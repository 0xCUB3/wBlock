import Darwin
import Foundation

/// Diagnostics other processes leave in the app group until the app's log view
/// reads them. Past the limit only the newest half is kept.
enum SharedLogFile {
    static let byteLimit = 256 * 1024
    private static let lock = NSLock()

    static func append(_ line: String, to filename: String, containerURL: URL? = nil) {
        guard let url = (containerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value
        ))?.appendingPathComponent(filename) else { return }
        let data = Data("[\(Date().ISO8601Format())] \(line)\n".utf8)
        // iOS can suspend an extension mid-log and kill it for holding a flock.
        // Serialize trims locally and append each line in one syscall across processes.
        // A concurrent trim or drain in another process may drop a diagnostic.
        lock.lock()
        defer { lock.unlock() }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard data.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == data.count,
              lseek(fd, 0, SEEK_CUR) > byteLimit, let log = try? Data(contentsOf: url) else { return }
        let tail = log.suffix(byteLimit / 2)
        let start = tail.firstIndex(of: 0x0A).map { $0 + 1 } ?? tail.startIndex
        try? Data(tail[start...]).write(to: url, options: .atomic)
    }
}
