import Foundation

/// Changes an eligible upstream response after the real server answered it. The matching request still reaches its
/// origin. Only complete, bounded replies reach the product's response transform.
struct ResponseTransformRule: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var enabled = true
    var name = ""
    /// `api.example.com` matches that host alone; `*.example.com` matches the domain and its subdomains.
    var host = ""
    /// A glob where `*` stands for any run of characters. A pattern containing `?` also matches the query string.
    var path = "*"
    /// Empty (or `ANY`) matches any method.
    var method = ""
    /// Developer ID only. A synchronous JavaScript function named `modifyResponse(args)`.
    var script = ""
    /// App Store only. A literal body in the same representation as the upstream reply.
    var bodyReplacement: ResponseBodyReplacement?

    static let methods = MockRule.methods

    static func newRule() -> Self {
        var rule = Self(path: "/*")
        rule.configure(for: .json)
        return rule
    }

    private mutating func configure(for representation: ResponseRepresentation) {
        #if APP_STORE
        bodyReplacement = ResponseBodyReplacement(representation: representation)
        #else
        script = Self.template(for: representation)
        #endif
    }

    var title: String {
        name.isEmpty ? "\(method.isEmpty ? "ANY" : method.uppercased()) \(host)\(path)" : name
    }

    /// Prefill the endpoint from the selected exchange without copying captured payload bytes into settings.
    init(transforming exchange: HTTPExchange, representation: ResponseRepresentation) {
        let endpoint = exchange.path.split(separator: "?").first.map(String.init) ?? "/"
        self.init(name: "Transform \(exchange.method.uppercased()) \(exchange.host)\(endpoint)",
                  host: exchange.host, path: endpoint, method: exchange.method)
        configure(for: representation)
    }

    init(id: UUID = UUID(), enabled: Bool = true, name: String = "", host: String = "", path: String = "*",
         method: String = "", script: String = "", bodyReplacement: ResponseBodyReplacement? = nil) {
        self.id = id; self.enabled = enabled; self.name = name; self.host = host; self.path = path
        self.method = method; self.script = script; self.bodyReplacement = bodyReplacement
    }

    enum CodingKeys: String, CodingKey { case id, enabled, name, host, path, method, script, bodyReplacement }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? "*"
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? ""
        script = try c.decodeIfPresent(String.self, forKey: .script) ?? ""
        bodyReplacement = try c.decodeIfPresent(ResponseBodyReplacement.self, forKey: .bodyReplacement)
    }

    static func template(for representation: ResponseRepresentation) -> String {
        switch representation {
        case .json:
            return """
            function modifyResponse(args) {
              const { method, url, responseJSON, requestHeaders } = args;

              // Change responseJSON in place, or return a replacement JSON value.
              return responseJSON;
            }
            """
        case .text:
            return """
            function modifyResponse(args) {
              const { method, url, responseText, requestHeaders } = args;

              // Return the text the app should receive.
              return responseText;
            }
            """
        }
    }
}

/// The supported body representations.
enum ResponseRepresentation: String, Codable, Equatable, Sendable {
    case json
    case text

    static func detect(headers: [HTTPHeader], body: Data) -> ResponseRepresentation? {
        let type = headers.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
            .split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if type == "application/json" || type.hasSuffix("+json") {
            return (try? JSONSerialization.jsonObject(with: body)) == nil ? nil : .json
        }
        guard String(data: body, encoding: .utf8) != nil else { return nil }
        return .text
    }
}

/// Literal, user-authored replacement bytes. The format must agree with the upstream Content-Type.
struct ResponseBodyReplacement: Codable, Equatable, Sendable {
    var representation: ResponseRepresentation = .json
    var text = ""

    var bytes: Data? {
        guard !text.isEmpty, text.utf8.count <= ResponseGate.holdLimit else { return nil }
        let data = Data(text.utf8)
        guard representation != .json || Self.isJSON(data) else { return nil }
        return data
    }

