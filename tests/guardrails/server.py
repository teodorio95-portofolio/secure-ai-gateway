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

    def chat(self, request):
        self.server.requests.append(request)
        text = output(json.dumps(request["messages"]), "pong")
        base = {"id": "stub", "created": 1, "model": request["model"]}
        if request.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for index in range(0, len(text), 3):
                delta = {"role": "assistant", "content": text[index : index + 3]}
                self.chunk(base, delta, None)
            self.chunk(base, {}, "stop")
            self.wfile.write(b"data: [DONE]\n\n")
            return
        message = {"role": "assistant", "content": text}
        response = {
            **base,
            "object": "chat.completion",
            "choices": [{"index": 0, "message": message, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 5, "completion_tokens": 5, "total_tokens": 10},
        }
        self.reply(json.dumps(response).encode())

    def chunk(self, base, delta, finish_reason):
        chunk = {
            **base,
            "object": "chat.completion.chunk",
            "choices": [{"index": 0, "delta": delta, "finish_reason": finish_reason}],
        }
        self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())


@contextmanager
def server():
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as http:
        http.url = f"http://127.0.0.1:{http.server_port}"
        http.requests = []
        http.spans = []
        http.calls = []
        thread = Thread(target=http.serve_forever, daemon=True)
        thread.start()
        try:
            yield http
        finally:
            http.shutdown()
            thread.join(timeout=2)
