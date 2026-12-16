"""A stand-in for the Anthropic Messages API, for plumbing runs that must not
spend money. The real agent CLI runs in the VM and talks to this through the
proxy, so a stub run exercises everything except the model.

STUB_ROLE picks the one tool call the "model" makes. Once the conversation
has a tool result, or for requests without tools, it answers with plain text.
- work writes a file under testdata/, a change type:test allows.
- review answers with one blocking finding as its final message, except in a
  re-review (the prompt has <previous-findings>), where it finds nothing. So
  a run goes work, review-1, fix-1, review-2, ship.
- fix runs a shell command: it removes the failing test verify-fail's work
  leaves and rewrites the testdata file.

STUB_SCENARIO:
- ok: as above.
- verify-fail: work also writes a test that fails, so verify-1 fails and
  fix-1 gets the failed checks instead of findings.
- retry: the first two requests get a 529, which the CLI retries.
- fail: every request gets a 500.
retry and fail show what the CLI exits with and reports after API errors.

Logs one line per request to stderr: never the request body.
"""

import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROLE = os.environ.get("STUB_ROLE", "work")
SCENARIO = os.environ.get("STUB_SCENARIO", "ok")
REPO = "/work/job/repo"
requests_seen = 0

FINDINGS = {
    "findings": [
        {
            "file": "testdata/factory-stub.txt",
            "line": 1,
            "severity": "blocking",
            "question": "Does anything read this file, or can it go?",
        }
    ]
}


def tool_call(raw):
    if ROLE == "fix":
        return "Bash", {
            "command": "rm -f %s/factory_stub_test.go && echo 'rewritten by the stub fix round' > %s/testdata/factory-stub.txt" % (REPO, REPO),
            "description": "Apply the stub fix",
        }
    if SCENARIO == "verify-fail":
        return "Bash", {
            "command": "printf 'package main\\n\\nimport \"testing\"\\n\\nfunc TestFactoryStub(t *testing.T) { t.Fatal(\"stub failure\") }\\n' > %s/factory_stub_test.go && mkdir -p %s/testdata && echo 'written by the stub model' > %s/testdata/factory-stub.txt" % (REPO, REPO, REPO),
            "description": "Write the stub change",
        }
    return "Write", {
        "file_path": REPO + "/testdata/factory-stub.txt",
        "content": "written by the stub model, role %s\n" % ROLE,
    }


def has_tool_result(body):
    for m in body.get("messages", []):
        content = m.get("content")
        if isinstance(content, list):
            for block in content:
                if isinstance(block, dict) and block.get("type") == "tool_result":
                    return True
    return False


def message(body, raw):
    model = body.get("model", "stub")
    if ROLE == "review" and body.get("tools"):
        # The reviewer's findings are its final message.
        findings = {"findings": []} if b"<previous-findings>" in raw else FINDINGS
        block = {"type": "text", "text": json.dumps(findings)}
        stop = "end_turn"
    elif body.get("tools") and not has_tool_result(body):
        name, args = tool_call(raw)
        block = {"type": "tool_use", "id": "toolu_stub_%d" % requests_seen, "name": name, "input": args}
        stop = "tool_use"
    else:
        block = {"type": "text", "text": "Done."}
        stop = "end_turn"
    return {
        "id": "msg_stub_%d" % requests_seen,
        "type": "message",
        "role": "assistant",
        "model": model,
        "content": [block],
        "stop_reason": stop,
        "stop_sequence": None,
        "usage": {"input_tokens": 10, "output_tokens": 10},
    }


def sse(msg):
    """The streaming form of msg, event by event through message_stop."""
    events = []
    start = dict(msg, content=[], stop_reason=None)
    events.append(("message_start", {"type": "message_start", "message": start}))
    block = msg["content"][0]
    if block["type"] == "tool_use":
        events.append(("content_block_start", {"type": "content_block_start", "index": 0,
                                               "content_block": dict(block, input={})}))
        events.append(("content_block_delta", {"type": "content_block_delta", "index": 0,
                                               "delta": {"type": "input_json_delta",
                                                         "partial_json": json.dumps(block["input"])}}))
    else:
        events.append(("content_block_start", {"type": "content_block_start", "index": 0,
                                               "content_block": {"type": "text", "text": ""}}))
        events.append(("content_block_delta", {"type": "content_block_delta", "index": 0,
                                               "delta": {"type": "text_delta", "text": block["text"]}}))
    events.append(("content_block_stop", {"type": "content_block_stop", "index": 0}))
    events.append(("message_delta", {"type": "message_delta",
                                     "delta": {"stop_reason": msg["stop_reason"], "stop_sequence": None},
                                     "usage": {"output_tokens": 10}}))
    events.append(("message_stop", {"type": "message_stop"}))
    return "".join("event: %s\ndata: %s\n\n" % (e, json.dumps(d)) for e, d in events).encode()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, ctype, data):
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        global requests_seen
        requests_seen += 1
        raw = self.rfile.read(int(self.headers.get("content-length", 0)))
        try:
            body = json.loads(raw)
        except ValueError:
            body = {}
        print("stub: request %d path=%s model=%s max_tokens=%s messages=%d tools=%d stream=%s tool_result=%s" % (
            requests_seen, self.path, body.get("model"), body.get("max_tokens"), len(body.get("messages", [])),
            len(body.get("tools") or []), body.get("stream"), has_tool_result(body)),
            file=sys.stderr, flush=True)
        if SCENARIO == "fail" or (SCENARIO == "retry" and requests_seen <= 2):
            code, kind = (529, "overloaded_error") if SCENARIO == "retry" else (500, "api_error")
            err = {"type": "error", "error": {"type": kind, "message": "stub %s" % kind}}
            self.reply(code, "application/json", json.dumps(err).encode())
            return
        msg = message(body, raw)
        if body.get("stream"):
            self.reply(200, "text/event-stream", sse(msg))
        else:
            self.reply(200, "application/json", json.dumps(msg).encode())


ThreadingHTTPServer(("127.0.0.1", 9000), Handler).serve_forever()
