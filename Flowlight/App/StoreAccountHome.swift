#if APP_STORE
import Darwin
import Foundation

/// A location for folder pickers. Access still requires the user's selection.
enum StoreAccountHome {
    static let url: URL? = {
        let suggestedSize = sysconf(_SC_GETPW_R_SIZE_MAX)
        var buffer = [CChar](repeating: 0, count: max(16_384, suggestedSize))
        var record = passwd()
        var result: UnsafeMutablePointer<passwd>?
        return buffer.withUnsafeMutableBufferPointer { storage in
            guard getpwuid_r(getuid(), &record, storage.baseAddress, storage.count, &result) == 0,
                  result != nil, let directory = record.pw_dir,
                  let path = String(validatingCString: directory), path.hasPrefix("/"), path != "/" else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
    }()
}
#endif
