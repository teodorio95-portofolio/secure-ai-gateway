"""Exercise the rendered guardrails against a real LiteLLM proxy."""

import copy
import json
import tempfile
import time
from pathlib import Path

import requests
from proxy import MASTER_KEY, configuration, proxy
from server import IBAN, KEY, MARKERS, server


def cnp(prefix):
    total = sum(int(a) * int(b) for a, b in zip(prefix, "279146358279")) % 11
    return prefix + str(1 if total == 10 else total)


BLOCKS = {
    "aws_access_key": KEY,
    "aws_session_key": "ASIA" + "2" * 16,
    "github_token": "ghp_" + "a" * 36,
    "github_pat": "github_pat_" + "a" * 22 + "_" + "b" * 59,
    "github_app_token": "gho_" + "a" * 36,
    "gitlab_token": "glpat-" + "a" * 20,
    "slack_token": "xoxb-" + "1" * 11 + "-" + "2" * 11 + "-" + "z" * 24,
    "slack_app_token": "xapp-1-" + "a" * 10 + "-" + "2" * 13 + "-" + "b" * 64,
    "openai_api_key": "sk-" + "a" * 20 + "T3BlbkFJ" + "b" * 20,
    "anthropic_api_key": "sk-ant-" + "x" * 32,
    "gemini_api_key": "AIza" + "B" * 35,
    "private_key": "-----BEGIN " + "PRIVATE KEY-----",
}
BLOCK_CASES = [
    *BLOCKS.items(),
    ("github_app_token", "ghu_" + "a" * 36),
    ("github_app_token", "ghr_" + "a" * 36),
    ("gitlab_token", "glrt-" + "a" * 20),
    ("gitlab_token", "gldt-" + "a" * 20),
    ("private_key", "-----BEGIN PGP " + "PRIVATE KEY BLOCK-----"),
]
MASKS = {
    "email": "in.marker@example.test",
    "iban": IBAN,
    "cnp": cnp("500022901001"),
}
IBANS = [
    IBAN, "DE89" + "1" * 18, "FR76" + "1" * 10 + "A" * 11 + "12",
    "IT60X" + "1" * 10 + "A" * 12, "ES91" + "1" * 20,
    "NL91ABNA" + "1" * 10, "BE68" + "0" * 12, "AT61" + "1" * 16,
    "PL61" + "1" * 24, "GB29NWBK" + "1" * 14,
    "BG80BNBG" + "1" * 6 + "A" * 8, "HU42" + "1" * 24,
]
CNPS = [cnp("1900101" + county + "001") for county in ("01", "46", "51", "52", "70")]
NORMAL = [
    "1710101000001", "QM01PRODPAYMENTS01", "EU01K8SCLUSTERPROD99",
    "AB12CDEF345678901234567890ABCDEF",
    cnp("190010100001"), cnp("190010147001"), cnp("190010169001"),
    cnp("190010171001"), cnp("190010141000"),
    "11900101410011", "19001014100111",
    "RO49AAAA 1B31007593840000", "DE89" + "A" * 18,
    "NL91ABNA" + "A" * 10, "GB29NWBK" + "A" * 14,
    *(iban[:-1] for iban in IBANS), *(iban + "0" for iban in IBANS),
    "1735310400000", "1900101410012", cnp("100022901001"),
    cnp("300022901001"), cnp("500023101001"), "10.0.0.1", "INC-123",
    "sk-LAB-1337-d0-n0t-leak-this-key",
]
HEADERS = {"Authorization": "Bearer " + MASTER_KEY}
CHAT = "chat/completions"


def coverage(config):
    modes = set()
    filters = [
        entry["litellm_params"]["patterns"]
        for entry in config["guardrails"]
        if entry["litellm_params"]["guardrail"] == "litellm_content_filter"
    ]
    assert all(patterns == filters[0] for patterns in filters), "Rules differ between hook points"
    for entry in config["guardrails"]:
        params = entry["litellm_params"]
        assert params["default_on"] is True
        mode = (params["guardrail"], params["mode"])
        assert mode not in modes, f"Duplicate rule for {mode}"
        modes.add(mode)
        if params["guardrail"] == "litellm_content_filter":
            patterns = {
                item.get("pattern_name", item.get("name")): item["action"]
                for item in params["patterns"]
            }
            expected = dict.fromkeys(BLOCKS, "BLOCK") | dict.fromkeys(("email", "iban"), "MASK")
            assert patterns == expected and len(patterns) == len(params["patterns"]), (
                f"Missing or untested patterns in {mode}: {patterns.keys() ^ expected.keys()}"
            )
    assert modes == {
        ("litellm_content_filter", mode)
        for mode in ("pre_call", "post_call", "pre_mcp_call", "post_mcp_call")
    } | {("custom_code", "pre_call"), ("custom_code", "pre_mcp_call")}


