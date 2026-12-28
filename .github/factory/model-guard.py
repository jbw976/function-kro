"""The VM's only way to the model: checks each request, then hands it to the
key-holding Caddy proxy on 127.0.0.1:8788 and streams the answer back.

The CLI's own limits (--max-budget-usd) are counted inside the VM, so they
bind only the CLI, and any process in the VM can send requests here. So this
guard limits what any request can ask for and what a job can spend: only POST
/v1/messages and /v1/messages/count_tokens, with a request line that is
exactly one of TARGETS, only the configured model, max_tokens a whole number
from 1 to max_tokens, only the top-level fields in FIELDS (so
nothing that changes the price per token, such as fast mode or a data
residency region), at most max_requests requests per job (retries
included), bodies at most 32 MiB with a Content-Length, no duplicate keys, no
server-side tools, no content the API would fetch itself (a URL or file
source), only the anthropic-beta values the CLI sends in a normal run, and no
new request once the job's answers have cost budget_usd. Anything else gets
an error and a log line. It holds no key.

Cost is counted from the usage each answer reports, at the model's list
prices in the config. The guard reads every answer to its end, even after
the caller hangs up, so a caller can't skip the count by leaving early. An
answer that ends without its final usage (a stream cut off upstream) is
charged its worst case: max_tokens of output, plus the input it reported or,
if it reported none, one token per body byte at the dearest input price.
count_tokens requests aren't billed by the API, so they cost nothing here,
but they count against max_requests.

Requests already in flight when the budget runs out still finish. At most
max_in_flight requests are in flight at once (more wait), which bounds that
overshoot: each one adds at most a full context window of input at the
dearest input price plus max_tokens of output. With claude-opus-5-5's 1M
window, one-hour cache writes at $8 per million and 32000 tokens at $20 per
million, that's $8.64 a request, so a job spends at most budget_usd + 4 x
$8.64 = $40.56. The prices belong to the model, so a model change needs new
prices.

When the model declines a request (the API's safety classifiers end an
answer with stop_reason "refusal", most often over security content), the
review stops there: the guard counts it and forwards nothing more for the
job, from the moment the refusal is read. A reviewer that carried on would be reviewing with part of the change
unread, and the CLI's own way on, a retry on another model, isn't something
this guard allows (run-job.sh turns it off). Requests already in flight
finish, at most max_in_flight - 1 of them.

A caller that stops reading but keeps its connection open is dropped after
TIMEOUT seconds, and its answer is then read to its end and counted like a
hung-up caller's.

Env: MODEL_CONFIG (reviewer/model.json), STATE (a JSON file the guard alone
writes: requests that passed its checks, messages forwarded, count_tokens
forwarded, dollars spent, refusals by kind, upstream_errors (forwarded
requests the upstream refused as malformed or unauthorised), declined
(answers in which the model declined), and active, the requests it
is still handling; the runner's ledger reads it once active is 0, since an
answer can still be arriving after its caller, or the whole VM, is gone, and
a refusal fails the review's status, since a refused request is work the
reviewer didn't get). Logs a line for each refusal, and for each forwarded
request a line when it goes out and one with its cost, to stderr, never the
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
INPUT_PRICE_MAX = max(v for k, v in PRICES.items() if k != "output_tokens")
IN_FLIGHT = threading.BoundedSemaphore(CONFIG["max_in_flight"])
STATE = os.environ["STATE"]
MAX_BODY = 32 << 20
MESSAGES, COUNT = "/v1/messages", "/v1/messages/count_tokens"
# The request lines the agent CLI 2.1.345 sends: either path, bare or with
# ?beta=true. The match is on the whole target as sent, because that is what
# goes on to Caddy: a target that names another host
# (http://other.example/v1/messages) has the right path, but Caddy doesn't
# serve that host, so the API would never see the request the guard charged.
TARGETS = {p + q for p in (MESSAGES, COUNT) for q in ("", "?beta=true")}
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
# count_tokens also gets the beta 2.1.345 sends with it (the CLI counts a big
# file it reads before sending it).
COUNT_BETAS = BETAS | {"token-counting-2024-11-01"}
# Seconds a write to the VM may block before the caller is dropped.
TIMEOUT = 60
# The top-level fields 2.1.345 sent in the same runs, plus tool_choice and
# cache_control, which leave the price per token alone and which the CLI may
# send in turns a stub run doesn't reach, and temperature, which the CLI's side
# queries can send: the API refuses it for claude-opus-5-5 and the CLI then
# resends without it, so it never reaches a billed answer. Everything else is
# refused by name:
# speed and inference_geo bill at a premium the budget doesn't count, and
# others (fallbacks, service_tier, mcp_servers, container) route or bill
# work elsewhere.
# context_management can't start a compaction pass, whose cost would be in
# usage.iterations, which isn't added up here: under the betas above the API
# refuses a compact_20260112 edit with a 400 (one real request through this
# guard, 2026-12-28), and the beta that would allow it isn't on the list.
FIELDS = {
    "cache_control",
    "context_management",
    "max_tokens",
    "messages",
    "metadata",
    "model",
    "output_config",
    "stream",
    "system",
    "temperature",
    "thinking",
    "tool_choice",
    "tools",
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
counted_tokens = 0
spent = 0.0
refused = {}
active = 0
upstream_errors = 0
declined = 0
# Set the moment a refusal is read in an answer, before that answer ends, so
# a request waiting for a slot isn't forwarded in between.
stopped = False
# Upstream answers that mean the request itself was wrong.
MALFORMED = (400, 401, 403, 404, 422)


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
    message_start holds the input side and message_delta the final output
    count, so each field keeps the largest value seen, and final says whether
    the final count arrived."""

    FIELDS = ("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")
    INPUT = ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")

    def __init__(self):
        self.tokens = {}
        self.final = False
        self.declined = False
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
        # A whole answer's usage is final; in a stream only message_delta's is.
        if isinstance(e.get("usage"), dict) and e.get("type") in ("message", "message_delta"):
            self.final = True
        # The model declined: a whole answer says so itself, a stream in its
        # message_delta.
        global stopped
        d = e.get("delta")
        if e.get("stop_reason") == "refusal" or (isinstance(d, dict) and d.get("stop_reason") == "refusal"):
            self.declined = True
            stopped = True

    def feed(self, chunk):
        """Reads the data lines of an event stream as they pass."""
        self.buf += chunk
        while b"\n" in self.buf:
            line, self.buf = self.buf.split(b"\n", 1)
            if line.startswith(b"data:"):
                self.note(line[5:].strip())
        if len(self.buf) > MAX_BODY:
            self.buf = b""

    def input_cost(self):
        """Dollars for the input side at list prices. cache_creation_input_tokens
        counts writes of both cache lifetimes, so the one-hour ones come out of
        it and are priced at their own rate."""
        t = self.tokens
        h1 = min(t.get("cache_creation_1h_input_tokens", 0), t.get("cache_creation_input_tokens", 0))
        return (t.get("input_tokens", 0) * PRICES["input_tokens"]
                + (t.get("cache_creation_input_tokens", 0) - h1) * PRICES["cache_creation_input_tokens"]
                + h1 * PRICES["cache_creation_1h_input_tokens"]
                + t.get("cache_read_input_tokens", 0) * PRICES["cache_read_input_tokens"]) / 1e6

    def cost(self, body_bytes, max_tokens):
        """What the answer cost: its own usage when the final count arrived,
        otherwise the worst case the docstring at the top describes."""
        if self.final:
            return self.input_cost() + self.tokens.get("output_tokens", 0) * PRICES["output_tokens"] / 1e6
        seen_input = any(k in self.tokens for k in self.INPUT)
        cost_in = self.input_cost() if seen_input else body_bytes * INPUT_PRICE_MAX / 1e6
        return cost_in + max_tokens * PRICES["output_tokens"] / 1e6


