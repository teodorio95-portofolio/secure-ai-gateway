#!/usr/bin/env bash
# Public-safe end-to-end checks. LIVE_PAUSE=1 temporarily affects all tailnet clients.
set -uo pipefail

exec python3 - <<'PY'
import base64
import concurrent.futures
import json
import os
from pathlib import Path
import re
import secrets
import select
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

started = time.time()
failed = False
tokens = {}
marker = secrets.token_hex(16)
reads = {"blocking_status", "check_domain"}
writes = {"pause_blocking", "resume_blocking"}
domain = {"domain": "ad.doubleclick.net"}


def report(name, passed):
    global failed
    print(f"{'PASS' if passed else 'FAIL'}  {name:<48}", flush=True)
    failed |= not passed


def check(name, test):
    try:
        passed = bool(test())
    except Exception:
        # Never publish exception text, URLs, response bodies or CLI diagnostics.
        passed = False
    report(name, passed)
    return passed


def kubectl(*args):
    return subprocess.check_output(
        ["kubectl", "-n", "ai-mcp", *args], stderr=subprocess.DEVNULL, timeout=15
    )


def dns_calls():
    logs = kubectl("logs", "deployment/dns-mcp", "--timestamps")
    return [line for line in logs.splitlines() if b'"tool"' in line and b'"decision"' in line]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def http(url, data=None, headers=None):
    request = urllib.request.Request(url, data, headers or {})
    for attempt in range(4):
        try:
            with urllib.request.build_opener(NoRedirect).open(request, timeout=10) as response:
                return response.status, response.read(), response.headers
        except urllib.error.HTTPError as error:
            with error:
                if error.code != 502 or attempt == 3:
                    return error.code, error.read(), error.headers
            time.sleep(0.25)


def issue(role):
    prefix = "MCP_TEST_" + role.upper() + "_CLIENT_"
    form = urllib.parse.urlencode({
        "grant_type": "client_credentials",
        "client_id": credentials[prefix + "ID"],
        "client_secret": credentials[prefix + "SECRET"],
    })
    status, body, _ = http(realm + "/protocol/openid-connect/token", form.encode(),
                           {"Content-Type": "application/x-www-form-urlencoded"})
    if status != 200:
        raise ValueError
    tokens[role] = json.loads(body)["access_token"]


def rpc(token, method, params, session=None):
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "MCP-Protocol-Version": "2025-06-18",
    }
    if token:
        headers["Authorization"] = "Bearer " + token
    if session:
        headers["Mcp-Session-Id"] = session
    message = {"jsonrpc": "2.0", "method": method, "params": params}
    if not method.startswith("notifications/"):
        message["id"] = 1
    status, body, response = http(mcp, json.dumps(message).encode(), headers)
    if response.get_content_type() == "text/event-stream":
        body = next(line[5:] for line in body.splitlines() if line.startswith(b"data:"))
    return status, body, response.get("Mcp-Session-Id")


def initialize(token):
    return rpc(token, "initialize", {
        "protocolVersion": "2025-06-18", "capabilities": {},
        "clientInfo": {"name": "mcp-oidc-test", "version": "1"},
    })


def request(role, method, params):
    token = tokens[role]
    status, body, session = initialize(token)
    if status != 200 or "result" not in json.loads(body):
        raise ValueError
    if rpc(token, "notifications/initialized", {}, session)[0] not in (200, 202, 204):
        raise ValueError
    status, body, _ = rpc(token, method, params, session)
    return status, json.loads(body)


def call(role, tool, args=None):
    params = {"name": tool}
    if args is not None:
        params["arguments"] = args
    return request(role, "tools/call", params)


def read(tool, args):
    status, reply = call("reader", tool, args)
    result = reply["result"]
    if status != 200 or result.get("isError"):
        raise ValueError
    return json.loads(result["content"][0]["text"])


def blocking_status():
    return read("blocking_status", {})


def active(state):
    return not state["enabled"] or state.get("disabledGroups") or state.get("autoEnableInSec")


def blocked():
    response = read("check_domain", domain)["responseType"]
    if response not in ("BLOCKED", "RESOLVED", "CACHED"):
        raise ValueError
    return response == "BLOCKED"


