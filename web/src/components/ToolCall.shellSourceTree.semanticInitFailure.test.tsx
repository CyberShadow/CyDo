// @vitest-environment jsdom
import { it } from "vitest";
import { warmHighlighting } from "../test-support/highlightWarmup";
import { joinedRows } from "../test-support/preactAct";
import { semanticInitFailure } from "./ToolCall.shellSourceTree.fixture";

warmHighlighting("bash");
const run = joinedRows();

it("maps semantic parser initialization failure to a typed result without rejection", (context) =>
  run(context, semanticInitFailure));
