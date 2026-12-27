import asyncio
import json

import httpx2
import pytest

import server

pytestmark = pytest.mark.anyio


class Blocky:
    def __init__(self):
        self.calls = []
        self.now = self.until = 0
        self.groups = []
        self.fail = False

    async def handle(self, request):
        path = request.url.path
        self.calls.append(path)
        await asyncio.sleep(0)
        if self.now >= self.until:
            self.groups = []
        if path == "/api/blocking/status":
            return httpx2.Response(200, json={"enabled": not self.groups, "disabledGroups": self.groups})
        if path == "/api/blocking/disable":
            assert request.method == "GET"
            params = request.url.params
            assert set(params) == {"duration", "groups"}
            assert params["groups"] == "pro,supplemental"
            self.groups = params["groups"].split(",")
            self.until = self.now + int(params["duration"].removesuffix("m")) * 60
            if self.fail:
                raise httpx2.ReadTimeout("timeout")
        elif path == "/api/blocking/enable":
            self.groups = []
        else:
            assert path == "/api/query" and request.method == "POST"
            assert json.loads(request.content) == {"query": "ads.example.org", "type": "A"}
            return httpx2.Response(200, json={"responseType": "RESOLVED" if self.groups else "BLOCKED"})
        return httpx2.Response(200)


@pytest.fixture
def anyio_backend():
    return "asyncio"


@pytest.fixture
async def rpc(monkeypatch, capsys):
    fake = Blocky()
    client = httpx2.AsyncClient
    monkeypatch.setattr(httpx2, "AsyncClient", lambda **kw: client(
        transport=httpx2.MockTransport(fake.handle), **kw
    ))
    manager = server.StreamableHTTPSessionManager(app=server.server, stateless=True, json_response=True)
    monkeypatch.setattr(server, "manager", manager)
    async with manager.run(), client(
        transport=httpx2.ASGITransport(app=server.app),
        base_url="http://localhost",
        headers={"Accept": "application/json, text/event-stream", "MCP-Protocol-Version": "2025-06-18"},
    ) as mcp:
        async def send(name, args=None, method="tools/call"):
            params = {"name": name}
            if args is not None:
                params["arguments"] = args
            response = await mcp.post("/mcp", json={
                "jsonrpc": "2.0", "id": 1, "method": method, "params": params if name else {}
            })
            assert "mcp-session-id" not in response.headers
            assert response.status_code == 200, response.text
            return response.json()

        yield fake, send, capsys


def value(reply):
    result = reply["result"]
    assert not result.get("isError")
    return json.loads(result["content"][0]["text"])


@pytest.mark.parametrize("args", [
    None, {}, {"minutes": None}, {"minutes": True}, {"minutes": False},
    {"minutes": "1"}, {"minutes": 1.0}, {"minutes": 1.5}, {"minutes": 0},
    {"minutes": 16}, {"minutes": 1, "groups": "secret"}, ["secret"],
])
async def test_invalid_pause(rpc, args):
    fake, send, logs = rpc
    reply = await send("pause_blocking", args)
    assert "error" in reply or reply["result"]["isError"]
    assert not fake.calls
    assert json.loads(logs.readouterr().out) == {
        "tool": "pause_blocking", "decision": "refused", "arguments": "redacted"
    }


@pytest.mark.parametrize("domain", [
    "", "localhost", "127.0.0.1", "a..org", "-a.org", "a-.org", "a.org.",
    "a.org\n", "a.org:80", "https://a.org", "a_1.org", "é.org", "a"*64+".org",
    "a."*126+"org", True, None,
])
async def test_domain(rpc, domain):
    fake, send, logs = rpc
    assert (await send("check_domain", {"domain": domain}))["result"]["isError"]
    assert not fake.calls


async def test_expiry(rpc):
    fake, send, logs = rpc
    value(await send("pause_blocking", {"minutes": 1}))
    assert value(await send("blocking_status"))["disabledGroups"] == ["pro", "supplemental"]
    assert (await send("pause_blocking", {"minutes": 15}))["result"]["isError"]
    assert value(await send("check_domain", {"domain": "ads.example.org"}))["responseType"] == "RESOLVED"
    fake.now = 60
    assert value(await send("check_domain", {"domain": "ads.example.org"}))["responseType"] == "BLOCKED"
    assert fake.calls.count("/api/blocking/disable") == 1
    assert [json.loads(line)["decision"] for line in logs.readouterr().out.splitlines()] == [
        "allowed", "allowed", "refused", "allowed", "allowed"
    ]


async def test_concurrent_pause_and_resume(rpc):
    fake, send, logs = rpc
    replies = await asyncio.gather(*(send("pause_blocking", {"minutes": 15}) for _ in range(2)))
    assert sum(bool(reply["result"].get("isError")) for reply in replies) == 1
    assert fake.until == 900
    value(await send("resume_blocking"))
    assert value(await send("blocking_status"))["enabled"]


async def test_no_retry(rpc):
    fake, send, logs = rpc
    fake.fail = True
    assert (await send("pause_blocking", {"minutes": 1}))["result"]["isError"]
    assert fake.calls == ["/api/blocking/status", "/api/blocking/disable"]


async def test_gateway_denial_boundary(rpc):
    # Model the reader allowlist at the gateway boundary using the advertised tools.
    fake, send, logs = rpc
    tools = (await send(None, method="tools/list"))["result"]["tools"]
    names = {tool["name"] for tool in tools}
    assert names == {"blocking_status", "check_domain", "pause_blocking", "resume_blocking"}
    reader_tools = names & {"blocking_status", "check_domain"}

    async def reader_call(name, args):
        if name not in reader_tools:
            return {"error": "forbidden"}
        return await send(name, args)

    assert "error" in await reader_call("pause_blocking", {"minutes": 1})
    assert "error" in await reader_call("resume_blocking", {})
    assert not fake.calls
    assert not logs.readouterr().out
    assert value(await reader_call("blocking_status", {}))["enabled"]