def denied(role, tool, args):
    status, reply = call(role, tool, args)
    return status == 400 and "unknown resource" in reply["error"]["message"].lower()


def invalid_pause(args):
    code, reply = call("operator", "pause_blocking", args)
    return code == 200 and reply["result"]["isError"] is True


def listed(role, expected):
    status, reply = request(role, "tools/list", {})
    return status == 200 and {tool["name"] for tool in reply["result"]["tools"]} == expected


def unchanged(before):
    return dns_calls() == before


def pause_test():
    if os.getenv("LIVE_PAUSE") != "1":
        print("SKIP  AC5 live pause (set LIVE_PAUSE=1 to enable)", flush=True)
        return
    if not check("AC5 no active pause", lambda: not active(blocking_status())):
        return
    if not check("AC5 ad blocked before pause", blocked):
        return
    deadline = time.monotonic() + 90

    def start_pause():
        status, reply = call("operator", "pause_blocking", {"minutes": 1})
        return status == 200 and not reply["result"].get("isError")

    if not check("AC5 operator pauses for one minute", start_pause):
        return
    try:
        def groups():
            state = blocking_status()
            return sorted(state["disabledGroups"]) == ["pro", "supplemental"]

        check("AC5 only pro and supplemental paused", groups)
        check("AC5 ad allowed during pause", lambda: not blocked())

        def second_pause():
            code, result = call("operator", "pause_blocking", {"minutes": 1})
            return code == 200 and result["result"]["isError"] is True

        check("AC5 second pause refused", second_pause)
        while time.monotonic() < deadline:
            if blocked() and not active(blocking_status()) and time.monotonic() <= deadline:
                report("AC5 ad blocked again within 90 seconds", True)
                return
            time.sleep(2)
        report("AC5 ad blocked again within 90 seconds", False)
    except Exception:
        report("AC5 ad blocked again within 90 seconds", False)
    finally:
        def cleanup():
            if not active(blocking_status()):
                return True
            code, result = call("operator", "resume_blocking", {})
            return code == 200 and not result["result"].get("isError") and not active(blocking_status())

        check("AC5 blocking enabled on exit", cleanup)


