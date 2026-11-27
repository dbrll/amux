"""Isolated restart/exit regression with real zmx. Never touches the installed host or sessions."""
import json
import os
from pathlib import Path
import pwd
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


with tempfile.TemporaryDirectory(prefix='amux-restore-', dir='/tmp') as directory:
    root = Path(directory).resolve()
    project = root / 'project'
    project.mkdir()
    env = dict(os.environ, AMUX_SUPPORT_DIR=str(root), ZMX_DIR=str(root / 'zmx'), XDG_STATE_HOME=str(root / 'state'))
    for key in ['ZMX_SESSION', 'ZMX_SESSION_PREFIX', 'LANG']:  # launchd provides no LANG either.
        env.pop(key, None)
    (root / 'bin').mkdir()
    (root / 'bin/amux').symlink_to((repo / '.build/release/amux').resolve())
    (root / 'bin/zmx').symlink_to(shutil.which('zmx') or sys.exit('zmx is required: brew install neurosnap/tap/zmx'))
    env['AMUX_ZMX'] = str(root / 'bin/zmx')
    zmx = str(root / 'bin/zmx')
    assert str(root / 'zmx') in subprocess.check_output([zmx, 'version'], env=env, text=True), 'zmx is not isolated'
    log = (root / 'host.log').open('wb')
    host = None

    def rpc(action, **values):
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(5)
            sock.connect(str(root / 'host.sock'))
            sock.sendall((json.dumps(dict(action=action, **values)) + '\n').encode())
            data = b''
            while b'\n' not in data:
                block = sock.recv(65536)
                if not block:
                    raise OSError('empty reply')
                data += block
        reply = json.loads(data.split(b'\n')[0])
        assert reply['ok'], reply
        return reply['output']

    def ready():
        try:
            rpc('viewer-list')
            return True
        except OSError:
            return False

    def start_host():
        global host
        host = subprocess.Popen([str(root / 'bin/amux'), 'host'], env=env, stdout=log, stderr=log)
        wait_for(lambda: host.poll() is None and ready(), 'host did not start', timeout=20)

    def stop_host():
        host.send_signal(signal.SIGTERM)
        host.wait(timeout=30)

    def live():
        return subprocess.check_output([zmx, 'list'], env=env, text=True, stderr=subprocess.DEVNULL)

    def stored():
        path = root / 'sessions.json'
        return json.loads(path.read_text()) if path.exists() else {}

    def run_in(session, command, output):
        subprocess.run([zmx, 'send', session, f'{command} > {output}\r'], env=env, check=True, stdout=subprocess.DEVNULL)
        wait_for(lambda: output.exists() and output.read_text().strip(), f'{session} did not run {command}')
        return output.read_text().strip()

    sessions = []
    try:
        start_host()
        first = 'amux-it-' + uuid.uuid4().hex[:12]
        rpc('create', name=first, cwd=str(project))
        sessions.append(first)
        wait_for(lambda: f'name={first}' in live(), 'session not created')
        time.sleep(1)  # Let the login shell start.
        shell = pwd.getpwuid(os.getuid()).pw_shell
        lang, session_shell = run_in(first, 'printf "%s|%s" "$LANG" "$SHELL"', root / 'env.txt').split('|')
        assert session_shell == shell, (session_shell, shell)
        assert lang.endswith('.UTF-8') and lang != '', lang
        print(f'PASS: session runs the login shell {shell} with LANG={lang} derived from the user locale', flush=True)

        # A session whose shell exits is forgotten while the host runs ...
        subprocess.run([zmx, 'send', first, 'exit\r'], env=env, check=True, stdout=subprocess.DEVNULL)
        wait_for(lambda: f'name={first}' not in live(), 'shell did not exit')
        wait_for(lambda: first not in stored(), 'exited session still stored', timeout=45)
        # ... and is not resurrected by a restart.
        stop_host()
        start_host()
        time.sleep(1)
        assert f'name={first}' not in live() and first not in stored()
        print('PASS: an exited session is forgotten and not resurrected by a host restart', flush=True)

        # A session lost with the machine (zmx gone while the host is stopped) is restored.
        second = 'amux-it-' + uuid.uuid4().hex[:12]
        rpc('create', name=second, cwd=str(project))
        sessions.append(second)
        wait_for(lambda: f'name={second}' in live(), 'second session not created')
        time.sleep(1)
        subprocess.run([zmx, 'send', second, 'echo restore-marker-$((40 + 2))\r'], env=env, check=True, stdout=subprocess.DEVNULL)
        wait_for(lambda: 'restore-marker-42' in subprocess.check_output([zmx, 'history', second], env=env, text=True), 'marker not printed')
        stop_host()  # Final history checkpoint.
        assert 'restore-marker-42' in (root / f'history/{second}.txt').read_text()
        subprocess.run([zmx, 'kill', second], env=env, check=True, stdout=subprocess.DEVNULL)
        start_host()
        wait_for(lambda: f'name={second}' in live(), 'lost session not restored', timeout=20)
        history = subprocess.check_output([zmx, 'history', second], env=env, text=True)
        assert 'restore-marker-42' in history and 'restored after restart' in history, history[-500:]
        print('PASS: a lost session is recreated with its transcript after a host restart', flush=True)
    finally:
        for name in sessions:
            subprocess.run([zmx, 'kill', name], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        if host is not None and host.poll() is None:
            stop_host()
        log.close()
print('PASS: isolated restore test cleaned up; no installed process was signalled')
