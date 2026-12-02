// @vitest-environment jsdom
import { it, vi } from "vitest";
import { warmHighlighting } from "../test-support/highlightWarmup";
import { joinedRows } from "../test-support/preactAct";
import { lifecycle } from "./ToolCall.shellSourceTree.fixture";

vi.mock("../lib/shellSemantic", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../lib/shellSemantic")>()),
  useShellSemantic: () => null,
}));

warmHighlighting("bash");
const run = joinedRows();

it("holds, settles, remounts, and rerenders with 'bytes' parser assets", (context) =>
  run(context, (row) => lifecycle(row, "bytes")));
