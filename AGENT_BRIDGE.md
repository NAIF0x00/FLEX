# FLEX Agent Bridge

Let an **AI agent query FLEX instead of a human driving the GUI toolbar.**

FLEX normally surfaces an app's state through an on-screen toolbar meant for a
person. The Agent Bridge exposes that same state — view hierarchy, network log,
`NSUserDefaults`, live objects, the filesystem, and SQLite databases — through a
small **HTTP/JSON server embedded in the app**, plus a **host-side MCP server**
so an agent (e.g. Claude Code) can call FLEX as native tools.

```
AI agent ──MCP──▶ flex_agent_mcp.py ──HTTP──▶ FLEXAgentServer (inside the app) ──▶ FLEX
   (host)            (host)                       (device)
```

This was built on top of standard FLEX, the open-source engine that the
FlexList tweak injects system-wide. To get an agent-readable FlexList, build
this fork and start the server from your injection point (below).

---

## 1. In-app server

### Enable it

After FLEX is loaded, start the server once:

```objc
#import <FLEX/FLEX.h>

// Default: port 8081, loopback-only (reach it via a USB port-forward), no auth.
[FLEXManager.sharedManager startAgentServer];

// Or configure fully:
NSError *error = nil;
[FLEXManager.sharedManager startAgentServerOnPort:8081
                                     loopbackOnly:YES
                                        authToken:@"my-secret"
                                            error:&error];

[FLEXManager.sharedManager stopAgentServer];
```

- **App embedding FLEX:** call this in `-application:didFinishLaunchingWithOptions:`.
- **Tweak / FlexList-style injection:** call it from your dylib once the app
  has finished launching (e.g. a `%ctor` that dispatches to the main queue, or
  after you trigger FLEX). The call is safe to make once per process.

### Security model

- **`loopbackOnly` (default `YES`)** binds `127.0.0.1` only. Nothing on the
  network can reach it; the agent connects over a USB port-forward. Recommended.
- Set `loopbackOnly:NO` to bind all interfaces for Wi-Fi access (development
  networks only — there is no transport encryption).
- **`authToken`** requires every request to carry a matching `X-FLEX-Token`
  header; otherwise the server returns `401`.
- The bridge is **read-only**: it never mutates app state. It can, however, read
  anything in the app sandbox (files, DBs, defaults, object memory). Treat it
  like any other debugging hook and never ship it in a release build.

### Connect over USB

Use `iproxy` (from `libimobiledevice`) to forward a host port to the device:

```sh
iproxy 8081 8081          # host:8081  ->  device:8081
curl http://127.0.0.1:8081/flex/info
```

---

## 2. HTTP endpoints

All responses are JSON. Errors are `{"error": "..."}` with a 4xx/5xx status.

| Method & path            | Params                                   | Returns |
|--------------------------|------------------------------------------|---------|
| `GET /`                  | —                                        | Endpoint index |
| `GET /flex/info`         | —                                        | Bundle id, version, sandbox path, device/OS, key window & root VC classes |
| `GET /flex/views`        | `max_depth` (int, def 25), `frames` (`0/1`) | View hierarchy tree (class, address, frame, text, accessibility, owning VC) |
| `GET /flex/network`      | `limit` (def 50), `q` (filter)           | Recorded HTTP transactions (newest first) |
| `GET /flex/network/body` | `id` (required)                          | Full headers + decoded request/response bodies |
| `GET /flex/defaults`     | `key`, `suite`                           | `NSUserDefaults` values (all, one key, or a named suite) |
| `GET /flex/object`       | `ptr=0x...` **or** `ref=app\|delegate\|keyWindow\|rootVC` | Class, description, ivars & properties with values (up the class chain) |
| `GET /flex/fs`           | `path` (def: sandbox home)               | Directory listing or file stat |
| `GET /flex/file`         | `path` (required), `max_bytes`           | File contents (UTF-8 text or base64) |
| `GET /flex/db/tables`    | `path` (required)                        | SQLite table names |
| `GET /flex/db/query`     | `path` (required), `table` **or** `sql`  | Columns + keyed rows. Raw SQL may also be sent as the POST body. |

**Following references:** `flex_views` and `flex_object` return an `address`
(e.g. `0x10c3a2400`) for each object. Pass it back as `flex_object?ptr=0x...`
to drill in. Unknown nested values are summarized as
`{"__class__", "__address__", "description"}` so the agent can keep navigating.

### Examples

```sh
curl 'http://127.0.0.1:8081/flex/views?max_depth=4'
curl 'http://127.0.0.1:8081/flex/network?limit=10&q=api'
curl 'http://127.0.0.1:8081/flex/network/body?id=ABC-123'
curl 'http://127.0.0.1:8081/flex/object?ref=rootVC'
curl 'http://127.0.0.1:8081/flex/db/query?path=/var/.../app.sqlite&table=ZUSER'
curl -X POST --data 'SELECT count(*) FROM ZUSER' \
     'http://127.0.0.1:8081/flex/db/query?path=/var/.../app.sqlite'
```

---

## 3. MCP server (for Claude Code & other agents)

`mcp/flex_agent_mcp.py` is a dependency-free (stdlib-only) stdio MCP server that
exposes one tool per capability: `flex_info`, `flex_views`, `flex_network`,
`flex_network_body`, `flex_defaults`, `flex_object`, `flex_fs`, `flex_file`,
`flex_db_tables`, `flex_db_query`.

Register it with Claude Code:

```sh
claude mcp add flex \
  --env FLEX_AGENT_URL=http://127.0.0.1:8081 \
  --env FLEX_AGENT_TOKEN=my-secret \
  -- python3 /Users/naif/Documents/flexlist/mcp/flex_agent_mcp.py
```

Or add it to a project `.mcp.json` — see [`mcp/README.md`](mcp/README.md).

| Env var              | Default                  | Meaning |
|----------------------|--------------------------|---------|
| `FLEX_AGENT_URL`     | `http://127.0.0.1:8081`  | Base URL of the in-app server (after `iproxy`) |
| `FLEX_AGENT_TOKEN`   | _(unset)_                | Sent as `X-FLEX-Token` |
| `FLEX_AGENT_TIMEOUT` | `15`                     | Per-request timeout (seconds) |

Once registered, just ask the agent things like *"what's on screen right now?"*,
*"show the last failed network request"*, or *"dump the ZUSER table from the
app's Core Data store"* and it will call these tools.

---

## 4. Source layout

| File | Role |
|------|------|
| `Classes/AgentBridge/FLEXAgentServer.{h,m}` | Generic, dependency-free HTTP/1.1 server (POSIX sockets + GCD) |
| `Classes/AgentBridge/FLEXAgentBridge.{h,m}` | Routes requests → JSON, reusing FLEX's own data sources |
| `Classes/Manager/FLEXManager+Agent.{h,m}`   | Public `startAgentServer…` / `stopAgentServer` API |
| `mcp/flex_agent_mcp.py`                      | Host-side MCP server proxying to the in-app endpoints |

The bridge reuses existing FLEX internals (`FLEXNetworkRecorder`, `FLEXMirror`,
`FLEXRuntimeUtility`, `FLEXSQLiteDatabaseManager`, `FLEXUtility`) rather than
reimplementing them, so it stays consistent with the GUI.
