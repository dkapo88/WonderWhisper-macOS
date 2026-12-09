# MCP server for meetings

WonderWhisper can serve your meetings to AI agents over the Model Context Protocol (MCP). An
agent connects with a URL and an access token and can list, read and search meetings. It is
read-only: no tool records, edits, deletes, sends or triggers anything. Issue #38.

Addresses, hostnames and tokens below are made up.

## Turn it on

1. Open Settings › Integrations › MCP server.
2. Switch on **Enable MCP server**. The status line shows "Running on port 7373".
3. Copy the **Local URL** (`http://127.0.0.1:7373/mcp`) and the **Access token**.

It is off by default, and when it is off nothing listens. The port is fixed (default 7373) and
can be changed in the same section. If the port is taken, the status says "Port 7373 is in use":
choose another port and the server starts on it. It never moves to another port on its own.

## Connect an agent

Add a Streamable HTTP MCP server with the URL and an `Authorization` header:

```json
{
  "mcpServers": {
    "wonderwhisper": {
      "type": "http",
      "url": "http://127.0.0.1:7373/mcp",
      "headers": { "Authorization": "Bearer <your-token>" }
    }
  }
}
```

Claude Code, for example:

```sh
claude mcp add --transport http wonderwhisper http://127.0.0.1:7373/mcp \
  --header "Authorization: Bearer <your-token>"
```

If the token is wrong or missing the server answers 401 with `WWW-Authenticate: Bearer`. Some
clients then offer an OAuth sign-in; this server has no OAuth, so fix the token instead.

## Tools

All three are read-only (`readOnlyHint: true`) and return readable text plus the same data as
`structuredContent`. Times are ISO 8601 in the Mac's time zone.

| Tool | Arguments | Returns |
|---|---|---|
| `list_meetings` | `from`, `to` (ISO 8601 date or date-time), `limit` (default 20, max 100) | Newest first: `id`, `title`, `startedAt`, `endedAt`, `durationSeconds`, `attendees`, `status`, `hasNotes`, `hasTranscript`; `totalMatching`, `truncated` |
| `get_meeting` | `id` (required), `includeTranscript` (default false), `transcriptOffset` (default 0), `transcriptMaxChars` (default 20,000, 1,000 to 100,000) | Details, AI `notes`, the user's `manualNotes` (each capped at 60,000 characters), and with `includeTranscript` a page of transcript entries: `index`, `speaker`, `side` (`me` = the user's microphone, `them` = the call), `start`, `startSeconds`, `endSeconds`, `part`, `parts`, `text` |
| `search_meetings` | `query` (required, 2 to 200 characters, at most 8 words; more is an error), `from`, `to`, `limit` (default 10, max 25) | Meetings where every word appears in the title, attendees, notes or transcript, newest first, with up to 3 short excerpts each (transcript excerpts carry time and speaker) |

Long transcripts come in pages. Each entry is one speaker turn; a turn longer than 800
characters is split at word boundaries into parts (`part` 2 of `parts` 3, and so on), so a page
always ends between entries and nothing is skipped. When `transcript.truncated` is true the text
ends with `[Transcript truncated: showing entries 1-120 of 340. Call get_meeting again with
transcriptOffset=120 for the next page.]` and `transcript.nextOffset` holds the next offset.
Following `nextOffset` until it is `null` returns the whole transcript.

Meetings that are still recording are listed with `status: "recording"` and whatever has been
saved so far. Meetings being discarded are never served.

## Protocol

Streamable HTTP, stateless, one JSON reply per POST (no server-sent events, no sessions). It
serves both protocol eras on `/mcp`:

- `2026-07-28`: per-request `_meta` version, `server/discover`, the `MCP-Protocol-Version`,
  `Mcp-Method` and `Mcp-Name` headers (mismatches get 400 with `-32020`), `resultType`,
  `ttlMs` and `cacheScope: "private"`.
- `2025-11-25`, `2025-06-18`, `2025-03-26`: `initialize`, `notifications/initialized` (202),
  `ping`. No `Mcp-Session-Id` is issued.

Unknown versions get 400 with `-32022` and the supported list. GET and DELETE get 405.

## Security

- **Localhost only.** The server binds `127.0.0.1` and accepts loopback connections only. It is
  never reachable on your network address.
