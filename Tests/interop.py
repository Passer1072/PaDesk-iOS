"""Loopback-only PaCore integration, usable with a Swift client compiled in WSL.

Run in a disposable scratch directory. The optional client command follows '--'.
No real credentials, production configuration, account or WebRTC session is used.
"""
from __future__ import annotations

import argparse
import base64
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import tempfile
import threading
import time


def check() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--server", required=True, type=Path)
    parser.add_argument("--v1", action="store_true", help="Only exercise the older v1 subset")
    parser.add_argument("client", nargs=argparse.REMAINDER)
    opts = parser.parse_args()
    command = opts.client[1:] if opts.client[:1] == ["--"] else opts.client
    assert command, "Pass a local test executable after --"
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as candidate:
        candidate.bind(("127.0.0.1", 0))
        port = candidate.getsockname()[1]
    with tempfile.TemporaryDirectory(prefix="fixture-", dir=Path.cwd()) as scratch, contextlib.ExitStack() as stack:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("PACORE_", "RUST_LOG"))}
        code = secrets.token_hex(32)
        env.update(PACORE_LISTEN=f"127.0.0.1:{port}", PACORE_DATA_DIR=scratch, PACORE_BOOTSTRAP_CODE=code)
        server = subprocess.Popen([str(opts.server.resolve(strict=True))], env=env, cwd=scratch,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def stop(child: subprocess.Popen) -> None:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=10)
        stack.callback(stop, server)
        for _ in range(150):
            assert server.poll() is None, "Fixture could not start"
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                    break
            except OSError:
                time.sleep(0.1)
        else:
            raise RuntimeError("Local readiness timed out")
        client = subprocess.Popen([*command, "--integration", *([] if opts.v1 else ["--v11"])],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        stack.callback(stop, client)
        timeout = threading.Timer(180, stop, [client])
        timeout.start()
        stack.callback(timeout.cancel)
        client.stdin.write((code + "\n").encode())
        client.stdin.flush()
        done = False
        calls = 0
        for line in client.stdout:
            if line.strip() == b"OK integration":
                done = True
                break
            assert server.poll() is None
            query = json.loads(line)
            method = query["method"]
            path = query["path"]
            assert method in {"GET", "POST", "PUT", "DELETE"}
            assert re.fullmatch(r"/[a-zA-Z0-9_\-/=?&]+", path)
            headers = {}
            if query.get("token"):
                headers["Authorization"] = "Bearer " + query["token"]
            payload = base64.b64decode(query["body"], validate=True) if query.get("body") else None
            if "/chunks/" in path:
                if method == "PUT":
                    assert hashlib.sha256(payload).hexdigest() == query["sha"]
                    headers.update({"X-Chunk-SHA256": query["sha"], "Content-Type": "application/octet-stream"})
            elif payload:
                headers["Content-Type"] = "application/json"
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
            try:
                connection.request(method, "/v1" + path, payload, headers)
                response = connection.getresponse()
                data = response.read()
                reply = {"status": response.status, "sha": response.getheader("X-Chunk-SHA256", ""),
                         "body": base64.b64encode(data).decode("ascii")}
                calls += 1
                client.stdin.write(json.dumps(reply).encode() + b"\n")
                client.stdin.flush()
            finally:
                connection.close()
        assert done and client.wait(timeout=10) == 0, f"Fixture failed after {calls} calls"
        print(f"PASS Swift + PaCore loopback ({calls} API calls), retry after lost ack, auth and authorization")
        if not opts.v1:
            print("PASS files-direct-v1 with in-memory channels and real PaCore grants, interruption, tamper and revocation")


if __name__ == "__main__":
    check()
