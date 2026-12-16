"""Offline OpenAI-compatible chat endpoint for driving real Pi without credentials.
Script: first top-level turn whose prompt contains DELEGATE calls the subagent tool
with two parallel tasks; children answer immediately; when the top session receives
tool results it waits TOOL_RESULT_DELAY seconds before answering, so the busy record
can be sampled after both children finished while the parent is still working."""
import json, os, sys, time, http.server, threading
LOG = os.environ["FAKE_LOG"]
DELAY = float(os.environ.get("TOOL_RESULT_DELAY", "0"))
lock = threading.Lock()
def log(msg):
    with lock, open(LOG, "a") as f:
        f.write(f"{time.time():.3f} {msg}\n")
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        body = json.dumps({"data": [{"id": "fake-1", "object": "model"}]}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); req = json.loads(self.rfile.read(n))
        msgs = req.get("messages", []); tools = [t.get("function", {}).get("name") for t in req.get("tools", [])]
        text_all = json.dumps(msgs)
        has_tool_result = any(m.get("role") == "tool" for m in msgs)
        users = [m for m in msgs if m.get("role") == "user"]
        last_user = json.dumps(users[-1]) if users else ""
        if "subagent" in tools and "DELEGATE" in last_user and not has_tool_result:
            kind = "top-delegate"
            calls = [{"index": 0, "id": "call_1", "type": "function", "function": {"name": "subagent",
                      "arguments": json.dumps(json.loads(os.environ["SUBAGENT_ARGS"]))}}]
            delta = {"role": "assistant", "content": None, "tool_calls": calls}; finish = "tool_calls"
        elif "RUNBASH" in last_user and not has_tool_result:
            kind = "bash-call"
            calls = [{"index": 0, "id": "call_b", "type": "function", "function": {"name": "bash",
                      "arguments": json.dumps({"command": "sleep 20; echo slept"})}}]
            delta = {"role": "assistant", "content": None, "tool_calls": calls}; finish = "tool_calls"
        elif has_tool_result and "RUNBASH" in last_user:
            kind = "bash-result"; delta = {"role": "assistant", "content": "bash done"}; finish = "stop"
        elif has_tool_result:
            kind = "top-after-children"; log(f"request {kind} tools={tools} (sleeping {DELAY}s)"); time.sleep(DELAY)
            delta = {"role": "assistant", "content": "final answer"}; finish = "stop"
        else:
            kind = "plain"; delta = {"role": "assistant", "content": "child or plain ok"}; finish = "stop"
        log(f"respond {kind} tools={tools}")
        self.send_response(200); self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache"); self.send_header("Connection", "close"); self.end_headers()
        def chunk(d, fin=None):
            c = {"id": "x", "object": "chat.completion.chunk", "created": int(time.time()), "model": "fake-1",
                 "choices": [{"index": 0, "delta": d, "finish_reason": fin}]}
            self.wfile.write(f"data: {json.dumps(c)}\n\n".encode())
        chunk(delta); chunk({}, finish)
        u = {"id": "x", "object": "chat.completion.chunk", "created": 0, "model": "fake-1", "choices": [],
             "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}}
        self.wfile.write(f"data: {json.dumps(u)}\n\ndata: [DONE]\n\n".encode()); self.wfile.flush()
        self.close_connection = True
srv = http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H)
srv.serve_forever()
