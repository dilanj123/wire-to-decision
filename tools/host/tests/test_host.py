"""UDP loopback test: serve-mock stands in for the board on 127.0.0.1.

Usage: test_host.py WIRE_HOST REPLAY WORKDIR
"""
import subprocess
import sys
import time
from pathlib import Path

host, replay, workdir = sys.argv[1], sys.argv[2], Path(sys.argv[3])
port = 42123

server = subprocess.Popen(
    [host, "serve-mock", "--replay", replay, "--port", str(port)],
    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
try:
    time.sleep(0.3)  # let it bind; client retries are not needed on loopback
    capture = workdir / "udp_capture.log"
    client = subprocess.run(
        [host, "run", "--replay", replay, "--transport", "udp",
         "--host", "127.0.0.1", "--port", str(port),
         "--capture", str(capture), "--pace-us", "1000"],
        capture_output=True, text=True, timeout=30)
    print(client.stdout, client.stderr, sep="")
    if "Operation not permitted" in client.stderr:
        # Some sandboxes block UDP sendto entirely; that is the environment,
        # not the code. Report a CTest skip (77) rather than a false pass.
        server.kill()
        print("SKIP: UDP sendto not permitted in this environment")
        sys.exit(77)
    assert client.returncode == 0, "udp loopback run failed"
    assert "result=PASS" in client.stdout
    text = capture.read_text()
    assert text.startswith("WIRE_RTL_LOG_V1"), text
    assert "DECISION" in text and "STATE" in text, text
finally:
    server_out, _ = server.communicate(timeout=10)
print(server_out, end="")
assert server.returncode == 0, "serve-mock did not receive every frame"
print("host_udp_loopback PASS")
