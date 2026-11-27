"""Opt-in installed-app PTY test; never touches a session it did not create."""
import argparse
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import shutil
import signal
import socket
import struct
import subprocess
import tempfile
import termios
import time
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--installed-host", action="store_true", required=True)
parser.add_argument("--expect-terminal", help="Expected hosting application bundle identifier")
args = parser.parse_args()
support = Path.home() / "Library/Application Support/AMUX"
amux = Path(shutil.which("amux") or Path.home() / ".local/bin/amux")
zmx = Path(shutil.which("zmx") or "/opt/homebrew/bin/zmx")


def rpc(action, **kwargs):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(5)
        sock.connect(str(support / "host.sock"))
        sock.sendall((json.dumps(dict(action=action, **kwargs)) + "\n").encode())
        data = bytearray()
        while b"\n" not in data:
            chunk = sock.recv(65536)
            if not chunk:
                raise RuntimeError("host closed connection")
            data.extend(chunk)
    reply = json.loads(data)
    assert reply["ok"], reply
    return reply["output"]


def inventory():
    text = subprocess.check_output([str(zmx), "list"], text=True)
    result = {}
    for line in text.splitlines():
        fields = dict(part.strip().split("=", 1) for part in line.split("\t") if "=" in part)
        if "name" in fields and "pid" in fields:
            result[fields["name"]] = int(fields["pid"])
    return result


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def panel_running():
    command = f"{amux.resolve()} sidebar"
    return any(line.strip() == command for line in subprocess.check_output(["/bin/ps", "-axo", "args="], text=True).splitlines())


originals = inventory()
initial_viewers = json.loads(rpc("viewer-list"))
assert not initial_viewers, "Run this test without other amux viewers"
assert not panel_running(), "Close the amux panel before running this test"
created = []
child = None
master = None
with tempfile.TemporaryDirectory(prefix="amux-lifecycle-") as project:
    try:
        for _ in range(2):
            name = "amux-life-" + uuid.uuid4().hex
            rpc("create", name=name, cwd=project)
            created.append(name)
        time.sleep(1)
        for name in created:
            subprocess.run([str(zmx), "send", name, "sleep 100000\r"], check=True, stdout=subprocess.DEVNULL)
        time.sleep(1)
        roots = {name: inventory()[name] for name in created}
        sleepers = []
        for pid in roots.values():
            tty = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "tty="], text=True).strip()
            rows = subprocess.check_output(["/bin/ps", "-t", tty, "-o", "pid=,comm="], text=True)
            sleepers.extend(int(line.split()[0]) for line in rows.splitlines() if line.split()[-1].endswith("sleep"))
        assert len(sleepers) == 2, "Disposable foreground commands not ready"

        child, master = pty.fork()
        if child == 0:
            os.environ["TERM"] = "xterm-256color"
            os.execv(str(amux), [str(amux)])  # Test the actual no-argument entry point.
        os.set_blocking(master, False)
        fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 100, 0, 0))

        def pump(seconds):
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline:
                try:
                    os.read(master, 65536)
                except OSError as error:
                    if error.errno not in (errno.EAGAIN, errno.EIO):
                        raise
                time.sleep(0.02)

        pump(4)
        viewers = json.loads(rpc("viewer-list"))
        assert len(viewers) == 1, viewers
        viewer = viewers[0]["name"]
        assert viewer == "main", viewers
        if args.expect_terminal:
            assert viewers[0].get("terminal", {}).get("bundleIdentifier") == args.expect_terminal, viewers
        assert panel_running(), "amux did not open its panel"
        for name in created:
            rpc("viewer-select", viewer=viewer, session=name, project=project)
            pump(2)
            children = subprocess.check_output(["/bin/ps", "-axo", "ppid=,command="], text=True)
            assert any(line.strip().startswith(str(child) + " ") and ("attach " + name) in line for line in children.splitlines()), "Viewer did not attach to selected session"
            assert all(alive(pid) for pid in sleepers), "Switch killed a foreground command"

        # Closing the master reproduces terminal hangup, not a graceful CLI exit.
        os.close(master)
        master = None
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            reaped, status = os.waitpid(child, os.WNOHANG)
            if reaped:
                child = None
                break
            time.sleep(0.1)
        assert child is None, "Viewer survived terminal hangup"
        assert all(alive(pid) for pid in sleepers), "Tab close killed a foreground command"
        current = inventory()
        assert all(current.get(name) == pid for name, pid in roots.items()), "Tab close replaced/killed backend shells"
        deadline = time.monotonic() + 14
        while panel_running() and time.monotonic() < deadline:
            time.sleep(0.5)
        assert not panel_running(), "Panel did not close after last viewer"
        assert not json.loads(rpc("viewer-list")), "Dead viewer still active"
        current = inventory()
        assert all(current.get(name) == pid for name, pid in originals.items()), "Pre-existing sessions changed"
        print("PASS: amux becomes current-tab viewer; switching and PTY hangup preserve both foreground commands; last-viewer panel closes; pre-existing session PIDs unchanged")
    finally:
        if master is not None:
            os.close(master)
        if child is not None:
            try:
                os.kill(child, signal.SIGTERM)
                time.sleep(1)
                if alive(child):
                    os.kill(child, signal.SIGKILL)
                os.waitpid(child, 0)
            except (ProcessLookupError, ChildProcessError):
                pass
        for name in created:
            rpc("kill", name=name)
        # The panel remembers projects it sees. Remove only this test's temporary one.
        sidebar = support / "sidebar.json"
        if sidebar.exists() and not panel_running():
            state = json.loads(sidebar.read_text())
            state["projectPaths"] = [path for path in state.get("projectPaths", []) if Path(path).resolve() != Path(project).resolve()]
            fd, temporary = tempfile.mkstemp(dir=support, prefix=".sidebar-test-")
            with os.fdopen(fd, "w") as output:
                json.dump(state, output)
            os.replace(temporary, sidebar)
