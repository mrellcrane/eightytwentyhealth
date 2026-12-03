// The 80/20 Health connector: a Cloudflare Worker that keeps the latest Apple Health
// snapshot the iPhone app uploads, and serves it to claude.ai as a remote MCP server.
//
//   POST /ingest          the app uploads a snapshot (Authorization: Bearer <ingest token>)
//   POST /mcp/<secret>    MCP over Streamable HTTP (JSON responses, no sessions)
//
// No accounts. The app makes two random secrets and registers them on its first upload:
// the ingest token (only the app knows it) and the link secret (in the URL you paste into
// claude.ai). The server keeps only their SHA-256. A later upload with the right ingest
// token can replace the link secret ("Make a new link" in Settings).
//
// Dependency-free on purpose: the whole server is this file.

const MAX_BODY = 2 * 1024 * 1024;
const SERVER_INFO = { name: "80/20 Health", version: "1.0.0" };
const DEFAULT_PROTOCOL = "2025-06-18";

const INSTRUCTIONS =
  "Apple Health data from the user's iPhone and Apple Watch, plus their Oura ring, uploaded by " +
  "their 80/20 Health app. Workouts cover every kind (strength, cycling, yoga, runs, ...) from every app. " +
  "Check get_health_overview or get_workouts before saying when they last worked out, and mention " +
  "synced_at if it's more than a day old: newer activity may not have reached the server yet.";

export default {
  async fetch(request, env) {
    try {
      return await handle(request, env);
    } catch (error) {
      console.error("Unhandled", error && error.message);
      return json({ error: "Server error" }, 500);
    }
  },
};

export async function handle(request, env) {
  const url = new URL(request.url);
  if (url.pathname === "/ingest") {
    return request.method === "POST" ? ingest(request, env) : json({ error: "Use POST" }, 405);
  }
  const match = url.pathname.match(/^\/mcp\/([A-Za-z0-9_-]{20,})\/?$/);
  if (match) return mcp(request, env, match[1]);
  if (url.pathname === "/") return new Response("80/20 Health connector\n", { headers: { "content-type": "text/plain" } });
  return new Response("Not found\n", { status: 404 });
}

// MARK: Upload from the app

