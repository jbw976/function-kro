"""The VM's only way to the model: checks each request, then hands it to the
key-holding Caddy proxy on 127.0.0.1:8788 and streams the answer back.

The CLI's own limits (--max-budget-usd) are counted inside the VM, so they
bind only the CLI, and any process in the VM can send requests here. So this
guard limits what any request can ask for and what a job can spend: only POST
/v1/messages, only the configured model, max_tokens at most max_tokens, at
most max_requests requests per job (retries included), bodies at most 32 MiB
with a Content-Length, no duplicate keys, no server-side tools, no content
the API would fetch itself (a URL or file source), only the anthropic-beta
values the CLI sends in a normal run, and no new request once the job's
answers have cost budget_usd. Anything else gets an error and a log line. It
holds no key.

Cost is counted from the usage each answer reports, at the model's list
prices in the config, so requests already in flight when the budget runs out
still finish. At most max_in_flight requests are in flight at once (more
wait), which bounds that overshoot: each one can add at most a full context
window of input plus max_tokens of output. The prices belong to the model, so
a model change needs new prices.

Env: MODEL_CONFIG (reviewer/model.json), STATE (a JSON file the guard alone
writes: requests that passed its checks, requests forwarded, dollars spent;
the runner's ledger reads it). Logs one line per request to stderr, never the
body. The job log is public, so the runner prints this log with workflow
commands stopped.
"""

import http.client
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

with open(os.environ["MODEL_CONFIG"]) as f:
    CONFIG = json.load(f)
MODEL = CONFIG["model"]
MAX_TOKENS = CONFIG["max_tokens"]
MAX_REQUESTS = CONFIG["max_requests"]
BUDGET = CONFIG["budget_usd"]
PRICES = CONFIG["prices_per_million"]
IN_FLIGHT = threading.BoundedSemaphore(CONFIG["max_in_flight"])
STATE = os.environ["STATE"]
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
# accept-encoding goes too, so answers come back uncompressed and their usage
# can be read.
HOP = {"connection", "keep-alive", "transfer-encoding", "te", "upgrade", "proxy-connection", "host", "content-length",
       "accept-encoding"}
# Content the API can take a reference to and fetch itself; the rest is
# inline. An uploaded file also needs the files beta, which BETAS leaves out.
INLINE_SOURCES = {"base64", "text", "content"}

lock = threading.Lock()
count = 0
forwarded = 0
spent = 0.0


def fetches(o):
    """Whether any content block in o has a source the API would fetch: a URL
    or an uploaded file. A fetched URL is a way out of the VM. A tool call's
    input is the model's own arguments, which the API never fetches, so it's
    skipped: a tool can take a parameter named source."""
    if isinstance(o, dict):
        src = o.get("source")
        if isinstance(src, dict) and src.get("type") not in INLINE_SOURCES:
            return True
        return any(fetches(v) for k, v in o.items() if not (k == "input" and o.get("type") == "tool_use"))
    if isinstance(o, list):
        return any(fetches(v) for v in o)
    return False


