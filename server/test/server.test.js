import { test } from "node:test";
import assert from "node:assert/strict";
import { handle, localDay } from "../src/index.js";

const INGEST = "i".repeat(43);
const LINK = "L".repeat(43);

function kv() {
  const map = new Map();
  return {
    map,
    async get(key, type) {
      const value = map.get(key);
      if (value === undefined) return null;
      return type === "json" ? JSON.parse(value) : value;
    },
    async put(key, value) {
      map.set(key, value);
    },
  };
}

const now = new Date();
const today = localDay(now, "America/Los_Angeles");
const shift = (n) => {
  const d = new Date(`${today}T12:00:00Z`);
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
};

const snapshot = () => ({
  generatedAt: now.toISOString(),
  timeZone: "America/Los_Angeles",
  usesMiles: true,
  days: [
    { date: shift(0), steps: 4200, exerciseMinutes: 12 },
    { date: shift(-3), steps: 11000, exerciseMinutes: 55, activeCalories: 640, weightKg: 85 },
    { date: shift(-40), weightKg: 86.5 },
  ],
  workouts: [
    { start: `${shift(-3)}T07:40:00-08:00`, end: `${shift(-3)}T08:32:00-08:00`, name: "Strength training", minutes: 52 },
    { start: `${shift(-10)}T17:00:00-08:00`, end: `${shift(-10)}T17:34:00-08:00`, name: "Run", minutes: 34, distanceMeters: 5000 },
    { start: `${shift(-50)}T09:00:00-08:00`, end: `${shift(-50)}T10:00:00-08:00`, name: "Cycling", minutes: 60 },
  ],
});

const upload = (env, body = snapshot(), token = INGEST, link = LINK) =>
  handle(
    new Request("https://x.workers.dev/ingest", {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, "x-mcp-secret": link, "content-type": "application/json" },
      body: JSON.stringify(body),
    }),
    env,
  );

const rpc = async (env, body, link = LINK) => {
  const response = await handle(
    new Request(`https://x.workers.dev/mcp/${link}`, {
      method: "POST",
      headers: { "content-type": "application/json", accept: "application/json, text/event-stream" },
      body: JSON.stringify(body),
    }),
    env,
  );
  return { status: response.status, body: response.status === 200 ? await response.json() : null };
};

const call = async (env, name, args = {}) => {
  const { body } = await rpc(env, { jsonrpc: "2.0", id: 9, method: "tools/call", params: { name, arguments: args } });
  return JSON.parse(body.result.content[0].text);
};

test("first upload registers; another install can't take over", async () => {
  const env = { HEALTH: kv() };
  assert.equal((await upload(env)).status, 200);
  assert.ok(!env.HEALTH.map.get("auth").includes(INGEST), "Only hashes are stored");
  assert.equal((await upload(env, snapshot(), "x".repeat(43))).status, 403);
  assert.equal((await upload(env, snapshot(), "short")).status, 401);
});

test("a new link replaces the old one", async () => {
  const env = { HEALTH: kv() };
  await upload(env);
  const NEW = "N".repeat(43);
  assert.equal((await upload(env, snapshot(), INGEST, NEW)).status, 200);
  assert.equal((await rpc(env, { jsonrpc: "2.0", id: 1, method: "ping" })).status, 404);
  assert.equal((await rpc(env, { jsonrpc: "2.0", id: 1, method: "ping" }, NEW)).status, 200);
});

test("wrong link is a plain 404", async () => {
  const env = { HEALTH: kv() };
  await upload(env);
  assert.equal((await rpc(env, { jsonrpc: "2.0", id: 1, method: "ping" }, "W".repeat(43))).status, 404);
});

test("MCP handshake and tool list", async () => {
  const env = { HEALTH: kv() };
  await upload(env);
  const init = await rpc(env, {
    jsonrpc: "2.0", id: 1, method: "initialize",
    params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "1" } },
  });
  assert.equal(init.body.result.protocolVersion, "2025-06-18");
  assert.deepEqual(init.body.result.capabilities, { tools: {} });
  assert.equal((await rpc(env, { jsonrpc: "2.0", method: "notifications/initialized" })).status, 202);
  const list = await rpc(env, { jsonrpc: "2.0", id: 2, method: "tools/list" });
  assert.deepEqual(list.body.result.tools.map((t) => t.name), ["get_health_overview", "get_workouts", "get_daily_metrics", "get_weight"]);
  assert.ok(list.body.result.tools.every((t) => !("run" in t)));
  const unknown = await rpc(env, { jsonrpc: "2.0", id: 3, method: "resources/list" });
  assert.equal(unknown.body.error.code, -32601);
});

test("overview answers 'when did I last work out'", async () => {
  const env = { HEALTH: kv() };
  await upload(env);
  const o = await call(env, "get_health_overview");
  assert.equal(o.last_workout.type, "Strength training");
  assert.equal(o.last_workout.days_ago, 3);
  assert.equal(o.workouts_last_7_days, 1);
  assert.equal(o.workouts_last_30_days, 2);
  assert.equal(o.last_7_days_totals.exercise_minutes, 67);
  assert.equal(o.weight.latest.weight_lb, 187.4);
  assert.equal(o.weight.about_a_month_before.weight_lb, 190.7);
  assert.equal(o.note, undefined, "Fresh data has no staleness note");
});

test("workouts by range, newest first, with miles", async () => {
  const env = { HEALTH: kv() };
  await upload(env);
  const w = await call(env, "get_workouts");
  assert.deepEqual(w.workouts.map((x) => x.type), ["Strength training", "Run"]);
  assert.equal(w.workouts[1].distance_mi, 3.11);
  const all = await call(env, "get_workouts", { start_date: shift(-60) });
  assert.equal(all.workouts.length, 3);
  const bad = await rpc(env, { jsonrpc: "2.0", id: 4, method: "tools/call", params: { name: "get_workouts", arguments: { start_date: "last week" } } });
  assert.equal(bad.body.result.isError, true);
});

test("daily metrics and weight", async () => {
  const env = { HEALTH: kv() };
  await upload(env);
  const d = await call(env, "get_daily_metrics");
  assert.deepEqual(d.days.map((x) => x.date), [shift(0), shift(-3)]);
  assert.equal(d.days[1].weight_lb, 187.4);
  const w = await call(env, "get_weight");
  assert.deepEqual(w.weigh_ins.map((x) => x.weight_lb), [187.4, 190.7]);
});

test("stale data says so; no data says how to fix it", async () => {
  const env = { HEALTH: kv() };
  await upload(env, { ...snapshot(), generatedAt: new Date(now - 50 * 3600000).toISOString() });
  assert.match((await call(env, "get_workouts")).note, /50 hours ago/);

  const empty = { HEALTH: kv() };
  await empty.HEALTH.put("auth", (await (async () => { await upload(env); return env.HEALTH.map.get("auth"); })()));
  const r = await rpc(empty, { jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "get_workouts", arguments: {} } });
  assert.equal(r.body.result.isError, true);
  assert.match(r.body.result.content[0].text, /Open the 80\/20 app/);
});

test("GET on the MCP path is 405, other paths 404", async () => {
  const env = { HEALTH: kv() };
  await upload(env);
  assert.equal((await handle(new Request(`https://x.workers.dev/mcp/${LINK}`), env)).status, 405);
  assert.equal((await handle(new Request("https://x.workers.dev/nope"), env)).status, 404);
  assert.equal((await handle(new Request("https://x.workers.dev/ingest"), env)).status, 405);
});