async function ingest(request, env) {
  const token = (request.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  const link = request.headers.get("x-mcp-secret") || "";
  if (!isSecret(token) || !isSecret(link)) return json({ error: "Missing or short token" }, 401);

  const body = await request.text();
  if (body.length > MAX_BODY) return json({ error: "Too large" }, 413);
  let snapshot;
  try {
    snapshot = JSON.parse(body);
  } catch {
    return json({ error: "Not JSON" }, 400);
  }
  if (!Array.isArray(snapshot.days) || !Array.isArray(snapshot.workouts)) {
    return json({ error: "Expected days and workouts" }, 400);
  }

  const auth = await env.HEALTH.get("auth", "json");
  const tokenHash = await sha256(token);
  const linkHash = await sha256(link);
  if (!auth) {
    await env.HEALTH.put("auth", JSON.stringify({ ingest: tokenHash, mcp: linkHash, registeredAt: new Date().toISOString() }));
  } else if (!same(auth.ingest, tokenHash)) {
    return json({ error: "This server belongs to another install. Reset it from the Health server workflow." }, 403);
  } else if (!same(auth.mcp, linkHash)) {
    await env.HEALTH.put("auth", JSON.stringify({ ...auth, mcp: linkHash }));
  }

  snapshot.receivedAt = new Date().toISOString();
  await env.HEALTH.put("snapshot", JSON.stringify(snapshot));
  return json({ ok: true, days: snapshot.days.length, workouts: snapshot.workouts.length });
}

// MARK: MCP

async function mcp(request, env, secret) {
  const auth = await env.HEALTH.get("auth", "json");
  // A wrong link looks the same as no server at all.
  if (!auth || !same(auth.mcp, await sha256(secret))) return new Response("Not found\n", { status: 404 });
  if (request.method !== "POST") {
    return new Response(null, { status: 405, headers: { allow: "POST" } });
  }

  let message;
  try {
    message = JSON.parse(await request.text());
  } catch {
    return json(rpcError(null, -32700, "Parse error"), 400);
  }

  const messages = Array.isArray(message) ? message : [message];
  const replies = [];
  for (const m of messages) {
    const reply = await respond(m, env);
    if (reply) replies.push(reply);
  }
  if (replies.length === 0) return new Response(null, { status: 202 });
  return json(Array.isArray(message) ? replies : replies[0]);
}

async function respond(m, env) {
  if (!m || m.jsonrpc !== "2.0" || typeof m.method !== "string") {
    return rpcError(m && m.id !== undefined ? m.id : null, -32600, "Invalid request");
  }
  const isNotification = m.id === undefined || m.id === null;
  if (isNotification) return null;

  switch (m.method) {
    case "initialize":
      return rpcResult(m.id, {
        protocolVersion: (m.params && m.params.protocolVersion) || DEFAULT_PROTOCOL,
        capabilities: { tools: {} },
        serverInfo: SERVER_INFO,
        instructions: INSTRUCTIONS,
      });
    case "ping":
      return rpcResult(m.id, {});
    case "tools/list":
      return rpcResult(m.id, { tools: TOOLS.map(({ run, ...tool }) => tool) });
    case "tools/call": {
      const tool = TOOLS.find((t) => t.name === (m.params && m.params.name));
      if (!tool) return rpcError(m.id, -32602, `Unknown tool: ${m.params && m.params.name}`);
      const snapshot = await env.HEALTH.get("snapshot", "json");
      if (!snapshot) {
        return rpcResult(m.id, toolText({ error: "No data yet. Open the 80/20 app on the iPhone to send it." }, true));
      }
      try {
        return rpcResult(m.id, toolText(tool.run(snapshot, (m.params && m.params.arguments) || {}, new Date())));
      } catch (error) {
        return rpcResult(m.id, toolText({ error: error.message }, true));
      }
    }
    default:
      return rpcError(m.id, -32601, `Method not found: ${m.method}`);
  }
}

// MARK: Tools

const RANGE = {
  type: "object",
  properties: {
    start_date: { type: "string", description: "First day, YYYY-MM-DD (in the user's time zone)." },
    end_date: { type: "string", description: "Last day, YYYY-MM-DD. Defaults to today." },
  },
  additionalProperties: false,
};

export const TOOLS = [
  {
    name: "get_health_overview",
    title: "Health overview",
    description:
      "Start here for fitness or exercise questions. The last 7 days (steps, exercise minutes, active calories, " +
      "sleep, readiness), the most recent workout and days since it, workout counts, and the weight trend.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    annotations: { readOnlyHint: true },
    run: overview,
  },
  {
    name: "get_workouts",
    title: "Workouts",
    description:
      "Every workout in Apple Health (any kind, any app or the watch) between two dates, newest first: " +
      "type, start time, minutes, distance. Defaults to the last 30 days. About 120 days are kept.",
    inputSchema: RANGE,
    annotations: { readOnlyHint: true },
    run: (s, args, now) => {
      const { start, end } = range(s, args, now, 30);
      return {
        ...meta(s, now),
        start_date: start,
        end_date: end,
        workouts: s.workouts
          .filter((w) => inRange(w.start.slice(0, 10), start, end))
          .sort((a, b) => b.start.localeCompare(a.start))
          .map((w) => workout(s, w)),
      };
    },
  },
  {
    name: "get_daily_metrics",
    title: "Daily metrics",
    description:
      "One row per day: steps, Apple exercise minutes, active calories, workout minutes, miles run, weight, " +
      "and from Oura: sleep hours and score, readiness, HRV, lowest heart rate, VO2 max. Defaults to the last 14 days.",
    inputSchema: RANGE,
    annotations: { readOnlyHint: true },
    run: (s, args, now) => {
      const { start, end } = range(s, args, now, 14);
      return {
        ...meta(s, now),
        start_date: start,
        end_date: end,
        days: s.days.filter((d) => inRange(d.date, start, end)).sort((a, b) => b.date.localeCompare(a.date)).map((d) => day(s, d)),
      };
    },
  },
  {
    name: "get_weight",
    title: "Weight",
    description: "Weigh-ins from Apple Health between two dates, newest first. Defaults to the last 90 days.",
    inputSchema: RANGE,
    annotations: { readOnlyHint: true },
    run: (s, args, now) => {
      const { start, end } = range(s, args, now, 90);
      return {
        ...meta(s, now),
        start_date: start,
        end_date: end,
        weigh_ins: s.days
          .filter((d) => d.weightKg != null && inRange(d.date, start, end))
          .sort((a, b) => b.date.localeCompare(a.date))
          .map((d) => ({ date: d.date, ...weight(s, d.weightKg) })),
      };
    },
  },
];

function overview(s, _args, now) {
  const today = localDay(now, s.timeZone);
  const weekStart = addDays(today, -6);
  const monthStart = addDays(today, -29);
  const workouts = [...s.workouts].sort((a, b) => b.start.localeCompare(a.start));
  const latest = workouts.find((w) => w.start.slice(0, 10) <= today);
  const week = s.days.filter((d) => inRange(d.date, weekStart, today));
  const sum = (key) => week.reduce((total, d) => total + (d[key] || 0), 0);

  const weighIns = s.days.filter((d) => d.weightKg != null).sort((a, b) => a.date.localeCompare(b.date));
  const lastWeight = weighIns[weighIns.length - 1];
  const monthBefore = lastWeight && [...weighIns].reverse().find((d) => d.date <= addDays(lastWeight.date, -28));

  return {
    ...meta(s, now),
    today,
    last_workout: latest
      ? { ...workout(s, latest), days_ago: daysBetween(latest.start.slice(0, 10), today) }
      : "None in the last ~120 days of Apple Health.",
    workouts_last_7_days: workouts.filter((w) => inRange(w.start.slice(0, 10), weekStart, today)).length,
    workouts_last_30_days: workouts.filter((w) => inRange(w.start.slice(0, 10), monthStart, today)).length,
    last_7_days_totals: {
      exercise_minutes: Math.round(sum("exerciseMinutes")),
      active_calories: Math.round(sum("activeCalories")),
      steps: Math.round(sum("steps")),
    },
    weight: lastWeight
      ? {
          latest: { date: lastWeight.date, ...weight(s, lastWeight.weightKg) },
          about_a_month_before: monthBefore ? { date: monthBefore.date, ...weight(s, monthBefore.weightKg) } : null,
        }
      : null,
    last_7_days: week.sort((a, b) => b.date.localeCompare(a.date)).map((d) => day(s, d)),
  };
}

// MARK: Formatting

function meta(s, now) {
  const synced = s.generatedAt || s.receivedAt;
  const hours = synced ? (now - new Date(synced)) / 3600000 : null;
  const out = { synced_at: synced, time_zone: s.timeZone };
  if (hours != null && hours > 24) {
    out.note = `Last synced ${Math.round(hours)} hours ago. Anything since then is missing; opening the 80/20 app on the iPhone syncs.`;
  }
  return out;
}

function workout(s, w) {
  const out = { type: w.name, start: w.start, minutes: w.minutes };
  if (w.distanceMeters) {
    out[s.usesMiles ? "distance_mi" : "distance_km"] = round(w.distanceMeters / (s.usesMiles ? 1609.344 : 1000), 2);
  }
  return out;
}

function day(s, d) {
  const { weightKg, ...rest } = d;
  return weightKg != null ? { ...rest, ...weight(s, weightKg) } : rest;
}

function weight(s, kg) {
  return s.usesMiles ? { weight_lb: round(kg / 0.45359237, 1) } : { weight_kg: round(kg, 1) };
}

function range(s, args, now, defaultDays) {
  const end = args.end_date || localDay(now, s.timeZone);
  const start = args.start_date || addDays(end, -(defaultDays - 1));
  for (const value of [start, end]) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) throw new Error(`Dates are YYYY-MM-DD, got ${value}`);
  }
  return { start, end };
}

