# Claude.ai connector

A tiny Cloudflare Worker that lets Claude on claude.ai read what the app knows from Apple
Health and Oura: every workout (any kind, any app or the watch), steps, exercise minutes,
active calories, weight, sleep, readiness and HRV. About 120 days, replaced on every sync.

```
iPhone app --POST /ingest--> Worker (KV) <--MCP /mcp/<link>-- claude.ai
```

- **No accounts.** On its first upload the app registers two random secrets it keeps in
  the Keychain: an upload token, and the link secret that's part of the URL you paste into
  claude.ai. The server stores only their SHA-256. Anyone with the link can read the data,
  so treat it like a password. Settings > Claude.ai connector > Make a new link replaces it.
- **Health numbers only.** No mood notes, gratitude, coach conversations or anything typed.
- **Tools:** `get_health_overview` (start here), `get_workouts`, `get_daily_metrics`, `get_weight`.
  Each answer has `synced_at`, plus a note when it's over a day old.

## Setup (once)

1. Make a free Cloudflare account at dash.cloudflare.com.
2. My Profile > API Tokens > Create Token > **Edit Cloudflare Workers** template >
   Account Resources: your account > Continue > Create. Copy the token.
3. GitHub repo > Settings > Secrets and variables > Actions > New repository secret:
   `CLOUDFLARE_API_TOKEN` = the token.
4. GitHub > Actions > **Health server** > Run workflow. It finds your account, makes the
   storage and a workers.dev address, and deploys. Then run **iOS** too (or push any app
   change): the build looks up the address and puts it in the app.
5. On the phone, once that build is installed: Settings > Claude.ai connector > Send now,
   then Copy the link for claude.ai.
6. claude.ai > Settings > Connectors > Add custom connector, paste the link.

## New phone, or "belongs to another install"

The Keychain secrets stay on the phone that made them. On a new phone: GitHub > Actions >
Health server > Run workflow, tick **Reset**. The app registers again on its next upload,
with a new link to paste into claude.ai.

## Tests

`cd server && npm test` (Node 22, no dependencies). The workflow runs them before deploying.