def audit():
    # Keep credentials and the malformed marker out of LogsQL and kubectl argv.
    forward = subprocess.Popen(
        ["kubectl", "-n", "logging", "port-forward", "--address", "127.0.0.1",
         "svc/victoria-logs", ":9428"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
    )
    try:
        if not select.select([forward.stdout], [], [], 10)[0]:
            raise TimeoutError
        port = re.search(rb"127\.0\.0\.1:(\d+)", forward.stdout.readline())[1].decode()
        query = urllib.parse.urlencode({"query": "namespace:ai-mcp", "start": str(started)})
        url = f"http://127.0.0.1:{port}/select/logsql/query"
        deadline = time.monotonic() + 15
        while True:
            status, body, _ = http(url, query.encode())
            if status != 200:
                raise ValueError
            records = [json.loads(line) for line in body.splitlines()]

            def logged(role, tool, decision):
                username = "service-account-" + credentials["MCP_TEST_" + role.upper() + "_CLIENT_ID"]
                return any(
                    row.get("audit.username") == username
                    and role in row.get("audit.roles", "")
                    and row.get("audit.tool") == tool
                    and row.get("audit.decision") == decision
                    and (decision == "allowed" or (
                        row.get("audit.reason") and row.get("audit.minutes") == "redacted"
                    ))
                    for row in records
                )

            allowed = logged("reader", "blocking_status", "allowed")
            refused = logged("operator", "pause_blocking", "refused")
            if (allowed and refused) or time.monotonic() >= deadline:
                break
            time.sleep(1)
        report("AC8 allowed audit record", allowed)
        report("AC8 refused audit record", refused)
        sensitive = [marker, *tokens.values()] + [
            value for key, value in credentials.items() if key.endswith(("_SECRET", "_PASSWORD"))
        ]
        jwt = re.search(rb"eyJ[\w-]+\.eyJ[\w-]+\.[\w-]+", body)
        report("AC8 no token, secret or malformed marker", bool(records) and not jwt and
               not any(value.encode() in body for value in sensitive))
    finally:
        forward.terminate()
        forward.wait(timeout=5)


def run():
    global credentials, realm, mcp
    credentials = dict(line.split("=", 1) for line in
                       (Path.home() / ".config/secure-ai-gateway/mcp-oidc.env").read_text().splitlines()
                       if line.startswith(("MCP_TEST_", "DEMO_")) and "=" in line)
    host = base64.b64decode(kubectl("get", "secret", "public-endpoint", "-o",
                                   "jsonpath={.data.host}")).decode().strip()
    realm = f"https://{host}:8444/realms/homelab"
    mcp = f"https://{host}:8445/mcp"
    issue("expired")
    expiry_check = time.monotonic() + 65
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        jobs = [pool.submit(issue, role) for role in ("reader", "operator", "norole", "noaud")]
        admin = {path: pool.submit(http, f"https://{host}:8444{path}")
                 for path in ("/admin/", "/realms/master")}
        for job in jobs:
            job.result()
        for path, job in admin.items():
            check("AC14 " + path + " returns 404", lambda: job.result()[0] == 404)

    header, payload, signature = tokens["operator"].split(".")
    claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
    claims["iss"] = "https://invalid.example/realms/homelab"
    changed = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    tokens["bad_signature"] = f"{header}.{payload}.{tokens['reader'].split('.')[2]}"
    tokens["bad_issuer"] = f"{header}.{changed}.{signature}"
    before = dns_calls()
    for name, token in (
        ("missing token", None), ("wrong audience", tokens["noaud"]),
        ("bad signature", tokens["bad_signature"]),
        ("wrong issuer (also bad signature)", tokens["bad_issuer"]),
    ):
        check("AC1 " + name + " returns 401", lambda: initialize(token)[0] == 401)
    check("AC1 no DNS calls", lambda: unchanged(before))
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        reader = pool.submit(listed, "reader", reads)
        norole = pool.submit(listed, "norole", set())
        check("AC3 reader sees only read tools", reader.result)
        check("AC7 no roles sees no tools", norole.result)
    tools = {"blocking_status": {}, "check_domain": domain,
             "pause_blocking": {"minutes": 1}, "resume_blocking": {}}
    before = dns_calls()
    for tool, args in tools.items():
        check("AC7 no roles denied " + tool, lambda: denied("norole", tool, args))
    check("AC7 no DNS calls", lambda: unchanged(before))

    state = blocking_status()
    before = dns_calls()
    for tool in sorted(writes):
        check("AC4 reader denied " + tool, lambda: denied("reader", tool, tools[tool]))
    check("AC4 no DNS calls", lambda: unchanged(before))
    check("AC4 blocking status unchanged", lambda: blocking_status() == state)

    before = dns_calls()
    for name, args in (
        ("missing arguments", None), ("missing minutes", {}), ("null", {"minutes": None}),
        ("true", {"minutes": True}), ("false", {"minutes": False}), ("string", {"minutes": "5"}),
        ("fraction", {"minutes": 1.5}), ("float", {"minutes": 5.0}), ("zero", {"minutes": 0}),
        ("negative", {"minutes": -1}), ("above limit", {"minutes": 16}),
        ("large integer", {"minutes": 10**30}), ("extra field", {"minutes": 1, "extra": marker}),
    ):
        check("AC6 refused " + name, lambda: invalid_pause(args))
    check("AC6 no DNS calls", lambda: unchanged(before))

    time.sleep(max(0, expiry_check - time.monotonic()))
    before = dns_calls()
    check("AC1 expired token returns 401", lambda: initialize(tokens["expired"])[0] == 401)
    check("AC1 expired token no DNS calls", lambda: unchanged(before))
    if failed and os.getenv("LIVE_PAUSE") == "1":
        print("SKIP  AC5 live pause after failed checks")
    else:
        pause_test()
    check("AC8 VictoriaLogs query", lambda: audit() is None)


def terminate(signum, frame):
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, terminate)
try:
    run()
except (Exception, KeyboardInterrupt):
    report("OIDC test setup or request failed", False)
sys.exit(int(failed))
PY
