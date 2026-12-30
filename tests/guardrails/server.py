"""Loopback provider, OTLP collector and stateless MCP server."""

import gzip
import json
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread

from opentelemetry.proto.collector.trace.v1.trace_service_pb2 import (
    ExportTraceServiceRequest,
)

# Synthetic outputs triggered by the corresponding markers in a request.
EMAIL = "out.marker@example.test"
IBAN = "RO49AAAA1B31007593840000"
KEY = "AKIA" + "1" * 16
MARKERS = {"LEAKMAIL": EMAIL, "LEAKIBAN": IBAN, "LEAKKEY": KEY}


def output(text, default):
    return next((value for marker, value in MARKERS.items() if marker in text), default)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.reply(b"", status=405)

    def log_message(self, *args):
        pass

    def reply(self, body, content_type="application/json", status=200):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.headers.get("Content-Encoding") == "gzip":
            body = gzip.decompress(body)
        if self.path == "/v1/traces":
            self.server.spans.append(str(ExportTraceServiceRequest.FromString(body)))
            self.reply(b"", "application/x-protobuf")
        elif self.path.rstrip("/") == "/mcp":
            self.mcp(json.loads(body))
        elif self.path == "/v1/responses":
            self.response_api(json.loads(body))
        elif self.path == "/v1/chat/completions":
            self.chat(json.loads(body))
        else:
            self.send_error(404)

    def mcp(self, request):
        method = request["method"]
        if "id" not in request:
            self.reply(b"", status=202)
            return
        response = {"jsonrpc": "2.0", "id": request["id"]}
        if method == "initialize":
            response["result"] = {
                "protocolVersion": request["params"]["protocolVersion"],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "stub", "version": "1"},
            }
        elif method == "tools/list":
            response["result"] = {
                "tools": [
                    {
                        "name": "echo",
                        "description": "Echo text",
                        "inputSchema": {
                            "type": "object",
                            "properties": {"text": {"type": "string"}},
                            "required": ["text"],
                        },
                    }
                ]
            }
        elif method == "tools/call" and request["params"]["name"] == "echo":
            args = request["params"]["arguments"]
            self.server.calls.append(args)
            text = output(args["text"], args["text"])
            response["result"] = {"content": [{"type": "text", "text": text}]}
            if text == "TOOL_ERROR":
                response["result"]["isError"] = True
        elif method == "ping":
            response["result"] = {}
        else:
            response["error"] = {"code": -32601, "message": "Method not found"}
        self.reply(json.dumps(response).encode())

    def stream(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

    def event(self, data):
        self.server.emitted.append(data)
        self.wfile.write(f"data: {json.dumps(data)}\n\n".encode())

    def response_api(self, request):
        self.server.requests.append(request)
        text = output(json.dumps(request["input"]), "pong")
        part = {"type": "output_text", "text": text, "annotations": []}
        item = {"type": "message", "id": "msg_stub", "role": "assistant",
                "status": "completed", "content": [part]}
        result = {"id": "resp_stub", "object": "response", "model": request["model"],
                  "created_at": 1, "status": "completed", "output": [item]}
        if not request.get("stream"):
            self.server.emitted.append(result)
            self.reply(json.dumps(result).encode())
            return
        self.stream()
        self.event({"type": "response.created", "sequence_number": 0,
                    "response": {**result, "status": "in_progress", "output": []}})
        for index in range(0, len(text), 3):
            self.event({"type": "response.output_text.delta", "sequence_number": index + 1,
                        "item_id": item["id"], "output_index": 0, "content_index": 0,
                        "delta": text[index : index + 3]})
        self.event({"type": "response.completed", "sequence_number": len(text) + 1,
                    "response": result})
        self.wfile.write(b"data: [DONE]\n\n")

    def chat(self, request):
        self.server.requests.append(request)
        text = output(json.dumps(request["messages"]), "pong")
        base = {"id": "stub", "created": 1, "model": request["model"]}
        tool = bool(request.get("tools"))
        finish = "tool_calls" if tool else "stop"
        if tool:
            text = json.dumps({"text": text})
            call = {"id": "call_stub", "type": "function",
                    "function": {"name": "echo", "arguments": text}}
        if request.get("stream"):
            self.stream()
            for index in range(0, len(text), 3):
                fragment = text[index : index + 3]
                delta = {"role": "assistant", "content": fragment}
                if tool:
                    entry = {"index": 0, "function": {"arguments": fragment}}
                    if not index:
                        entry.update(id=call["id"], type="function")
                        entry["function"]["name"] = "echo"
                    delta = {"role": "assistant", "tool_calls": [entry]}
                self.chunk(base, delta, None)
            self.chunk(base, {}, finish)
            self.wfile.write(b"data: [DONE]\n\n")
            return
        message = {"role": "assistant", "content": text}
        if tool:
            message.update(content=None, tool_calls=[call])
        response = {
            **base,
            "object": "chat.completion",
            "choices": [{"index": 0, "message": message, "finish_reason": finish}],
            "usage": {"prompt_tokens": 5, "completion_tokens": 5, "total_tokens": 10},
        }
        self.server.emitted.append(response)
        self.reply(json.dumps(response).encode())

    def chunk(self, base, delta, finish_reason):
        chunk = {
            **base,
            "object": "chat.completion.chunk",
            "choices": [{"index": 0, "delta": delta, "finish_reason": finish_reason}],
        }
        self.event(chunk)


@contextmanager
def server():
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as http:
        http.url = f"http://127.0.0.1:{http.server_port}"
        http.requests = []
        http.emitted = []
        http.spans = []
        http.calls = []
        thread = Thread(target=http.serve_forever, daemon=True)
        thread.start()
        try:
            yield http
        finally:
            http.shutdown()
            thread.join(timeout=2)
