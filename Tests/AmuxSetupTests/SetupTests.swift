import Foundation
import Testing
import AmuxProtocol
@testable import AmuxSetup

/// launchd as a dictionary of loaded jobs; records every call.
private final class FakeLaunchd {
    var loaded: [String: Int32] = [:] // service → pid
    var calls: [[String]] = []
    var hostIdentity: String?
    private var nextPID: Int32 = 500

    func run(_ arguments: [String]) -> (status: Int32, output: String) {
        calls.append(arguments)
        switch arguments.first {
        case "print":
            guard let pid = loaded[arguments[1]] else { return (113, "Could not find service") }
            return (0, "state = running\n\tpid = \(pid)\n")
        case "bootout": loaded.removeValue(forKey: arguments[1]); return (0, "")
        case "bootstrap":
            nextPID += 1
            loaded["\(arguments[1])/\(Installation.hostLabel)"] = nextPID
            return (0, "")
        default: return (1, "unexpected")
        }
    }
    var actions: [String] { calls.map { $0[0] }.filter { $0 != "print" } }
}

private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("amux-setup-\(UUID().uuidString)")
    let launchd = FakeLaunchd()
    var home: URL { root.appendingPathComponent("home") }
    var waits = 0

    init() throws { try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }

    func executable(_ path: String = "bin/amux") throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        }
        return url
    }

    func setup(_ executable: URL, identity: String = "v1", zmx: String = "/opt/homebrew/bin/zmx") -> Setup {
        var setup = Setup(home: home, executable: executable, zmx: zmx, identity: identity,
                          launchctl: launchd.run, hostIdentity: { self.launchd.hostIdentity }, waitForHost: { self.waits += 1 })
        setup.processExists = { _ in false }
        return setup
    }

    var job: [String: Any]? {
        let url = home.appendingPathComponent("Library/LaunchAgents/co.dbrll.amux.host.plist")
        return (try? Data(contentsOf: url)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    }
}

struct SetupTests {
    @Test func firstRunWritesTheLaunchAgentForThisBinary() throws {
        let fixture = try Fixture()
        let amux = try fixture.executable()
        #expect(try fixture.setup(amux).ensure() == .configured)
        let job = try #require(fixture.job)
        #expect(job["ProgramArguments"] as? [String] == [amux.path, "host"])
        #expect(job["EnvironmentVariables"] as? [String: String] == ["AMUX_ZMX": "/opt/homebrew/bin/zmx"])
        #expect(job["KeepAlive"] as? Bool == true)
        #expect(fixture.launchd.actions == ["bootstrap"])
        #expect(fixture.waits == 1)
    }

    @Test func aSecondRunChangesNothing() throws {
        let fixture = try Fixture()
        let setup = fixture.setup(try fixture.executable())
        _ = try setup.ensure()
        fixture.launchd.hostIdentity = "v1"
        fixture.launchd.calls = []
        #expect(try setup.ensure() == .unchanged)
        #expect(fixture.launchd.actions == [])
    }

    @Test func aReplacedBinaryRestartsTheHost() throws {
        let fixture = try Fixture()
        let amux = try fixture.executable()
        _ = try fixture.setup(amux, identity: "v1").ensure()
        fixture.launchd.hostIdentity = "v1"
        fixture.launchd.calls = []
        #expect(try fixture.setup(amux, identity: "v2").ensure() == .restarted)
        #expect(fixture.launchd.actions == ["bootout", "bootstrap"])
    }

    @Test func aMovedBinaryOrNewZmxRewritesTheJob() throws {
        let fixture = try Fixture()
        let old = try fixture.executable("old/amux")
        _ = try fixture.setup(old).ensure()
        try FileManager.default.removeItem(at: old) // Moved away: the job is orphaned.
        let moved = try fixture.executable("new/amux")
        fixture.launchd.calls = []
        #expect(try fixture.setup(moved).ensure() == .configured)
        #expect(fixture.job?["ProgramArguments"] as? [String] == [moved.path, "host"])
        #expect(fixture.launchd.actions == ["bootout", "bootstrap"])
        #expect(try fixture.setup(moved, zmx: "/usr/local/bin/zmx").ensure() == .configured)
    }

