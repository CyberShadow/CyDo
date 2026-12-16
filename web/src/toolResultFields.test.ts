import { describe, expect, it } from "vitest";
import { unknownToolResultFields } from "./toolResultFields";

describe("OpenCode result metadata", () => {
  it.each([
    ["shell", { status: "completed", truncated: false, exit: 0 }],
    [
      "shell",
      { status: "running", truncated: false, shellID: "sh_1", pid: 42 },
    ],
    [
      "shell",
      {
        interrupted: true,
        notice: "Command interrupted by the user (shell ID: sh_example).",
      },
    ],
    ["shell", { signal: "SIGTERM", timeout: 1, killed: true }],
    ["glob", { count: 2 }],
    ["grep", { matches: 2 }],
    ["patch", { files: [] }],
    ["webfetch", { contentType: "text/plain" }],
    ["websearch", { provider: "exa" }],
    ["execute", { toolCalls: [], error: true, files: [] }],
    ["todowrite", { todos: [] }],
    ["skill", { name: "test", directory: "/tmp/example" }],
    ["question", { answers: [] }],
    ["read_mcp_resource", { server: "example", uri: "file:///test" }],
    ["write", { truncated: false }],
    ["edit", { files: [{ file: "notes.txt" }], truncated: false }],
  ] as const)(
    "recognizes %s metadata and retains any unknown fields",
    (name, metadata) => {
      expect(
        unknownToolResultFields(name, undefined, "opencode", {
          ...metadata,
          vendorResult: true,
        }),
      ).toEqual({ vendorResult: true });
    },
  );

  it.each([
    ["Ask", "cydo"],
    ["verify_askform", undefined],
  ])("recognizes OpenCode wrapper fields for %s", (name, server) => {
    const metadata = {
      truncated: true,
      outputPath: "/tmp/output.txt",
      vendorResult: true,
    };
    expect(unknownToolResultFields(name, server, "opencode", metadata)).toEqual(
      {
        vendorResult: true,
      },
    );
    expect(unknownToolResultFields(name, server, "claude", metadata)).toEqual(
      metadata,
    );
  });
});
