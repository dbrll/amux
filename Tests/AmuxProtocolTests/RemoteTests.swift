import Foundation
import Testing
@testable import AmuxProtocol

struct RemoteTests {
    @Test func destinationsAreSSHTargetsNeverOptions() {
        for valid in ["192.168.0.92", "pro", "user@workstation.local", "[fe80::1%en0]", "host-1.example.com"] {
            #expect(Remote.isDestination(valid), "\(valid)")
        }
        for invalid in ["", "-oProxyCommand=x", "a b", "h;rm", "h'q", "h\n"] {
            #expect(!Remote.isDestination(invalid), "\(invalid)")
        }
    }

    @Test func viewerNamesNameTheAccessPointNeverMain() {
        #expect(Remote.clientName("Laptop.local") == "laptop")
        #expect(Remote.clientName("Mac de Jane.local") == "mac-de-jane")
        #expect(Remote.viewerName(client: "laptop") == "ssh-laptop")
        #expect(Remote.viewerName(sshConnection: "192.168.0.10 50000 192.168.0.92 22") == "ssh-192-168-0-10")
        #expect(Naming.isViewerName(Remote.viewerName(client: Remote.clientName(String(repeating: "x", count: 80))) + "-99999"))
    }

    @Test func eachDestinationHasItsOwnShortDirectory() {
        let support = URL(fileURLWithPath: "/Users/someone/Library/Application Support/AMUX")
        let a = Remote.directory(for: "192.168.0.92", support: support), b = Remote.directory(for: "pro", support: support)
        #expect(a != b && a == Remote.directory(for: "192.168.0.92", support: support))
        #expect(a.appendingPathComponent("host.sock").path.utf8.count < 104, "Unix socket path limit")
    }

    @Test func theControlPathSurvivesSSHSplittingOptionsOnSpaces() {
        let options = Remote.sshOptions(directory: URL(fileURLWithPath: "/Users/x/Library/Application Support/AMUX/remotes/abc"))
        #expect(options.contains(#"ControlPath="/Users/x/Library/Application Support/AMUX/remotes/abc/ssh.sock""#))
    }

    @Test func theRemoteCommandFindsAmuxWithoutAProfileAndQuotesArguments() {
        #expect(Remote.command(["view", "--remote", "laptop"])
                == #"PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH" exec 'amux' 'view' '--remote' 'laptop'"#)
    }

    @Test func aSidebarIsLocalUnlessAmuxRemoteSaysOtherwise() {
        let local = SidebarIdentity(environment: [:])
        #expect(local.title == "localhost" && local.viewer == "main" && local.remote == nil)
        #expect(local.owns("main") && local.owns("view-123") && !local.owns("ssh-laptop") && !local.owns("ssh-laptop-123"))
        let terminal = #"{"bundleIdentifier":"com.mitchellh.ghostty","name":"Ghostty","surface":"AB-12"}"#
        let remote = SidebarIdentity(environment: ["AMUX_REMOTE": "192.168.0.92", "AMUX_VIEWER": "ssh-laptop", "AMUX_TERMINAL": terminal])
        #expect(remote.title == "192.168.0.92" && remote.viewer == "ssh-laptop" && remote.terminal?.surface == "AB-12")
        #expect(remote.owns("ssh-laptop") && remote.owns("ssh-laptop-4242") && !remote.owns("main") && !remote.owns("view-1") && !remote.owns("ssh-laptops"))
    }
}
