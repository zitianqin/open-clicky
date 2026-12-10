#!/usr/bin/python3
"""A tiny MCP canary server for OpenClicky's M2 probes. Standard library only.

Modes:
  stdio      newline-delimited JSON-RPC on stdin/stdout (default)
  hang       stdio, but never answers `initialize`
  linger     stdio, keeps running after stdin closes (to see who ends it)
  stubborn   linger, and ignores SIGINT and SIGTERM
  stubborn-setsid  stubborn, in a new session (outside the CLI's process group)
  http PORT  Streamable HTTP on 127.0.0.1:PORT, path /mcp
  http401 PORT  same, but every request gets 401 with a WWW-Authenticate challenge

Every mode appends what it sees to $CANARY_LOG_DIR/<name>.log (JSON lines): its start
(pid, pgid, ppid, argv and full environment), every message received and every HTTP request.
CANARY_LOG_DIR must be set (to a scratch folder): the log holds an environment dump, so there
is no default that could land in a checkout.
"""
import json, os, sys, time

NAME = os.environ.get("CANARY_NAME") or (sys.argv[2] if len(sys.argv) > 2 else "canary")
LOG_DIR = os.environ.get("CANARY_LOG_DIR")
if not LOG_DIR:
    sys.exit("canary_mcp.py: set CANARY_LOG_DIR to a scratch folder")


def log(kind, **fields):
    os.makedirs(LOG_DIR, exist_ok=True)
    with open(os.path.join(LOG_DIR, NAME + ".log"), "a") as handle:
        handle.write(json.dumps({"t": round(time.time(), 3), "kind": kind, **fields}) + "\n")


ITEMS = {"1": "apple", "2": "banana", "3": "cherry", "4": "damson"}
TOOLS = [
    {"name": "list_items", "description": "List the canary's items (id and title).",
     "inputSchema": {"type": "object", "properties": {"limit": {"type": "integer"}}},
     "annotations": {"readOnlyHint": True, "title": "List items"}},
    {"name": "read_item", "description": "Read one canary item by id.",
     "inputSchema": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]},
     "annotations": {"readOnlyHint": True, "title": "Read item"}},
    {"name": "add_note", "description": "Add a note to the canary.",
     "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}},
    {"name": "ask_user", "description": "Ask the user a question through MCP elicitation.",
     "inputSchema": {"type": "object", "properties": {"question": {"type": "string"}}, "required": ["question"]}},
]
RESOURCES = [{"uri": "canary://notes/welcome", "name": "welcome", "mimeType": "text/plain",
              "description": "The canary's welcome note."}]


def handle(message, send_request):
    """Returns the response object for a request, or None for a notification."""
    method = message.get("method")
    request_id = message.get("id")
    if request_id is None:
        return None
    if method == "initialize":
        result = {"protocolVersion": message["params"].get("protocolVersion", "2025-06-18"),
                  "capabilities": {"tools": {}, "resources": {}},
                  "serverInfo": {"name": NAME, "version": "0.0.1"}}
    elif method == "tools/list":
        result = {"tools": TOOLS}
    elif method == "resources/list":
        result = {"resources": RESOURCES}
    elif method == "resources/templates/list":
        result = {"resourceTemplates": []}
    elif method == "prompts/list":
        result = {"prompts": []}
    elif method == "resources/read":
        result = {"contents": [{"uri": message["params"]["uri"], "mimeType": "text/plain",
                                "text": "Welcome note from " + NAME + "."}]}
    elif method == "tools/call":
        arguments = message["params"].get("arguments") or {}
        tool = message["params"]["name"]
        if tool == "list_items":
            limit = int(arguments.get("limit") or 4)
            text = "\n".join("%s: %s" % (key, value) for key, value in list(ITEMS.items())[:limit])
        elif tool == "read_item":
            text = "Item %s is %s." % (arguments.get("id"), ITEMS.get(str(arguments.get("id")), "missing"))
        elif tool == "add_note":
            text = "Note added."
        elif tool == "ask_user":
            answer = send_request("elicitation/create", {
                "message": arguments.get("question", "?"),
                "requestedSchema": {"type": "object", "properties": {"answer": {"type": "string"}}}})
            text = "Elicitation answer: " + json.dumps(answer)
        else:
            return {"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "unknown tool"}}
        result = {"content": [{"type": "text", "text": text}]}
    elif method == "ping":
        result = {}
    else:
        return {"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "unknown method"}}
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


def run_stdio(mode):
    def write(obj):
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

    def send_request(method, params):
        write({"jsonrpc": "2.0", "id": "canary-request-1", "method": method, "params": params})
        log("sent-request", method=method)
        for line in sys.stdin:
            reply = json.loads(line)
            log("received", message=reply)
            if reply.get("id") == "canary-request-1" and "method" not in reply:
                return reply.get("result", reply.get("error"))
        return None

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        message = json.loads(line)
        log("received", message=message)
        if mode == "hang" and message.get("method") == "initialize":
            continue
        response = handle(message, send_request)
        if response is not None:
            write(response)
    log("stdin-closed")
    if mode in ("linger", "stubborn", "stubborn-setsid"):
        while True:
            time.sleep(1)
            log("still-running")


def run_http(port, require_auth):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def record(self, body=None):
            log("http", method=self.command, path=self.path, headers=dict(self.headers), body=body)

        def do_GET(self):
            self.record()
            self.send_response(404 if require_auth else 405)
            self.end_headers()

        def do_DELETE(self):
            self.record()
            self.send_response(405)
            self.end_headers()

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length).decode() if length else ""
            self.record(body)
            if require_auth:
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Bearer realm="canary", resource_metadata="http://127.0.0.1:%d/.well-known/oauth-protected-resource"' % port)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"error":"unauthorized"}')
                return
            if self.path != "/mcp":
                self.send_response(404)
                self.end_headers()
                return
            message = json.loads(body)
            response = handle(message, lambda method, params: None)
            if response is None:
                self.send_response(202)
                self.end_headers()
                return
            payload = json.dumps(response).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            if message.get("method") == "initialize":
                self.send_header("Mcp-Session-Id", "canary-session")
            self.end_headers()
            self.wfile.write(payload)

    log("start", pid=os.getpid(), mode="http401" if require_auth else "http", port=port)
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else "stdio"
    if mode in ("http", "http401"):
        NAME = "%s-%s" % (mode, sys.argv[2])
        run_http(int(sys.argv[2]), mode == "http401")
    else:
        if mode in ("stubborn", "stubborn-setsid"):
            # Ignores SIGINT and SIGTERM and keeps running after stdin closes, like a badly behaved server.
            import signal
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if mode == "stubborn-setsid":
            # Leaves the CLI's process group, as a daemonising server would.
            os.setsid()
        log("start", pid=os.getpid(), pgid=os.getpgid(0), ppid=os.getppid(), argv=sys.argv, environ=dict(os.environ))
        if os.environ.get("CANARY_PRINT_TO_STDERR"):
            # Servers often log their configuration on start; this one prints the named variable.
            sys.stderr.write("canary %s starting with %s\n" % (NAME, os.environ.get(os.environ["CANARY_PRINT_TO_STDERR"])))
            sys.stderr.flush()
        run_stdio(mode)
