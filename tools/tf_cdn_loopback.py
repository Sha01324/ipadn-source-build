#!/usr/bin/env python3
"""Loopback-only CDN fixture; run --help or self-test (stdlib, no Apple services)."""
import argparse
from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import threading
from urllib.request import ProxyHandler, Request, build_opener
from urllib.error import HTTPError

FOREIGN = "tf_cdn_foreign_fixture=local-only"
RESPONSE = "tf_cdn_response_fixture=local-response"
PATHS = ["/isolated", "/retry-same", "/retry-same", "/retry-rotate",
         "/rotated", "/legacy", "/isolated-after-legacy"]
STATUSES = [200, 503, 200, 503, 200, 200, 200]


@contextmanager
def fixture(output):
    output.mkdir(parents=True, exist_ok=True)
    rows = []
    lock = threading.Lock()
    counts = {}
    with (output / "requests.jsonl").open("w", buffering=1) as log:
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                raw_cookie = self.headers.get("Cookie", "")
                with lock:
                    counts[self.path] = counts.get(self.path, 0) + 1
                    status = 404 if self.path not in PATHS else 200
                    if self.path in ("/retry-same", "/retry-rotate") and counts[self.path] == 1:
                        status = 503
                    # Only synthetic fixture cookies enter diagnostics, never other values.
                    cookies = [c.strip() for c in raw_cookie.split(";") if c.strip()]
                    row = {"path": self.path, "status": status,
                           "cookie": "; ".join(c for c in cookies if c in (FOREIGN, RESPONSE)),
                           "cookie_present": bool(raw_cookie),
                           "other_cookie_present": any(c not in (FOREIGN, RESPONSE) for c in cookies)}
                    rows.append(row)
                    log.write(json.dumps(row) + "\n")
                payload = json.dumps({"cookie": raw_cookie}).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Set-Cookie", RESPONSE + "; Path=/")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, *args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads = True
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        url = f"http://127.0.0.1:{server.server_port}"
        (output / "fixture.json").write_text(json.dumps({"base_url": url, "pid": os.getpid(),
                                                        "bind": server.server_address}, indent=2) + "\n")
        print("CDN fixture listening:", url, flush=True)
        try:
            yield url, rows
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)
            (output / "closed.json").write_text(json.dumps({"closed": not thread.is_alive()}) + "\n")


def verify(rows):
    assert [r["path"] for r in rows] == PATHS, rows
    assert [r["status"] for r in rows] == STATUSES, rows
    assert all(not r["cookie_present"] for i, r in enumerate(rows) if i != 5), rows
    assert FOREIGN in rows[5]["cookie"], rows


def patch_xctestrun(products, url, output):
    # Keep the copy alongside the original: __TESTROOT__ paths are relative here.
    destination = products / "TFCDN-loopback.xctestrun"
    sources = [p for p in products.glob("*.xctestrun") if p != destination]
    if len(sources) != 1:
        raise RuntimeError(f"Expected one built xctestrun in {products}, got {sources}")
    source = sources[0]
    data = plistlib.loads(source.read_bytes())
    if "TestConfigurations" in data:
        targets = [t for c in data["TestConfigurations"] for t in c["TestTargets"]
                   if t.get("BlueprintName") == "iPadnTests"]
    else:
        targets = [t for name, t in data.items() if name == "iPadnTests"]
    if len(targets) != 1:
        raise RuntimeError(f"Expected one iPadnTests target, got {len(targets)}")
    target = targets[0]
    for key in ("EnvironmentVariables", "TestHostEnvironmentVariables"):
        target.setdefault(key, {})["TF_CDN_LOOPBACK_BASE_URL"] = url
    destination.write_bytes(plistlib.dumps(data))
    (output / "xctestrun-injection.json").write_text(json.dumps({
        "source": str(source), "copy": str(destination), "target": "iPadnTests",
        "keys": ["EnvironmentVariables", "TestHostEnvironmentVariables"],
        "source_sha256": hashlib.sha256(source.read_bytes()).hexdigest(),
        "copy_sha256": hashlib.sha256(destination.read_bytes()).hexdigest()
    }, indent=2) + "\n")
    return destination


def self_test(url, rows):
    # No proxy, cookie jar or external request: explicitly exercise the seven HTTP responses.
    client = build_opener(ProxyHandler({}))
    for path, status in zip(PATHS, STATUSES):
        request = Request(url + path, headers={"Cookie": FOREIGN} if path == "/legacy" else {})
        try:
            response = client.open(request, timeout=5)
        except HTTPError as error:
            response = error
        with response:
            assert response.code == status, (path, response.code)
            assert response.headers["Set-Cookie"] == RESPONSE + "; Path=/"
            assert json.load(response)["cookie"] == (FOREIGN if path == "/legacy" else "")
    verify(rows)


def run_command(command):
    child = subprocess.Popen(command, start_new_session=True)

    def terminate(signum, frame):
        raise SystemExit(128 + signum)

    previous = {s: signal.signal(s, terminate) for s in (signal.SIGTERM, signal.SIGINT)}
    try:
        return child.wait()
    finally:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGTERM)
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait()
        for sig, handler in previous.items():
            signal.signal(sig, handler)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("self-test", "run"))
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument("--products", type=Path)
    # Separate the child command explicitly so fixture options remain normal options.
    import sys
    arguments = sys.argv[1:]
    split = arguments.index("--") if "--" in arguments else len(arguments)
    args = parser.parse_args(arguments[:split])
    command = arguments[split + 1:]
    result = {"mode": args.mode, "verified": False}
    try:
        with fixture(args.output_dir) as (url, rows):
            if args.mode == "self-test":
                self_test(url, rows)
                code = 0
            else:
                if not args.products or command.count("{tf-cdn-xctestrun}") != 1:
                    raise ValueError("run requires --products and one {tf-cdn-xctestrun} command argument")
                xctestrun = patch_xctestrun(args.products, url, args.output_dir)
                command = [str(xctestrun) if c == "{tf-cdn-xctestrun}" else c for c in command]
                code = run_command(command)
                result["command_exit_code"] = code
                verify(rows)
            result["requests"] = len(rows)
            if code:
                raise SystemExit(code)
            result["verified"] = True
        print("PASS: seven loopback requests, 503 same/rotated retry paths, synthetic cookie controls", flush=True)
    except BaseException as error:
        result["error"] = str(error)
        raise
    finally:
        args.output_dir.mkdir(parents=True, exist_ok=True)
        (args.output_dir / "verification.json").write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
