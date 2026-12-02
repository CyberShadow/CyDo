// @vitest-environment jsdom
import { it, vi } from "vitest";
import { warmHighlighting } from "../test-support/highlightWarmup";
import { joinedRows } from "../test-support/preactAct";
import { initFailure } from "./ToolCall.shellSourceTree.fixture";

vi.mock("../lib/shellSemantic", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/shellSemantic")>()),
  useShellSemantic: () => null,
}));

warmHighlighting("bash");
const run = joinedRows();

it("keeps highlighted raw input after 'bytes' parser initialization failure", (context) =>
  run(context, (row) => initFailure(row, "bytes")));
