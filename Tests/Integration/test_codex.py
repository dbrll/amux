"""Codex resume, end to end with the real codex and zmx: the host finds the conversation file Codex
writes for the process in the foreground, and resumes it after a restart. Isolated amux and CODEX_HOME
(auth.json is linked, never copied). No model is called: Codex writes its conversation file at the
first exchange, so the test writes it for the thread the real Codex opened.
Never touches the installed host, sessions or Codex setup."""
import json
import os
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
codex = shutil.which('codex') or sys.exit('SKIP: codex is not installed')
auth = Path.home() / '.codex/auth.json'
auth.exists() or sys.exit('SKIP: codex is not logged in')


def wait_for(check, label, timeout=10):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if check():
            return
        time.sleep(.2)
    raise AssertionError(label)


with tempfile.TemporaryDirectory(prefix='amux-codex-', dir='/tmp') as directory:
    root = Path(directory).resolve()
    for path in ('bin', 'project', 'codex'):
        (root / path).mkdir()
    (root / 'bin/amux').symlink_to((repo / '.build/release/amux').resolve())
    (root / 'bin/zmx').symlink_to(shutil.which('zmx') or sys.exit('zmx is required: brew install neurosnap/tap/zmx'))
    (root / 'codex/auth.json').symlink_to(auth)
    (root / 'codex/config.toml').write_text(
        'check_for_update_on_startup = false\n'
        + ''.join(f'\n[projects."{folder}"]\ntrust_level = "trusted"\n' for folder in (root / 'project', Path('/private') / (root / 'project').relative_to('/'))))
    env = dict(os.environ, AMUX_SUPPORT_DIR=str(root), ZMX_DIR=str(root / 'zmx'), XDG_STATE_HOME=str(root / 'state'),
               AMUX_ZMX=str(root / 'bin/zmx'), CODEX_HOME=str(root / 'codex'), PATH=f'{Path(codex).parent}:{os.environ["PATH"]}')
    for key in ('ZMX_SESSION', 'AMUX_SESSION'):
        env.pop(key, None)
    zmx = str(root / 'bin/zmx')
    session = 'amux-it-' + uuid.uuid4().hex[:12]
    host = None

    def rpc(action, **values):
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(5)
            sock.connect(str(root / 'host.sock'))
            sock.sendall((json.dumps(dict(action=action, **values)) + '\n').encode())
            data = b''
            while b'\n' not in data:
                data += sock.recv(65536)
        return json.loads(data.split(b'\n')[0])

    def start_host():
        global host
        host = subprocess.Popen([str(root / 'bin/amux'), 'host'], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def ready():
            try:
                return rpc('list')['ok']
            except OSError:
                return False
        wait_for(ready, 'host did not start', timeout=20)

    def stop_host():
        host.send_signal(signal.SIGTERM)
        host.wait(timeout=30)

    def stored():
        try:
            return json.loads((root / 'sessions.json').read_text()).get(session, {})
        except (OSError, ValueError):
            return {}

    def threads():  # Opened by the interface at start, before anything is written.
        folder = root / 'codex/tui-thread-reference-capabilities'
        return sorted(path.name for path in folder.iterdir()) if folder.exists() else []

    def ours():  # Processes of this test's Codex, including its daemon.
        lines = subprocess.check_output(['/bin/ps', '-axo', 'pid=,args='], text=True).splitlines()
        return [int(line.split()[0]) for line in lines if str(root) in line and 'codex' in line]

    try:
        start_host()
        assert rpc('create', name=session, cwd=str(root / 'project'))['ok']
        time.sleep(1)  # Let the login shell start.
        subprocess.run([zmx, 'send', session, 'codex\r'], env=env, check=True, stdout=subprocess.DEVNULL)
        try:
            wait_for(threads, 'codex opened no thread', timeout=40)
        except AssertionError:
            screen = subprocess.run([zmx, 'history', session], env=env, text=True, capture_output=True).stdout
            print(screen[-1500:], flush=True)
            raise
        conversation = threads()[-1]
        time.sleep(12)  # Two host scans: nothing said yet, nothing to resume.
        assert not stored().get('agentToResume') and stored().get('pendingCommandRuns'), stored()
        print('PASS: a Codex with nothing said is not resumed; codex would start again', flush=True)

        now = time.localtime()
        folder = root / 'codex/sessions' / time.strftime('%Y/%m/%d', now)
        folder.mkdir(parents=True)
        header = dict(type='session_meta', payload=dict(id=conversation, cwd=str(root / 'project'), timestamp=time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())))
        turn = dict(type='response_item', payload=dict(type='message', role='user', content=[]))
        (folder / f"rollout-{time.strftime('%Y-%m-%dT%H-%M-%S', now)}-{conversation}.jsonl").write_text(json.dumps(header) + '\n' + json.dumps(turn) + '\n')
        wait_for(lambda: (stored().get('agentRecord') or {}).get('session_id') == conversation and stored().get('agentToResume'),
                 'the host did not find the conversation of the Codex in the foreground', timeout=30)
        print('PASS: the host finds the conversation of the Codex in the foreground from its file', flush=True)

        stop_host()
        root_pid = stored()['rootPID']
        subprocess.run([zmx, 'kill', session], env=env, check=True, stdout=subprocess.DEVNULL)  # Lost with the machine.

        def gone():
            try:
                os.kill(root_pid, 0)
                return False
            except ProcessLookupError:
                return True
        wait_for(gone, 'the session shell outlived its session', timeout=20)  # As after a reboot.
        start_host()
        resumed = lambda: f'codex resume {conversation}' in subprocess.check_output(['/bin/ps', '-axo', 'args='], text=True)
        wait_for(resumed, 'the conversation was not resumed', timeout=30)
        print('PASS: after a restart, codex resume resumes the conversation', flush=True)
    finally:
        subprocess.run([zmx, 'kill', session], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if host is not None and host.poll() is None:
            stop_host()
        time.sleep(1)
        for pid in ours():
            os.kill(pid, signal.SIGTERM)
        time.sleep(1)
        assert not ours(), 'codex processes left running'
print('PASS: isolated Codex test cleaned up')
