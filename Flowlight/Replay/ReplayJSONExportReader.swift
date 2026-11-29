import Foundation

/// Frames a snapshot of a user-selected JSON export. OpenCode v1.2.27's `opencode export`
/// writes one UTF-8 object with `info` and `messages`; each message has `info` and `parts`.
/// https://github.com/anomalyco/opencode/blob/4ee426ba549131c4903a71dfb6259200467aca81/packages/opencode/src/cli/cmd/export.ts
/// This reader checks the envelope and session membership. Part interpretation belongs to ingestion.
enum ReplayJSONExportReader {
    static let maximumChunkBytes = 16 * 1024
    static let maximumObjectBytes = 1024 * 1024
    static let maximumDepth = 64

    struct Session: Decodable, Equatable {
        struct Time: Decodable, Equatable {
            let created: Int64      // Unix milliseconds
            let updated: Int64
        }

        /// Native identity for grant-scoped token derivation. Treat all metadata as source data.
        let id: String
        let title: String?
        let version: String?
        let time: Time?
    }

    struct GooseSession: Equatable {
        /// Use only to derive a grant-scoped identity. Other export metadata is discarded.
        let id: String
    }

    struct Message: Equatable {
        /// Half-open byte range in the original file, including braces and excluding separators.
        let range: Range<UInt64>
        let bytes: Data
    }

    enum ReadError: Error, Equatable {
        case invalidJSON, unsupportedSchema, objectTooLarge, nestingTooDeep, shortRead
    }

    /// `readAt` reads exact ranges from one opened snapshot. Use cancellation to bound the
    /// duration of a pass. Callbacks are provisional until the entire document returns successfully.
    /// Stage bounded derived rows, then commit only after success and a source snapshot check.
    /// For excerpt provenance, store the range and a grant-keyed proof of its exact bytes. Reopen
    /// through the same grant and revision, check file identity and bounds, and verify the proof
    /// before interpreting the same message object and checking its session membership again.
    static func readOpenCode(snapshotSize: UInt64, cancellation: TrafficReadCancellation,
                             chunkBytes: Int = maximumChunkBytes, objectBytes: Int = maximumObjectBytes,
                             depth: Int = maximumDepth,
                             readAt: (UInt64, Int) throws -> Data,
                             onMessage: (Message) throws -> Void) throws -> Session {
        precondition((1...maximumChunkBytes).contains(chunkBytes))
        precondition((1...maximumObjectBytes).contains(objectBytes))
        precondition((1...maximumDepth).contains(depth))
        try cancellation.check()
        // Keep the nonescaping read callback scoped to this pass.
        return try withoutActuallyEscaping(readAt) { read in
            var reader = Reader(snapshotSize: snapshotSize, chunkBytes: chunkBytes, objectBytes: objectBytes,
                                depth: depth, cancellation: cancellation, readAt: read)
            return try reader.readOpenCode(onMessage: onMessage)
        }
    }

    /// Goose v1.61.1 serializes one Session with a conversation array in transcript order.
    /// https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/session/session_manager.rs#L2848
    /// As with OpenCode, emitted frames remain provisional until the envelope is validated.
    static func readGoose(snapshotSize: UInt64, cancellation: TrafficReadCancellation,
                          chunkBytes: Int = maximumChunkBytes, objectBytes: Int = maximumObjectBytes,
                          depth: Int = maximumDepth, readAt: (UInt64, Int) throws -> Data,
                          onMessage: (Message) throws -> Void) throws -> GooseSession {
        precondition((1...maximumChunkBytes).contains(chunkBytes))
        precondition((1...maximumObjectBytes).contains(objectBytes))
        precondition((1...maximumDepth).contains(depth))
        try cancellation.check()
        return try withoutActuallyEscaping(readAt) { read in
            var reader = Reader(snapshotSize: snapshotSize, chunkBytes: chunkBytes, objectBytes: objectBytes,
                                depth: depth, cancellation: cancellation, readAt: read)
            return try reader.readGoose(onMessage: onMessage)
        }
    }

    private struct Reader {
        let snapshotSize: UInt64
        let chunkBytes: Int
        let objectBytes: Int
        let depth: Int
        let cancellation: TrafficReadCancellation
        let readAt: (UInt64, Int) throws -> Data
        var offset: UInt64 = 0
        var chunkStart: UInt64 = 0
        var chunk = Data()