class Usage:
    """The usage one answer reports, from its JSON body or its event stream.
    message_start holds the input side and message_delta the running output
    count, so each field keeps the largest value seen."""

    FIELDS = ("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")

    def __init__(self):
        self.tokens = {}
        self.buf = b""

    def keep(self, k, v):
        if isinstance(v, int) and v > self.tokens.get(k, 0):
            self.tokens[k] = v

    def note(self, data):
        try:
            e = json.loads(data)
        except ValueError:
            return
        if not isinstance(e, dict):
            return
        m = e.get("message")
        for u in (e.get("usage"), m.get("usage") if isinstance(m, dict) else None):
            if isinstance(u, dict):
                for k in self.FIELDS:
                    self.keep(k, u.get(k))
                cc = u.get("cache_creation")
                if isinstance(cc, dict):
                    self.keep("cache_creation_1h_input_tokens", cc.get("ephemeral_1h_input_tokens"))

    def feed(self, chunk):
        """Reads the data lines of an event stream as they pass."""
        self.buf += chunk
        while b"\n" in self.buf:
            line, self.buf = self.buf.split(b"\n", 1)
            if line.startswith(b"data:"):
                self.note(line[5:].strip())
        if len(self.buf) > MAX_BODY:
            self.buf = b""

    def cost(self):
        """Dollars at list prices. cache_creation_input_tokens counts writes of
        both cache lifetimes, so the one-hour ones come out of it and are
        priced at their own rate."""
        t = self.tokens
        h1 = min(t.get("cache_creation_1h_input_tokens", 0), t.get("cache_creation_input_tokens", 0))
        return (t.get("input_tokens", 0) * PRICES["input_tokens"]
                + t.get("output_tokens", 0) * PRICES["output_tokens"]
                + (t.get("cache_creation_input_tokens", 0) - h1) * PRICES["cache_creation_input_tokens"]
                + h1 * PRICES["cache_creation_1h_input_tokens"]
                + t.get("cache_read_input_tokens", 0) * PRICES["cache_read_input_tokens"]) / 1e6


def save_state():
    """Writes the counts and spend for the runner's ledger. Called with lock
    held."""
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"requests": count, "forwarded": forwarded, "spent_usd": round(spent, 6)}, f)
    os.replace(tmp, STATE)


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
        try:
            fetched = fetches([body.get("messages"), body.get("system")])
        except RecursionError:
            return self.refuse(400, "body is nested too deeply to check")
        if fetched:
            return self.refuse(403, "a content block has a URL or file source, which the API would fetch")
        with IN_FLIGHT:
            self.forward(raw, body)

    def forward(self, raw, body):
        global count, forwarded, spent
        # Requests that pass the checks above count, refused for the budget
        # or not, so the count cap still holds once the budget is spent.
        with lock:
            count += 1
            n, so_far = count, spent
            save_state()
        if n > MAX_REQUESTS:
            return self.refuse(403, "request %d is past this job's cap of %d" % (n, MAX_REQUESTS))
        if so_far >= BUDGET:
            return self.refuse(403, "this job's answers have cost $%.2f, past its budget of $%.2f" % (so_far, BUDGET))
        with lock:
            forwarded += 1
            save_state()
        log("request %d/%d model=%s max_tokens=%d stream=%s" % (n, MAX_REQUESTS, body["model"], body["max_tokens"],
                                                                 body.get("stream")))

        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        up = http.client.HTTPConnection("127.0.0.1", 8788, timeout=900)
        usage = Usage()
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
            streamed = "text/event-stream" in (resp.getheader("content-type") or "")
            whole = b""
            while True:
                chunk = resp.read1(65536)
                if not chunk:
                    break
                if streamed:
                    usage.feed(chunk)
                elif len(whole) <= MAX_BODY:
                    whole += chunk
                if length is None:
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                else:
                    self.wfile.write(chunk)
                self.wfile.flush()
            if length is None:
                self.wfile.write(b"0\r\n\r\n")
            if not streamed:
                usage.note(whole)
            if resp.status >= 400:
                log("request %d: upstream answered %d" % (n, resp.status))
        except OSError as e:
            log("request %d: upstream failed: %s" % (n, e))
        finally:
            up.close()
            self.close_connection = True
            # Whatever the answer reported before it ended counts.
            with lock:
                spent += usage.cost()
                total = spent
                save_state()
            log("request %d: cost $%.4f, job total $%.4f" % (n, usage.cost(), total))


with lock:
    save_state()
# Every address, because vm0 doesn't exist yet when this starts. proxy.sh
# drops port 8787 on every interface but loopback before starting it, and
# vm-run.sh then lets vm0 in.
ThreadingHTTPServer(("0.0.0.0", 8787), Handler).serve_forever()
