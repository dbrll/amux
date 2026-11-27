import Foundation
import Darwin
import AmuxProtocol

/// One sidebar per support directory. A second launch asks the running one to come forward,
/// unless it runs another build of amux: then it replaces it.
enum SingleInstance {
    static let showNotification = Notification.Name("co.dbrll.amux.sidebar.show")
    private static var lock: URL { HostRPC.support.appendingPathComponent("sidebar.lock") }

    /// False when another sidebar of this build holds the lock; it has then been asked to show itself.
    static func acquire() -> Bool {
        try? FileManager.default.createDirectory(at: HostRPC.support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return true } // Better a duplicate panel than none.
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let owner = String(decoding: (try? Data(contentsOf: lock)) ?? Data(), as: UTF8.self).split(separator: " ", maxSplits: 1)
            let pid = owner.first.flatMap { Int32($0) } ?? holder()
            guard owner.count == 2, owner[1].trimmingCharacters(in: .whitespacesAndNewlines) == Installation.identity else {
                // Written by another build, or by one that did not record itself: replace it.
                if let pid, ProcessLookup.parent(of: pid)?.name == "amux" { kill(pid, SIGTERM) }
                let deadline = Date().addingTimeInterval(3)
                while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                    guard Date() < deadline else { close(fd); return false }
                    usleep(50_000)
                }
                record(fd)
                return true
            }
            close(fd)
            DistributedNotificationCenter.default().postNotificationName(showNotification, object: HostRPC.support.path,
                                                                         userInfo: nil, deliverImmediately: true)
            return false
        }
        record(fd) // The lock is held until the process exits.
        return true
    }

    private static func record(_ fd: Int32) {
        let line = Data("\(getpid()) \(Installation.identity)\n".utf8)
        ftruncate(fd, 0)
        _ = line.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
    }

    /// The process holding the lock, for sidebars that predate `record`.
    private static func holder() -> Int32? {
        let output = (try? Subprocess.capture("/usr/sbin/lsof", ["-t", lock.path])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return output.split(whereSeparator: \.isNewline).compactMap { Int32($0) }.first { $0 != getpid() }
    }
}
