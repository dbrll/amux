import Foundation
import Darwin

public enum HostConnection {
    public static func isTransient(_ error: Error) -> Bool {
        let value = error as NSError
        return value.domain == "AMUX" && [ENOENT, ECONNREFUSED, ECONNRESET, EPIPE, EPROTO, EAGAIN, ETIMEDOUT, EINTR].contains(Int32(value.code))
    }

    /// Ask launchd to start the job of THIS installation. Never kill/restart a live writer or
    /// launch an independent host. An isolated test support directory disables it.
    public static func wakeInstalledHost() {
        guard !Installation.isIsolated else { return }
        let plist = Installation.launchAgent
        guard let data = try? Data(contentsOf: plist),
              let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let program = (value["ProgramArguments"] as? [String])?.first,
              URL(fileURLWithPath: program).resolvingSymlinksInPath() == Installation.executable else { return }
        let domain = "gui/\(getuid())"
        if (try? Subprocess.capture("/bin/launchctl", ["kickstart", domain + "/" + Installation.hostLabel])) == nil {
            _ = try? Subprocess.capture("/bin/launchctl", ["bootstrap", domain, plist.path])
        }
    }

    /// Retry only idempotent requests. A dropped reply must never repeat create/kill.
    public static func callWhenReady(_ request: RPCRequest, timeout: TimeInterval = 12,
                                     cancelled: () -> Bool = { false }) throws -> RPCReply {
        guard request.action.isIdempotent else {
            throw NSError(domain: "AMUX", code: 1, userInfo: [NSLocalizedDescriptionKey: "This request cannot be retried."])
        }
        let deadline = Date().addingTimeInterval(timeout)
        var nextWake = Date.distantPast
        repeat {
            if cancelled() { throw NSError(domain: "AMUX", code: 1, userInfo: [NSLocalizedDescriptionKey: "amux startup cancelled."]) }
            do { return try HostRPC.call(request) }
            catch {
                guard isTransient(error) else { throw error }
                if Date() >= nextWake { wakeInstalledHost(); nextWake = Date().addingTimeInterval(1) }
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        throw NSError(domain: "AMUX", code: 1, userInfo: [NSLocalizedDescriptionKey: "The amux host is not responding. If this persists, run: amux setup"])
    }
}
