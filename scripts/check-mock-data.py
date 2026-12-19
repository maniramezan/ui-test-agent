"""Exercise HAR import and endpoint authoring against disposable bundles."""

import json
import socket
import subprocess
import time
import urllib.request
import tempfile
from pathlib import Path


def run(*args, payload=None):
    result = subprocess.run(["moq-author", *args], check=True, text=True, stdout=subprocess.PIPE,
                            input=json.dumps(payload) if payload else None)
    return json.loads(result.stdout)


def served_body(bundle):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    server = subprocess.Popen(["moqserver", "serve", "--project", bundle, "--port", str(port)],
                              stdout=subprocess.DEVNULL)
    try:
        for _ in range(50):
            if server.poll() is not None:
                raise RuntimeError("moqserver stopped before serving the bundle")
            try:
                with opener.open(f"http://127.0.0.1:{port}/items", timeout=2) as response:
                    return json.load(response)
            except urllib.error.HTTPError:
                raise
            except urllib.error.URLError:
                time.sleep(0.1)
        raise RuntimeError("moqserver never became ready")
    finally:
        server.terminate()
        try:
            server.wait(timeout=5)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait()


def check(root, recorded):
    bundle = root / ("recorded.moqproj" if recorded else "authored.moqproj")
    run("project", "create", "--path", bundle, "--name", "ExampleApp")
    project = ["--project", bundle]
    body = {"items": ["example"]}
    if recorded:
        har = root / "example.har"
        entry = {
            "startedDateTime": "2026-01-01T00:00:00Z", "time": 1,
            "request": {"method": "GET", "url": "https://api.example.test/items", "headers": [],
                        "queryString": [], "cookies": [], "httpVersion": "HTTP/1.1", "headersSize": -1, "bodySize": 0},
            "response": {"status": 200, "statusText": "OK", "headers": [], "cookies": [], "redirectURL": "",
                         "httpVersion": "HTTP/1.1", "headersSize": -1, "bodySize": -1,
                         "content": {"mimeType": "application/json", "text": json.dumps(body), "size": len(json.dumps(body))}},
            "cache": {}, "timings": {"send": 0, "wait": 1, "receive": 0},
        }
        har.write_text(json.dumps({"log": {"version": "1.2", "creator": {"name": "ExampleApp", "version": "1"},
                                           "entries": [entry]}}))
        run("import", "har", *project, "--har-path", har, "--infer-header-rules")
    else:
        run("endpoint", "upsert", *project, "--json", "-",
            payload={"id": "get-items", "method": "GET", "path": "/items"})
        run("variant", "upsert", *project, "--json", "-",
            payload={"endpoint_id": "get-items", "name": "success", "status": 200, "default": True, "body": body})
    run("project", "validate", *project, "--strict")
    endpoint, = run("endpoint", "list", *project)["endpoints"]
    detail = run("endpoint", "get", *project, "--id", endpoint["id"])
    variant, = detail["variants"]
    if (endpoint["method"], endpoint["path"], variant["status"], served_body(bundle)) != ("GET", "/items", 200, body):
        raise ValueError(detail)
    print(f"{bundle.name} passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        for recorded in (False, True):
            check(Path(directory), recorded)