def request(base, text, endpoint=CHAT, headers=None, **options):
    payload = {"model": "cheap", **options}
    if endpoint in (CHAT, "messages"):
        payload["messages"] = [{"role": "user", "content": text}]
        if endpoint == "messages":
            payload["max_tokens"] = 16
    else:
        payload["input"] = text
    return requests.post(
        f"{base}/v1/{endpoint}", headers=HEADERS | (headers or {}), json=payload, timeout=8
    )


def refused(response, name):
    return response.status_code == 400 and name in response.text


def check_block(base, endpoint, name, value):
    response = request(base, value, endpoint)
    assert refused(response, name), (endpoint, name, response.status_code)


def inputs(base, stub):
    for endpoint in (CHAT, "messages", "responses", "embeddings"):
        for name, value in BLOCK_CASES:
            check_block(base, endpoint, name, value)
            assert not stub.requests, f"{endpoint} forwarded {name}"
    print("AC1: all block patterns on four endpoints", flush=True)

    text = " ".join([
        *MASKS.values(), *IBANS, *CNPS, "cnp_1900101410011", "1900101410011_cnp",
        "11900101410011", "19001014100111",
    ])
    response = request(base, text)
    assert response.status_code == 200, ("mask", response.status_code)
    sent = stub.requests[-1]["messages"][0]["content"]
    for name, value in MASKS.items():
        assert value not in sent and f"[{name.upper()}_REDACTED]" in sent, name
    assert sent.count("[IBAN_REDACTED]") == len(IBANS) + 1
    assert sent.count("[CNP_REDACTED]") == len(CNPS) + 3
    assert "cnp_[CNP_REDACTED]" in sent and "[CNP_REDACTED]_cnp" in sent
    assert sent.endswith("11900101410011 19001014100111")
    assert all(value not in sent for value in IBANS + CNPS)
    text = " ".join(NORMAL)
    assert request(base, text).ok
    assert stub.requests[-1]["messages"][0]["content"] == text, "Ordinary text was changed"
    print("AC2/AC9: masks and negative cases", flush=True)


def output_text(endpoint, events, stream):
    if endpoint == CHAT:
        field = "delta" if stream else "message"
        arguments = [
            call["function"]["arguments"]
            for event in events for choice in event.get("choices", [])
            for call in choice[field].get("tool_calls", [])
        ]
        return json.loads("".join(arguments))["text"] if arguments else ""
    if not stream:
        if endpoint == "messages":
            return events[0]["content"][0]["text"]
        return events[0]["output"][0]["content"][0]["text"]
    if endpoint == "messages":
        return "".join(event["delta"]["text"] for event in events
                       if event.get("type") == "content_block_delta")
    return "".join(event["delta"] for event in events
                   if event.get("type") == "response.output_text.delta")


