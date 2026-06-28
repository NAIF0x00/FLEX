#!/usr/bin/env python3
"""
FLEX Agent Bridge — MCP server.

Exposes the FLEX in-app debugger's state (view hierarchy, network log,
NSUserDefaults, live objects, filesystem, SQLite databases) to an AI agent as
MCP tools. It is a thin proxy: each tool issues an HTTP request to the
FLEXAgentServer running inside the target app on the device, and returns the
JSON response.

Transport: MCP stdio (newline-delimited JSON-RPC 2.0). No third-party deps —
Python 3.8+ standard library only.

Configuration (environment variables):
  FLEX_AGENT_URL    Base URL of the in-app server. Default: http://127.0.0.1:8081
                    Over USB, forward the port first, e.g.:  iproxy 8081 8081
  FLEX_AGENT_TOKEN  Value sent as the X-FLEX-Token header (if the app set one).
  FLEX_AGENT_TIMEOUT Request timeout in seconds. Default: 15
"""

import json
import os
import sys
import urllib.parse
import urllib.request
import urllib.error

PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "flex-agent-bridge", "version": "1.0.0"}

BASE_URL = os.environ.get("FLEX_AGENT_URL", "http://127.0.0.1:8081").rstrip("/")
AUTH_TOKEN = os.environ.get("FLEX_AGENT_TOKEN")
TIMEOUT = float(os.environ.get("FLEX_AGENT_TIMEOUT", "15"))


# --- HTTP to the in-app server -------------------------------------------------

def flex_get(path, params=None, body=None, method="GET"):
    """Issue a request to the in-app FLEX server and return decoded JSON text."""
    url = BASE_URL + path
    if params:
        clean = {k: v for k, v in params.items() if v is not None and v != ""}
        if clean:
            url += "?" + urllib.parse.urlencode(clean)

    data = body.encode("utf-8") if isinstance(body, str) else body
    req = urllib.request.Request(url, data=data, method=method)
    if AUTH_TOKEN:
        req.add_header("X-FLEX-Token", AUTH_TOKEN)
    if data is not None:
        req.add_header("Content-Type", "text/plain")

    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
            return resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        # The server returns JSON error bodies; surface them verbatim.
        detail = e.read().decode("utf-8", "replace") if e.fp else ""
        return detail or json.dumps({"error": f"HTTP {e.code}: {e.reason}"})
    except urllib.error.URLError as e:
        return json.dumps({
            "error": f"could not reach FLEX at {BASE_URL}: {e.reason}. "
                     f"Is the app running with the agent server started, and is the "
                     f"port forwarded (e.g. `iproxy 8081 8081`)?"
        })
    except Exception as e:  # noqa: BLE001 - report any failure as JSON
        return json.dumps({"error": f"{type(e).__name__}: {e}"})


# --- Tool definitions ----------------------------------------------------------

