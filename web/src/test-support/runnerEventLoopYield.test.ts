import { setImmediate } from "node:timers";
import { describe, expect, it } from "vitest";

describe.sequential("runner event loop yield", { shuffle: false }, () => {
  let ran = false;

  it("schedules an immediate", () => {
    setImmediate(() => {
      ran = true;
    });
  });

  it("lets the immediate run before the next test starts", () => {
    expect(ran).toBe(true);
  });
});
