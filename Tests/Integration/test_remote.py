"""amux remote, end to end without a network: tests/Integration/fake_ssh.py plays ssh. The "remote"
is an isolated amux with its own HOME; its own amux tab (main) must be left alone. Briefly shows an
amux window. Never touches the installed host, panel or sessions."""
import hashlib
import json
import os
import pty
import select
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid

repo = Path(__file__).resolve().parents[2]
destination = 'fake-pro'


def wait_for(check, label, timeout=15):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if check():
            return
        time.sleep(.1)
    raise AssertionError(label)


def rpc(path, action, **values):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(5)
        sock.connect(str(path))
        sock.sendall((json.dumps(dict(action=action, **values)) + '\n').encode())
        data = b''
        while b'\n' not in data:
            data += sock.recv(65536)
    return json.loads(data.split(b'\n')[0])


with tempfile.TemporaryDirectory(prefix='amux-remote-', dir='/tmp') as directory:
    root = Path(directory).resolve()
    amux = (repo / '.build/release/amux').resolve()
    zmx = shutil.which('zmx') or sys.exit('zmx is required: brew install neurosnap/tap/zmx')
    remote, local, home = root / 'remote', root / 'Application Support', root / 'home'  # A space, like the real one.
    for path in (remote, local, home / '.local/bin', root / 'project'):
        path.mkdir(parents=True)
    (home / '.local/bin/amux').symlink_to(amux)
    remote_env = dict(os.environ, AMUX_SUPPORT_DIR=str(remote), AMUX_ZMX=zmx, ZMX_DIR=str(root / 'zmx'))
    for key in ('ZMX_SESSION', 'AMUX_SESSION', 'SSH_CONNECTION'):
        remote_env.pop(key, None)
    local_env = dict(remote_env, AMUX_SUPPORT_DIR=str(local), AMUX_SSH=str(repo / 'Tests/Integration/fake_ssh.py'),
                     FAKE_REMOTE_HOME=str(home), FAKE_REMOTE_SUPPORT=str(remote), FAKE_REMOTE_ZMX_DIR=str(root / 'zmx'),
                     FAKE_REMOTE_ZMX=zmx, FAKE_SSH_PROMPT='1')
    environment = local / 'remotes' / hashlib.sha256(destination.encode()).hexdigest()[:12]
    host = subprocess.Popen([amux, 'host'], env=remote_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    sessions = ['amux-it-' + uuid.uuid4().hex[:12] for _ in range(2)]
    terminals, stop, output = [], threading.Event(), {}

    def drain():  # A real terminal reads what viewers write; a full pty would block them.
        while not stop.is_set():
            fds = [fd for _, fd in terminals]
            for fd in (select.select(fds, [], [], .05)[0] if fds else []):
                try:
                    output[fd] = output.get(fd, b'')[-4096:] + os.read(fd, 65536)
                except OSError:
                    pass
            if not fds:
                time.sleep(.05)

    def start(argv, env):
        pid, fd = pty.fork()
        if pid == 0:
            os.execve(str(argv[0]), [str(a) for a in argv], env)
        terminals.append((pid, fd))
        return pid

    def remote_viewers():
        return {row['name']: row for row in json.loads(rpc(remote / 'host.sock', 'viewer-list')['output'])}

    def sidebar_pid():
        try:
            pid = int((environment / 'sidebar.lock').read_text().split()[0])
            os.kill(pid, 0)
            return pid
        except (OSError, ValueError, IndexError):
            return None

    drainer = threading.Thread(target=drain, daemon=True)
    drainer.start()
    try:
        wait_for(lambda: (remote / 'host.sock').exists() and rpc(remote / 'host.sock', 'viewer-list')['ok'], 'remote host did not start')
        for session in sessions:
            assert rpc(remote / 'host.sock', 'create', name=session, cwd=str(root / 'project'))['ok']
        own = start([amux, 'view'], remote_env)  # The remote Mac's own amux tab.
        wait_for(lambda: 'main' in remote_viewers(), 'the remote Mac\'s own tab did not register')
        assert rpc(remote / 'host.sock', 'viewer-select', viewer='main', session=sessions[0], project=str(root / 'project'))['ok']

        start([amux, 'remote', destination], local_env)
        prompt = terminals[-1][1]
        try:
            wait_for(lambda: b'fake password' in output.get(prompt, b''), 'ssh could not ask its question in the terminal')
        except AssertionError:
            print(output.get(prompt, b'').decode(errors='replace'), flush=True)
            raise
        os.write(prompt, b'secret\r')
        wait_for(lambda: any(name.startswith('ssh-') for name in remote_viewers()), 'the remote access did not register')
        access = next(name for name in remote_viewers() if name.startswith('ssh-'))
        viewers = remote_viewers()
        assert viewers['main']['pid'] == own and viewers['main']['session'] == sessions[0], 'the remote Mac\'s own tab was taken over'
        print(f'PASS: ssh can ask in the terminal; amux remote shows the remote sessions as {access}, beside the remote Mac\'s own tab', flush=True)

        forwarded = environment / 'host.sock'
        wait_for(lambda: forwarded.exists(), 'the remote host socket was not forwarded')
        names = {row['name'] for row in json.loads(rpc(forwarded, 'viewer-list')['output'])}
        assert names == set(remote_viewers()), names
        wait_for(lambda: sidebar_pid() is not None, 'the remote sidebar did not start')
        print('PASS: a local sidebar of its own talks to the remote host through the SSH connection', flush=True)

        assert rpc(forwarded, 'viewer-select', viewer=access, session=sessions[1], project=str(root / 'project'))['ok']
        children = lambda: subprocess.check_output(['/bin/ps', '-axo', 'command='], text=True)
        wait_for(lambda: f'attach {sessions[1]}' in children(), 'the remote tab did not switch')
        assert remote_viewers()['main']['session'] == sessions[0]
        print('PASS: switching the remote access leaves the remote Mac\'s tab on its session', flush=True)
    finally:
        stop.set()
        drainer.join()
        for pid, fd in terminals:
            os.close(fd)
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        for pid, _ in terminals:
            for _ in range(50):
                if os.waitpid(pid, os.WNOHANG)[0]:
                    break
                time.sleep(.1)
            else:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
        if (pid := sidebar_pid()) is not None:
            os.kill(pid, signal.SIGTERM)
        for session in sessions:
            try:
                rpc(remote / 'host.sock', 'kill', name=session)
            except OSError:
                pass
        host.terminate()
        host.wait(timeout=30)
print('PASS: isolated remote test cleaned up')