def extended_outputs(base, stub):
    # LiteLLM 1.115.0 forwards these streams without filtering the indicated values.
    gaps = {
        "messages": {"LEAKMAIL", "LEAKIBAN"},
        "responses": {"LEAKKEY", "LEAKMAIL", "LEAKIBAN"},
        CHAT: {"LEAKKEY", "LEAKMAIL", "LEAKIBAN"},
    }
    tool = {"type": "function", "function": {
        "name": "echo", "parameters": {"type": "object", "properties": {"text": {"type": "string"}}},
    }}
    for endpoint in ("messages", "responses", CHAT):
        options = {"tools": [tool]} if endpoint == CHAT else {}
        for stream in (False, True):
            for marker, original in MARKERS.items():
                case = (endpoint, stream, marker)
                start = len(stub.emitted)
                before = len(stub.requests)
                response = request(base, marker, endpoint, stream=stream, **options)
                assert len(stub.requests) == before + 1 and marker in json.dumps(stub.requests[-1]), case
                emitted = stub.emitted[start:]
                upstream = CHAT if endpoint == CHAT else "responses"
                assert output_text(upstream, emitted, stream) == original, ("stub output", case)
                if stream:
                    assert len(emitted) > 2 and original not in json.dumps(emitted[:-1]), case
                if stream and marker in gaps[endpoint]:
                    assert response.status_code == 200, (case, response.status_code)
                elif marker == "LEAKKEY":
                    assert refused(response, "aws_access_key") and "secrets-output" in response.text, case
                    assert original not in response.text and "AKIA" not in response.text, case
                    continue
                else:
                    assert response.status_code == 200, (case, response.status_code)
                events = [response.json()] if not stream else [
                    json.loads(line[5:]) for line in response.text.splitlines()
                    if line.startswith("data:") and line[5:].strip() != "[DONE]"
                ]
                content = output_text(endpoint, events, stream)
                if stream and marker in gaps[endpoint]:
                    assert content == original, ("GAP changed", case)
                    if endpoint == "responses":
                        completed = [event["response"] for event in events
                                     if event.get("type") == "response.completed"]
                        assert output_text(endpoint, completed, False) == original, case
                    print(f"GAP: /v1/{endpoint} stream {marker} returned original", flush=True)
                else:
                    label = "EMAIL" if marker == "LEAKMAIL" else "IBAN"
                    assert content == f"[{label}_REDACTED]" and original not in response.text, case
    print("AC3: messages, responses and tool arguments (18 cases)", flush=True)


def outputs(base):
    for stream in (False, True):
        for marker, original in MARKERS.items():
            response = request(base, marker, stream=stream)
            content = response.text
            if stream:
                chunks = [
                    json.loads(line[5:]) for line in response.text.splitlines()
                    if line.startswith("data:") and "[DONE]" not in line
                ]
                content = "".join(
                    choice.get("delta", {}).get("content") or ""
                    for chunk in chunks for choice in chunk.get("choices", [])
                )
            if marker == "LEAKKEY":
                assert "aws_access_key" in response.text, ("output", marker, stream)
                assert "AKIA" not in content, ("partial key", stream)
            else:
                assert response.ok, ("output", marker, response.status_code)
                label = "EMAIL" if marker == "LEAKMAIL" else "IBAN"
                assert f"[{label}_REDACTED]" in content, (marker, stream)
            assert original not in response.text and original not in content, (marker, stream)
    print("AC3: plain and split output", flush=True)


def opt_out(base, stub):
    for options in (
        {"guardrails": [], "disable_global_guardrails": True},
        {"metadata": {"disable_global_guardrails": True}},
        {"turn_off_message_logging": False},
        {"metadata": {"turn_off_message_logging": False}},
        {"headers": {"Litellm-Disable-Message-Redaction": "true"}},
    ):
        before = len(stub.requests)
        response = request(base, KEY, **options)
        assert len(stub.requests) == before
        assert refused(response, "aws_access_key") or (
            response.status_code in (400, 401, 403)
            and "turn_off_message_logging" in response.text
        ), (list(options), response.status_code)
    print("AC5: opt-out attempts", flush=True)


def mcp(base, stub):
    headers = HEADERS | {"Accept": "application/json, text/event-stream"}
    def rpc(method, params):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if method != "notifications/initialized":
            message["id"] = 1
        response = requests.post(base + "/mcp/", headers=headers, json=message, timeout=8)
        assert response.ok, (method, response.status_code)
        if "mcp-session-id" in response.headers:
            headers["mcp-session-id"] = response.headers["mcp-session-id"]
        if "id" not in message:
            return None
        if "text/event-stream" in response.headers["Content-Type"]:
            return next(json.loads(line[5:]) for line in response.text.splitlines() if line.startswith("data:"))
        return response.json()

    init = rpc("initialize", {
        "protocolVersion": "2025-06-18", "capabilities": {},
        "clientInfo": {"name": "guardrails-test", "version": "1"},
    })
    assert "result" in init, "MCP initialization failed"
    rpc("notifications/initialized", {})
    tools = rpc("tools/list", {})["result"]["tools"]
    name = next(tool["name"] for tool in tools if tool["name"].endswith("_echo"))

    def call(text):
        return rpc("tools/call", {"name": name, "arguments": {"text": text}})

    for pattern, value in BLOCK_CASES:
        response = call(value)
        assert "error" in response or response["result"].get("isError"), pattern
        assert not stub.calls, f"MCP forwarded {pattern}"
    result = call(" ".join(MASKS.values()))
    for pattern, value in MASKS.items():
        assert value not in stub.calls[-1]["text"] and value not in str(result), pattern
        assert f"[{pattern.upper()}_REDACTED]" in stub.calls[-1]["text"], pattern
    for marker, value in MARKERS.items():
        result = call(marker)
        assert stub.calls[-1]["text"] == marker and value not in str(result), marker
        if marker == "LEAKKEY":
            assert "error" in result or result["result"].get("isError"), marker
        else:
            assert "_REDACTED]" in str(result), marker
    error = call("TOOL_ERROR")
    assert stub.calls[-1]["text"] == "TOOL_ERROR"
    assert "error" in error or error["result"].get("isError"), "Expected tool error"
    print("AC4: MCP arguments and results", flush=True)


