import { describe, it } from "vitest";

it.concurrent("rejects a concurrent row before its body", () => {
  throw new Error("concurrent body ran");
});

describe.concurrent("concurrent suite", () => {
  it.sequential("rejects a sequential row in a concurrent suite", () => {
    throw new Error("concurrent suite body ran");
  });
});
