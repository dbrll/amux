"""Isolated launch of the bundle-less sidebar: detached from the terminal, single instance.
Briefly shows an amux window. Never touches the installed host, panel or sessions."""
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
import time
import uuid

repo = Path(__file__).resolve().parents[2]


def wait_for(check, label, timeout=10):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if check():
            return
        time.sleep(.1)
    raise AssertionError(label)


with tempfile.TemporaryDirectory(prefix='amux-sidebar-', dir='/tmp') as directory:
    root = Path(directory).resolve()
    (root / 'project').mkdir()
    (root / 'bin').mkdir()
    (root / 'bin/amux').symlink_to((repo / '.build/release/amux').resolve())
    (root / 'bin/zmx').symlink_to(shutil.which('zmx') or sys.exit('zmx is required: brew install neurosnap/tap/zmx'))
    env = dict(os.environ, AMUX_SUPPORT_DIR=str(root), AMUX_ZMX=str(root / 'bin/zmx'), ZMX_DIR=str(root / 'zmx'))
    env.pop('ZMX_SESSION', None)
    amux = str((repo / '.build/release/amux').resolve())
    host = subprocess.Popen([root / 'bin/amux', 'host'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    session = 'amux-it-' + uuid.uuid4().hex[:12]
    children = []

    def rpc(action, **values):
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(5)
            sock.connect(str(root / 'host.sock'))
            sock.sendall((json.dumps(dict(action=action, **values)) + '\n').encode())
            data = b''
            while b'\n' not in data:
                data += sock.recv(65536)
        return json.loads(data.split(b'\n')[0])

    def sidebars():
        lines = subprocess.check_output(['/bin/ps', '-axo', 'pid=,tty=,args='], text=True).splitlines()
        return [line.split(None, 2) for line in lines if line.split(None, 2)[-1] == f'{amux} sidebar']

    try:
        wait_for(lambda: (root / 'host.sock').exists() and rpc('viewer-list')['ok'], 'host did not start')
        assert rpc('create', name=session, cwd=str(root / 'project'))['ok']  # Otherwise it asks for a project.
        started = time.monotonic()
        subprocess.run([root / 'bin/amux', 'panel'], env=env, check=True, timeout=5)
        assert time.monotonic() - started < 2, 'amux panel must not wait for the sidebar'
        wait_for(lambda: len(sidebars()) == 1, 'sidebar did not start')
        pid, tty, _ = sidebars()[0]
        assert tty == '??', f'sidebar still attached to terminal {tty}'
        time.sleep(1)
        subprocess.run([root / 'bin/amux', 'panel'], env=env, check=True, timeout=5)
        time.sleep(2)
        assert [row[0] for row in sidebars()] == [pid], 'a second sidebar stayed running'
        print('PASS: amux panel starts one detached sidebar; launching again reuses it', flush=True)
        for variable in ['AMUX_SESSION', 'ZMX_SESSION']:
            nested = subprocess.run([root / 'bin/amux'], env=dict(env, **{variable: session}), capture_output=True, text=True, timeout=5)
            assert nested.returncode == 1 and 'already inside session' in nested.stderr, nested
        print('PASS: amux refuses to start a viewer inside a session outside amux', flush=True)
        viewer, terminal = pty.fork()
        if viewer == 0:
            os.execve(str(root / 'bin/amux'), ['amux', 'view'], env)
        children.append((viewer, terminal))
        wait_for(lambda: any(row['name'] == 'main' for row in json.loads(rpc('viewer-list')['output'])), 'viewer did not register')
        assert rpc('viewer-select', viewer='main', session=session, project=str(root / 'project'))['ok']
        inside = subprocess.run([root / 'bin/amux'], env=dict(env, AMUX_SESSION=session), capture_output=True, text=True, timeout=5)
        assert inside.returncode == 0 and 'the sidebar switches it' in inside.stderr, inside
        time.sleep(1)
        assert [row[0] for row in sidebars()] == [pid], 'amux inside a viewer must reuse the sidebar'
        print('PASS: amux inside an amux tab opens the sidebar on that tab', flush=True)
        other = 'amux-it-' + uuid.uuid4().hex[:12]
        assert rpc('create', name=other, cwd=str(root / 'project'))['ok']
        secondary, secondary_fd = pty.fork()
        if secondary == 0:
            os.execve(str(root / 'bin/amux'), ['amux', 'view', '--session', other], env)
        children.append((secondary, secondary_fd))
        def drained_fd(fd, check):
            def step():
                while select.select([fd], [], [], 0)[0]:
                    try:
                        if not os.read(fd, 65536):
                            break
                    except OSError:
                        break
                return check()
            return step

        def drained(check):  # A real terminal reads what the viewer writes; a full pty would block it.
            def step():
                while select.select([secondary_fd], [], [], 0)[0]:
                    try:
                        if not os.read(secondary_fd, 65536):
                            break
                    except OSError:
                        break
                return check()
            return step
        rows = lambda: {row['name']: row.get('session') for row in json.loads(rpc('viewer-list')['output'])}
        wait_for(drained(lambda: rows().get(f'view-{secondary}') == other), 'secondary tab did not show its session')
        assert rows()['main'] == session, 'a secondary tab must not move the amux tab'
        assert rpc('kill', name=other)['ok']
        wait_for(drained(lambda: os.waitpid(secondary, os.WNOHANG)[0] == secondary), 'secondary tab did not stop with its session')
        children.remove((secondary, secondary_fd)); os.close(secondary_fd)
        assert f'view-{secondary}' not in rows() and 'main' in rows()
        print('PASS: a secondary tab shows one session beside the amux tab and stops with it', flush=True)
        main = json.loads(rpc('viewer-list')['output'])[0]['pid']
        assert rpc('viewer-close', viewer='main')['ok']  # What the sidebar sends when the user quits it.
        main_child = next(child for child in children if child[0] == main)
        wait_for(drained_fd(main_child[1], lambda: os.waitpid(main, os.WNOHANG)[0] == main), 'the amux tab did not stop with its sidebar')
        children.remove(main_child); os.close(main_child[1])
        print('PASS: quitting the sidebar stops its amux tab', flush=True)
    finally:
        for child, terminal in children:
            os.close(terminal)  # Hang up, as when the tab closes.
            os.kill(child, signal.SIGTERM)
            for _ in range(50):
                if os.waitpid(child, os.WNOHANG)[0]: break
                time.sleep(0.1)
            else:
                os.kill(child, signal.SIGKILL)
                os.waitpid(child, 0)
        for row in sidebars():
            os.kill(int(row[0]), signal.SIGTERM)
        rpc('kill', name=session)
        host.terminate()
        host.wait(timeout=30)
print('PASS: isolated sidebar launch test cleaned up')
