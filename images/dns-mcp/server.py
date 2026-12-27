"""Stateless DNS tools for the authenticated MCP gateway."""

import asyncio
import json
import os
import re
from contextvars import ContextVar

import httpx2
import uvicorn
from mcp import types
from mcp.server.lowlevel import Server
from mcp.server.streamable_http_manager import StreamableHTTPSessionManager
from starlette.applications import Starlette
from starlette.routing import Route

BLOCKY_URL = os.getenv("BLOCKY_URL", "http://blocky-admin.dns-adblock.svc.cluster.local:4000")
GROUPS = "pro,supplemental"
LABEL = re.compile(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?")
write_lock = asyncio.Lock()
audit = ContextVar("audit")


def tool(name, description, properties):
    return types.Tool(
        name=name,
        description=description,
        input_schema={
            "type": "object",
            "properties": properties,
            "required": list(properties),
            "additionalProperties": False,
        },
    )


TOOLS = {
    item.name: item
    for item in [
        tool("blocking_status", "Show Blocky's blocking status.", {}),
        tool("check_domain", "Check an ASCII domain using an A query.", {"domain": {"type": "string"}}),
        tool("pause_blocking", "Pause pro and supplemental ad blocking.", {
            "minutes": {"type": "integer", "minimum": 1, "maximum": 15}
        }),
        tool("resume_blocking", "Enable blocking immediately.", {}),
    ]
}


def valid_domain(value):
    if not isinstance(value, str) or len(value) > 253:
        return False
    labels = value.split(".")
    return len(labels) >= 2 and not labels[-1].isdigit() and all(
        LABEL.fullmatch(label) for label in labels
    )


def result(value, error=False):
    return types.CallToolResult(
        content=[types.TextContent(type="text", text=json.dumps(value))], is_error=error
    )


async def status(client):
    data = (await client.get("/api/blocking/status")).raise_for_status().json()
    if not isinstance(data, dict) or type(data.get("enabled")) is not bool:
        raise ValueError("Invalid status")
    return data


async def call_tool(ctx, params):
    name = params.name
    args = params.arguments
    record = audit.get()
    if name not in TOOLS:
        return result("Unknown tool", True)
    if args is None and "arguments" not in params.model_fields_set:
        args = {}
    if args is None or args.keys() != TOOLS[name].input_schema["properties"].keys():
        return result("Invalid arguments", True)
    if name == "check_domain" and not valid_domain(args["domain"]):
        return result("Invalid domain", True)
    # JSON Schema accepts 1.0 as an integer. Require the original JSON integer type.
    if name == "pause_blocking":
        minutes = args["minutes"]
        if type(minutes) is not int or not 1 <= minutes <= 15:
            return result("Expected an integer from 1 to 15", True)

    record.pop("arguments")
    record["decision"] = "error"
    try:
        async with httpx2.AsyncClient(base_url=BLOCKY_URL, timeout=5, trust_env=False) as client:
            if name == "blocking_status":
                data = await status(client)
            elif name == "check_domain":
                response = await client.post("/api/query", json={"query": args["domain"], "type": "A"})
                data = response.raise_for_status().json()
            else:
                async with write_lock:
                    if name == "pause_blocking":
                        current = await status(client)
                        if not current["enabled"] or current.get("disabledGroups") or current.get("autoEnableInSec"):
                            record["decision"] = "refused"
                            return result("Blocking is already paused", True)
                        response = await client.get("/api/blocking/disable", params={
                            "duration": f"{minutes}m", "groups": GROUPS
                        })
                    else:
                        response = await client.get("/api/blocking/enable")
                    response.raise_for_status()
                    data = {"success": True}
    except (httpx2.HTTPError, ValueError):
        return result("Blocky request failed", True)
    record["decision"] = "allowed"
    return result(data)


async def list_tools(ctx, params):
    return types.ListToolsResult(tools=list(TOOLS.values()))


server = Server("dns-mcp", on_list_tools=list_tools, on_call_tool=call_tool)
manager = StreamableHTTPSessionManager(app=server, stateless=True, json_response=True)


class Endpoint:
    async def __call__(self, scope, receive, send):
        # Audit even calls rejected by the SDK before dispatch (e.g. non-object arguments).
        body = bytearray()
        record = None

        async def audited_receive():
            nonlocal record
            event = await receive()
            if event["type"] != "http.request":
                return event
            body.extend(event.get("body", b""))
            if event.get("more_body"):
                return event
            try:
                message = json.loads(body)
            except ValueError:
                message = None
            if isinstance(message, dict) and message.get("method") == "tools/call":
                params = message.get("params")
                name = params.get("name") if isinstance(params, dict) else None
                record = {
                    "tool": name if isinstance(name, str) and name in TOOLS else "unknown",
                    "decision": "refused",
                    "arguments": "redacted",
                }
                audit.get().update(record)
            return event

        token = audit.set({})
        try:
            await manager.handle_request(scope, audited_receive, send)
        finally:
            record = audit.get()
            audit.reset(token)
            if record:
                print(json.dumps(record))


app = Starlette(routes=[Route("/mcp", Endpoint(), methods=["POST", "GET", "DELETE"])], lifespan=lambda app: manager.run())

if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=int(os.getenv("PORT", "8080")), access_log=False)