def save_state():
    """Writes the counts and spend for the runner's ledger. Called with lock
    held."""
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump({"requests": count, "forwarded": forwarded, "count_tokens": counted_tokens,
                   "spent_usd": round(spent, 6), "refused": refused, "active": active,
                   "upstream_errors": upstream_errors, "declined": declined}, f)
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
    control characters are escaped, the line is cut at 400 characters (a
    refused model name can be megabytes), and each entry stays on one line
    that starts with "guard: ". The runner prints this log with workflow
    commands stopped, since such a value could otherwise read as one."""
    safe = msg.encode("unicode_escape").decode("ascii")[:400]
    stamp = time.strftime("%H:%M:%S", time.gmtime())
    print("guard: %s %s" % (stamp, safe), file=sys.stderr, flush=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = TIMEOUT

    def log_message(self, *args):
        pass

    def send_error(self, code, message=None, explain=None):
        """What the HTTP layer turns away before any do_ method runs (a
        method we don't define, an unknown HTTP version, too many or too long
        headers, a first line that isn't a request line) is a refusal like
        ours: counted, under "http", and logged."""
        with lock:
            refused["http"] = refused.get("http", 0) + 1
            save_state()
        log("refused by the HTTP layer with %s: %s" % (code, message))
        super().send_error(code, message, explain)

    def refuse(self, code, kind, why):
        """Refuses the request, counting it under kind, a fixed word of ours
        (why can hold values from the VM)."""
        with lock:
            refused[kind] = refused.get(kind, 0) + 1
            save_state()
        log("refused %s %s: %s" % (self.command, urlsplit(self.path).path, why))
        body = json.dumps({"type": "error", "error": {"type": "permission_error", "message": "factory guard: " + why}}).encode()
        try:
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.send_header("connection", "close")
            self.end_headers()
            self.wfile.write(body)
        except OSError:
            pass

    def do_GET(self):
        self.refuse(403, "path", "only POST /v1/messages and /v1/messages/count_tokens")

    do_HEAD = do_PUT = do_DELETE = do_PATCH = do_GET

    def do_POST(self):
        global active
        with lock:
            active += 1
            save_state()
        try:
            try:
                checked = self.check()
            except Exception as e:  # noqa: BLE001
                # Whatever a request's shape does to the checks, it gets an
                # answer and is counted: a request that only closed the
                # connection would be in no ledger.
                checked = self.refuse(400, "body", "the request couldn't be checked (%s)" % type(e).__name__)
            if checked:
                with IN_FLIGHT:
                    self.forward(*checked)
        finally:
            with lock:
                active -= 1
                save_state()

    def check(self):
        """Checks the request. Returns what forward() needs, or None when it
        refused."""
        if self.path not in TARGETS:
            return self.refuse(403, "path", "only POST /v1/messages and /v1/messages/count_tokens, bare or with ?beta=true")
        path = self.path.partition("?")[0]
        length = self.headers.get("content-length", "")
        # isascii too: isdigit() is true for digits like "\u00b2" that int() won't take.
        if not (length.isascii() and length.isdigit()) or int(length) > MAX_BODY:
            return self.refuse(413, "body size", "content-length %r isn't a number up to %d" % (length, MAX_BODY))
        raw = self.rfile.read(int(length))
        try:
            body = json.loads(raw, object_pairs_hook=unique_keys)
            model, max_tokens = body.get("model"), body.get("max_tokens")
        except (ValueError, AttributeError, RecursionError) as e:
            # RecursionError: a body nested deeper than the parser goes.
            return self.refuse(400, "body", "body isn't a JSON object with unique keys: %s" % (e or type(e).__name__))
        if model != MODEL:
            return self.refuse(403, "model", "model %r isn't %r" % (model, MODEL))
        # count_tokens takes no max_tokens and generates nothing. For a
        # message it must be a whole number from 1 to the cap: an answer
        # without its final usage is charged max_tokens of output, so a
        # negative one would be a negative charge, which takes spend back out
        # of the budget. type() rather than isinstance(), which true passes.
        if path == MESSAGES and (type(max_tokens) is not int or not 1 <= max_tokens <= MAX_TOKENS):
            return self.refuse(403, "max_tokens", "max_tokens %r isn't a whole number from 1 to %d" % (max_tokens, MAX_TOKENS))
        extra = sorted(set(body) - FIELDS)
        if extra:
            return self.refuse(403, "fields", "top-level fields %s" % ", ".join(extra))
        # A tool with a type is one the API runs itself (web search, web
        # fetch, code execution), billed on top of the tokens. The CLI's own
        # tools are plain custom tools.
        tools = body.get("tools") or []
        if not isinstance(tools, list):
            return self.refuse(400, "body", "tools isn't a list")
        server = sorted({str(t.get("type")) if isinstance(t, dict) else "non-object"
                         for t in tools if not isinstance(t, dict) or t.get("type") not in (None, "custom")})
        if server:
            return self.refuse(403, "server-side tools", "server-side tools %s" % ", ".join(server))
        betas = {b.strip() for h in self.headers.get_all("anthropic-beta") or [] for b in h.split(",") if b.strip()}
        allowed = COUNT_BETAS if path == COUNT else BETAS
        if betas - allowed:
            return self.refuse(403, "anthropic-beta", "anthropic-beta %s" % ", ".join(sorted(betas - allowed)))
        try:
            fetched = fetches([body.get("messages"), body.get("system")])
        except RecursionError:
            return self.refuse(400, "body", "body is nested too deeply to check")
        if fetched:
            return self.refuse(403, "source", "a content block has a URL or file source, which the API would fetch")
        return path, raw, body

    def forward(self, path, raw, body):
        global count, forwarded, counted_tokens, spent, upstream_errors, declined
        # Requests that pass the checks above count, refused for the budget
        # or not, so the count cap still holds once the budget is spent.
        with lock:
            count += 1
            n, so_far = count, spent
            save_state()
        if n > MAX_REQUESTS:
            return self.refuse(403, "request cap", "request %d is past this job's cap of %d" % (n, MAX_REQUESTS))
        if so_far >= BUDGET:
            return self.refuse(403, "budget", "this job's answers have cost $%.2f, past its budget of $%.2f" % (so_far, BUDGET))
        if stopped:
            return self.refuse(403, "declined", "the model declined an earlier request of this job, so the review has stopped")
        with lock:
            if path == MESSAGES:
                forwarded += 1
            else:
                counted_tokens += 1
            save_state()
        if path == MESSAGES:
            log("request %d/%d model=%s max_tokens=%d stream=%s" % (n, MAX_REQUESTS, body["model"], body["max_tokens"],
                                                                     body.get("stream")))
        else:
            log("request %d/%d count_tokens model=%s" % (n, MAX_REQUESTS, body["model"]))

        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        up = http.client.HTTPConnection("127.0.0.1", 8788, timeout=900)
        usage = Usage()
        status = None
        sent = False
        # caller: whether the VM's side is still there to write to. When a
        # write fails, the answer is still read to its end and counted.
        caller = True

        def relay(data):
            nonlocal caller
            if not caller:
                return
            try:
                self.wfile.write(data)
                self.wfile.flush()
            except OSError:
                caller = False
                log("request %d: the caller hung up or stopped reading; reading the answer to its end to count it" % n)

        try:
            up.request("POST", self.path, raw, headers)
            sent = True
            resp = up.getresponse()
            status = resp.status
            length = resp.getheader("content-length")
            try:
                self.send_response(resp.status, resp.reason)
                for k, v in resp.getheaders():
                    if k.lower() not in HOP:
                        self.send_header(k, v)
                self.send_header("connection", "close")
                # A streamed answer has no length, so it goes out chunked,
                # chunk by chunk as it arrives: the CLI reads events as they
                # come.
                if length is not None:
                    self.send_header("content-length", length)
                else:
                    self.send_header("transfer-encoding", "chunked")
                self.end_headers()
            except OSError:
                caller = False
                log("request %d: the caller hung up or stopped reading; reading the answer to its end to count it" % n)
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
                relay(chunk if length is not None else b"%x\r\n%s\r\n" % (len(chunk), chunk))
            if length is None:
                relay(b"0\r\n\r\n")
            if not streamed:
                usage.note(whole)
            if resp.status >= 400:
                log("request %d: upstream answered %d" % (n, resp.status))
        except OSError as e:
            log("request %d: upstream failed: %s" % (n, e))
        finally:
            up.close()
            self.close_connection = True
            # The API bills a successful answer, not an error, and never a
            # count. A successful answer without its final usage, or a request
            # that reached the upstream but got no answer back, is charged its
            # worst case (Usage.cost).
            cost = 0.0
            if path == MESSAGES and sent and (status is None or status < 300):
                cost = usage.cost(len(raw), body["max_tokens"])
                if not usage.final:
                    log("request %d: the answer ended without its final usage; charged its worst case" % n)
            # The budget check compares against spent, so spent never goes
            # down, whatever a request or an answer claims.
            cost = max(cost, 0.0)
            with lock:
                spent += cost
                total = spent
                # A forwarded request the upstream refused as malformed or
                # unauthorised costs nothing, so spend can't show it. The
                # CLI's own requests are well formed, so a count here is a
                # sign that something else is calling. Not counted: the
                # upstream's own trouble (429, 500, 529, no answer), which the
                # CLI meets on a busy day and retries, and a request with
                # temperature, the one field of the CLI's the API is known to
                # refuse (FIELDS).
                if status in MALFORMED and "temperature" not in body:
                    upstream_errors += 1
                if usage.declined:
                    declined += 1
                save_state()
            log("request %d: cost $%.4f, job total $%.4f" % (n, cost, total))
            if usage.declined:
                log("request %d: the model declined (stop_reason refusal); nothing more is forwarded for this job" % n)


with lock:
    save_state()
# Every address, because vm0 doesn't exist yet when this starts. proxy.sh
# drops port 8787 on every interface but loopback before starting it, and
# vm-run.sh then lets vm0 in.
ThreadingHTTPServer(("0.0.0.0", 8787), Handler).serve_forever()