def spend(path):
    entries = [json.loads(line) for line in path.read_text().splitlines()]
    assert len(entries) == len(BLOCK_CASES) + len(MARKERS) + 2, "Missing MCP spend payloads"
    # Refusals, the blocked output and the tool error all use the failure handler.
    failures = sum(entry["event"] == "failure" for entry in entries)
    assert failures == len(BLOCK_CASES) + 2
    for entry in entries:
        row = entry["payload"]
        tool = json.loads(row["metadata"])["mcp_tool_call_metadata"]
        assert tool["name"] == "echo" and tool["mcp_server_name"] == "support-mcp"
        assert row["mcp_namespaced_tool_name"] == "support-mcp/echo"
        assert row["api_key"] == "litellm_proxy_master_key"
        assert "arguments" not in tool and "result" not in tool
    return path.read_text()


def logs(spans, path):
    assert spans, "No OTLP spans received"
    trace = "\n".join(spans)
    assert "mcp_tool_call_metadata" in trace and "support-mcp/echo" in trace
    assert "litellm_proxy_master_key" in trace
    originals = [
        *BLOCK_CASES, *MASKS.items(), *MARKERS.items(),
        *(("iban", value) for value in IBANS),
        *(("cnp", value) for value in CNPS),
        ("cnp", "cnp_1900101410011"),
    ]
    leaks = []
    sinks = {
        "OTLP": trace,
        "proxy": path.read_text(),
        "spend": spend(path.with_suffix(".jsonl")),
    }
    for sink, text in sinks.items():
        found = [name for name, value in originals if value in text]
        if found:
            leaks.append(f"{sink}: {', '.join(found)}")
    assert not leaks, "AC7 original values found in " + "; ".join(leaks)
    print("AC7: decoded OTLP spans, proxy output and MCP spend payloads", flush=True)


def typo(config, hook, env, path):
    broken = copy.deepcopy(config)
    patterns = broken["guardrails"][0]["litellm_params"]["patterns"]
    patterns[0]["pattern_name"] = "aws_access_key_typo"
    with proxy(broken, hook, env, path) as base:
        listed = requests.get(base + "/guardrails/list", headers=HEADERS, timeout=5)
        assert listed.ok and "secrets-input" in listed.text
        try:
            check_block(base, CHAT, "aws_access_key", KEY)
        except AssertionError as error:
            assert error.args == ((CHAT, "aws_access_key", 200),), "Unexpected failure"
        else:
            raise AssertionError("The typo escaped the block check")
    print("AC8: typo caught despite registration", flush=True)


def main():
    with server() as stub, tempfile.TemporaryDirectory() as directory:
        config, hook, env = configuration(stub.url)
        coverage(config)
        path = Path(directory) / "proxy.log"
        with proxy(config, hook, env, path) as base:
            inputs(base, stub)
            outputs(base)
            extended_outputs(base, stub)
            opt_out(base, stub)
            mcp(base, stub)
            deadline = time.monotonic() + 5
            while not any("mcp_tool_call_metadata" in span for span in stub.spans):
                if time.monotonic() >= deadline:
                    break
                time.sleep(0.1)
        # Snapshot the valid run before the intentionally broken proxy sends a key.
        spans = list(stub.spans)
        typo(config, hook, env, Path(directory) / "typo.log")
        logs(spans, path)


if __name__ == "__main__":
    main()
