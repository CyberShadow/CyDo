import { describe, it } from "vitest";

it.concurrent("rejects a concurrent row before its body", () => {
  throw new Error("concurrent body ran");
});

describe.concurrent("concurrent suite", () => {
  it(
    "rejects a sequential row in a concurrent suite",
    { concurrent: false },
    () => {
      throw new Error("concurrent suite body ran");
    },
  );
});
