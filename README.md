# amux

`amux` is an agent multiplexer for macOS that gets out of the way.

- **Dependable**: sessions and scrollback survive a hard reboot
- **Lean**: 3500 lines of Swift (+ 2500 lines of tests)
- **Resource efficient**: native code, 880 KB binary + zmx (terminal session handler in Zig)
- **KISS**: no embedded terminal, your terminal is the view
- **Agent aware**: Claude Code, Codex, OpenCode and Pi are automatically detected and monitored
- **Remote**: local or remote sessions over SSH

The alternatives I tried did too much, changed constantly, and kept losing sessions across updates and reboots.

This tool does one thing and does it well.

## Install

    brew install dbrll/tap/amux

zmx, the single dependency, comes with it. Then run `amux` once in a terminal tab:
it sets itself up and reports which agent integrations it installed.

Without Homebrew: `brew install neurosnap/tap/zmx`, then copy `amux` from the
[releases](https://github.com/dbrll/amux/releases) to a folder in your `PATH`,
such as `~/.local/bin`.

## Usage

Run `amux` in a terminal tab. A sidebar opens next to it:

<img width="422" height="736" alt="sidebar" src="https://github.com/user-attachments/assets/8824bbc7-baca-4ff1-a409-5bddd7a5a554" />

- **⌘N** adds a project, **⌘T** adds a session to the selected project
- A click shows the session in the tab
- Right-click to rename, close, or open in a new tab
- Quit the sidebar, and the tab goes back to its shell. Sessions keep running.

To reach another Mac: `amux remote HOST`. It needs `amux` there too.

## Agents

amux knows which conversation runs in each session, and a small background
service (a launchd agent) watches them. After a reboot, it starts each one again
where it was: `claude --resume`, `codex resume`, `opencode --session`,
`pi --session`. One-shot tasks are never rerun.

    amux integrations             # status
    amux integrations uninstall   # remove the hooks amux installed

## Requirements

macOS 13 or later, [zmx](https://github.com/neurosnap/zmx).
Works best with Ghostty. iTerm and Terminal.app work too.

## Uninstall

    amux uninstall
    brew uninstall amux   # if installed with Homebrew

## Building

Requires Swift 6, from Xcode 16 or its Command Line Tools.

    swift build -c release        # .build/release/amux
    scripts/test.sh               # unit and UI tests
    scripts/test.sh --integration # end-to-end tests, isolated from your sessions
    scripts/package.sh            # dist/amux-VERSION-macos-ARCH.tar.gz

Running a build from `.build` leaves an installed `amux` in charge.
Run `amux setup` to switch the background service to that build.

## Is this slop?

Absolutely. This code is AI-generated, with a focus on concision and robustness. It has been tested but not thoroughly reviewed. Feedback welcome.
