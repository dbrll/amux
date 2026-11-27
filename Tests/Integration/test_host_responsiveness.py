"""Opt-in read-only host stress test across periodic history checkpoint cycles."""
import argparse
import json
import os
from pathlib import Path
import re
import socket
import statistics
import subprocess
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--installed-host", action="store_true", required=True)
parser.add_argument("--seconds", type=float, default=35)
args = parser.parse_args()
support = Path.home() / "Library/Application Support/AMUX"


def host_pid():
    value = subprocess.check_output(["launchctl", "print", f"gui/{os.getuid()}/co.dbrll.amux.host"], text=True)
    match = re.search(r"\bpid = (\d+)", value)
    assert match, "Host is not running"
    return int(match[1])


def request(action, cancel=False):
    start = time.monotonic()
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(2)
        sock.connect(str(support / "host.sock"))
        sock.sendall((json.dumps({"action": action}) + "\n").encode())
        if cancel:
            return 0  # Exercise replying to a client that has already disappeared.
        data = bytearray()
        while b"\n" not in data:
            block = sock.recv(65536)
            assert block, "Empty host reply"
            data.extend(block)
        reply = json.loads(data.split(b"\n", 1)[0])
        assert reply["ok"], reply
    return time.monotonic() - start


def descriptor_count(pid):
    output = subprocess.check_output(["/usr/sbin/lsof", "-p", str(pid), "-Ff"], text=True)
    return sum(line.startswith("f") and line[1:].isdigit() for line in output.splitlines())


pid = host_pid()
request("list")  # Warm up Process/Pipe bookkeeping before measuring resources.
fds_before = descriptor_count(pid)
latencies = []
end = time.monotonic() + args.seconds
while time.monotonic() < end:
    if len(latencies) % 25 == 0:
        request("list", cancel=True)
    latencies.append(request("viewer-list"))
    time.sleep(0.1)
assert host_pid() == pid, "Host restarted during test"
fds_after = descriptor_count(pid)
assert fds_after <= fds_before + 8, f"Subprocess descriptors leaked: {fds_before} -> {fds_after}"
assert max(latencies) < 2, "Checkpoint cycle exceeded the client's RPC timeout"
print(f"PASS: {len(latencies)} RPC replies over {args.seconds:g}s; same host PID {pid}; "
      f"max={max(latencies) * 1000:.0f}ms; median={statistics.median(latencies) * 1000:.0f}ms; "
      f"FDs={fds_before}->{fds_after}; canceled clients tolerated")
