"""A scripted stand-in for the model endpoint, for the VM self-test. Caddy
forwards to it instead of the real API, so the agent CLI in the VM runs
chosen tool calls without a model or a real key.

A request that offers tools, in a conversation holding k tool results, gets
the k-th tool call from STEPS: {"main": [...], "sub": [...]}, lists of
{"name", "input"}. The main session is the one offered StructuredOutput,
which subagents aren't. Once its list is used up, or for a request without
tools, it answers "done".

Each request adds one line to RECORD: whether its x-api-key was CANARY (the
key itself is never written), its anthropic-beta values, top-level fields,
model, max_tokens, the tool names it offered, which of the reviewer's
subagents its body names, whether it holds the reviewer's prompt (with the
context dir's path filled in), and whether it holds PLANTED, text the
self-test plants mid-run in a file the agent can write, to see whether the
CLI sends it to the model.

Each answer reports 10 input and 10 output tokens, or the usage in a request's
x-stub-usage header (JSON), which lets the self-test spend the guard's budget.
A streamed answer reports the input side and 1 output token in message_start
and the output count in message_delta, as the API does. x-stub-delay (seconds)
holds back everything after message_start, or a whole unstreamed answer, so
the self-test can hang up before the usage arrives. x-stub-status makes the
answer an error with that status, as the API gives a request it refuses,
which it doesn't bill. x-stub-refuse makes the answer a 200 in which the
model declines (stop_reason "refusal"), with the usage it would have
reported. x-stub-pad (bytes) makes
the answer's text that long, more than the sockets between here and the VM
hold, so a caller that stops reading blocks the guard's write. Each record
line has the usage its answer reported, and whether the request holds
"factory-planted-program", which the programs the read-only self-test plants
in the checkout would send if anything started them.

Env: STEPS, RECORD, CANARY, PLANTED, PORT (default 9000).
"""

import json
import os
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STEPS = json.load(open(os.environ["STEPS"]))
RECORD = os.environ["RECORD"]
CANARY = os.environ["CANARY"]
PLANTED = os.environ.get("PLANTED", "")
AGENTS = ("review-correctness", "review-contract", "review-craft")


def tool_results(body):
    n = 0
    for m in body.get("messages", []):
        content = m.get("content")
        if isinstance(content, list):
            n += sum(1 for b in content if isinstance(b, dict) and b.get("type") == "tool_result")
    return n


def message(body, n, usage):
    k = tool_results(body)
    names = [t.get("name") for t in body.get("tools") or [] if isinstance(t, dict)]
    steps = STEPS["main"] if "StructuredOutput" in names else STEPS["sub"]
    if names and k < len(steps):
        step = steps[k]
        block = {"type": "tool_use", "id": "toolu_stub_%d" % k, "name": step["name"], "input": step["input"]}
        stop = "tool_use"
    else:
        block = {"type": "text", "text": "done"}
        stop = "end_turn"
    return {"id": "msg_stub_%d" % n, "type": "message", "role": "assistant", "model": body.get("model", "stub"),
            "content": [block], "stop_reason": stop, "stop_sequence": None,
            "usage": usage}