// MARK: Helpers

export function localDay(date, timeZone) {
  try {
    return new Intl.DateTimeFormat("en-CA", { timeZone: timeZone || "UTC", year: "numeric", month: "2-digit", day: "2-digit" }).format(date);
  } catch {
    return date.toISOString().slice(0, 10);
  }
}

function addDays(day, n) {
  const d = new Date(`${day}T12:00:00Z`);
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
}

function daysBetween(a, b) {
  return Math.round((new Date(`${b}T12:00:00Z`) - new Date(`${a}T12:00:00Z`)) / 86400000);
}

const inRange = (day, start, end) => day >= start && day <= end;
const round = (x, places) => Math.round(x * 10 ** places) / 10 ** places;
const isSecret = (value) => /^[A-Za-z0-9_-]{32,}$/.test(value);

async function sha256(text) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function same(a, b) {
  if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

const toolText = (value, isError = false) => ({
  content: [{ type: "text", text: JSON.stringify(value, null, 1) }],
  ...(isError ? { isError: true } : {}),
});
const rpcResult = (id, result) => ({ jsonrpc: "2.0", id, result });
const rpcError = (id, code, message) => ({ jsonrpc: "2.0", id, error: { code, message } });
const json = (value, status = 200) =>
  new Response(JSON.stringify(value), { status, headers: { "content-type": "application/json" } });
