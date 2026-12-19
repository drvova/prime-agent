"""Local deterministic OpenAI-compatible Chat Completions (SSE) model for the benchmark.

    python3 -I model_server.py PORT LOGFILE [LATENCY_MS]

POST .../chat/completions replays the task named by "[bench:TASK:RUN]" in the first user
message (tasks.py). The dialect follows the request's `eval` tool schema: a description
mentioning Scheme gets the Rust kernel's cells, one mentioning Janet the port's. The step
is the number of tool results already in the conversation; after the last step the
model answers. Usage is scripted: prompt_tokens = ceil(request body bytes / 4),
completion_tokens = ceil(emitted bytes / 4). Every request is logged as one JSON line.
LATENCY_MS (default 0) delays each response, simulating model time.
"""
import json
import math
import os
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tasks import TASKS  # noqa: E402

PORT = int(sys.argv[1])
LOG = open(sys.argv[2], "a", buffering=1)
LATENCY = float(sys.argv[3]) / 1000 if len(sys.argv) > 3 else 0.0
LOCK = threading.Lock()


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(p.get("text", "") for p in content if isinstance(p, dict))
    return ""


def dialect_of(body):
    for t in body.get("tools") or []:
        fn = t.get("function", t)
        if fn.get("name") == "eval":
            d = (fn.get("description") or "") + json.dumps(fn.get("parameters") or {})
            if "Scheme" in d:
                return "scheme"
            if "Janet" in d:
                return "janet"
    return "unknown"


TAG = re.compile(r"\[bench:([a-z]+):([^\]]+)\]")


def task_of(messages):
    for m in messages:
        if m.get("role") == "user":
            found = TAG.search(text_of(m.get("content")))
            if found:
                return found.group(1), found.group(2)
    return None, None


def chunk(delta=None, finish=None, usage=None):
    c = {"id": "bench", "object": "chat.completion.chunk", "model": "bench",
         "choices": [] if usage else [{"index": 0, "delta": delta or {}, "finish_reason": finish}]}
    if usage:
        c["usage"] = usage
    return ("data: " + json.dumps(c) + "\n\n").encode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_GET(self):
        body = b'{"object":"list","data":[{"id":"bench"}]}' if self.path.endswith("/models") else b"ok"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True

    def do_POST(self):
        t_recv = time.time()
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        body = json.loads(raw)
        messages = body.get("messages", [])
        dialect = dialect_of(body)
        name, run = task_of(messages)
        tool_msgs = [m for m in messages if m.get("role") == "tool"]
        step_no = len(tool_msgs)
        task = TASKS.get(name)
        if task is None or dialect == "unknown":
            delta, finish = {"content": "unknown task or dialect"}, "stop"
        elif step_no < len(task["steps"]):
            code = task["steps"][step_no][dialect]
            delta = {"tool_calls": [{"index": 0, "id": f"call_{step_no}", "type": "function",
                                     "function": {"name": "eval", "arguments": json.dumps({"code": code})}}]}
            finish = "tool_calls"
        else:
            delta, finish = {"content": task["answer"]}, "stop"
        emitted = json.dumps(delta)
        usage = {"prompt_tokens": math.ceil(len(raw) / 4), "completion_tokens": math.ceil(len(emitted) / 4)}
        usage["total_tokens"] = usage["prompt_tokens"] + usage["completion_tokens"]
        if LATENCY:
            time.sleep(LATENCY)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(chunk({"role": "assistant", "content": ""}))
        self.wfile.write(chunk(delta))
        self.wfile.write(chunk(finish=finish))
        self.wfile.write(chunk(usage=usage))
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()
        self.close_connection = True
        last_tool = text_of(tool_msgs[-1].get("content")) if tool_msgs else None
        rec = {"t_recv": t_recv, "t_done": time.time(), "task": name, "run": run, "dialect": dialect,
               "step": step_no, "body_bytes": len(raw), "messages": len(messages),
               "tools": len(body.get("tools") or []), "usage": usage, "finish": finish,
               "last_tool_result": last_tool[:4000] if last_tool is not None else None}
        with LOCK:
            LOG.write(json.dumps(rec) + "\n")


ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