    @Test func anotherLiveCopyKeepsTheServiceUnlessForced() throws {
        let fixture = try Fixture()
        let installed = try fixture.executable("installed/amux")
        _ = try fixture.setup(installed).ensure()
        let development = try fixture.executable("repo/.build/release/amux")
        fixture.launchd.calls = []
        #expect(try fixture.setup(development).ensure() == .ownedBy(installed.path))
        #expect(fixture.launchd.actions == [])
        #expect(try fixture.setup(development).ensure(force: true) == .configured)
        #expect(fixture.job?["ProgramArguments"] as? [String] == [development.path, "host"])
    }

    @Test func homebrewRunsItsLinkThatSurvivesUpgrades() throws {
        let brewed = URL(fileURLWithPath: "/opt/homebrew/Cellar/amux/0.2.1/bin/amux")
        let link = URL(fileURLWithPath: "/opt/homebrew/opt/amux/bin/amux")
        #expect(Installation.launchPath(for: brewed, resolve: { $0 == link ? brewed : $0 }) == link)
        #expect(Installation.launchPath(for: brewed, resolve: { $0 }) == brewed, "a link elsewhere is not ours")
        let copied = URL(fileURLWithPath: "/Users/me/.local/bin/amux")
        #expect(Installation.launchPath(for: copied, resolve: { _ in brewed }) == copied)
    }

    @Test func theChosenZmxOutlivesUninstall() throws {
        let fixture = try Fixture()
        let amux = try fixture.executable()
        let support = fixture.home.appendingPathComponent("Library/Application Support/AMUX")
        _ = try fixture.setup(amux, zmx: "/Users/me/.local/libexec/amux/zmx").ensure()
        #expect(try fixture.setup(amux).uninstall())
        #expect(Installation.recordedZmx(in: support) == "/Users/me/.local/libexec/amux/zmx",
                "a reinstall must keep reaching the sessions this zmx runs")
        _ = try fixture.setup(amux, zmx: "/opt/homebrew/bin/zmx").ensure()
        #expect(Installation.recordedZmx(in: support) == "/opt/homebrew/bin/zmx")
    }

    @Test func uninstallRemovesOnlyOurService() throws {
        let fixture = try Fixture()
        let amux = try fixture.executable()
        _ = try fixture.setup(amux).ensure()
        #expect(try !fixture.setup(try fixture.executable("other/amux")).uninstall())
        #expect(fixture.job != nil)
        #expect(try fixture.setup(amux).uninstall())
        #expect(fixture.job == nil && fixture.launchd.loaded.isEmpty)
    }

    @Test func embeddedPiExtensionMatchesItsSource() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("integrations/pi/amux-session.ts")
        #expect(try String(contentsOf: source, encoding: .utf8) == PiExtension.source)
        #expect(try String(contentsOf: source.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("opencode/amux-session.ts"), encoding: .utf8) == OpenCodePlugin.source)
    }
}

struct ZmxLocationTests {
    @Test func explicitThenConfiguredThenPathThenHomebrew() {
        let all: (String) -> Bool = { _ in true }
        #expect(Installation.zmx(environment: ["AMUX_ZMX": "/x/zmx", "PATH": "/a"], configured: "/c/zmx", isExecutable: all) == "/x/zmx")
        #expect(Installation.zmx(environment: ["AMUX_ZMX": "/x/zmx"], configured: nil, isExecutable: { _ in false }) == nil)
        #expect(Installation.zmx(environment: ["PATH": "/a"], configured: "/c/zmx", isExecutable: all) == "/c/zmx",
                "the zmx of the running host wins over the PATH")
        #expect(Installation.zmx(environment: ["PATH": "/a"], configured: "/gone/zmx", isExecutable: { $0 != "/gone/zmx" }) == "/a/zmx")
        #expect(Installation.zmx(environment: ["PATH": "relative:/a:/b"], configured: nil, isExecutable: { $0 == "/b/zmx" }) == "/b/zmx")
        #expect(Installation.zmx(environment: ["PATH": "/usr/bin:/bin"], configured: nil, isExecutable: { $0 == "/opt/homebrew/bin/zmx" }) == "/opt/homebrew/bin/zmx")
        #expect(Installation.zmx(environment: [:], configured: nil, isExecutable: { _ in false }) == nil)
    }
}
