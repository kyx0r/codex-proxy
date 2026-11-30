# Standalone Codex subscription adapter

`codex-proxy.c` exposes a local Chat Completions endpoint backed by a ChatGPT
subscription. It performs device-code login, refreshes its own credentials,
and translates HTTP requests directly. It does not execute or require Codex,
Node, Python, or an editor process. Nextvi continues to use HTTP and executes
its own `ex` tools.

This uses the **undocumented Codex subscription backend**, not the public
OpenAI API. Backend or authentication changes may require updating the adapter.
It does not establish an officially supported third-party subscription API.

## Build

Requires a C99 compiler, POSIX sockets and file APIs, libcurl 7.32 or newer with
TLS support, and cJSON. Linux is tested; macOS and BSD portability is intended
but not tested. Native Windows is not implemented.

From this directory:

```sh
./build.sh
```

The script creates `codex-proxy` beside the source files and can be invoked from
any directory. It uses pkg-config for libcurl flags when available, falling back
to `-lcurl`. Override `CC`, `CPPFLAGS`, `CFLAGS`, `LDFLAGS`, or `LDLIBS` as needed:

```sh
CC=clang CFLAGS='-O0 -g -Wall -Wextra' ./build.sh
```

To move the program into a separate project, copy `build.sh`, `codex-proxy.c`,
`cJSON.c`, and `cJSON.h`. There are no editor dependencies or editor build changes.

## Login and run

```sh
./codex-proxy login
./codex-proxy serve --model YOUR_CODEX_MODEL_ID
# Optional default reasoning effort:
./codex-proxy serve --model YOUR_CODEX_MODEL_ID --reasoning-effort high
```

`login` prints a browser URL and a one-time code. Sign in using your ChatGPT
account. Device-code login must be enabled in your ChatGPT security settings
or workspace permissions. There is no browser callback server or Codex binary.
The model must be available to your account; the adapter does not discover
available models or substitute another model.

Credentials are stored in `$HOME/.codex-proxy.json`, created with mode 0600 and
replaced atomically after refresh. They are independent of Codex CLI credentials.
Do not copy a shared refresh token into this file. `--auth-file PATH` selects
another file; its parent directory must already exist. A sibling `.lock` file
prevents concurrent login/serve processes from rotating the same credentials.
Stop the server before logging in again.

The server listens on `127.0.0.1:8080` by default. Use `--host IPv4` to bind
another IPv4 address (or `0.0.0.0` for all IPv4 interfaces) and `--port PORT`
to choose a port, for example:

```sh
CODEX_PROXY_KEY=your-secret-key ./codex-proxy serve --host 192.168.1.10 --port 8080
```

The default bearer key is `local`, matching Nextvi's existing LOCAL configuration.
If exposing the server to other machines, set a strong `CODEX_PROXY_KEY` and
configure the same key in clients. HTTP traffic is unencrypted; use a trusted
network or a TLS reverse proxy. This key is unrelated to subscription tokens.

Nextvi's current configuration already matches:

```c
static char *api_key = "local";
static char *endpoint = "http://127.0.0.1:8080/v1/chat/completions";
static char *request_extra = "{}";
```

For remote clients, set their endpoint to `http://<server-ip>:8080/v1/chat/completions`
and use the configured bearer key.

`--model` supplies the model when the HTTP request omits it.
`--reasoning-effort` supplies the effort when the request omits `reasoning_effort`.
Client values take precedence over these defaults; Nextvi can send either field
through `request_extra`. If neither the flag nor the request supplies an effort,
the backend uses its default. Supported effort levels depend on the model and
are validated by the backend. There is no need to change the harness protocol.

## Supported requests

- `POST /v1/chat/completions`: non-streaming JSON responses, text messages,
  function tools, multiple calls, and `role: "tool"` follow-ups.
- Request fields: `model`, `messages`, `tools`, `stream` (false or omitted),
  `reasoning_effort`, and `tool_choice` (`auto`, `none`, or `required`).
- `GET /health`: process health only; it does not verify subscription access.
- `GET /v1/models`: lists only the configured default model, not account
  availability. Empty when no default is configured.

Requests other than `/health` require `Authorization: Bearer <local key>`.
Send `Content-Length`; chunked request bodies and browser Origin headers are
rejected. One request is served at a time. Limits are 16 KiB of HTTP headers
and 32 MiB for each request body and accumulated upstream response stream.
Request reads have a 15-second deadline. `--timeout SECONDS` controls the
upstream request timeout (default 300). Closing the HTTP client cancels the
upstream transfer when libcurl next checks progress.

Although responses to Nextvi are non-streaming, the subscription backend uses
SSE. The adapter collects completed output items and uses them when the terminal
event omits its output or leaves it empty. It waits for a complete terminal
response. Failed, truncated,
and incomplete streams return errors without partially executable tool calls.
It does not automatically retry model requests except once following HTTP 401
and a successful token refresh. HTTP 429 is returned to the caller.