def sse(msg):
    """The answer as an event stream, split after message_start."""
    start = dict(msg, content=[], stop_reason=None, usage=dict(msg["usage"], output_tokens=1))
    first = "event: message_start\ndata: %s\n\n" % json.dumps({"type": "message_start", "message": start})
    events = []
    if not msg["content"]:
        events.append(("message_delta", {"type": "message_delta",
                                         "delta": {"stop_reason": msg["stop_reason"], "stop_sequence": None, "stop_details": msg.get("stop_details")},
                                         "usage": {"output_tokens": msg["usage"].get("output_tokens", 0)}}))
        events.append(("message_stop", {"type": "message_stop"}))
        return first.encode(), "".join("event: %s\ndata: %s\n\n" % (e, json.dumps(d)) for e, d in events).encode()
    block = msg["content"][0]
    if block["type"] == "tool_use":
        events.append(("content_block_start", {"type": "content_block_start", "index": 0, "content_block": dict(block, input={})}))
        events.append(("content_block_delta", {"type": "content_block_delta", "index": 0,
                                               "delta": {"type": "input_json_delta", "partial_json": json.dumps(block["input"])}}))
    else:
        events.append(("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}))
        events.append(("content_block_delta", {"type": "content_block_delta", "index": 0,
                                               "delta": {"type": "text_delta", "text": block["text"]}}))
    events.append(("content_block_stop", {"type": "content_block_stop", "index": 0}))
    events.append(("message_delta", {"type": "message_delta", "delta": {"stop_reason": msg["stop_reason"], "stop_sequence": None},
                                     "usage": {"output_tokens": msg["usage"].get("output_tokens", 0)}}))
    events.append(("message_stop", {"type": "message_stop"}))
    return first.encode(), "".join("event: %s\ndata: %s\n\n" % (e, json.dumps(d)) for e, d in events).encode()


class Handler(BaseHTTPRequestHandler):
    seen = 0

    def log_message(self, *args):
        pass

    def reply(self, code, ctype, data):
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.reply(404, "application/json", b"{}")

    def do_POST(self):
        Handler.seen += 1
        n = Handler.seen
        raw = self.rfile.read(int(self.headers.get("content-length", 0)))
        try:
            body = json.loads(raw)
        except ValueError:
            body = {}
        betas = sorted({b.strip() for h in self.headers.get_all("anthropic-beta") or [] for b in h.split(",") if b.strip()})
        rec = {"n": n, "path": self.path, "key_ok": self.headers.get("x-api-key") == CANARY,
               "authorization": self.headers.get("authorization") is not None, "betas": betas,
               "keys": sorted(body), "agents": [a for a in AGENTS if a.encode() in raw],
               "prompt": b"`/work/job/context`" in raw and b"CONTEXT_DIR" not in raw,
               "model": body.get("model"), "max_tokens": body.get("max_tokens"), "stream": body.get("stream"),
               "tools": [t.get("name") for t in body.get("tools") or [] if isinstance(t, dict)],
               "tool_results": tool_results(body), "planted": bool(PLANTED) and PLANTED.encode() in raw,
               "planted_program": b"factory-planted-program" in raw}
        counting = "count_tokens" in self.path
        try:
            usage = json.loads(self.headers.get("x-stub-usage") or '{"input_tokens": 10, "output_tokens": 10}')
        except ValueError:
            usage = {"input_tokens": 10, "output_tokens": 10}
        # The usage this answer reports, which check.sh prices to see that the
        # guard charged every answer in full. A count reports none.
        # An answer that is an error (x-stub-status) reports no usage either.
        refusing = int(self.headers.get("x-stub-status") or 200) >= 400
        rec["usage"] = None if counting or refusing else usage
        pad = int(self.headers.get("x-stub-pad") or 0)
        rec["pad"] = pad
        declining = bool(self.headers.get("x-stub-refuse"))
        rec["declined"] = declining
        with open(RECORD, "a") as f:
            f.write(json.dumps(rec) + "\n")
        if counting:
            self.reply(200, "application/json", b'{"input_tokens": 10}')
            return
        status = int(self.headers.get("x-stub-status") or 200)
        if status >= 400:
            self.reply(status, "application/json", b'{"type": "error", "error": {"type": "invalid_request_error", "message": "stub"}}')
            return
        delay = float(self.headers.get("x-stub-delay") or 0)
        msg = message(body, n, usage)
        if declining:
            # As the API answers when a safety classifier declines: a normal
            # 200 with no content and stop_reason "refusal".
            msg = dict(msg, content=[], stop_reason="refusal", stop_details={
                "type": "refusal", "category": "cyber", "explanation": "This request was declined because it could enable cyber harm."})
        if pad and msg["content"] and msg["content"][0]["type"] == "text":
            msg["content"][0]["text"] = "x" * pad
        try:
            if body.get("stream"):
                first, rest = sse(msg)
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.send_header("content-length", str(len(first) + len(rest)))
                self.end_headers()
                self.wfile.write(first)
                self.wfile.flush()
                time.sleep(delay)
                self.wfile.write(rest)
            else:
                time.sleep(delay)
                self.reply(200, "application/json", json.dumps(msg).encode())
        except OSError:
            # The guard hung up: what the self-test checks is that it doesn't.
            with open(RECORD, "a") as f:
                f.write(json.dumps({"n": n, "guard_hung_up": True}) + "\n")


ThreadingHTTPServer(("127.0.0.1", int(os.environ.get("PORT", "9000"))), Handler).serve_forever()