TOOLS = [
    {
        "name": "flex_info",
        "description": "Get metadata about the app FLEX is running inside: bundle id, "
                       "version, sandbox path, device/OS, key window and root view "
                       "controller class. Start here to orient yourself.",
        "inputSchema": {"type": "object", "properties": {}},
        "handler": lambda a: flex_get("/flex/info"),
    },
    {
        "name": "flex_views",
        "description": "Read the current on-screen UIKit view hierarchy as a tree. "
                       "Each node has class, address, frame, visibility, any text/title/"
                       "accessibility labels, and its owning view controller. Use the "
                       "node 'address' with flex_object to inspect a specific view.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "max_depth": {"type": "integer", "description": "Max recursion depth (default 25)."},
                "frames": {"type": "boolean", "description": "Include frame geometry (default true)."},
            },
        },
        "handler": lambda a: flex_get("/flex/views", {
            "max_depth": a.get("max_depth"),
            "frames": None if a.get("frames", True) else "0",
        }),
    },
    {
        "name": "flex_network",
        "description": "List recorded HTTP transactions (newest first) with URL, method, "
                       "status, mime, timing and size. Use flex_network_body with an 'id' "
                       "to read full headers and bodies.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "description": "Max transactions (default 50)."},
                "q": {"type": "string", "description": "Filter string matched against each transaction."},
            },
        },
        "handler": lambda a: flex_get("/flex/network", {"limit": a.get("limit"), "q": a.get("q")}),
    },
    {
        "name": "flex_network_body",
        "description": "Get the full request and response for a single HTTP transaction, "
                       "including headers and decoded bodies (UTF-8 text or base64).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "id": {"type": "string", "description": "Transaction id from flex_network."},
            },
            "required": ["id"],
        },
        "handler": lambda a: flex_get("/flex/network/body", {"id": a.get("id")}),
    },
    {
        "name": "flex_defaults",
        "description": "Read NSUserDefaults. Without args, returns all key/values in the "
                       "standard suite. Pass 'key' for a single value, or 'suite' for a "
                       "named suite (app group).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "key": {"type": "string", "description": "Read just this key."},
                "suite": {"type": "string", "description": "Named suite / app-group identifier."},
            },
        },
        "handler": lambda a: flex_get("/flex/defaults", {"key": a.get("key"), "suite": a.get("suite")}),
    },
    {
        "name": "flex_object",
        "description": "Reflect a live Objective-C object: its class, description, and all "
                       "ivars and properties (with values) up the class chain. Identify the "
                       "object by 'ptr' (a 0x... address from flex_views/flex_object) or by "
                       "'ref' shortcut: app | delegate | keyWindow | rootVC.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "ptr": {"type": "string", "description": "Object address, e.g. 0x10c3a2400."},
                "ref": {"type": "string", "enum": ["app", "delegate", "keyWindow", "rootVC"],
                        "description": "Well-known object shortcut."},
            },
        },
        "handler": lambda a: flex_get("/flex/object", {"ptr": a.get("ptr"), "ref": a.get("ref")}),
    },
    {
        "name": "flex_fs",
        "description": "List a directory or stat a path inside the app sandbox. Defaults to "
                       "the sandbox home. Returns entries with name, isDirectory, size, modified.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute path (default: app sandbox home)."},
            },
        },
        "handler": lambda a: flex_get("/flex/fs", {"path": a.get("path")}),
    },
    {
        "name": "flex_file",
        "description": "Read the contents of a file in the sandbox as UTF-8 text or base64.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute file path."},
                "max_bytes": {"type": "integer", "description": "Max bytes to read."},
            },
            "required": ["path"],
        },
        "handler": lambda a: flex_get("/flex/file", {"path": a.get("path"), "max_bytes": a.get("max_bytes")}),
    },
    {
        "name": "flex_db_tables",
        "description": "List the tables in a SQLite database file inside the sandbox.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute path to the .sqlite/.db file."},
            },
            "required": ["path"],
        },
        "handler": lambda a: flex_get("/flex/db/tables", {"path": a.get("path")}),
    },
    {
        "name": "flex_db_query",
        "description": "Query a SQLite database. Provide 'table' to dump a whole table, or "
                       "'sql' to run an arbitrary statement. Returns columns and keyed rows.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute path to the database file."},
                "table": {"type": "string", "description": "Table name to dump."},
                "sql": {"type": "string", "description": "Raw SQL statement to execute."},
            },
            "required": ["path"],
        },
        "handler": lambda a: flex_get(
            "/flex/db/query",
            {"path": a.get("path"), "table": a.get("table")},
            body=a.get("sql"),
            method="POST" if a.get("sql") else "GET",
        ),
    },
]

TOOLS_BY_NAME = {t["name"]: t for t in TOOLS}


# --- JSON-RPC / MCP plumbing ---------------------------------------------------

def make_result(request_id, result):
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


def make_error(request_id, code, message):
    return {"jsonrpc": "2.0", "id": request_id, "error": {"code": code, "message": message}}


def handle_message(msg):
    """Return a response dict, or None for notifications."""
    method = msg.get("method")
    request_id = msg.get("id")

    if method == "initialize":
        return make_result(request_id, {
            "protocolVersion": PROTOCOL_VERSION,
            "capabilities": {"tools": {}},
            "serverInfo": SERVER_INFO,
        })

    if method == "notifications/initialized":
        return None

    if method == "ping":
        return make_result(request_id, {})

    if method == "tools/list":
        listed = [{"name": t["name"], "description": t["description"],
                   "inputSchema": t["inputSchema"]} for t in TOOLS]
        return make_result(request_id, {"tools": listed})

    if method == "tools/call":
        params = msg.get("params") or {}
        name = params.get("name")
        args = params.get("arguments") or {}
        tool = TOOLS_BY_NAME.get(name)
        if not tool:
            return make_error(request_id, -32602, f"unknown tool: {name}")
        try:
            text = tool["handler"](args)
        except Exception as e:  # noqa: BLE001
            text = json.dumps({"error": f"{type(e).__name__}: {e}"})
        return make_result(request_id, {"content": [{"type": "text", "text": text}]})

    if request_id is not None:
        return make_error(request_id, -32601, f"method not found: {method}")
    return None


def main():
    out = sys.stdout
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        response = handle_message(msg)
        if response is not None:
            out.write(json.dumps(response) + "\n")
            out.flush()


if __name__ == "__main__":
    main()