    static func representation(headers: [HTTPHeader]) -> ResponseRepresentation? {
        let types = headers.filter { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
        guard types.count == 1 else { return nil }
        let fields = types[0].value.lowercased().components(separatedBy: ";")
        let type = fields[0].trimmingCharacters(in: .whitespaces)
        for parameter in fields.dropFirst() {
            let parts = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.first?.trimmingCharacters(in: .whitespaces) == "charset" else { continue }
            guard parts.count == 2,
                  ["utf-8", "\"utf-8\""].contains(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
        }
        if type == "application/json" || type.hasSuffix("+json") { return .json }
        return type.hasPrefix("text/") && type != "text/event-stream" ? .text : nil
    }

    static func accepts(status: Int?, headers: [HTTPHeader]) -> Bool {
        guard let status, (200...599).contains(status), ![204, 205, 206, 304].contains(status) else { return false }
        return !headers.contains { $0.name.caseInsensitiveCompare("Content-Range") == .orderedSame }
    }

    static func detect(headers: [HTTPHeader], body: Data) -> ResponseRepresentation? {
        guard let representation = representation(headers: headers), body.count <= ResponseGate.holdLimit,
              !body.contains(0), String(data: body, encoding: .utf8) != nil,
              representation != .json || isJSON(body) else { return nil }
        return representation
    }

    private static func isJSON(_ data: Data) -> Bool {
        // JSONSerialization also detects UTF-16/32 automatically. Only UTF-8 bytes are permitted here.
        !data.contains(0) && (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil
    }
}

/// The small, credential-free request context a response script can inspect.
struct ResponseTransformRequest: Equatable, Sendable {
    var method: String
    var url: String
    var headers: [String: String]

    init(head: HTTPHead, host: String, scheme: String, port: Int) {
        method = head.method
        let defaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        url = "\(scheme)://\(host)\(defaultPort ? "" : ":\(port)")\(Self.redactedTarget(head.target))"
        var safe: [String: String] = [:]
        for header in head.headers where !HeaderRedaction.isSecret(header.name) {
            // HTTP permits repeated headers. A script gets the last public value, which is predictable and avoids
            // inventing a delimiter that could alter the meaning of a value.
            safe[header.name] = header.value
        }
        headers = safe
    }

    /// Query values often carry credentials too. Keep their names and replace only values whose names are known to
    /// be credentials, so scripts can branch on public routing parameters without receiving a token by accident.
    private static func redactedTarget(_ target: String) -> String {
        guard var parts = URLComponents(string: "http://flowlight.invalid\(target)") else { return target }
        if let items = parts.queryItems {
            parts.queryItems = items.map { item in
                HeaderRedaction.isSecret(item.name) ? URLQueryItem(name: item.name, value: "•••") : item
            }
        }
        let rendered = parts.percentEncodedPath + (parts.percentEncodedQuery.map { "?\($0)" } ?? "")
        return rendered.isEmpty ? "/" : rendered
    }
}

enum ResponseTransformRules {
    static func supported(_ rules: [ResponseTransformRule]) -> [ResponseTransformRule] {
        #if APP_STORE
        rules.filter { $0.script.isEmpty && $0.bodyReplacement != nil }
        #else
        rules
        #endif
    }

    static func intervention(_ rules: [ResponseTransformRule], flow: ProxyFlow) -> ResponseGate.Intervention? {
        let hostRules = matching(supported(rules), host: flow.host)
        guard !hostRules.isEmpty else { return nil }
        let applicableRules: (ResponseGate.Context) -> [ResponseTransformRule] = { context in
            applicable(hostRules, host: flow.host, method: context.head.method, path: context.head.target)
        }
        let acceptsResponseHead: (ResponseGate.Context, HTTPHead) -> Bool
        #if APP_STORE
        acceptsResponseHead = { context, head in
            guard head.startLine.hasPrefix("HTTP/1.1 "),
                  ResponseBodyReplacement.accepts(status: head.status, headers: head.headers),
                  let representation = ResponseBodyReplacement.representation(headers: head.headers) else { return false }
            return applicableRules(context).contains { $0.bodyReplacement?.representation == representation }
        }
        #else
        acceptsResponseHead = { _, _ in true }
        #endif
        return ResponseGate.Intervention(
            transform: { context, head, body in
                let applicable = applicableRules(context)
                guard !applicable.isEmpty else { return nil }
                let transformed: Data
                let applied: [ResponseTransformRule]
                #if APP_STORE
                guard let (replacement, rule) = replaceBody(applicable, head: head, body: body) else { return nil }
                transformed = replacement
                applied = [rule]
                #else
                let request = ResponseTransformRequest(head: context.head, host: flow.host, scheme: flow.scheme, port: flow.port)
                guard let replacement = ResponseScriptRunner.shared.transform(rules: applicable, request: request,
                                                                             responseHead: head, responseBody: body) else { return nil }
                transformed = replacement.body
                applied = replacement.rules
                #endif
                let reference = InspectionPolicyReference.encode(applied.map {
                    InspectionPolicyReference.Entry(id: $0.id, title: $0.title)
                }) ?? applied.map(\.title).joined(separator: " · ")
                return ResponseGate.Replacement(body: transformed, note: reference)
            },
            shouldTransform: { !applicableRules($0).isEmpty },
            acceptsResponseHead: acceptsResponseHead
        )
    }

    /// Store tries rules in list order. Attribute only the first compatible replacement, and preserve the upstream
    /// bytes and attribution if that replacement is identical.
    static func replaceBody(_ rules: [ResponseTransformRule], head: HTTPHead, body: Data) -> (Data, ResponseTransformRule)? {
        guard let representation = ResponseBodyReplacement.detect(headers: head.headers, body: body) else { return nil }
        for rule in rules where rule.script.isEmpty && rule.bodyReplacement?.representation == representation {
            guard let replacement = rule.bodyReplacement?.bytes else { continue }
            return replacement == body ? nil : (replacement, rule)
        }
        return nil
    }

    static func matching(_ rules: [ResponseTransformRule], host: String) -> [ResponseTransformRule] {
        rules.filter { $0.enabled && GlobMatch.host($0.host, host) }
    }

    static func applicable(_ rules: [ResponseTransformRule], host: String, method: String, path: String) -> [ResponseTransformRule] {
        rules.filter {
            $0.enabled && GlobMatch.host($0.host, host) && GlobMatch.method($0.method, method) && GlobMatch.path($0.path, path)
        }
    }
}

/// The selected exchange plus only display-safe data for a prefilled editor. It intentionally contains no retained
/// request/response body: transform rules are settings and must not silently outlive captured traffic.
struct ResponseTransformDraft: Identifiable, Equatable, Sendable {
    var id: UUID { rule.id }
    var rule: ResponseTransformRule
    var method: String
    var url: String
    var status: Int?
    var requestHeaders: [HTTPHeader]
    var responseHeaders: [HTTPHeader]
    var representation: ResponseRepresentation?
    var unavailableReason: String?

    init(exchange: HTTPExchange, responseBody: Data?) {
        let representation: ResponseRepresentation?
        let unavailableReason: String?
        if exchange.note != nil || exchange.mockRule != nil {
            representation = nil
            unavailableReason = L("Only a real upstream response can be modified.")
        } else if exchange.responseTruncated {
            representation = nil
            unavailableReason = L("This response was only partially retained, so Flowlight cannot safely prepare a transform.")
        } else if exchange.responseHeaders.contains(where: { $0.name.caseInsensitiveCompare("Transfer-Encoding") == .orderedSame }) {
            representation = nil
            unavailableReason = L("This response was streamed or chunked, so Flowlight cannot safely transform it.")
        } else if let encoding = exchange.responseHeaders.first(where: { $0.name.caseInsensitiveCompare("Content-Encoding") == .orderedSame })?.value,
                  !encoding.trimmingCharacters(in: .whitespaces).isEmpty,
                  encoding.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("identity") != .orderedSame {
            representation = nil
            unavailableReason = L("This response was compressed, so Flowlight cannot safely transform it.")
        } else if let responseBody {
            #if APP_STORE
            let fixedLength = ResponseGate.fixedLength(headers: exchange.responseHeaders)
            if exchange.method != "HEAD", fixedLength == responseBody.count,
               ResponseGate.hasIdentityEncoding(headers: exchange.responseHeaders),
               ResponseBodyReplacement.accepts(status: exchange.status, headers: exchange.responseHeaders) {
                representation = ResponseBodyReplacement.detect(headers: exchange.responseHeaders, body: responseBody)
            } else {
                representation = nil
            }
            #else
            representation = ResponseRepresentation.detect(headers: exchange.responseHeaders, body: responseBody)
            #endif
            unavailableReason = representation == nil ? L("This response is not a complete JSON or UTF-8 text response.") : nil
        } else {
            representation = nil
            unavailableReason = L("The captured response body is unavailable.")
        }
        self.representation = representation
        self.unavailableReason = unavailableReason
        rule = ResponseTransformRule(transforming: exchange, representation: representation ?? .text)
        method = exchange.method
        url = exchange.url
        status = exchange.status
        requestHeaders = exchange.requestHeaders
        responseHeaders = exchange.responseHeaders
    }
}
