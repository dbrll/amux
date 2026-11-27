import Foundation
import Testing
@testable import AmuxSetup

private final class Home {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("amux-integrations-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }

    var integrations: Integrations { Integrations(home: root, environment: ["PATH": "/nonexistent"], hookCommand: "amux claude-hook") }
    func url(_ path: String) -> URL { root.appendingPathComponent(path) }
    func folder(_ path: String) throws { try FileManager.default.createDirectory(at: url(path), withIntermediateDirectories: true) }
    func write(_ text: String, _ path: String) throws {
        try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url(path), atomically: true, encoding: .utf8)
    }
    func read(_ path: String) -> String? { try? String(contentsOf: url(path), encoding: .utf8) }
    func json(_ path: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url(path))) as? [String: Any])
    }
    func states(_ changes: [Integrations.Change]) -> [Integrations.Agent: Integrations.State] {
        Dictionary(uniqueKeysWithValues: changes.map { ($0.agent, $0.state) })
    }
}

struct IntegrationsTests {
    @Test func onlyForAgentsUsedOnThisMac() throws {
        let home = try Home()
        #expect(home.integrations.install().allSatisfy { $0.state == .unused && !$0.changed })
        #expect(!FileManager.default.fileExists(atPath: home.url(".claude").path))
        try home.folder(".pi/agent"); try home.folder(".codex"); try home.folder(".config/opencode")
        let changes = home.integrations.install()
        #expect(home.states(changes) == [.claude: .unused, .pi: .installed, .codex: .builtIn, .opencode: .installed])
        #expect(home.read(".pi/agent/extensions/amux-session.ts") == PiExtension.source)
        #expect(home.read(".config/opencode/plugin/amux-session.ts") == OpenCodePlugin.source)
        #expect(home.states(home.integrations.status()) == home.states(changes))
    }

