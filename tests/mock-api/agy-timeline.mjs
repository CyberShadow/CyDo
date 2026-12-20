// Merge mock requests, backend ACP traces and agy lifecycle logs in UTC.
// The e2e cell runs this script only on failure.
import { readFileSync } from "node:fs";
import { basename } from "node:path";

const [mockLog, backendLog, ...agyLogs] = process.argv.slice(2);
const lines = (file) => readFileSync(file, "utf8").split("\n").slice(0, -1);
const events = [];
const workers = new Map();
const newSessions = new Set();

for (const line of lines(backendLog)) {
  const spawn = line.match(/^.*agent process spawned: (agy-\S+) pid (\d+)$/s);
  if (spawn) workers.set(spawn[2], spawn[1]);

  const match = line.match(/^(\S+) \[trace\].*?\[(agy-\S+)\] ([<>]) (.*)$/s);
  if (!match) continue;
  const [, stamp, worker, direction, payload] = match;
  const msg = JSON.parse(payload);
  const key = `${worker}:${msg.id}`;
  if (direction === ">" && /^session\/(new|load|prompt|cancel)$/.test(msg.method)) {
    if (msg.method === "session/new") newSessions.add(key);
    events.push([`${stamp}Z`, `[${worker}] ${msg.method} ${msg.params?.sessionId ?? `rpc=${msg.id}`}`]);
  } else if (direction === "<" && newSessions.delete(key)) {
    events.push([`${stamp}Z`, `[${worker}] session/new result ${msg.result?.sessionId ?? "error"}`]);
  }
}

for (const line of lines(mockLog)) {
  const match = line.match(/^\[mock-api\] (\S+) (\[gemini\].* rid=\S+ tools=\[.*\]|POST \/v1internal:\S+)$/s);
  if (match) events.push(match.slice(1));
}

for (const file of agyLogs) {
  const name = basename(file);
  const identity = name.match(/^acp-server-(\d{4})(\d{4})_\d+-(\d+)\.log$/);
  if (!identity) continue;
  const [, year, startDay, pid] = identity;
  const worker = workers.get(pid);
  for (const line of lines(file)) {
    const match = line.match(/^([IWEF])(\d{2})(\d{2}) (\d\d:\d\d:\d\d\.\d+)\s+\d+ (.*)$/s);
    if (!match) continue;
    const [, level, month, day, time, message] = match;
    if (!/mcp|plugin|experiment|auth|refreshing features/i.test(message)) continue;
    // Keep lifecycle text, skip serialized ACP messages containing tool data.
    if (/Sending initialize response:|\{"jsonrpc"/.test(message)) continue;
    const eventYear = Number(year) + (startDay.startsWith("12") && month === "01" ? 1 : 0);
    const stamp = `${eventYear}-${month}-${day}T${time}Z`;
    const label = worker ? `${name} ${worker}` : name;
    events.push([stamp, `[${label}] ${level} ${message.slice(0, 260)}`]);
  }
}

console.log("=== agy request and lifecycle timeline (UTC) ===");
const sortableTime = (stamp) => stamp.replace(/\.(\d+)Z$/, (_, fraction) => `.${fraction.padEnd(6, "0")}Z`);
events.sort(([a], [b]) => sortableTime(a).localeCompare(sortableTime(b)));
for (const [timestamp, event] of events) console.log(`${timestamp} ${event}`);
