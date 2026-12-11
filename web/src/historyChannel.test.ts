import { expect, it } from "vitest";
import { HistoryChannel } from "./historyChannel";

type Step =
  | "primary"
  | "other"
  | "start"
  | "end"
  | "error"
  | "reload"
  | "delete";
const steps: readonly Step[] = [
  "primary",
  "other",
  "start",
  "end",
  "error",
  "reload",
  "delete",
];
const tid = 42;

function oracle(prefix: readonly Step[]) {
  const writes = prefix.filter(
    (step) => step === "primary" || step === "other",
  );
  const outcomes = prefix.filter((step) => step === "end" || step === "error");
  const invalidatedAt = Math.max(
    prefix.lastIndexOf("reload"),
    prefix.lastIndexOf("delete"),
  );
  const endedAt = prefix.lastIndexOf("end");
  const deleted = prefix.includes("delete");
  const owner =
    !deleted && endedAt > invalidatedAt
      ? writes[outcomes.lastIndexOf("end")]
      : undefined;
  const waiting = writes.slice(outcomes.length);
  const started =
    prefix.lastIndexOf("start") >
    Math.max(endedAt, prefix.lastIndexOf("error"));
  const writePositions = prefix.flatMap((step, index) =>
    step === "primary" || step === "other" ? [index] : [],
  );
  // Project the owner if every outstanding request ends successfully.
  const finalWrite = waiting.length
    ? writePositions.at(-1)
    : owner === undefined
      ? undefined
      : writePositions[outcomes.lastIndexOf("end")];
  function covers(scope: "primary" | "other") {
    return (
      !deleted &&
      finalWrite !== undefined &&
      finalWrite > invalidatedAt &&
      prefix[finalWrite] === scope
    );
  }
  return { owner, waiting, started, deleted, covers };
}

function apply(channel: HistoryChannel, step: Step) {
  switch (step) {
    case "primary":
    case "other":
      channel.sent(tid, step);
      break;
    case "reload":
    case "delete":
      channel.invalidate(tid, step === "delete");
      break;
    default:
      channel.reply(step, tid);
  }
}

it("tracks wire order through ordinary deduplicated sequences up to eight operations", () => {
  function walk(prefix: readonly Step[]) {
    const channel = new HistoryChannel();
    for (const step of prefix) apply(channel, step);
    const { owner, waiting, started, deleted, covers } = oracle(prefix);
    const actual = [
      channel.inFlight(tid),
      channel.subscribed(tid),
      channel.workspace(tid),
      channel.covers(tid, "primary"),
      channel.covers(tid, "other"),
    ];
    const expected = [
      waiting.length,
      owner !== undefined,
      owner,
      covers("primary"),
      covers("other"),
    ];
    if (actual.some((value, i) => value !== expected[i]))
      expect(actual, prefix.join(" → ")).toEqual(expected);
    if (prefix.length === 8) return;
    for (const step of steps) {
      switch (step) {
        case "primary":
        case "other":
          if (!deleted && !covers(step)) walk([...prefix, step]);
          break;
        case "reload":
        case "delete":
          if (!deleted) walk([...prefix, step]);
          break;
        default:
          if (waiting.length && started === (step === "end")) {
            walk([...prefix, step]);
          } else {
            expect(() => {
              apply(channel, step);
            }, prefix.join(" → ")).toThrow(
              `Unexpected history ${step} for tid ${tid}`,
            );
          }
      }
    }
  }
  walk([]);
});

it("tracks a reload replacement behind a request that later errors", () => {
  const channel = new HistoryChannel();
  channel.sent(tid, "primary");
  channel.invalidate(tid, false);
  expect(channel.covers(tid, "primary")).toBe(false);
  expect(channel.inFlight(tid)).toBe(1);
  channel.sent(tid, "other");
  channel.reply("start", tid);
  channel.reply("end", tid);
  expect(channel.workspace(tid)).toBe("primary");
  channel.reply("error", tid);
  expect(channel.covers(tid, "other")).toBe(false);

  channel.invalidate(tid, false);
  channel.sent(tid, "other");
  channel.sent(tid, "other");
  channel.reply("error", tid);
  expect(channel.inFlight(tid)).toBe(1);
  channel.reply("start", tid);
  channel.reply("end", tid);
  expect(channel.covers(tid, "other")).toBe(true);
});

it("rewrites a revisited scope while pre-reload replies are still draining", () => {
  const channel = new HistoryChannel();
  channel.sent(tid, "primary");
  channel.sent(tid, "other");
  channel.invalidate(tid, false);
  channel.reply("start", tid);
  channel.reply("end", tid);
  expect(channel.workspace(tid)).toBe("primary");
  expect(channel.covers(tid, "primary")).toBe(false);
  expect(channel.covers(tid, "other")).toBe(false);

  channel.sent(tid, "primary");
  channel.reply("start", tid);
  channel.reply("end", tid);
  expect(channel.workspace(tid)).toBe("other");
  expect(channel.covers(tid, "primary")).toBe(true);
  expect(channel.covers(tid, "other")).toBe(false);
  channel.reply("start", tid);
  channel.reply("end", tid);
  expect(channel.workspace(tid)).toBe("primary");
  expect(channel.covers(tid, "primary")).toBe(true);
});
