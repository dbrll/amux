#!/usr/bin/env python3
"""Stand-in for ssh in the remote test: runs the command on this machine, in the isolated amux of
the "remote" (FAKE_REMOTE_HOME, FAKE_REMOTE_SUPPORT, FAKE_REMOTE_ZMX_DIR), and relays -L local:remote
Unix sockets like OpenSSH. No network, no real ssh."""
import os
import socket
import subprocess
import sys
import threading

args, forwards = sys.argv[1:], []
while args and args[0] != '--':
    option = args.pop(0)
    if option == '-o':
        value = args.pop(0)  # Real ssh splits -o values on spaces, outside double quotes.
        if ' ' in value.split('=', 1)[-1] and not value.split('=', 1)[-1].startswith('"'):
            sys.exit(f'command-line line 0: keyword {value.split("=")[0].lower()} extra arguments at end of line')
    elif option == '-L':
        local, remote = args.pop(0).split(':', 1)
        forwards.append((local, remote))
    elif option != '-t':
        sys.exit(f'fake ssh: unexpected option {option}')
args.pop(0)
destination, command = args


def pump(source, target):
    try:
        while data := source.recv(65536):
            target.sendall(data)
    except OSError:
        pass
    finally:
        for end in (source, target):
            try:
                end.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def relay(local, remote):
    if os.path.exists(local):
        os.unlink(local)  # StreamLocalBindUnlink=yes
    server = socket.socket(socket.AF_UNIX)
    server.bind(local)
    server.listen(16)
    while True:
        client, _ = server.accept()
        upstream = socket.socket(socket.AF_UNIX)
        try:
            upstream.connect(remote)
        except OSError:
            client.close()
            continue
        threading.Thread(target=pump, args=(client, upstream), daemon=True).start()
        threading.Thread(target=pump, args=(upstream, client), daemon=True).start()


if os.environ.get('FAKE_SSH_PROMPT') and '-t' not in sys.argv:
    # Like a password or host-key question: ssh talks to the terminal, not to stdin/stdout.
    tty = os.open('/dev/tty', os.O_RDWR)
    os.write(tty, b'fake password: ')
    while not os.read(tty, 1024).endswith((b'\n', b'\r')):
        pass
    os.close(tty)

for local, remote in forwards:
    threading.Thread(target=relay, args=(local, remote), daemon=True).start()

env = {key: value for key, value in os.environ.items() if not key.startswith(('AMUX_', 'FAKE_', 'ZMX_'))}
env.update(HOME=os.environ['FAKE_REMOTE_HOME'], AMUX_SUPPORT_DIR=os.environ['FAKE_REMOTE_SUPPORT'],
           ZMX_DIR=os.environ['FAKE_REMOTE_ZMX_DIR'], AMUX_ZMX=os.environ['FAKE_REMOTE_ZMX'],
           SSH_CONNECTION=f'127.0.0.1 50000 {destination} 22')
sys.exit(subprocess.call(['/bin/sh', '-c', command], env=env))