        mutating func readOpenCode(onMessage: (Message) throws -> Void) throws -> Session {
            try expect(0x7B) // {
            var session: Session?
            var sawMessages = false
            var messageSessionID: String?
            if try nextNonWhitespace() != 0x7D {
                while true {
                    let key = try readKey()
                    try expect(0x3A) // :
                    switch key {
                    case "info" where session == nil:
                        let info = try readObject(envelopeDepth: 1)
                        _ = try decodeObject(info.bytes) // Validate all fields, including ignored ones.
                        guard let decoded = try? JSONDecoder().decode(Session.self, from: info.bytes),
                              Self.isSessionID(decoded.id), messageSessionID == nil || messageSessionID == decoded.id else {
                            throw ReadError.unsupportedSchema
                        }
                        session = decoded
                    case "messages" where !sawMessages:
                        sawMessages = true
                        messageSessionID = try readMessages(sessionID: session?.id, onMessage: onMessage)
                    default:
                        // The pinned exporter writes exactly these two root members, once each.
                        throw ReadError.unsupportedSchema
                    }
                    guard try consumeComma() else { break }
                }
            }
            try expect(0x7D) // }
            guard try nextNonWhitespace() == nil else { throw ReadError.invalidJSON }
            guard let session, sawMessages else { throw ReadError.unsupportedSchema }
            try cancellation.check()
            return session
        }

        private mutating func readMessages(sessionID: String?, onMessage: (Message) throws -> Void) throws -> String? {
            try expect(0x5B) // [
            guard depth >= 2 else { throw ReadError.nestingTooDeep }
            var expectedID = sessionID
            if try nextNonWhitespace() != 0x5D {
                repeat {
                    let message = try readObject(envelopeDepth: 2)
                    // Release Foundation decode temporaries per message, even on a long-running worker.
                    try autoreleasepool {
                        let object = try decodeObject(message.bytes)
                        guard let info = object["info"] as? [String: Any], let id = info["sessionID"] as? String,
                              Self.isSessionID(id), expectedID == nil || expectedID == id,
                              object["parts"] is [Any] else { throw ReadError.unsupportedSchema }
                        expectedID = id
                        try cancellation.check()
                        try onMessage(message)
                        try cancellation.check()
                    }
                } while try consumeComma()
            }
            try expect(0x5D) // ]
            return expectedID
        }

        mutating func readGoose(onMessage: (Message) throws -> Void) throws -> GooseSession {
            try expect(0x7B) // {
            var keys: Set<String> = []
            var sessionID: String?
            if try nextNonWhitespace() != 0x7D {
                repeat {
                    let key = try readKey(maximumBytes: min(objectBytes, 256))
                    guard keys.count < 128 else { throw ReadError.objectTooLarge }
                    guard keys.insert(key).inserted else { throw ReadError.unsupportedSchema }
                    try expect(0x3A) // :
                    if key == "conversation" {
                        guard try nextNonWhitespace() == 0x5B else {
                            _ = try readGooseField()
                            throw ReadError.unsupportedSchema
                        }
                        try readGooseConversation(onMessage: onMessage)
                    } else {
                        try autoreleasepool {
                            let value = try readGooseField()
                            switch key {
                            case "id":
                                guard let id = value as? String, !id.isEmpty, id.utf8.count <= 128,
                                      id.utf8.allSatisfy(Self.isGooseIDByte) else { throw ReadError.unsupportedSchema }
                                sessionID = id
                            case "name", "working_dir", "created_at", "updated_at":
                                guard value is String else { throw ReadError.unsupportedSchema }
                            default:
                                break // Settings, recipes, usage and other session metadata are never projected.
                            }
                        }
                    }
                } while try consumeComma()
            }
            try expect(0x7D) // }
            guard try nextNonWhitespace() == nil else { throw ReadError.invalidJSON }
            guard let sessionID, keys.isSuperset(of: ["name", "working_dir", "created_at", "updated_at", "conversation"]) else {
                throw ReadError.unsupportedSchema
            }
            try cancellation.check()
            return .init(id: sessionID)
        }

        private mutating func readGooseConversation(onMessage: (Message) throws -> Void) throws {
            try expect(0x5B) // [
            guard depth >= 2 else { throw ReadError.nestingTooDeep }
            if try nextNonWhitespace() != 0x5D {
                repeat {
                    let message = try readObject(envelopeDepth: 2, uniqueKeys: true)
                    try autoreleasepool {
                        _ = try decodeObject(message.bytes)
                        try cancellation.check()
                        try onMessage(message)
                        try cancellation.check()
                    }
                } while try consumeComma()
            }
            try expect(0x5D) // ]
        }

        private static func isGooseIDByte(_ byte: UInt8) -> Bool {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: true // 0-9 A-Z a-z - _
            default: false
            }
        }

