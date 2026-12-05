"""OpenCode resume, end to end with the real opencode and zmx: integrations/opencode/amux-session.ts
records the conversation, the host resumes it after a restart. Isolated amux, OpenCode config and data;
a helper plugin creates an empty conversation, as a first message would, without calling any model.
Never touches the installed host, sessions or OpenCode setup."""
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
opencode = shutil.which('opencode') or sys.exit('SKIP: opencode is not installed')


def wait_for(check, label, timeout=10):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if check():
            return
        time.sleep(.2)
    raise AssertionError(label)


def opencode_processes():
    return {line.split()[0] for line in subprocess.check_output(['/bin/ps', '-axo', 'pid=,comm='], text=True).splitlines()
            if line.split()[-1].endswith('opencode')}


with tempfile.TemporaryDirectory(prefix='amux-opencode-', dir='/tmp') as directory:
    root = Path(directory).resolve()
    (root / 'bin').mkdir()
    (root / 'project').mkdir()
    (root / 'bin/amux').symlink_to((repo / '.build/release/amux').resolve())
    (root / 'bin/zmx').symlink_to(shutil.which('zmx') or sys.exit('zmx is required: brew install neurosnap/tap/zmx'))
    plugins = root / 'config/opencode/plugin'
    plugins.mkdir(parents=True)
    shutil.copy(repo / 'integrations/opencode/amux-session.ts', plugins / 'amux-session.ts')
    (plugins / 'first-message.ts').write_text(
        'export const FirstMessage = async (ctx: any) => {\n'
        '  setTimeout(() => ctx.client.session.create({ body: {} }).catch(() => {}), 2000);\n'
        '  return {};\n'
        '};\n')
    env = dict(os.environ, AMUX_SUPPORT_DIR=str(root), ZMX_DIR=str(root / 'zmx'), XDG_STATE_HOME=str(root / 'state'),
               AMUX_ZMX=str(root / 'bin/zmx'), XDG_CONFIG_HOME=str(root / 'config'), XDG_DATA_HOME=str(root / 'data'),
               PATH=f'{Path(opencode).parent}:{os.environ["PATH"]}')
    for key in ('ZMX_SESSION', 'AMUX_SESSION'):
        env.pop(key, None)
    zmx = str(root / 'bin/zmx')
    session = 'amux-it-' + uuid.uuid4().hex[:12]
    before = opencode_processes()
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

    def history():
        result = subprocess.run([zmx, 'history', session], env=env, text=True, capture_output=True)
        return result.stdout if result.returncode == 0 else ''  # Not recreated yet.

    try:
        start_host()
        assert rpc('create', name=session, cwd=str(root / 'project'))['ok']
        time.sleep(1)  # Let the login shell start.
        subprocess.run([zmx, 'send', session, 'opencode\r'], env=env, check=True, stdout=subprocess.DEVNULL)
        record = root / f'agents/{session}.json'
        try:
            wait_for(record.exists, 'the plugin recorded no conversation', timeout=30)
        except AssertionError:
            print(history()[-2000:], flush=True)
            raise
        conversation = json.loads(record.read_text())['session_id']
        assert conversation.startswith('ses_'), conversation
        wait_for(lambda: (stored().get('agentRecord') or {}).get('session_id') == conversation and stored().get('agentToResume'),
                 'the host did not bind the conversation to the OpenCode in the foreground', timeout=30)
        print('PASS: the OpenCode plugin records the conversation; the host binds it to the process in the foreground', flush=True)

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
        # OpenCode takes the whole screen: look for the process rather than the typed line.
        resumed = lambda: f'opencode --session {conversation}' in subprocess.check_output(['/bin/ps', '-axo', 'args='], text=True)
        wait_for(resumed, 'the conversation was not resumed', timeout=30)
        print('PASS: after a restart, opencode --session resumes the conversation', flush=True)
    finally:
        subprocess.run([zmx, 'kill', session], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if host is not None and host.poll() is None:
            stop_host()
        time.sleep(1)
        leftovers = opencode_processes() - before
        for pid in leftovers:
            os.kill(int(pid), signal.SIGTERM)
        assert not leftovers, f'opencode processes left running: {leftovers}'
print('PASS: isolated OpenCode test cleaned up')
