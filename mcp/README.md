# FLEX Agent Bridge — MCP server

A dependency-free (Python 3.8+ stdlib only) stdio MCP server that lets an AI
agent read FLEX's in-app state through the [Agent Bridge](../AGENT_BRIDGE.md).

## Prerequisites

1. Build this fork of FLEX into your app/tweak and start the in-app server:
   `[FLEXManager.sharedManager startAgentServer];`
2. Make it reachable from the host. Over USB:
   ```sh
   iproxy 8081 8081
   ```

## Register with Claude Code

```sh
claude mcp add flex \
  --env FLEX_AGENT_URL=http://127.0.0.1:8081 \
  -- python3 "$(pwd)/flex_agent_mcp.py"
```

Or add to a project `.mcp.json`:

```json
{
  "mcpServers": {
    "flex": {
      "command": "python3",
      "args": ["/Users/naif/Documents/flexlist/mcp/flex_agent_mcp.py"],
      "env": {
        "FLEX_AGENT_URL": "http://127.0.0.1:8081",
        "FLEX_AGENT_TOKEN": "",
        "FLEX_AGENT_TIMEOUT": "15"
      }
    }
  }
}
```

## Tools

`flex_info`, `flex_views`, `flex_network`, `flex_network_body`, `flex_defaults`,
`flex_object`, `flex_fs`, `flex_file`, `flex_db_tables`, `flex_db_query`.

See [`../AGENT_BRIDGE.md`](../AGENT_BRIDGE.md) for parameters and the HTTP
endpoints each tool maps to.

## Quick test

Verify the server speaks MCP without a device attached (tool calls will report
the device is unreachable, which is expected):

```sh
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  | python3 flex_agent_mcp.py
```

## Configuration

| Env var              | Default                 | Meaning                                  |
|----------------------|-------------------------|------------------------------------------|
| `FLEX_AGENT_URL`     | `http://127.0.0.1:8081` | Base URL of the in-app server            |
| `FLEX_AGENT_TOKEN`   | _(unset)_               | Sent as the `X-FLEX-Token` header        |
| `FLEX_AGENT_TIMEOUT` | `15`                    | Per-request timeout in seconds           |