        private mutating func readGooseField() throws -> Any {
            guard let first = try nextNonWhitespace() else { throw ReadError.invalidJSON }
            let bytes: Data
            switch first {
            case 0x7B, 0x5B: // { [
                bytes = try readContainer(envelopeDepth: 1, uniqueKeys: true).bytes
            case 0x22: // "
                bytes = try readString(maximumBytes: objectBytes)
            default:
                var scalar = Data()
                while let byte = try peek(), !Self.isWhitespace(byte), byte != 0x2C, byte != 0x7D {
                    guard scalar.count < objectBytes else { throw ReadError.objectTooLarge }
                    scalar.append(byte)
                    offset += 1
                }
                bytes = scalar
            }
            guard let value = try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed) else {
                throw ReadError.invalidJSON
            }
            return value
        }

        private static func isSessionID(_ id: String) -> Bool {
            id.hasPrefix("ses") // OpenCode's upstream SessionID validator.
        }

        private func decodeObject(_ data: Data) throws -> [String: Any] {
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw ReadError.invalidJSON
            }
            return object
        }

        private mutating func readObject(envelopeDepth: Int, uniqueKeys: Bool = false) throws -> Message {
            guard try nextNonWhitespace() == 0x7B else { throw ReadError.invalidJSON }
            return try readContainer(envelopeDepth: envelopeDepth, uniqueKeys: uniqueKeys)
        }

        private mutating func readContainer(envelopeDepth: Int, uniqueKeys: Bool) throws -> Message {
            let start = offset
            var bytes = Data()
            var closers: [UInt8] = []
            var containerKeys: [Set<String>] = []
            var keyStart: Int?
            var inString = false
            var escaped = false
            var previousToken: UInt8? = nil
            while let byte = try peek() {
                guard bytes.count < objectBytes else { throw ReadError.objectTooLarge }
                offset += 1
                bytes.append(byte)
                if inString {
                    guard byte >= 0x20 else { throw ReadError.invalidJSON }
                    if escaped { escaped = false }
                    else if byte == 0x5C { escaped = true } // \
                    else if byte == 0x22 {
                        inString = false
                        if let start = keyStart {
                            let key = try Self.decodeKey(bytes[start..<bytes.count])
                            guard containerKeys[containerKeys.count - 1].insert(key).inserted else {
                                throw ReadError.invalidJSON
                            }
                            keyStart = nil
                        }
                    }
                    continue
                }
                if Self.isWhitespace(byte) { continue }
                guard byte >= 0x20 else { throw ReadError.invalidJSON }
                switch byte {
                case 0x22: // "
                    inString = true
                    if uniqueKeys, closers.last == 0x7D, previousToken == 0x7B || previousToken == 0x2C {
                        keyStart = bytes.count - 1
                    }
                case 0x7B, 0x5B: // { [
                    guard envelopeDepth + closers.count < depth else { throw ReadError.nestingTooDeep }
                    closers.append(byte == 0x7B ? 0x7D : 0x5D)
                    if uniqueKeys { containerKeys.append([]) }
                case 0x7D, 0x5D: // } ]
                    // Foundation accepts a trailing comma inside objects and arrays.
                    guard closers.popLast() == byte, previousToken != 0x2C else { throw ReadError.invalidJSON }
                    if uniqueKeys { containerKeys.removeLast() }
                    if closers.isEmpty { return .init(range: start..<offset, bytes: bytes) }
                default: break
                }
                previousToken = byte
            }
            throw ReadError.invalidJSON
        }

        private mutating func readKey(maximumBytes: Int = 64) throws -> String {
            // Both of the OpenCode envelope keys fit in 64 bytes even with full escaping.
            do { return try Self.decodeKey(readString(maximumBytes: maximumBytes)) }
            catch ReadError.objectTooLarge { throw ReadError.invalidJSON }
        }

        private static func decodeKey(_ bytes: Data) throws -> String {
            guard let key = (try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)) as? String else {
                throw ReadError.invalidJSON
            }
            return key
        }

        private mutating func readString(maximumBytes: Int) throws -> Data {
            try expect(0x22) // "
            var bytes = Data([0x22])
            var escaped = false
            while let byte = try peek() {
                guard bytes.count < maximumBytes else { throw ReadError.objectTooLarge }
                guard byte >= 0x20 else { throw ReadError.invalidJSON }
                offset += 1
                bytes.append(byte)
                if !escaped && byte == 0x22 { return bytes }
                escaped = !escaped && byte == 0x5C
            }
            throw ReadError.invalidJSON
        }

        private mutating func expect(_ byte: UInt8) throws {
            guard try nextNonWhitespace() == byte else { throw ReadError.invalidJSON }
            offset += 1
        }

        private mutating func consumeComma() throws -> Bool {
            guard try nextNonWhitespace() == 0x2C else { return false }
            offset += 1
            return true
        }

        private mutating func nextNonWhitespace() throws -> UInt8? {
            while let byte = try peek() {
                if !Self.isWhitespace(byte) { return byte }
                offset += 1
            }
            return nil
        }

        private mutating func peek() throws -> UInt8? {
            guard offset < snapshotSize else { return nil }
            if offset - chunkStart >= UInt64(chunk.count) {
                try cancellation.check()
                let count = Int(min(UInt64(chunkBytes), snapshotSize - offset))
                chunk = try readAt(offset, count)
                guard chunk.count == count else { throw ReadError.shortRead }
                chunkStart = offset
            }
            return chunk[chunk.startIndex + Int(offset - chunkStart)]
        }

        private static func isWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }
    }
}
