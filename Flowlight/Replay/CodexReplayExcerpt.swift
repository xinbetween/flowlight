import CoreFoundation
import Foundation

struct ReplayExcerptSection: Equatable, Sendable {
    enum Kind: String, Sendable {
        case message, invocation, command, arguments, result, requestedFiles, reportedFiles
    }

    let kind: Kind
    let text: String
    let truncated: Bool
    let programLabel: String?

    init(kind: Kind, text: String, truncated: Bool, programLabel: String? = nil) {
        self.kind = kind
        self.text = text
        self.truncated = truncated
        self.programLabel = programLabel
    }
}

/// Renders a single verified rollout line into transient plain text. No filesystem or tool access.
enum CodexReplayExcerpt {
    private typealias Object = [String: Any]
    private typealias Kind = ReplayExcerptSection.Kind
    private static let maximumLineBytes = 256 * 1024 // The replay JSONL framer's default.
    private static let maximumFieldBytes = 32 * 1024
    private static let maximumSectionBytes = 8 * 1024
    private static let maximumBlocks = 128
    private static let maximumFiles = 32
    private static let redacted = "[Redacted]"
    private static let omitted = "[Excerpt omitted]"
    private static let binary = "[Binary content omitted]"

    static func sections(from validatedLine: Data) -> [ReplayExcerptSection] {
        guard validatedLine.count <= maximumLineBytes,
              let envelope = (try? JSONSerialization.jsonObject(with: validatedLine)) as? Object,
              let payload = envelope["payload"] as? Object,
              let type = payload["type"] as? String else { return [] }
        switch envelope["type"] as? String {
        case "response_item": return response(type, payload)
        case "event_msg": return event(type, payload)
        default: return []
        }
    }

    /// A preview for separately supplied capture evidence. Incomplete bodies have no safe preview.
    static func httpBody(_ body: Data, isTruncated: Bool, contentType: String) -> (text: String, truncated: Bool)? {
        guard !isTruncated, body.count <= maximumFieldBytes, let text = String(data: body, encoding: .utf8) else { return nil }
        let mime = contentType.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let preview: Preview?
        if mime == "application/json" || (mime.hasPrefix("application/") && mime.hasSuffix("+json")) {
            preview = encodedJSON(text).map(json)
        } else if mime == "text/event-stream" {
            preview = eventStream(text)
        } else {
            return nil
        }
        guard let section = one(.result, preview).first else { return nil }
        return (section.text, section.truncated)
    }

