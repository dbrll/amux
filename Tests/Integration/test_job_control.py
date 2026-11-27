"""Isolated PTY/job-control regression. Never signals the installed host or viewers."""
import json
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid

repo = Path(__file__).resolve().parents[2]


def wait_for(check, label, timeout=10):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if check():
            return
        time.sleep(.05)
    raise AssertionError(label)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


with tempfile.TemporaryDirectory(prefix='amux-job-', dir='/tmp') as directory:
    root = Path(directory).resolve()
    env = dict(os.environ, AMUX_SUPPORT_DIR=str(root), ZMX_DIR=str(root / 'zmx'), XDG_STATE_HOME=str(root / 'state'))
    env.pop('ZMX_SESSION', None)
    env.pop('ZMX_SESSION_PREFIX', None)
    (root / 'bin').mkdir()
    (root / 'bin/amux').symlink_to((repo / '.build/release/amux').resolve())
    (root / 'bin/zmx').symlink_to(shutil.which('zmx') or sys.exit('zmx is required: brew install neurosnap/tap/zmx'))
    env['AMUX_ZMX'] = str(root / 'bin/zmx')
    zmx = str(root / 'bin/zmx')
    version = subprocess.check_output([zmx, 'version'], env=env, text=True)
    assert str(root / 'zmx') in version, 'Refusing test without isolated zmx sockets'
    log = (root / 'host.log').open('wb')
    host = None
    shell_pid = None
    fd = None
    view_pids = set()
    session = 'amux-job-' + uuid.uuid4().hex[:16]
    created = False
    terminal_output = bytearray()

    def rpc(action, **values):
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(3)
            sock.connect(str(root / 'host.sock'))
            sock.sendall((json.dumps(dict(action=action, **values)) + '\n').encode())
            data = b''
            while b'\n' not in data:
                block = sock.recv(65536)
                if not block:
                    raise OSError('empty isolated host response')
                data += block
            return json.loads(data.split(b'\n')[0])

    def active():
        return json.loads(rpc('viewer-list')['output'])

    def start_host():
        global host
        host = subprocess.Popen([str(root / 'bin/amux'), 'host'], env=env, stdout=log, stderr=log)
        wait_for(lambda: host.poll() is None and ready(), 'Isolated host did not start')

    def ready():
        try:
            return rpc('viewer-list')['ok']
        except (OSError, ValueError):
            return False

    def drain(seconds=.1):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if select.select([fd], [], [], .02)[0]:
                try:
                    terminal_output.extend(os.read(fd, 65536))
                except OSError:
                    break

    def send(text):
        os.write(fd, text.encode())
        drain()

    def start_view():
        send(str(root / 'bin/amux') + ' view\r')
        wait_for(lambda: bool(active()), 'Viewer did not register')
        pid = active()[0]['pid']
        view_pids.add(pid)
        return pid

    try:
        start_host()
        # A second writer must fail without unlinking the first host's socket.
        inode = (root / 'host.sock').stat().st_ino
        other = subprocess.run([str(root / 'bin/amux'), 'host'], env=env, capture_output=True, timeout=5)
        assert other.returncode != 0 and (root / 'host.sock').stat().st_ino == inode and ready()
        print('PASS: second isolated host cannot replace the live socket', flush=True)

        shell_pid, fd = pty.fork()
        if shell_pid == 0:
            os.execve('/bin/zsh', ['zsh', '-f'], env)
        drain(.2)
        send("PROMPT='JOB> '\r")
        first = start_view()
        send('\x1a')  # Terminal-generated SIGTSTP, with native shell job control.
        wait_for(lambda: not active(), 'Suspended viewer still reserved the tab')
        send('fg\r')
        wait_for(lambda: bool(active()), 'Foreground resume did not reactivate the viewer')
        assert active()[0]['pid'] == first
        send('\x1a')
        wait_for(lambda: not active(), 'Re-suspended viewer still reserved the tab')
        send('bg\r')
        wait_for(lambda: not alive(first), 'Background viewer did not detach and exit')
        second = start_view()
        assert second != first
        print('PASS: Ctrl-Z then bg releases the viewer name and allows immediate relaunch', flush=True)

        send('\x1a')
        wait_for(lambda: not active(), 'Stopped viewer remained active')
        third = start_view()
        assert third != second and alive(second)
        rejected = rpc('viewer-poll', viewer='main', pid=second)
        assert not rejected['ok'] and rejected['code'] == 'viewer-replaced'
        os.kill(second, signal.SIGCONT)
        wait_for(lambda: not alive(second), 'Old background viewer did not exit')
        assert active()[0]['pid'] == third, 'Old viewer cleared the replacement registration'
        print('PASS: suspended stale owner can be replaced and cannot reclaim or unregister its successor', flush=True)

        peer, peer_fd = pty.fork()
        if peer == 0:
            os.execve(str(root / 'bin/amux'), ['amux', 'view'], env)
        try:
            wait_for(lambda: bool(active()) and active()[0]['pid'] == peer, 'A new tab did not take amux over')
            wait_for(lambda: not alive(third), 'The previous amux tab did not leave')
            drain(.3)
            assert b'amux: moved to another terminal tab' in terminal_output, terminal_output[-500:]
        finally:
            os.close(peer_fd)
            if alive(peer):
                os.kill(peer, signal.SIGTERM)
            os.waitpid(peer, 0)
        print('PASS: amux in another tab takes over; the previous tab says so and returns to its shell', flush=True)
        wait_for(lambda: not active(), 'The closed tab still holds amux')
        third = start_view()

        assert rpc('create', name=session, cwd=str(root))['ok']
        created = True
        time.sleep(.7)
        subprocess.run([zmx, 'send', session, 'sleep 600\r'], env=env, check=True, stdout=subprocess.DEVNULL)
        assert rpc('viewer-select', viewer='main', session=session, project=str(root))['ok']
        time.sleep(.7)
        listing = subprocess.check_output([zmx, 'list'], env=env, text=True)
        root_pid = int(re.search(r'\bpid=(\d+)', listing)[1])
        tty = subprocess.check_output(['/bin/ps', '-p', str(root_pid), '-o', 'tty='], text=True).strip()
        processes = subprocess.check_output(['/bin/ps', '-t', tty, '-o', 'pid=,comm='], text=True).splitlines()
        sleeper = next(int(line.split()[0]) for line in processes if Path(line.split(None, 1)[1].strip()).name == 'sleep')
        assert os.getpgid(third) == third and os.getpgid(sleeper) != third
        os.killpg(third, signal.SIGSTOP)  # Raw attach may ignore TSTP. Stop only our frontend group.
        wait_for(lambda: not active(), 'Attached stopped viewer remained active')
        send('bg\r')
        try:
            wait_for(lambda: not alive(third), 'Attached background viewer did not exit')
        except AssertionError:
            print(subprocess.check_output(['/bin/ps', '-p', f'{shell_pid},{third}', '-o', 'pid=,ppid=,pgid=,tpgid=,stat=,comm='], text=True), flush=True)
            print(repr(terminal_output[-2500:]), flush=True)
            raise
        assert alive(sleeper) and alive(root_pid)
        third = start_view()
        time.sleep(.5)
        print('PASS: background detach with an attached command preserves shell/sleep and allows relaunch', flush=True)
        os.kill(third, signal.SIGTERM)
        host.terminate()
        host.wait(timeout=15)
        wait_for(lambda: not alive(third), 'Viewer did not exit')
        drain()
        os.kill(sleeper, 0)
        assert alive(root_pid)

        # Serve one deliberately empty reply, like a socket closing during shutdown.
        (root / 'host.sock').unlink(missing_ok=True)
        empty = socket.socket(socket.AF_UNIX)
        empty.bind(str(root / 'host.sock')); empty.listen(4); empty.settimeout(3)
        send(str(root / 'bin/amux') + ' view\r')
        connection, _ = empty.accept(); connection.close(); empty.close()
        time.sleep(.2)
        start_host()
        wait_for(lambda: bool(active()), 'Viewer did not recover from an empty reply and delayed host restart')
        fourth = active()[0]['pid']; view_pids.add(fourth)
        assert alive(root_pid) and alive(sleeper)
        listing = subprocess.check_output([zmx, 'list'], env=env, text=True)
        assert int(re.search(r'\bpid=(\d+)', listing)[1]) == root_pid
        print('PASS: immediate relaunch survives empty reply/delayed host restart; original shell and sleep PIDs survive', flush=True)
    finally:
        for pid in view_pids:
            if alive(pid):
                try:
                    os.kill(pid, signal.SIGTERM)
                    os.kill(pid, signal.SIGCONT)
                except ProcessLookupError:
                    pass
        time.sleep(.2)
        if created:
            subprocess.run([zmx, 'kill', session], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5, check=True)
        if host is not None and host.poll() is None:
            host.terminate()
            host.wait(timeout=15)
        if fd is not None:
            os.close(fd)  # Hang up the disposable terminal before waiting for its shell.
        if shell_pid:
            try:
                os.kill(shell_pid, signal.SIGHUP)
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    if os.waitpid(shell_pid, os.WNOHANG)[0]:
                        break
                    time.sleep(.05)
                else:
                    os.kill(shell_pid, signal.SIGKILL)  # Only our isolated zsh -f child.
                    os.waitpid(shell_pid, 0)
            except (ProcessLookupError, ChildProcessError):
                pass
        log.close()
print('PASS: isolated job-control test cleaned up; no installed process was signalled')