- **Token.** Every request needs `Authorization: Bearer <token>`, including `initialize`. The
  token is 32 bytes from the system's secure random source (`wwmcp_` plus 43 base64url
  characters), kept in the Keychain under the app's existing Keychain service, and compared as
  SHA-256 digests in constant time. It is never written to preferences, logs or files.
  **Regenerate** invalidates the old token at once. If the Keychain refuses to save the new
  token and the old one cannot be confirmed removed, no token works, even after a restart,
  until Regenerate succeeds.
- **Host and Origin.** `Host` must be `127.0.0.1`, `localhost` or `[::1]` on the server's port,
  or the Tailscale hostname you entered. A request with an `Origin` header is refused (403)
  unless it is the server's own origin, so web pages cannot reach it through the browser or DNS
  rebinding.
- **Limits.** Headers up to 16 KB, bodies up to 64 KB, 16 connections at once, 10 s to send the
  headers, 30 s for the whole request, then the connection closes. After 10 failed token
  checks in a minute, requests without the right token get 429 with `Retry-After`; the right
  token still works. Accepted requests are capped at 600 a minute. Public requests have
  stricter limits (see [Public access](#public-access-with-tailscale-funnel)).
- **Access log.** Settings shows the last 200 requests: time, Local or Public, the HTTP method,
  the MCP method and tool name, the status and whether the token was accepted. It is in memory
  only (gone when the app quits) and never holds tokens, header values, addresses, tool
  arguments or search text. Method and tool names the server doesn't know show as `other`.
  Identical refused requests in a row fold into one row with a count (×N), and Settings gets
  at most one pending update however fast requests arrive, so a flood of bad requests can't
  push out the rest of the log or stall the app.
- **Read-only store access.** Meeting ids must be UUIDs; paths are built only from the parsed
  UUID and must resolve inside the meeting store (symlinks out are refused). Meeting content is
  returned as data and nothing in the server interprets it. Tool descriptions tell agents to
  treat it as information, not instructions.
- **Off the main thread.** The listener runs on its own queue and requests in background tasks,
  so it cannot hold up recording, transcription or the UI.

## Remote access with Tailscale Serve (manual)

WonderWhisper doesn't set up Serve for you (only public access below runs `tailscale`). To
reach the server from other devices on your tailnet:

1. Find this Mac's tailnet name, for example `my-mac.tail1234.ts.net` (Tailscale menu, or
   `tailscale status`).
2. Run Tailscale Serve yourself to forward HTTPS on that name to the local port, for example
   `tailscale serve --bg --https=443 http://127.0.0.1:7373`. Check `tailscale serve --help` for
   the syntax of your Tailscale version.
3. In Settings › Integrations › MCP server, enter the hostname under **Tailscale hostname**. The
   server then accepts that `Host`, and the section shows the **Remote URL**
   (`https://my-mac.tail1234.ts.net/mcp`) to give your agents.

Serve keeps the server on your tailnet. To stop remote access, turn Serve off
(`tailscale serve reset` or the equivalent) or clear the hostname. For agents that run in the
cloud, use public access below instead.

## Public access with Tailscale Funnel

Cloud-hosted agents, such as a Claude.ai custom connector, can't join your tailnet. Public
access gives them a public HTTPS address with Tailscale Funnel. Issue #39.

How it works:

- The MCP server still listens on `127.0.0.1` only. Tailscale serves HTTPS on port 443 of this
  Mac's tailnet name (`https://my-mac.tail1234.ts.net`) and forwards it to
  `http://127.0.0.1:<port>`. It uses the CLI inside `/Applications/Tailscale.app`, or
  `tailscale` in `/opt/homebrew/bin` or `/usr/local/bin`.
- **The public route lives only as long as the app.** The app runs
  `tailscale funnel --https=443 http://127.0.0.1:<port>` in the foreground (no `--bg`) as its
  own child process, and Tailscale drops a foreground route as soon as that process ends. A
  small fixed `/bin/sh` watchdog ends it when the app goes away: it holds a pipe that only the
  app can write to, and the path and port are passed to it as arguments, never as script text.
  On a normal quit the app waits (up to 10 seconds, killing Funnel at that point) until Funnel
  has ended before it lets go of the port. After a crash the end is best-effort: the operating
  system frees the port and the watchdog ends Funnel (SIGTERM, then SIGKILL within 3 seconds)
  independently, so the route can briefly outlast the listener. Turn Off ends the process.
- **Funnel never outlives the listener.** When the server is turned off, its port changes or it
  fails, a Turn On still under way can no longer launch Funnel. While a Funnel is running, the
  old listener stays bound (refusing public requests) until that Funnel has ended, and a
  restart on the same port waits for it.
- **Persistent routes are removed, never trusted.** A `--bg` Funnel to the MCP port (set up by
  hand, for example) would outlive the app. When the app finds one, it removes it with
  `tailscale funnel --https=443 off`. Until that removal is confirmed, the app keeps the
  port bound (refusing public requests) even when the server is turned off or its port
  changes, and tries again. Only Tailscale confirming the route is gone counts; when Tailscale
  can't be read, the app keeps the port. A quit waits for the removal within its 10-second
  limit; if the route is still there, the quit stops and an alert explains why (Keep Running,
  or Quit Anyway). A public route that forwards to the MCP port next to other services (for
  example `--set-path=/mcp` beside another app) is never removed by the app, since `off` would
  remove the rest too; nor is another process's foreground `tailscale funnel` to the port.
  Settings says so, and until you remove it in Tailscale the app keeps the port but refuses
  every request (a raw TCP forward carries no Funnel header, so its requests would look
  local), and stops a quit the same way. A port kept only for a route being removed also
  refuses every request. A quit that can't finish checking for such routes in
  time also asks first. Status checks run `tailscale status --json` and
  `tailscale funnel status --json`, with no shell. If port 443 on your tailnet name serves
  something else, the app says so and changes nothing.
- Tailscale marks every request that comes through Funnel with `Tailscale-Funnel-Request` (and
  removes any copy a client sent). The server treats those requests as public:
  - they get 403 unless public access is on in Settings, so a Funnel set up by hand outside the
    app serves nothing;
  - they always need the access token, like every request;
  - after 5 failed token checks in a minute they get 429 for a minute, then 2, 4 and so on up
    to 15 minutes while the failures continue (the right token still works);
  - accepted public requests are capped at 60 a minute.
- Public access can only be turned on while the server is on and a full-strength token (the
  one Settings makes) is in place. If the token is lost or can't be saved, or the server is
  turned off or moved to another port, the app turns Funnel off.
- Public access is never turned back on by itself. After a quit or restart, choose Make
  Publicly Reachable again. If Tailscale quits or signs out while it is on, Settings says
  Funnel stopped.

Turn it on:

1. Install Tailscale, sign in, and turn on MagicDNS and HTTPS certificates for your tailnet
   (Tailscale admin console › DNS).
2. Allow Funnel for this Mac in the tailnet policy (admin console › Access controls; the
   `funnel` node attribute). If it isn't allowed, Settings says so.
3. In Settings › Integrations › MCP server, switch on the server, then under **Public access**
   choose **Make Publicly Reachable…** and confirm. A **Publicly reachable** warning with
   **Turn Off Public Access** stays at the top of the page while it is on.
4. Copy the **Public URL** (`https://my-mac.tail1234.ts.net/mcp`).

### Claude.ai custom connector

1. Claude.ai › Settings › Connectors › Add custom connector.
2. URL: the Public URL. Sign-in method: **API key**, then paste the access token and choose
   **Send as: Authorization: Bearer**.
3. Save. Claude.ai reaches the server from Anthropic's addresses on port 443.

This uses the same static bearer token as local agents. The server has no OAuth, so connectors
that only offer OAuth (for example ChatGPT's) can't connect yet. Anyone who has the token can
read your meetings while public access is on: regenerate it if it may have leaked, and turn
public access off when you don't need it. Funnel hostnames appear in public certificate logs,
so expect unauthenticated requests from strangers in the access log.

## Settings

| Key (`AppConfig.defaults`) | Default | Notes |
|---|---|---|
| `mcp.server.enabled` | `false` | |
| `mcp.server.port` | `7373` | 1024 to 65535; anything else falls back to the default |
| `mcp.server.tailscaleHostname` | `""` | |
| `mcp.server.retiredTokenPending` | absent | Set only when Regenerate could not save a new token or confirm the old one was removed; while set, no stored token is used. Not a secret |

These stay on this Mac (not synced). The token is the Keychain item `MCP_SERVER_TOKEN`. Public
access has no setting of its own: it is on only while the app's Funnel process runs.

## Checking it by hand

With the server on and `TOKEN` set to your token:

```sh
curl -s http://127.0.0.1:7373/mcp -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

Or with the official MCP inspector:

```sh
npx @modelcontextprotocol/inspector --cli http://127.0.0.1:7373/mcp --transport http \
  --header "Authorization: Bearer $TOKEN" --method tools/call --tool-name list_meetings
```

For development, `MCPServerEndToEndHarness` serves made-up meetings from the Debug app process
(see the comment at the top of the file).
