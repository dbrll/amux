import Foundation
import Testing
import AmuxProtocol
@testable import AmuxTerminal

struct TerminalScriptingTests {
    @Test func theViewCommandCarriesOnlyIsolationVariables() {
        #expect(TerminalScripting.viewCommand(session: "amux-x", executable: "/opt/a b/amux", environment: ["HOME": "/h"])
                == "'/opt/a b/amux' 'view' '--session' 'amux-x'")
        #expect(TerminalScripting.viewCommand(session: "amux-x", executable: "/amux", environment: ["AMUX_SUPPORT_DIR": "/t/it's", "PATH": "/bin"])
                == "'/usr/bin/env' 'AMUX_SUPPORT_DIR=/t/it'\\''s' '/amux' 'view' '--session' 'amux-x'")
    }

    @Test func scriptsQuoteEverythingTheyEmbed() {
        let script = TerminalScripting.newTab(bundle: TerminalScripting.ghostty, command: #"'/a' "b" \c"#, cwd: "/p\"q")
        #expect(script.contains(#"set command of configuration to "'/a' \"b\" \\c""#))
        #expect(script.contains(#"set initial working directory of configuration to "/p\"q""#))
        #expect(TerminalScripting.focus(surface: "AD90086D-E760") == #"tell application id "com.mitchellh.ghostty" to focus (first terminal whose id is "AD90086D-E760")"#)
    }

    @Test func unscriptableTerminalsFallBackToTerminalApp() {
        #expect(TerminalScripting.scriptable("com.mitchellh.ghostty") == "com.mitchellh.ghostty")
        #expect(TerminalScripting.scriptable("com.github.wez.wezterm") == "com.apple.Terminal")
        #expect(TerminalScripting.scriptable(nil) == "com.apple.Terminal")
        let script = TerminalScripting.newTab(bundle: "com.apple.Terminal", command: "'/amux'", cwd: "/my dir")
        #expect(script.contains(#"do script "cd '/my dir' && exec '/amux'""#))
    }

    @Test func surfacesAreValidatedLikeTheRestOfTheAssociation() {
        #expect(TerminalApplication(bundleIdentifier: "com.mitchellh.ghostty", name: "Ghostty", surface: "AD90086D-E760-42C8").isValid)
        #expect(!TerminalApplication(bundleIdentifier: "com.mitchellh.ghostty", name: "Ghostty", surface: "x\" to quit").isValid)
    }
}
