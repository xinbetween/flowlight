import Darwin
import Foundation

/// Descriptor-relative access to an approved Replay store. Discovery names locate files.
/// File identities come from open descriptors and session identities from concordant records.
struct CodexRolloutSource: Sendable {
    struct Identity: Codable, Hashable, Sendable {
        let device: Int32
        let inode: UInt64
        let birthSeconds: Int
        let birthNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanos = info.st_birthtimespec.tv_nsec
        }

        var key: String { "\(device):\(inode):\(birthSeconds):\(birthNanos)" }
        var birthDate: Date? {
            guard birthSeconds > 0 else { return nil }
            return Date(timeIntervalSince1970: Double(birthSeconds) + Double(birthNanos) / 1e9)
        }
    }

    struct Locator: Sendable {
        let components: [String]
        let identity: Identity
        var parentIdentities: [Identity] = []
    }

    struct Inventory {
        var files: [Locator] = []
        var issues: Set<ReplayCoverageIssue> = []
        var foundStore = false
    }

    enum AccessError: Error { case permissionLost, unavailable, changed }

    let root: URL
    let identity: Identity
    let layout: ReplaySourceKind
    private let allowsFlatPiSessions: Bool

    init(root: URL, expectedIdentity: Identity? = nil, layout: ReplaySourceKind = .codex,
         allowsFlatPiSessions: Bool = false, checkCancellation: () throws -> Void = {}) throws {
        guard root.isFileURL else { throw AccessError.permissionLost }
        // Keep the path returned by the picker/bookmark. A symlink at the selected root
        // is refused, and a future path replacement must match the original identity.
        self.root = root.standardizedFileURL
        self.layout = layout
        self.allowsFlatPiSessions = allowsFlatPiSessions
        try checkCancellation()
        let fd = try Self.openRoot(self.root, isExport: layout.usesExportFile)
        defer { close(fd) }
        identity = Identity(try Self.info(fd))
        if let expectedIdentity, identity != expectedIdentity { throw AccessError.permissionLost }
    }

    func validate(checkCancellation: () throws -> Void = {}) throws {
        let fd = try openValidatedRoot(checkCancellation: checkCancellation)
        close(fd)
    }

    /// Verify that the default location is a usable store before saving its approval.
    func validateSessionDirectory(checkCancellation: () throws -> Void) throws {
        let rootFD = try openValidatedRoot(checkCancellation: checkCancellation)
        defer { close(rootFD) }
        // Non-Codex grants select the store itself, including an empty store.
        if layout.usesLocatorIdentity || layout.usesExportFile { return }
        for tree in ["sessions", "archived_sessions"] {
            try checkCancellation()
            let fd = openat(rootFD, tree, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            if try Self.info(fd).st_dev == identity.device { return }
        }
        throw AccessError.unavailable
    }

    func discover(maximumEntries: Int, maximumFiles: Int, cancellation: TrafficReadCancellation) throws -> Inventory {
        let rootFD = try openValidatedRoot(checkCancellation: cancellation.check)
        defer { close(rootFD) }
        if layout.usesExportFile {
            // A file grant has one locator with no directory components or filename in the index.
            return Inventory(files: maximumFiles > 0 ? [.init(components: [], identity: identity)] : [],
                             issues: maximumFiles > 0 ? [] : [.discoveryLimit], foundStore: true)
        }
        var inventory = Inventory()
        var remaining = maximumEntries
        var candidates: [(locator: Locator, modification: OpenFile.FileModification)] = []

        // The entry budget bounds traversal and candidate sorting independently of the file cap.
        func scan(_ fd: Int32, prefix: [String], parentIdentities: [Identity] = []) throws {
            let duplicate = dup(fd)
            guard duplicate >= 0 else { inventory.issues.insert(.inaccessibleSource); return }
            guard let directory = fdopendir(duplicate) else {
                close(duplicate)
                inventory.issues.insert(.inaccessibleSource)
                return
            }
            defer { closedir(directory) }
            var children: [(name: String, identity: Identity, calendarPart: Int, modification: OpenFile.FileModification)] = []
            while remaining > 0 {
                try cancellation.check()
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { inventory.issues.insert(.inaccessibleSource) }
                    break
                }
                remaining -= 1
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingCString: $0) }
                }
                guard let name, name != ".", name != ".." else { continue }
                let path = prefix + [name]
                let candidate = allowsFile(path)
                let directoryAllowed = layout.allowsDirectory(path)
                guard candidate || directoryAllowed || layout == .codex else { continue }
                var st = stat()
                guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno != ENOENT { inventory.issues.insert(.inaccessibleSource) }
                    continue
                }
                guard st.st_dev == identity.device else {
                    inventory.issues.insert(.inaccessibleSource)
                    continue
                }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    guard directoryAllowed else {
                        inventory.issues.insert(layout == .codex ? .discoveryLimit : .inaccessibleSource)
                        continue
                    }
                    children.append((name, Identity(st), Self.calendarPart(name, in: prefix), .init(st)))
                case S_IFREG where candidate:
                    // A file with multiple links could also be reachable outside the approved tree.
                    guard st.st_nlink == 1 else { inventory.issues.insert(.inaccessibleSource); continue }
                    candidates.append((Locator(components: path, identity: Identity(st),
                                               parentIdentities: parentIdentities), .init(st)))
                default:
                    if candidate || (layout.usesLocatorIdentity && directoryAllowed && st.st_mode & S_IFMT == S_IFLNK) {
                        inventory.issues.insert(.inaccessibleSource)
                    }
                }
            }
            if remaining == 0 { inventory.issues.insert(.discoveryLimit); return }
            // Codex uses sessions/YYYY/MM/DD. Enumerate siblings before descending so an old branch
            // cannot exhaust the scan before we reach a newer day. Other directories use mtime.
            children.sort {
                if $0.calendarPart != $1.calendarPart { return $0.calendarPart > $1.calendarPart }
                if $0.modification != $1.modification { return $0.modification > $1.modification }
                return $0.name > $1.name
            }
            for child in children {
                try cancellation.check()
                guard remaining > 0 else { break }
                let opened = openat(fd, child.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard opened >= 0 else { inventory.issues.insert(.inaccessibleSource); continue }
                defer { close(opened) }
                guard Identity(try Self.info(opened)) == child.identity else { continue }
                let parents = layout.usesLocatorIdentity ? parentIdentities + [child.identity] : []
                try scan(opened, prefix: prefix + [child.name], parentIdentities: parents)
            }
        }
        switch layout {
        case .codex:
            for tree in ["sessions", "archived_sessions"] {
                try cancellation.check()
                let fd = openat(rootFD, tree, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else {
                    if errno != ENOENT { inventory.issues.insert(.inaccessibleSource) }
                    continue
                }
                defer { close(fd) }
                guard try Self.info(fd).st_dev == identity.device else {
                    inventory.issues.insert(.inaccessibleSource)
                    continue
                }
                inventory.foundStore = true
                try scan(fd, prefix: [tree])
            }
        case .claudeCode, .copilot, .cursor, .windsurf, .aider, .geminiCLI, .pi:
            inventory.foundStore = true
            try scan(rootFD, prefix: [])
        case .openCode, .goose:
            break // Single-file discovery returned before opening any directory.
        }
        try cancellation.check()
        candidates.sort {
            let lhsActive = $0.locator.components.first == "sessions"
            let rhsActive = $1.locator.components.first == "sessions"
            if lhsActive != rhsActive { return lhsActive }
            if $0.modification != $1.modification { return $0.modification > $1.modification }
            return $1.locator.components.lexicographicallyPrecedes($0.locator.components)
        }
        if candidates.count > maximumFiles { inventory.issues.insert(.discoveryLimit) }
        inventory.files = candidates.prefix(maximumFiles).map(\.locator)
        try validate(checkCancellation: cancellation.check)
        return inventory
    }

    private static func calendarPart(_ name: String, in prefix: [String]) -> Int {
        guard prefix.first == "sessions", (1...3).contains(prefix.count),
              name.utf8.count == (prefix.count == 1 ? 4 : 2),
              name.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return 0 }
        return Int(name) ?? 0
    }

    func withFile<T>(_ locator: Locator, allowAppend: Bool = true, checkCancellation: @escaping () throws -> Void = {},
                     _ read: (OpenFile) throws -> T) throws -> T {
        func openLocatedFile() throws -> Int32 {
            if layout.usesExportFile {
                guard locator.components.isEmpty, locator.parentIdentities.isEmpty, locator.identity == identity else {
                    throw AccessError.changed
                }
                return try openValidatedRoot(checkCancellation: checkCancellation)
            }
            let rootFD = try openValidatedRoot(checkCancellation: checkCancellation)
            defer { close(rootFD) }
            return try openFile(locator, from: rootFD, checkCancellation: checkCancellation)
        }
        let fd = try openLocatedFile()
        defer { close(fd) }
        let file = try OpenFile(fd, isExport: layout.usesExportFile, checkCancellation: checkCancellation)
        let result = try read(file)
        // Verify the locator still refers to the approved regular file. Only live stores may append.
        let currentFD = try openLocatedFile()
        defer { close(currentFD) }
        let current = try OpenFile(currentFD, checkCancellation: checkCancellation)
        if allowAppend && layout.supportsLivePlayback && layout != .geminiCLI {
            guard current.size >= file.size else { throw AccessError.changed }
            if current.size == file.size {
                guard current.modification == file.modification,
                      layout != .pi || current.contentChange == file.contentChange else { throw AccessError.changed }
            }
        } else {
            guard current.size == file.size, current.modification == file.modification,
                  current.contentChange == file.contentChange else { throw AccessError.changed }
        }
        try checkCancellation()
        return result
    }

    func sessionIndexTail() throws -> (bytes: Data, startsAtBeginning: Bool)? {
        guard layout == .codex else { return nil }
        let name = "session_index.jsonl"
        let rootFD = try openValidatedRoot()
        defer { close(rootFD) }
        var entry = stat()
        guard fstatat(rootFD, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              Self.isSessionIndex(entry, device: identity.device) else { return nil }
        let fd = openat(rootFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let opened = try Self.info(fd)
        guard Self.isSessionIndex(opened, device: identity.device), Identity(opened) == Identity(entry) else { return nil }
        let file = try OpenFile(fd)
        let count = Int(min(file.size, 65_536))
        let offset = file.size - UInt64(count)
        let tail = try file.read(at: offset, count: count)
        // Index entries are optional. Drop the whole read if the path or data changed mid-read.
        guard fstatat(rootFD, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              Self.isSessionIndex(entry, device: identity.device), Identity(entry) == Identity(opened),
              UInt64(entry.st_size) == file.size, OpenFile.FileModification(entry) == file.modification else { return nil }
        try validate()
        return (tail, offset == 0)
    }

    private static func isSessionIndex(_ info: stat, device: Int32) -> Bool {
        info.st_dev == device && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_size >= 0
    }

    private func allowsFile(_ components: [String]) -> Bool {
        if layout == .pi && components.count == 1 && !allowsFlatPiSessions { return false }
        return layout.allowsFile(components)
    }

    private func openFile(_ locator: Locator, from rootFD: Int32, checkCancellation: () throws -> Void) throws -> Int32 {
        let components = locator.components
        guard let leaf = components.last,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) && !$0.utf8.contains(47) })
        else { throw AccessError.unavailable }
        guard allowsFile(components),
              !layout.usesLocatorIdentity || locator.parentIdentities.count == components.count - 1
        else { throw AccessError.unavailable }
        var directory = rootFD
        defer { if directory != rootFD { close(directory) } }
        for (index, component) in components.dropLast().enumerated() {
            try checkCancellation()
            let next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw AccessError.unavailable }
            if directory != rootFD { close(directory) }
            directory = next
            let opened = try Self.info(directory)
            guard opened.st_dev == identity.device else { throw AccessError.unavailable }
            if layout.usesLocatorIdentity && Identity(opened) != locator.parentIdentities[index] {
                throw AccessError.changed
            }
        }
        try checkCancellation()
        if layout.usesLocatorIdentity {
            var entry = stat()
            guard fstatat(directory, leaf, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                  Self.isSessionIndex(entry, device: identity.device), Identity(entry) == locator.identity
            else { throw AccessError.changed }
        }
        let fd = openat(directory, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw AccessError.unavailable }
        do {
            let info = try Self.info(fd)
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size >= 0,
                  Identity(info) == locator.identity else { throw AccessError.changed }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func openRoot(_ root: URL, isExport: Bool) throws -> Int32 {
        guard !isExport || root.pathExtension.lowercased() == "json" else { throw AccessError.permissionLost }
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (isExport ? O_NONBLOCK : O_DIRECTORY)
        let fd = root.withUnsafeFileSystemRepresentation { path in path.map { open($0, flags) } ?? -1 }
        guard fd >= 0 else { throw AccessError.permissionLost }
        if isExport {
            do {
                let entry = try info(fd)
                guard entry.st_mode & S_IFMT == S_IFREG, entry.st_nlink == 1, entry.st_size >= 0 else {
                    throw AccessError.permissionLost
                }
            } catch {
                close(fd)
                throw error
            }
        }
        return fd
    }

    private func openValidatedRoot(checkCancellation: () throws -> Void = {}) throws -> Int32 {
        try checkCancellation()
        let fd = try Self.openRoot(root, isExport: layout.usesExportFile)
        do {
            guard Identity(try Self.info(fd)) == identity else { throw AccessError.permissionLost }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func info(_ fd: Int32) throws -> stat {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw AccessError.unavailable }
        return value
    }

    struct OpenFile {
        private let fd: Int32
        private let isExport: Bool
        private let checkCancellation: () throws -> Void
        let size: UInt64
        let modification: FileModification
        let contentChange: FileModification

        struct FileModification: Codable, Comparable {
            let seconds: Int
            let nanos: Int

            static func < (lhs: Self, rhs: Self) -> Bool {
                (lhs.seconds, lhs.nanos) < (rhs.seconds, rhs.nanos)
            }

            fileprivate init(_ info: stat, contentChange: Bool = false) {
                let time = contentChange ? info.st_ctimespec : info.st_mtimespec
                seconds = time.tv_sec
                nanos = time.tv_nsec
            }
        }

        fileprivate init(_ fd: Int32, isExport: Bool = false, checkCancellation: @escaping () throws -> Void = {}) throws {
            try checkCancellation()
            let info = try CodexRolloutSource.info(fd)
            guard info.st_size >= 0 else { throw AccessError.changed }
            self.fd = fd
            self.isExport = isExport
            self.checkCancellation = checkCancellation
            size = UInt64(info.st_size)
            modification = .init(info)
            contentChange = .init(info, contentChange: true)
        }

        func read(at offset: UInt64, count: Int) throws -> Data {
            try checkCancellation()
            // Excerpt reads can cover one complete object or JSONL record.
            let maximumReadBytes = isExport ? ReplayJSONExportReader.maximumObjectBytes : ReplayJSONLFramer.defaultMaximumLineBytes + 2
            let maximumReadChunk = isExport ? ReplayJSONExportReader.maximumChunkBytes : 65_536
            guard offset <= size, (0...maximumReadBytes).contains(count) else {
                throw AccessError.changed
            }
            let target = Int(min(UInt64(count), size - offset))
            guard target > 0 else { return Data() }
            var bytes = Data(count: target)
            try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                guard let base = buffer.baseAddress else { throw AccessError.unavailable }
                var completed = 0
                while completed < target {
                    try checkCancellation()
                    let n = pread(fd, base.advanced(by: completed), min(maximumReadChunk, target - completed),
                                  off_t(offset) + off_t(completed))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw AccessError.changed }
                    completed += n
                }
            }
            try checkCancellation()
            return bytes
        }
    }
}
