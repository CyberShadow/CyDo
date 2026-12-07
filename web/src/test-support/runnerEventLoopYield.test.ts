import { setImmediate } from "node:timers";
import { describe, expect, it } from "vitest";

describe(
  "runner event loop yield",
  { concurrent: false, shuffle: false },
  () => {
    let ran = false;

    it("schedules an immediate", () => {
      setImmediate(() => {
        ran = true;
      });
    });

    it("lets the immediate run before the next test starts", () => {
      expect(ran).toBe(true);
    });
  },
);
