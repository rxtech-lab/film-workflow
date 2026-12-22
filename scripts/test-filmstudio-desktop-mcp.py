#!/usr/bin/env python3
"""Verify CLI stdio forwarding without touching any real desktop films or credentials."""
import json
import os
import subprocess
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer

session = str(uuid.uuid4())
events = []


class Desktop(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        packet = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/redirect":
            events.append("unexpected redirect")
            self.send_error(401)
            return
        if self.headers.get("Authorization") == "Bearer redirect":
            self.send_response(307)
            self.send_header("Location", "/redirect")
            self.end_headers()
            return
        if self.headers.get("Authorization") != "Bearer fixture":
            self.send_error(401)
            return
        assert self.path == "/mcp"
        method = packet["method"]
        events.append(method)
        self.send_response(200)
        if method == "initialize":
            assert not self.headers.get("Mcp-Session-Id")
            self.send_header("Mcp-Session-Id", session)
            result = {"serverInfo": {"name": "film-workflow"}}
        else:
            assert self.headers["Mcp-Session-Id"] == session
            if method == "tools/list":
                result = {"tools": [{"name": "film_select"}]}
            else:
                assert packet["params"]["name"] == "film_select"
                result = {"content": [{"type": "text", "text": packet["params"]["arguments"]["film"]}]}
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"jsonrpc": "2.0", "id": packet["id"], "result": result}).encode())

    def do_DELETE(self):
        assert self.headers.get("Authorization") == "Bearer fixture"
        assert self.headers.get("Mcp-Session-Id") == session
        events.append("DELETE")
        self.send_response(204)
        self.end_headers()


with HTTPServer(("127.0.0.1", 0), Desktop) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    command = [sys.argv[1], "mcp", "--desktop", "--port", str(server.server_port)]
    requests = [{"id": "init", "method": "initialize"}, {"method": "notifications/initialized"},
                {"id": 2, "method": "tools/list"},
                {"id": 3, "method": "tools/call", "params": {"name": "film_select", "arguments": {"film": "Cut"}}}]

    def run(token, packets):
        data = "".join(json.dumps(dict(packet, jsonrpc="2.0")) + "\n" for packet in packets)
        proc = subprocess.run(command, env=dict(os.environ, FILMSTUDIO_MCP_TOKEN=token),
                              text=True, input=data, capture_output=True, timeout=60, check=True)
        return [json.loads(line) for line in proc.stdout.splitlines()]

    assert run("", requests[:1])[0]["error"]["code"] == -32010
    assert run("redirect", requests[:1])[0]["error"]["code"] == -32000
    replies = run("fixture", requests)
    assert [packet["id"] for packet in replies] == ["init", 2, 3], replies
    assert replies[1]["result"]["tools"][0]["name"] == "film_select", replies
    assert replies[2]["result"]["content"][0]["text"] == "Cut", replies
    assert events == ["initialize", "tools/list", "tools/call", "DELETE"], events
    server.shutdown()
print("Desktop MCP authorization, tool forwarding and session cleanup passed")