    private static func eventStream(_ text: String) -> Preview? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard normalized.hasSuffix("\n\n") else { return nil }
        var data: [Substring] = []
        var count = 0
        var completedResponse: Object?
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("data:") {
                let value = line.dropFirst(5)
                data.append(value.first == " " ? value.dropFirst() : value)
            } else if line.isEmpty, !data.isEmpty {
                let event = data.joined(separator: "\n")
                data.removeAll(keepingCapacity: true)
                if event == "[DONE]" { continue }
                count += 1
                guard count <= maximumBlocks, let decoded = encodedJSON(event) as? Object else { return nil }
                // Token deltas can split credentials across events. Only the final assembled Responses API object is previewable.
                let response = decoded["response"] as? Object
                if decoded["type"] as? String == "response.completed", response?["object"] as? String == "response",
                   response?["status"] as? String == "completed" {
                    completedResponse = response
                } else {
                    completedResponse = nil
                }
            }
        }
        return completedResponse.map(json)
    }

    private static func response(_ type: String, _ payload: Object) -> [ReplayExcerptSection] {
        switch type {
        case "message":
            switch payload["role"] as? String {
            case "user": return one(.message, blocks(payload["content"], types: ["input_text"]))
            case "assistant": return one(.message, blocks(payload["content"], types: ["output_text"]))
            default: return []
            }
        case "function_call", "custom_tool_call":
            let custom = type == "custom_tool_call"
            let name = payload["name"] as? String
            let invocation = one(.invocation, joined([field(payload["namespace"]), field(name)], separator: "/"))
            let defaultNamespace = payload["namespace"] == nil || payload["namespace"] is NSNull
            // The custom apply_patch input includes the complete diff. File records supply its operations.
            if custom && name == "apply_patch" { return invocation }
            if custom && name == "exec" {
                // The input is source code. Expose only a proven, decoded shell command.
                guard defaultNamespace, let input = payload["input"] as? String,
                      let shell = CodexCodeModeShell.decode(input) else { return invocation }
                return shellCommand(shell.command, workingDirectory: shell.workingDirectory)
            }
            if !custom && defaultNamespace && name == ReplayBuiltInTool.execCommand.rawValue,
               let input = payload["arguments"] as? String, let arguments = CodexReplayStep.commandArguments(input),
               let command = arguments.command {
                return shellCommand(command, workingDirectory: arguments.workingDirectory)
            }
            return invocation + one(.arguments, jsonOrText(payload[custom ? "input" : "arguments"], requireJSON: !custom))
        case "function_call_output", "custom_tool_call_output":
            return one(.result, output(payload["output"]))
        case "local_shell_call":
            guard let action = payload["action"] as? Object, action["type"] as? String == "exec" else { return [] }
            return shellInvocation(action)
        default: return []
        }
    }

    private static func event(_ type: String, _ payload: Object) -> [ReplayExcerptSection] {
        switch type {
        case "user_message", "agent_message": return one(.message, recordedText(payload["message"]))
        case "exec_command_begin": return shellInvocation(payload)
        case "exec_command_end": return one(.result, shellResult(payload))
        case "mcp_tool_call_begin", "mcp_tool_call_end":
            guard let invocation = payload["invocation"] as? Object else { return [] }
            if type == "mcp_tool_call_begin" { return mcpInvocation(invocation) }
            guard let result = payload["result"] as? Object, (result["Ok"] != nil) != (result["Err"] != nil) else { return [] }
            if let ok = result["Ok"] as? Object { return one(.result, mcpResult(ok)) }
            return one(.result, recordedText(result["Err"]))
        case "patch_apply_begin", "patch_apply_end":
            return patch(payload, started: type == "patch_apply_begin", legacy: true)
        case "item_started", "item_completed":
            guard let item = payload["item"] as? Object else { return [] }
            return turnItem(item, started: type == "item_started")
        default: return []
        }
    }

    private static func turnItem(_ item: Object, started: Bool) -> [ReplayExcerptSection] {
        switch item["type"] as? String {
        case "UserMessage", "AgentMessage":
            guard !started else { return [] }
            return one(.message, blocks(item["content"], types: ["text", "Text"]))
        case "FunctionCallOutput" where !started: return one(.result, output(item["output"]))
        case "CommandExecution": return started ? shellInvocation(item) : one(.result, shellResult(item))
        case "McpToolCall":
            if started { return mcpInvocation(item) }
            let error = item["error"] as? Object
            let result = (item["result"] as? Object).flatMap(mcpResult)
            return one(.result, joined([result, jsonOrText(error?["message"])]))
        case "FileChange": return patch(item, started: started, legacy: false)
        default: return []
        }
    }

    private static func shellInvocation(_ fields: Object) -> [ReplayExcerptSection] {
        let directory = (fields["working_directory"] ?? fields["cwd"]) as? String
        // Raw interactive input can be a response to an unrecorded password prompt.
        if let words = fields["command"] as? [String] { return shellCommand(words, workingDirectory: directory) }
        if let command = fields["command"] as? String { return shellCommand(command, workingDirectory: directory) }
        return shellDirectory(directory)
    }

    /// Render a command from an adapter's explicitly recorded shell tool input.
    static func shellCommand(_ command: String, workingDirectory: String? = nil, powerShell: Bool = false) -> [ReplayExcerptSection] {
        let directory = shellDirectory(workingDirectory)
        guard let plain = plaintext(command, powerShell: powerShell) else { return directory }
        let words = powerShell || plain.truncated ? nil : ReplayShellSyntax.literalWords(command)
        // Shell quote concatenation can split credential names and values in the raw source.
        let decoded = words.flatMap { plaintext($0.joined(separator: " ")) }
        let preview = decoded.flatMap { isWithheld($0) ? $0 : nil } ?? plain
        let program = words.flatMap(ReplayShellSyntax.programLabel)
        return one(.command, preview, redactNativeIDs: true, programLabel: program) + directory
    }

    /// Render argv with its boundaries intact, unwrapping only the established system shell forms.
    static func shellCommand(_ words: [String], workingDirectory: String? = nil) -> [ReplayExcerptSection] {
        let directory = shellDirectory(workingDirectory)
        guard !words.isEmpty else { return directory }
        guard words.count <= 64, words.reduce(words.count - 1, { $0 + $1.utf8.count }) <= maximumFieldBytes else {
            return one(.command, .omitted) + directory
        }
        if let command = ReplayShellSyntax.wrappedCommand(words) { return shellCommand(command, workingDirectory: workingDirectory) }
        let program = ReplayShellSyntax.programLabel(words)
        // Scan across argv boundaries for options such as --password followed by a separate value.
        if let combined = plaintext(words.joined(separator: " ")), isWithheld(combined) {
            return one(.command, combined, programLabel: program) + directory
        }
        let sanitized = words.map { plaintext($0)?.text ?? "" }
        guard let encoded = try? JSONSerialization.data(withJSONObject: sanitized, options: [.withoutEscapingSlashes]) else {
            return one(.command, .omitted) + directory
        }
        let preview = Preview(text: String(decoding: encoded, as: UTF8.self))
        return one(.command, preview, redactNativeIDs: true, programLabel: program) + directory
    }

    private static func shellDirectory(_ path: String?) -> [ReplayExcerptSection] {
        one(.arguments, field(path)?.labeled("Working directory"), redactNativeIDs: true)
    }

    private static func isWithheld(_ preview: Preview) -> Bool {
        preview.truncated || preview.text == redacted || preview.text == binary
    }

    private static func shellResult(_ fields: Object) -> Preview? {
        recordedText(fields["aggregated_output"]) ?? streams(fields)
    }

    private static func streams(_ fields: Object) -> Preview? {
        let out = fields["stdout"] as? String ?? ""
        let err = fields["stderr"] as? String ?? ""
        // Scan together before introducing labels or other material between the streams.
        if out.isEmpty { return recordedText(err)?.labeled("Stderr") }
        if err.isEmpty { return recordedText(out)?.labeled("Stdout") }
        return recordedText(out + "\n" + err)?.labeled("Stdout / stderr")
    }

    private static func mcpInvocation(_ fields: Object) -> [ReplayExcerptSection] {
        let invocation = joined([field(fields["server"]), field(fields["tool"])], separator: "/")
        return one(.invocation, invocation) + one(.arguments, jsonOrText(fields["arguments"]))
    }

    private static func mcpResult(_ fields: Object) -> Preview? {
        joined([
            blocks(fields["content"], types: ["text"]),
            (fields["structuredContent"] as? Object).map(json)?.labeled("Structured result")
        ])
    }

    private static func patch(_ fields: Object, started: Bool, legacy: Bool) -> [ReplayExcerptSection] {
        var sections: [ReplayExcerptSection] = []
        if let changes = fields["changes"] as? Object, !changes.isEmpty {
            var lines: [Preview] = []
            for path in changes.keys.sorted().prefix(maximumFiles) {
                guard let change = changes[path] as? Object, let path = filePath(path) else { continue }
                switch change["type"] as? String {
                case "add": lines.append(path.labeled("Add"))
                case "delete": lines.append(path.labeled("Delete"))
                case "update":
                    if let destination = filePath(change["move_path"]) {
                        lines.append(.init(text: "Update and move: \(path.text) → \(destination.text)",
                                           truncated: path.truncated || destination.truncated))
                    } else {
                        lines.append(path.labeled("Update"))
                    }
                default: continue
                }
            }
            if changes.count > maximumFiles { lines.append(.omitted) }
            if !lines.isEmpty, !started {
                let outcome: String
                switch fields["status"] as? String {
                case "declined": outcome = "declined"
                case "failed": outcome = "failed"
                default:
                    if legacy, let success = fields["success"] as? NSNumber,
                       CFGetTypeID(success) == CFBooleanGetTypeID() {
                        outcome = success.boolValue ? "succeeded" : "failed"
                    } else {
                        outcome = fields["status"] as? String == "completed" ? "completed" : "unspecified"
                    }
                }
                lines.insert(.init(text: "Reported patch outcome: \(outcome)"), at: 0)
            }
            sections += one(started ? .requestedFiles : .reportedFiles, joined(lines.map(Optional.some)))
        }
        if !started { sections += one(.result, streams(fields)) }
        return sections
    }

    private static func filePath(_ value: Any?) -> Preview? {
        guard let value = value as? String, let path = plaintext(value) else { return nil }
        // Quoting prevents embedded newlines and tabs from impersonating another file operation.
        guard let escaped = try? JSONSerialization.data(withJSONObject: path.text, options: [.fragmentsAllowed, .withoutEscapingSlashes]) else {
            return .omitted
        }
        return .init(text: String(decoding: escaped, as: UTF8.self), truncated: path.truncated)
    }

    private struct Preview {
        let text: String
        var truncated = false
        static let omitted = Preview(text: CodexReplayExcerpt.omitted, truncated: true)

        func labeled(_ label: String) -> Self { .init(text: "\(label): \(text)", truncated: truncated) }
    }

    static func transcriptText(_ text: [String], kind: ReplayExcerptSection.Kind) -> [ReplayExcerptSection] {
        one(kind, textPreview(text), redactNativeIDs: true)
    }

    static func transcriptTool(name: String?, input: [String: Any]) -> [ReplayExcerptSection] {
        one(.invocation, field(name)) + one(.arguments, json(input), redactNativeIDs: true)
    }

    private static let nativeID = try! NSRegularExpression(pattern: #"(?i)[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|\b(?:toolu|srvtoolu|msg|req|session|sess)_[a-z0-9_-]+"#)

    private static func one(_ kind: Kind, _ candidate: Preview?, redactNativeIDs: Bool = false,
                            programLabel: String? = nil) -> [ReplayExcerptSection] {
        guard let candidate, !candidate.text.isEmpty else { return [] }
        let preview: Preview
        if redactNativeIDs {
            let text = nativeID.stringByReplacingMatches(in: candidate.text,
                range: NSRange(candidate.text.startIndex..., in: candidate.text), withTemplate: redacted)
            preview = .init(text: text, truncated: candidate.truncated)
        } else {
            preview = candidate
        }
        guard preview.text.utf8.count > maximumSectionBytes else {
            return [.init(kind: kind, text: preview.text, truncated: preview.truncated, programLabel: programLabel)]
        }
        // The underlying fields have been inspected completely. Clip only sanitized text.
        var end = preview.text.unicodeScalars.startIndex
        var remaining = maximumSectionBytes
        while end < preview.text.unicodeScalars.endIndex {
            remaining -= preview.text.unicodeScalars[end].utf8.count
            if remaining < 0 { break }
            preview.text.unicodeScalars.formIndex(after: &end)
        }
        return [.init(kind: kind, text: String(preview.text.unicodeScalars[..<end]), truncated: true, programLabel: programLabel)]
    }

    private static func joined(_ parts: [Preview?], separator: String = "\n") -> Preview? {
        let present = parts.compactMap { $0 }
        guard !present.isEmpty else { return nil }
        return .init(text: present.map(\.text).joined(separator: separator), truncated: present.contains { $0.truncated })
    }

    private static func output(_ value: Any?) -> Preview? {
        if value is [Any] { return blocks(value, types: ["input_text", "output_text"]) }
        return recordedText(value)
    }

    private static func blocks(_ value: Any?, types: Set<String>) -> Preview? {
        guard let blocks = value as? [Any] else { return nil }
        guard blocks.count <= maximumBlocks else { return .omitted }
        var text: [String] = []
        for block in blocks {
            guard let block = block as? Object, let type = block["type"] as? String, types.contains(type) else { continue }
            guard let part = block["text"] as? String else { return .omitted }
            text.append(part)
        }
        return textPreview(text)
    }

    private static func textPreview(_ text: [String]) -> Preview? {
        let joined = text.joined(separator: "\n")
        // Also inspect adjacent chunks without the display separator, which can split a token.
        if text.count > 1, plaintext(text.joined())?.text == redacted { return .init(text: redacted) }
        return recordedText(joined)
    }

    private static func recordedText(_ value: Any?) -> Preview? {
        guard let text = value as? String else { return nil }
        return jsonOrText(text)
    }

    private static func field(_ value: Any?) -> Preview? {
        (value as? String).flatMap { plaintext($0) }
    }

    private static func jsonOrText(_ value: Any?, requireJSON: Bool = false) -> Preview? {
        guard let value, !(value is NSNull) else { return nil }
        guard let string = value as? String else { return requireJSON ? .omitted : json(value) }
        guard string.utf8.count <= maximumFieldBytes else { return .omitted }
        if let decoded = encodedJSON(string) { return json(decoded) }
        return requireJSON ? .omitted : plaintext(string)
    }

    private static func encodedJSON(_ text: String) -> Any? {
        let first = text.first { !$0.isWhitespace }
        guard first == "{" || first == "[" || first == "\"" else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
    }

    private static func json(_ value: Any) -> Preview {
        var nodes = 256
        var remainingBytes = maximumFieldBytes
        guard let clean = sanitizeJSON(value, depth: 0, nodes: &nodes, bytes: &remainingBytes),
              let data = try? JSONSerialization.data(withJSONObject: clean, options: [.fragmentsAllowed, .sortedKeys, .prettyPrinted, .withoutEscapingSlashes]) else {
            return .omitted
        }
        return .init(text: String(decoding: data, as: UTF8.self))
    }

    private static func sanitizeJSON(_ value: Any, depth: Int, nodes: inout Int, bytes: inout Int) -> Any? {
        guard depth <= 8, nodes > 0, bytes >= 0 else { return nil }
        nodes -= 1
        if let text = value as? String {
            bytes -= text.utf8.count
            guard bytes >= 0 else { return nil }
            if let nested = encodedJSON(text) {
                return sanitizeJSON(nested, depth: depth + 1, nodes: &nodes, bytes: &bytes)
            }
            return plaintext(text)?.text ?? ""
        }
        if let object = value as? Object {
            guard object.count <= nodes else { return nil }
            if let type = object["type"] as? String, binaryTypes.contains(normalizedKey(type)) { return binary }
            // Header lists often use name/value records instead of dictionary keys.
            let pairName = (object["name"] ?? object["key"]) as? String
            let sensitivePair = pairName.map(isSensitiveKey) ?? false
            var clean: Object = [:]
            for (key, value) in object {
                bytes -= key.utf8.count
                guard bytes >= 0 else { return nil }
                if binaryKeys.contains(normalizedKey(key)) { continue }
                guard let label = plaintext(key)?.text, label != redacted, label != binary else { continue }
                if isSensitiveKey(key) || (sensitivePair && normalizedKey(key) == "value") {
                    clean[label] = redacted
                } else {
                    guard let entry = sanitizeJSON(value, depth: depth + 1, nodes: &nodes, bytes: &bytes) else { return nil }
                    clean[label] = entry
                }
            }
            return clean
        }
        if let array = value as? [Any] {
            guard array.count <= nodes else { return nil }
            if array.count == 2, let key = array.first as? String, isSensitiveKey(key) {
                bytes -= key.utf8.count
                return bytes >= 0 ? [plaintext(key)?.text ?? redacted, redacted] : nil
            }
            var items: [Any] = []
            for item in array {
                guard let entry = sanitizeJSON(item, depth: depth + 1, nodes: &nodes, bytes: &bytes) else { return nil }
                items.append(entry)
            }
            return items
        }
        return (value is NSNumber || value is NSNull) ? value : nil
    }

    private static let binaryKeys: Set<String> = ["audio", "audiodata", "base64", "b64json", "binary", "blob", "bytes",
                                                  "image", "imageurl", "imagedata", "filedata", "pdfdata", "unifieddiff", "patch",
                                                  "encryptedcontent"]
    private static let binaryTypes: Set<String> = ["image", "inputimage", "outputimage", "audio", "inputaudio",
                                                   "outputaudio", "buffer", "blob", "resource", "resourcelink"]

    private static func normalizedKey(_ key: String) -> String {
        key.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static let sensitiveSuffixes = ["authorization", "apikey", "authtoken", "accesstoken", "refreshtoken",
                                             "sessiontoken", "idtoken", "apitoken", "password", "passwd", "passphrase", "cookie",
                                             "privatekey", "secretkey", "signingkey", "authkey", "clientkey", "consumerkey",
                                             "secret", "credential", "signature", "accesskey", "accesskeyid", "sessionid",
                                             "connectionstring", "databaseurl"]

    private static func isSensitiveKey(_ key: String) -> Bool {
        let normalized = normalizedKey(key)
        if ["auth", "authentication", "key", "pass", "pwd", "token", "bearer", "sig"].contains(normalized) { return true }
        return sensitiveSuffixes.contains { normalized.hasSuffix($0) || normalized.hasSuffix($0 + "s") }
    }

    private static func plaintext(_ value: String, powerShell: Bool = false) -> Preview? {
        guard value.utf8.count <= maximumFieldBytes else { return .omitted }
        guard !value.unicodeScalars.contains(where: { $0.value == 0 || $0.value == 0xfffd }) else {
            return .init(text: binary)
        }
        let withoutANSI = ansiPattern.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "")
        var text = String.UnicodeScalarView()
        for scalar in withoutANSI.unicodeScalars {
            if scalar == "\n" || scalar == "\t" { text.append(scalar); continue }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: continue
            default: text.append(scalar)
            }
        }
        let plain = String(text)
        guard !plain.isEmpty else { return nil }
        var inspected = plain.folding(options: [.widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "\\\n", with: "")
        // Recognize URL-encoded markers without replacing what the record actually displayed.
        for _ in 0...2 {
            if matches(credentialPattern, inspected) || matches(unsafeURL, inspected) ||
                (powerShell && matches(powerShellCredentialParameter, inspected)) {
                // The end of a free-text credential can be ambiguous (quoted or multiline).
                return .init(text: redacted)
            }
            if matches(binaryPattern, inspected) { return .init(text: binary) }
            guard let decoded = inspected.removingPercentEncoding, decoded != inspected else { break }
            inspected = decoded
        }
        return .init(text: plain)
    }

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static let credentialPattern = try! NSRegularExpression(pattern: #"""
        (?ix)(?: -----\s*(?:BEGIN|END)\b[^\r\n]{0,80}\bPRIVATE[\p{Z}\s]+KEY\b
          | (?:AKIA|ASIA)[A-Z0-9]{16}
          | (?:gh[pousr]_|github_pat_|glpat-|sk-|rk_(?:live|test)_|xox[baprs]-|AIza)[A-Za-z0-9_-]{12,}
          | eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+
          | \b(?:bearer|basic)\s+[A-Za-z0-9_.~+/-]+
          | \b(?:authorization|credentials?|auth(?:entication)?|key|password|passwd|passphrase|pwd|token|secret|signature|cookie|sig|[A-Z0-9_-]{0,96}(?:api[_-]?key|token|password|secret|private[_-]?key|access[_-]?key(?:[_-]?id)?|cookie|credentials?))\s*["'`]?\s*[:=]
          | (?:^|\s)["']?(?:--(?:[A-Z0-9_-]{0,96}[-_])?(?:password|passwd|passphrase|token|api[-_]?key|secret|credential|user|cookie|oauth2-bearer|proxy-user)|-[ubU])["']?(?=\s|=|$)
        )
        """#)
    private static let powerShellCredentialParameter = try! NSRegularExpression(
        pattern: #"(?i)(?:^|\s)-[A-Z0-9_-]{0,64}(?:password|passwd|passphrase|token|api[-_]?key|secret|credentials?|cookie)(?=\s|:|=|$)"#
    )
    // Any URL userinfo, query, or fragment may carry a credential under an application-specific key.
    private static let unsafeURL = try! NSRegularExpression(pattern: #"(?i)(?:[a-z][a-z0-9+.-]{0,31}:)?//[^\s/"'<>?#]*@|[a-z][a-z0-9+.-]{0,31}://[^\s"'<>]*[?#]"#)
    private static let ansiPattern = try! NSRegularExpression(pattern: #"(?:\x1B\[|\x{009B})[0-?]*[ -/]*[@-~]|(?:\x1B\]|\x{009D})[^\x07\x1B\x{009C}]*(?:\x07|\x1B\\|\x{009C})"#)
    private static let binaryPattern = try! NSRegularExpression(pattern: #"(?i)\bdata:[^\s,]{0,256},|\b(?:iVBORw0KGgo|/9j/|R0lGOD|JVBERi0|UEsDB|H4sIA)[A-Za-z0-9+/=_-]{8,}|[A-Za-z0-9+/_-]{128,}={0,2}"#)
}