Assistant messages can include `reasoning_content` (a summary) and the
nonstandard `codex_reasoning` array (opaque encrypted reasoning items). Clients
should replay the whole assistant message. Nextvi already preserves it.
The adapter replays encrypted reasoning on subsequent tool rounds without
storing conversation state. Do not print or edit the opaque items.

Images, audio, downstream SSE, tool execution, model discovery, and general
Chat Completions compatibility are outside this small adapter's scope.
Unsupported top-level request fields return HTTP 400.

## Anthropic backend

`--backend anthropic` makes the same binary relay the Anthropic Messages API
instead of translating Chat Completions:

```sh
./codex-proxy login --backend anthropic
./codex-proxy serve --backend anthropic --model claude-opus-4-5-20251101 \
    --reasoning-effort medium
```

- Credentials are kept in `$HOME/.anthropic-proxy.json` (mode 0600, with a
  sibling `.lock` file). The server refreshes an expired token before sending
  and retries one request after an upstream HTTP 401.
- Anthropic gates models by Claude Code version. Requests carry the OAuth user
  agent `claude-cli/2.1.280 (external, cli)`; set `CODEX_PROXY_CLAUDE_VERSION`
  to raise it when a newer model demands a newer client.
- `POST /v1/messages` and `POST /v1/messages/count_tokens` are relayed verbatim:
  upstream status and body are returned unchanged, `"stream": true` is passed
  through as `text/event-stream`, and upstream errors keep their own shape.
- Query strings such as `?beta=true` are ignored; any other
  `/v1/messages` sub-path returns HTTP 404.
- `max_tokens` is required for `/v1/messages`; it is read but not forwarded for
  `count_tokens`.
- `tools` entries in Chat Completions form (`{"type":"function","function":{...}}`)
  are rewritten to the Messages form before relaying: `name` and `description`
  move out, and `parameters` (or an existing `input_schema`) becomes
  `input_schema`. Tools already in Messages form are left alone.
- `--model` supplies a missing model. `--reasoning-effort` (`minimal` and `low`
  mean a 1024 token budget, `medium` 8000, `high` 16000) or `--thinking-budget N`
  injects extended thinking when the request has none. The budget is clamped to
  fit `max_tokens`, and thinking is omitted when fewer than 1024 tokens would
  remain. An explicit `thinking` field is left untouched.
- A malformed JSON body, or one that is not an object, returns HTTP 400
  `{"error":{"type":"invalid_request_error","message":...},"type":"error"}`;
  every other field is relayed without local validation.
- Errors generated by the proxy itself use the Anthropic shape
  `{"type":"error","error":{"type":...,"message":...}}`. `GET /health`,
  `GET /v1/models`, and the local bearer key behave as described above.
- `--upstream-anthropic URL` overrides the Messages endpoint for mock servers.

## Diagnostics and testing

`--upstream URL` and `--auth-base URL` permit endpoint overrides, including a
local mock server. HTTPS is required except for `localhost` or `127.0.0.1` HTTP
URLs. Redirects are not followed. Credentials are sent to the configured
endpoints, so use overrides only for endpoints you control.

Verified locally with GCC, Clang, AddressSanitizer, UndefinedBehaviorSanitizer,
and a mock HTTP service: device polling and token exchange, refresh before
expiry and after 401, credential persistence and locking, multiple tool calls
and follow-ups, reasoning replay, SSE parsing, HTTP errors, fragmented requests,
100-continue, and cancellation. A live subscription request with `gpt-6-luna`
also passed. Regression cases cover empty, null, and omitted terminal output,
reordered and repeated completed items, and truncated streams after tool output.

Protocol references inspected during implementation:

- [OpenAI authentication documentation](https://learn.chatgpt.com/docs/auth)
- [CLIProxyAPI device login](https://github.com/router-for-me/CLIProxyAPI/blob/main/sdk/auth/codex_device.go)
- [CLIProxyAPI request translation](https://github.com/router-for-me/CLIProxyAPI/blob/main/internal/translator/codex/openai/chat-completions/codex_openai_request.go)
- [cezar's C backend](https://github.com/douglascorrea/cezar/blob/master/src/codex_provider.c)

These are protocol references, not dependencies. The implementation is separate;
cJSON retains its own license in its source files.

## Claude Code attribution (Anthropic backend)

A claude.ai OAuth token (sk-ant-oat01-...) is metered by the tier bound to the
token, not by the model name: Pro plan tokens report
`rateLimitTier: default_claude_ai` (see `~/.claude/.credentials.json`). Asked
plainly, that tier answers 200 for `claude-haiku-4-5` and
`429 rate_limit_error` for `claude-sonnet-4-5` and `claude-opus-5-5`, with
`x-should-retry: true` and no `Retry-After`. Re-login does not change this:
a fresh token lands in the same tier, and Claude Code own access token posted
straight to `api.anthropic.com/v1/messages` 429s the same way.

What Claude Code does differently is not a signature. It puts
`x-anthropic-billing-header: cc_version=...; cc_entrypoint=cli; cch=...;`
as the *first block of its system prompt*, and the gateway bills the request
against the Claude Code allowance: with that line a Pro token returns 200 for
opus and sonnet, without it 429. The proxy prepends the same line, reusing
CODEX_PROXY_CLAUDE_VERSION and a `cch` that is fixed per process, in front of
whatever system text the client sent; `CODEX_PROXY_CC_BILLING=` (empty, or `0`)
leaves it out and puts the request back in the plain subscription bucket.
Neither the `?beta=true` query form nor that billing line as an HTTP header has
any effect. The
`anthropic-beta: oauth-2025-04-20` header and `claude-cli/...` User-Agent
decide only whether a request authenticates: without them it is
`401 authentication_error` ("x-api-key header is required"); with them it
authenticates and is then metered.

## Prompt caching (Anthropic backend)

An agent loop resends the same system prompt and tool list on every tool
round.  The Messages API bills a cached prefix that ends at a
`"cache_control": {"type": "ephemeral"}` breakpoint, so the gateway keeps the
breakpoint at the end of the transcript: `openai_cache()` marks the last
`tools` entry and the last `system` block, and `openai_cache_messages()`
marks the newest block of the newest message, which is where a tool round
adds its text.  Marks sit on blocks, never on a whole message, and blocks
that hold `thinking`, `redacted_thinking` or empty text are left alone.

Four breakpoints is the most a request may carry, counting the marks the
client sent itself: the marks are added tools, system, second to last
position, newest block, and the process stops when the budget is used, so a
client that already set four marks gets no extra mark from us.  Marks on
`tools` and on `system` blocks answer a wrong field there with HTTP 400
(`system.1.cache_control.ephemeral.scope: Extra inputs are not permitted`)
and measured here they never billed on their own; they stay because a prefix
that runs through them cannot be confirmed unbilled on every model, and a
breakpoint that is not billed costs nothing.  The breakpoint must also sit
behind the model minimum, measured at about 1024 tokens on Sonnet and about
4096 on Opus and Haiku; a mark under the floor is accepted and bills nothing.

A mark only on the newest block throws the cache away in the shape nextvi
actually sends, where a large tool result is followed by rounds of small
blocks: the new newest block no longer contains the prefix the old newest
block pinned, so every round rewrites the whole conversation at 1.25x.  So
when the newest block sits more than `CACHE_LOOKBACK` (16) blocks behind the
mark closest to it, a second mark is dropped 16 blocks back.  The old prefix
then stays pinned while the round appends its few blocks in front of it, and
the newest mark still bills the tail.

Two knobs.  `CODEX_PROXY_CACHE_TTL=1h` asks for the one hour TTL on the tools
and system marks; that needs `--beta extended-cache-ttl-2025-04-11` on the
request, and without the beta the proxy says so on stderr and stays at 5m.
The rolling mark on the transcript is always 5m, since it moves every round.
`CODEX_PROXY_CCH=hex` overrides the `cch` field of the Claude Code billing
line, which is otherwise derived from the Claude Code version and fixed for
the life of the process (`cache_nonce()`); it used to carry
`time(NULL) ^ request pointer`, which rewrote the first cached system line on
every request.  `CODEX_PROXY_CACHE=0` drops every mark, and
`CODEX_PROXY_CC_BILLING=0` drops the billing line itself.

To watch the counters, start the proxy with `CODEX_PROXY_DEBUG_USAGE=1`: each
request logs `upstream usage http 200: input N cache_read N cache_write N
output N uncached NN%` to stderr, reading the counters from the SSE body when
the request streams, and a request that rewrote more than half of its input
at 1.25x gets a `cache miss` line saying how many tokens went unread.  The
same flag logs `upstream prefix: tools HASH system HASH`, the hash of the
tools and system blocks as they left the gateway: two rounds that should hit
the cache must show the same pair.  Chat Completions clients get the same
numbers back: cached tokens are added to `prompt_tokens` and reported as
`usage.prompt_tokens_details.cached_tokens`.  `CODEX_PROXY_DEBUG_REQ=/tmp/req.json`
also writes the exact outbound body and its headers to `/tmp/req.json[.hdrs]`,
which is how the placements above were measured.

`./test.sh` proves the loop end to end: one long marked prompt billed
`cache_write 5378` on its first round and `cache_read 5378` on its second.
It then runs an offline suite against a mock Messages endpoint - a second
proxy started with `--upstream-anthropic` pointing at it - that replays usage
the way a cache does, and checks that a native body with array `system` and
array message `content` is passed through with only its own breakpoints, that
a second round reads back what the first one wrote, that the blocks after a
large tool result enter the cache, that four client breakpoints leave no room
for another mark, and that `cch` survives a restart.  Those need no
credentials, so the request shape stays covered when the subscription is
rate limited.
