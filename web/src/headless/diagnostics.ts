import { agnosticEventTypes, type AgnosticEvent } from "../protocol";
import { resultTargetBlock, supportedItemTypes } from "../sessionReducer";
import {
  extraFieldEntries,
  renderedUserContentTypes,
  unknownBlockExtras,
  unknownToolResultFields,
} from "../toolResultFields";
import type { TaskState } from "../types";

export const agentMessageHandlingFailedSubject =
  "Agent message handling failed";

export function eventFindings(
  state: TaskState,
  event: AgnosticEvent,
): string[] {
  const findings: string[] = [];
  const report = (label: string, value: unknown) =>
    findings.push(`${label}: ${JSON.stringify(value)}`);

  if (!Object.hasOwn(agnosticEventTypes, event.type))
    report("Unknown message type", event);
  if (event.type === "agent/unrecognized")
    report("Unrecognized agent data", event.reason);
  if (
    event.type === "cydo/task_diagnostic" &&
    event.subject === agentMessageHandlingFailedSubject
  )
    report(agentMessageHandlingFailedSubject, event.body);
  if (
    event.type === "item/started" &&
    (!supportedItemTypes.has(event.item_type) ||
      event.item_type === "unrecognized")
  )
    report("Unknown block", event);

  const userMessage =
    event.type === "item/started" && event.item_type === "user_message";
  const blockExtras =
    (event.type === "item/started" && !userMessage) ||
    event.type === "item/completed" ||
    event.type === "item/result";
  const inspectExtras = (source: object) => {
    if (!("extras" in source)) return;
    const raw = source.extras as Record<string, unknown> | undefined;
    const extras = blockExtras ? unknownBlockExtras(raw) : raw;
    if (extraFieldEntries(extras).length)
      report("Unknown extra fields", extras);
  };

  inspectExtras(event);
  if ("content" in event && Array.isArray(event.content)) {
    for (const block of event.content as unknown[]) {
      if (typeof block !== "object" || block === null) continue;
      if (
        userMessage &&
        "type" in block &&
        typeof block.type === "string" &&
        !renderedUserContentTypes.has(block.type)
      )
        report("Unknown block", block);
      inspectExtras(block);
    }
  }

  if (event.type === "item/result") {
    const block = resultTargetBlock(state, event.item_id);
    const result = event.tool_result;
    if (!block) {
      report("Unmatched tool result", event);
    } else if (result && typeof result === "object" && !Array.isArray(result)) {
      const fields = unknownToolResultFields(
        block.name ?? "",
        block.toolServer,
        block.driver,
        result as Record<string, unknown>,
      );
      if (extraFieldEntries(fields).length)
        report("Unknown tool result fields", fields);
    }
  }

  return findings;
}
