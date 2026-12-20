"""The VM's only way to the model: checks each request, then hands it to the
key-holding Caddy proxy on 127.0.0.1:8788 and streams the answer back.

The CLI's own limits (--max-budget-usd) are counted inside the VM, so they
bind only a CLI that nothing in the VM tampers with. This guard limits what
any request can ask for: only POST /v1/messages, only the configured model,
max_tokens at most MAX_TOKENS, at most MAX_REQUESTS requests per job (retries
included), bodies at most 32 MiB with a Content-Length, no duplicate keys, no
server-side tools, and only the anthropic-beta values the CLI sends in a
normal run. It doesn't limit input size within the body cap, so a request's
input cost depends on the model's context window. Anything else gets an
error and a log line. It holds no key.

Env: MODEL, MAX_TOKENS, MAX_REQUESTS. Logs one line per request to stderr,
never the body. The job log is public, so the runner prints this log with
workflow commands stopped.
"""

import http.client
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

MODEL = os.environ["MODEL"]
MAX_TOKENS = int(os.environ["MAX_TOKENS"])
MAX_REQUESTS = int(os.environ["MAX_REQUESTS"])
MAX_BODY = 32 << 20
# What the agent CLI 2.1.345 sent in every request of a stub run with the
# review's flags, a subagent and structured output. A CLI bump that adds one
# shows up as a refused request naming it.
BETAS = {
    "advanced-tool-use-2025-11-20",
    "claude-code-20250219",
    "context-management-2025-06-27",
    "effort-2025-11-24",
    "interleaved-thinking-2025-05-14",
    "mid-conversation-tool-changes-2026-07-01",
    "per-turn-control-2026-07-01",
    "thinking-display-updates-2026-08-18",
    "thinking-token-count-2026-05-13",
}
# Hop-by-hop headers belong to each connection, not to the request.
HOP = {"connection", "keep-alive", "transfer-encoding", "te", "upgrade", "proxy-connection", "host", "content-length"}

lock = threading.Lock()
count = 0


def unique_keys(pairs):
    """Refuses a JSON object with a key twice: we'd check one copy and the API
    might use the other."""
    keys = [k for k, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key")
    return dict(pairs)


def log(msg):
    """Logs one line for the job log. msg can hold values from the VM, so
    control characters are escaped and each entry stays on one line that
    starts with "guard: ". The runner prints this log with workflow commands
    stopped, since such a value could otherwise read as one."""
    safe = msg.encode("unicode_escape").decode("ascii")
    stamp = time.strftime("%H:%M:%S", time.gmtime())
    print("guard: %s %s" % (stamp, safe), file=sys.stderr, flush=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def refuse(self, code, why):
        log("refused %s %s: %s" % (self.command, urlsplit(self.path).path, why))
        body = json.dumps({"type": "error", "error": {"type": "permission_error", "message": "factory guard: " + why}}).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.refuse(403, "only POST /v1/messages")

    do_HEAD = do_PUT = do_DELETE = do_PATCH = do_GET

    def do_POST(self):
        global count
        if urlsplit(self.path).path != "/v1/messages":
            return self.refuse(403, "only POST /v1/messages")
        length = self.headers.get("content-length", "")
        if not length.isdigit() or int(length) > MAX_BODY:
            return self.refuse(413, "content-length %r isn't a number up to %d" % (length, MAX_BODY))
        raw = self.rfile.read(int(length))
        try:
            body = json.loads(raw, object_pairs_hook=unique_keys)
            model, max_tokens = body.get("model"), body.get("max_tokens")
        except (ValueError, AttributeError) as e:
            return self.refuse(400, "body isn't a JSON object with unique keys: %s" % e)
        if model != MODEL:
            return self.refuse(403, "model %r isn't %r" % (model, MODEL))
        if not isinstance(max_tokens, int) or max_tokens > MAX_TOKENS:
            return self.refuse(403, "max_tokens %r is over %d" % (max_tokens, MAX_TOKENS))
        # A tool with a type is one the API runs itself (web search, web
        # fetch, code execution), billed on top of the tokens. The CLI's own
        # tools are plain custom tools.
        tools = body.get("tools") or []
        server = sorted({str(t.get("type")) if isinstance(t, dict) else "non-object"
                         for t in tools if not isinstance(t, dict) or t.get("type") not in (None, "custom")})
        if server:
            return self.refuse(403, "server-side tools %s" % ", ".join(server))
        betas = {b.strip() for h in self.headers.get_all("anthropic-beta") or [] for b in h.split(",") if b.strip()}
        if betas - BETAS:
            return self.refuse(403, "anthropic-beta %s" % ", ".join(sorted(betas - BETAS)))
        # Only requests that would reach the model count; a refused one costs
        # nothing.
        with lock:
            count += 1
            n = count
        if n > MAX_REQUESTS:
            return self.refuse(403, "request %d is past this job's cap of %d" % (n, MAX_REQUESTS))
        log("request %d/%d model=%s max_tokens=%d stream=%s" % (n, MAX_REQUESTS, model, max_tokens, body.get("stream")))

        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        up = http.client.HTTPConnection("127.0.0.1", 8788, timeout=900)
        try:
            up.request("POST", self.path, raw, headers)
            resp = up.getresponse()
            self.send_response(resp.status, resp.reason)
            length = resp.getheader("content-length")
            for k, v in resp.getheaders():
                if k.lower() not in HOP:
                    self.send_header(k, v)
            self.send_header("connection", "close")
            # A streamed answer has no length, so it goes out chunked, chunk
            # by chunk as it arrives: the CLI reads events as they come.
            if length is not None:
                self.send_header("content-length", length)
            else:
                self.send_header("transfer-encoding", "chunked")
            self.end_headers()
            while True:
                chunk = resp.read1(65536)
                if not chunk:
                    break
                if length is None:
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                else:
                    self.wfile.write(chunk)
                self.wfile.flush()
            if length is None:
                self.wfile.write(b"0\r\n\r\n")
            if resp.status >= 400:
                log("request %d: upstream answered %d" % (n, resp.status))
        except OSError as e:
            log("request %d: upstream failed: %s" % (n, e))
        finally:
            up.close()
            self.close_connection = True


ThreadingHTTPServer(("0.0.0.0", 8787), Handler).serve_forever()