    @Test func theClaudeHookIsAddedToTheUsersSettingsKeepingEverythingElse() throws {
        let home = try Home()
        let settings = #"{"model":"opus","hooks":{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command","command":"echo hi"}]}],"Stop":[]}}"#
        try home.write(settings, ".claude/settings.json")
        let change = try #require(home.integrations.install().first { $0.agent == .claude })
        #expect(change.state == .installed && change.changed)
        let written = try home.json(".claude/settings.json")
        #expect(written["model"] as? String == "opus")
        let hooks = try #require(written["hooks"] as? [String: Any])
        #expect(hooks["Stop"] != nil)
        let groups = try #require(hooks["SessionStart"] as? [[String: Any]])
        #expect(groups.count == 2 && Integrations.hasHook(written))
        #expect(home.read(".claude/settings.json.amux-backup") == settings)

        #expect(home.integrations.install().first { $0.agent == .claude }?.changed == false, "never twice")
        #expect(home.integrations.uninstall().first { $0.agent == .claude }?.changed == true)
        let restored = try home.json(".claude/settings.json")
        #expect(NSDictionary(dictionary: restored) == NSDictionary(dictionary: try #require(
            JSONSerialization.jsonObject(with: Data(settings.utf8)) as? [String: Any])))
    }

    @Test func settingsWithoutHooksKeepTheirOrderAndLayout() throws {
        let home = try Home()
        let settings = "{\n  \"theme\": \"dark\",\n  \"env\": {\"A\": \"1\"}\n}\n"
        try home.write(settings, ".claude/settings.json")
        _ = home.integrations.install()
        let text = try #require(home.read(".claude/settings.json"))
        #expect(text.hasPrefix("{\n  \"theme\": \"dark\",\n  \"env\": {\"A\": \"1\"},\n  \"hooks\": {"), "\(text)")
        #expect(Integrations.hasHook(try home.json(".claude/settings.json")))
        try home.write("{}", ".claude/settings.json")
        _ = home.integrations.install()
        #expect(Integrations.hasHook(try home.json(".claude/settings.json")))
    }

    @Test func aHookTheUserAddedByHandCountsAndIsRemovedAlone() throws {
        let home = try Home()
        try home.write(#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo hi"},{"type":"command","command":"'/Users/me/bin/amux' claude-hook"}]}]}}"#,
                       ".claude/settings.json")
        #expect(home.states(home.integrations.status())[.claude] == .installed)
        _ = home.integrations.uninstall()
        let groups = try #require((try home.json(".claude/settings.json")["hooks"] as? [String: Any])?["SessionStart"] as? [[String: Any]])
        #expect((groups.first?["hooks"] as? [[String: Any]])?.map { $0["command"] as? String } == ["echo hi"])
    }

    @Test func settingsThatAreNotJSONAreLeftAlone() throws {
        let home = try Home()
        try home.write("{ // mine\n", ".claude/settings.json")
        guard case .blocked = home.states(home.integrations.install())[.claude] else { Issue.record("not blocked"); return }
        #expect(home.read(".claude/settings.json") == "{ // mine\n")
    }

    @Test func aClaudeWithoutSettingsGetsThem() throws {
        let home = try Home()
        try home.folder(".claude")
        _ = home.integrations.install()
        #expect(Integrations.hasHook(try home.json(".claude/settings.json")))
        #expect(home.read(".claude/settings.json.amux-backup") == nil)
    }

    @Test func filesOfTheUserAreNeitherOverwrittenNorRemoved() throws {
        let home = try Home()
        try home.write("mine", ".pi/agent/extensions/amux-session.ts")
        try home.write("mine", ".config/opencode/plugin/amux-session.ts")
        for changes in [home.integrations.install(), home.integrations.uninstall()] {
            guard case .blocked = home.states(changes)[.pi], case .blocked = home.states(changes)[.opencode] else {
                Issue.record("not blocked: \(changes)"); return
            }
        }
        #expect(home.read(".pi/agent/extensions/amux-session.ts") == "mine")
        #expect(home.read(".config/opencode/plugin/amux-session.ts") == "mine")
    }

    @Test func configurationFoldersFollowTheirVariables() throws {
        let home = try Home()
        try home.folder("xdg/opencode"); try home.folder("claude-config")
        let integrations = Integrations(home: home.root, environment: ["XDG_CONFIG_HOME": home.url("xdg").path,
                                                                        "CLAUDE_CONFIG_DIR": home.url("claude-config").path],
                                        hookCommand: "amux claude-hook")
        _ = integrations.install()
        #expect(home.read("xdg/opencode/plugin/amux-session.ts") == OpenCodePlugin.source)
        #expect(Integrations.hasHook(try home.json("claude-config/settings.json")))
    }

    @Test func installedOnceSoWhatTheUserRemovedStaysRemoved() throws {
        let home = try Home()
        try home.folder(".pi/agent")
        let marker = home.url("support/integrations-installed")
        #expect(home.integrations.installOnce(marker: marker) != nil)
        _ = home.integrations.uninstall()
        #expect(home.integrations.installOnce(marker: marker) == nil)
        #expect(home.read(".pi/agent/extensions/amux-session.ts") == nil)
    }

    @Test func recognizesTheHookByNameOrPath() {
        #expect(Integrations.isHook("amux claude-hook"))
        #expect(Integrations.isHook("/Users/me/.local/bin/amux claude-hook"))
        #expect(Integrations.isHook("'/Users/me/My Tools/amux' claude-hook"))
        #expect(!Integrations.isHook("echo amux claude-hook"))
        #expect(!Integrations.isHook("amux claude-hook --other"))
        #expect(!Integrations.isHook("notamux claude-hook"))
    }

    @Test func theReportIsAligned() {
        let report = Integrations.report([
            .init(agent: .claude, state: .installed, changed: true, detail: "SessionStart hook in ~/.claude/settings.json"),
            .init(agent: .opencode, state: .unused, changed: false, detail: nil),
        ])
        #expect(report == """
              Claude Code  installed: SessionStart hook in ~/.claude/settings.json
              OpenCode     not used on this Mac
            """)
    }
}
