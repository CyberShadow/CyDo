// Mock API server for CyDo integration tests.
// Implements:
//   POST /v1/messages                                   — Anthropic Messages API (Claude Code)
//   POST /v1/responses                                  — OpenAI Responses API   (Codex CLI)
//   POST /v1internal:*                                 — Cloud Code API          (Antigravity CLI OAuth)

import { createServer } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import { appendFileSync, existsSync, readFileSync } from "node:fs";
import {
  matchPattern,
  matchesContext,
  messageTextBlocks,
  responsesTextBlocks,
  geminiTextBlocks,
  matchUsageHeadersFixture,
  stallBeforeHeaders,
  historyResumeText,
  holdHistoryResume,
  holdResponseUntilFile,
  respondUnlessHeld,
  stallOnFollowupMarker,
  expectToolErrorMarker,
  waitForBackgroundCommandsRelease,
} from "./patterns.mjs";
import { monitorEventLoop } from "./loop-monitor.mjs";

function log(message) {
  const header = `[mock-api] ${new Date().toISOString()} `;
  console.log(message.split(/\r\n|[\r\n]/).map(line => header + line).join("\n"));
}

const PORT = parseInt(process.env.MOCK_API_PORT || "9000", 10);
const OPENCODE_PORT = process.env.MOCK_OPENCODE_PORT
  ? parseInt(process.env.MOCK_OPENCODE_PORT, 10)
  : undefined;
let msgCounter = 0;
let toolCounter = 0;
let respCounter = 0;
let callCounter = 0;

function nextMsgId() {
  return `msg_mock_${String(++msgCounter).padStart(5, "0")}`;
}

function nextToolId() {
  return `toolu_mock_${String(++toolCounter).padStart(5, "0")}`;
}

function nextRespId() {
  return `resp_mock_${String(++respCounter).padStart(5, "0")}`;
}

function nextCallId() {
  return `call_mock_${String(++callCounter).padStart(5, "0")}`;
}

function splitResponsesFunctionName(name) {
  if (!name.startsWith("mcp__")) return { name };
  const delimiter = name.lastIndexOf("__");
  if (delimiter <= "mcp".length) return { name };
  return {
    namespace: name.slice(0, delimiter),
    name: name.slice(delimiter + 2),
  };
}

// SSE helpers
function sseEvent(res, event, data) {
  if (data.content_block?.type === "tool_use")
    checkAnthropicTool(res, data.content_block.name);
  res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
}

function streamTextResponse(
  res,
  text,
  model = "claude-sonnet-4-20250514",
  stopReason = "end_turn",
  hold = false,
  releaseFile,
) {
  const msgId = nextMsgId();
  sseEvent(res, "message_start", {
    type: "message_start",
    message: {
      id: msgId,
      type: "message",
      role: "assistant",
      content: [],
      model,
      stop_reason: null,
      stop_sequence: null,
      usage: { input_tokens: 10, output_tokens: 1 },
    },
  });
  const openBlock = (index) =>
    sseEvent(res, "content_block_start", {
      type: "content_block_start",
      index,
      content_block: { type: "text", text: "" },
    });
  const writeDelta = (index, text) =>
    sseEvent(res, "content_block_delta", {
      type: "content_block_delta",
      index,
      delta: { type: "text_delta", text },
    });
  const closeBlock = (index) =>
    sseEvent(res, "content_block_stop", {
      type: "content_block_stop",
      index,
    });
  const finish = (index) => {
    closeBlock(index);
    sseEvent(res, "message_delta", {
      type: "message_delta",
      delta: { stop_reason: stopReason, stop_sequence: null },
      usage: { output_tokens: text.length },
    });
    sseEvent(res, "message_stop", { type: "message_stop" });
    res.end();
  };
  const streamBlock = (index) => {
    openBlock(index);
    if (hold)
      holdHistoryResume(
        res,
        (chunk) => writeDelta(index, chunk),
        () => finish(index),
      );
    else {
      writeDelta(index, text);
      if (releaseFile) holdResponseUntilFile(res, releaseFile, () => finish(index));
      else finish(index);
    }
  };
  if (
    hold &&
    res.socket?.server !== piServer &&
    res.socket?.server !== opencodeServer
  ) {
    // Claude emits its initial transcript mirror as it starts streaming.
    // Finish delivering this context before opening the resumable text block.
    openBlock(0);
    writeDelta(0, "Preparing streamed reply");
    closeBlock(0);
    holdResponseUntilFile(res, "history-resume-prefix.release", () => streamBlock(1));
  } else streamBlock(0);
}

// A thinking-block signature carrying the server's block_kind tag. Real
// signatures are an envelope (field 2) whose plaintext header (field 1)
// holds block_kind in field 8 ("thinking" or "narration"); Claude Code reads
// that tag to tell narration (progress prose shown to the user) apart from
// reasoning. The rest of the envelope is opaque and left out here.
function thinkingSignature(blockKind) {
  const bytes = (field, payload) => [field * 8 + 2, payload.length, ...payload];
  const varint = (field, value) => [field * 8, value];
  const header = [
    ...varint(1, 19),
    ...varint(3, 2),
    ...varint(7, 1),
    ...bytes(8, [...Buffer.from(blockKind)]),
  ];
  const envelope = [
    ...varint(1, 4),
    ...bytes(2, bytes(1, header)),
    ...varint(3, 1),
  ];
  return Buffer.from(envelope).toString("base64");
}

// Reasoning, then narration, then the answer — the block sequence the API
// returns when Claude Code asks for narration alongside thinking.
function streamNarrationResponse(res, reasoning, narration, text, model) {
  sseEvent(res, "message_start", {
    type: "message_start",
    message: {
      id: nextMsgId(),
      type: "message",
      role: "assistant",
      content: [],
      model,
      stop_reason: null,
      stop_sequence: null,
      usage: { input_tokens: 10, output_tokens: 1 },
    },
  });
  const thinkingBlocks = [
    { kind: "thinking", text: reasoning },
    { kind: "narration", text: narration },
  ];
  thinkingBlocks.forEach((block, index) => {
    sseEvent(res, "content_block_start", {
      type: "content_block_start",
      index,
      content_block: { type: "thinking", thinking: "", signature: "" },
    });
    sseEvent(res, "content_block_delta", {
      type: "content_block_delta",
      index,
      delta: { type: "thinking_delta", thinking: block.text },
    });
    sseEvent(res, "content_block_delta", {
      type: "content_block_delta",
      index,
      delta: {
        type: "signature_delta",
        signature: thinkingSignature(block.kind),
      },
    });
    sseEvent(res, "content_block_stop", { type: "content_block_stop", index });
  });
  const textIndex = thinkingBlocks.length;
  sseEvent(res, "content_block_start", {
    type: "content_block_start",
    index: textIndex,
    content_block: { type: "text", text: "" },
  });
  sseEvent(res, "content_block_delta", {
    type: "content_block_delta",
    index: textIndex,
    delta: { type: "text_delta", text },
  });
  sseEvent(res, "content_block_stop", {
    type: "content_block_stop",
    index: textIndex,
  });
  sseEvent(res, "message_delta", {
    type: "message_delta",
    delta: { stop_reason: "end_turn", stop_sequence: null },
    usage: { output_tokens: text.length },
  });
  sseEvent(res, "message_stop", { type: "message_stop" });
  res.end();
}

function interruptedReplyPrompt(text) {
  return text?.replace(
    /^\[SYSTEM: Session start: blank\]\n\n([\s\S]*)\n\n\n\[\/SYSTEM\]/,
    "$1",
  );
}

// Cut off the SSE response before its message terminators.
function interruptClaudeReply(res, stream, model, scenario, continuation) {
  const thinking = {
    type: "thinking",
    thinking: "Completed thinking before disconnect.",
    signature: thinkingSignature("thinking"),
  };
  const content =
    scenario === "tool"
      ? [
          {
            type: "tool_use",
            id: nextToolId(),
            name: "Bash",
            input: { command: "echo fallback-tool-ran" },
          },
        ]
      : [{ type: "text", text: `fallback-${scenario}-answer` }];
  if (scenario === "thinking") content.unshift(thinking);
  const message = {
    id: nextMsgId(),
    type: "message",
    role: "assistant",
    model,
    content,
    stop_reason: scenario === "tool" ? "tool_use" : "end_turn",
    stop_sequence: null,
    usage: { input_tokens: 10, output_tokens: 10 },
  };
  console.log(
    `[mock-api] interrupted reply scenario=${scenario} stream=${stream} id=${message.id}`
  );

  if (!stream) {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify(message));
    return;
  }

  res.writeHead(200, { "Content-Type": "text/event-stream" });
  sseEvent(res, "message_start", {
    type: "message_start",
    message: { ...message, content: [], stop_reason: null },
  });
  const isThinking = scenario === "thinking" && !continuation;
  sseEvent(res, "content_block_start", {
    type: "content_block_start",
    index: 0,
    content_block: isThinking
      ? { type: "thinking", thinking: "", signature: "" }
      : { type: "text", text: "" },
  });
  if (!continuation) {
    sseEvent(res, "content_block_delta", {
      type: "content_block_delta",
      index: 0,
      delta: isThinking
        ? { type: "thinking_delta", thinking: thinking.thinking }
        : { type: "text_delta", text: "Abandoned text before disconnect." },
    });
  }
  if (isThinking) {
    sseEvent(res, "content_block_delta", {
      type: "content_block_delta",
      index: 0,
      delta: { type: "signature_delta", signature: thinking.signature },
    });
    sseEvent(res, "content_block_stop", { type: "content_block_stop", index: 0 });
    sseEvent(res, "content_block_start", {
      type: "content_block_start",
      index: 1,
      content_block: { type: "text", text: "" },
    });
  }
  res.end();
}

// A response the model breaks off with a refusal, as the API's safeguards
// do: stop_reason "refusal" with the refusal's category.
function streamRefusalResponse(res, text, model) {
  const msgId = nextMsgId();
  sseEvent(res, "message_start", {
    type: "message_start",
    message: {
      id: msgId,
      type: "message",
      role: "assistant",
      content: [],
      model,
      stop_reason: null,
      stop_sequence: null,
      usage: { input_tokens: 10, output_tokens: 1 },
    },
  });
  sseEvent(res, "content_block_start", {
    type: "content_block_start",
    index: 0,
    content_block: { type: "text", text: "" },
  });
  sseEvent(res, "content_block_delta", {
    type: "content_block_delta",
    index: 0,
    delta: { type: "text_delta", text },
  });
  sseEvent(res, "content_block_stop", { type: "content_block_stop", index: 0 });
  sseEvent(res, "message_delta", {
    type: "message_delta",
    delta: {
      stop_reason: "refusal",
      stop_sequence: null,
      stop_details: {
        type: "refusal",
        category: "cyber",
        explanation: "mock refusal",
      },
    },
    usage: { output_tokens: text.length },
  });
  sseEvent(res, "message_stop", { type: "message_stop" });
  res.end();
}

function isOpencodeRequest(res) {
  return opencodeServer !== undefined && res.socket?.server === opencodeServer;
}

// Claude Code accepts some tool names it does not declare, such as `Task` for
// `Agent` and deferred tools, so only CyDo tools are checked on its listener.
function checkAnthropicTool(res, name) {
  const request = res.anthropicTools;
  if ((request.strict || name.startsWith("mcp__cydo__")) && !request.names.includes(name))
    throw new Error(`Anthropic mock emitted undeclared tool ${name}. Declared tools: ${JSON.stringify(request.names)}`);
}

function anthropicTool(res, name, input) {
  if (isOpencodeRequest(res)) {
    if (typeof name !== "string" || name.length === 0)
      throw new Error("Missing tool name in OpenCode fixture response");
    switch (name) {
      case "Bash": {
        const shellInput = { command: input.command };
        if (input.background) shellInput.background = true;
        if (input.timeout !== undefined) shellInput.timeout = input.timeout;
        return { name: "shell", input: shellInput };
      }
      case "Task":
        return {
          name: "subagent",
          input: { agent: input.agent ?? "general", description: input.description, prompt: input.prompt,
            ...(input.sessionID ? { sessionID: input.sessionID } : {}) },
        };
      case "Read":
        return { name: "read", input: { path: input.file_path } };
      case "Write":
        return { name: "write", input: { path: input.file_path, content: input.content } };
      case "Edit":
        return {
          name: "edit",
          input: {
            path: input.file_path,
            oldString: input.old_string,
            newString: input.new_string,
          },
        };
      case "forms_run":
      case "execute":
      case "question":
      case "websearch":
      case "fx_elicit":
      case "verify_askform":
        return { name, input };
      default:
        if (name.startsWith("mcp__cydo__")) return { name, input };
        throw new Error(`Unsupported OpenCode fixture tool: ${name}`);
    }
  }
  if (!piServer || res.socket?.server !== piServer) return { name, input };
  if (typeof name !== "string" || name.length === 0)
    throw new Error("Missing tool name in Pi fixture response");
  switch (name) {
    case "Bash":
      return { name: "bash", input: { command: input.command } };
    case "Read":
      return { name: "read", input: { path: input.file_path } };
    case "Write":
      return { name: "write", input: { path: input.file_path, content: input.content } };
    case "Edit":
      return {
        name: "edit",
        input: {
          path: input.file_path,
          edits: [{ oldText: input.old_string, newText: input.new_string }],
        },
      };
    default:
      if (name.startsWith("mcp__")) return { name, input };
      throw new Error(`Unsupported Pi fixture tool: ${name}`);
  }
}

function streamToolUseResponse(
  res,
  toolName,
  input,
  model = "claude-sonnet-4-20250514",
  text,
) {
  ({ name: toolName, input } = anthropicTool(res, toolName, input));
  const msgId = nextMsgId();
  const toolId = nextToolId();
  sseEvent(res, "message_start", {
    type: "message_start",
    message: {
      id: msgId,
      type: "message",
      role: "assistant",
      content: [],
      model,
      stop_reason: null,
      stop_sequence: null,
      usage: { input_tokens: 10, output_tokens: 1 },
    },
  });
  const index = text === undefined ? 0 : 1;
  if (text !== undefined) {
    sseEvent(res, "content_block_start", {
      type: "content_block_start",
      index: 0,
      content_block: { type: "text", text: "" },
    });
    sseEvent(res, "content_block_delta", {
      type: "content_block_delta",
      index: 0,
      delta: { type: "text_delta", text },
    });
    sseEvent(res, "content_block_stop", { type: "content_block_stop", index: 0 });
  }
  sseEvent(res, "content_block_start", {
    type: "content_block_start",
    index,
    content_block: {
      type: "tool_use",
      id: toolId,
      name: toolName,
      input: {},
      caller: { type: "direct" },
    },
  });
  sseEvent(res, "content_block_delta", {
    type: "content_block_delta",
    index,
    delta: { type: "input_json_delta", partial_json: JSON.stringify(input) },
  });
  sseEvent(res, "content_block_stop", {
    type: "content_block_stop",
    index,
  });
  sseEvent(res, "message_delta", {
    type: "message_delta",
    delta: { stop_reason: "tool_use", stop_sequence: null },
    usage: { output_tokens: 20 },
  });
  sseEvent(res, "message_stop", { type: "message_stop" });
  res.end();
}

function createTitleSwitchOverlapFixture() {
  let held;
  let signalStarted;
  const started = new Promise((resolve) => {
    signalStarted = resolve;
  });

  return {
    started,
    hold(res, model, text) {
      if (held !== undefined)
        throw new Error("title switch overlap fixture already holds a response");
      held = { res, model, text };
      res.once("close", () => {
        if (held?.res === res) held = undefined;
      });
      signalStarted();
    },
    release() {
      if (held === undefined) return false;
      const pending = held;
      held = undefined;
      streamTextResponse(pending.res, pending.text, pending.model);
      return true;
    },
  };
}

const titleSwitchOverlapFixture = createTitleSwitchOverlapFixture();
let rejectedSteerCarrier;
let rejectedSteerReleaseRequested = false;
let codexChildTitleResponse;

// Stream a message whose first block is a complete Ask tool_use while a
// second Bash tool_use block keeps trickling input_json_delta for several
// seconds. Claude Code ≥2.1.2xx dispatches a completed tool_use block
// eagerly, so the Ask executes while the same assistant message is still
// streaming — the asker keeps emitting turn work after entering waiting.
function streamEagerAskThenSlowToolResponse(res, askInput, model) {
  const msgId = nextMsgId();
  sseEvent(res, "message_start", {
    type: "message_start",
    message: {
      id: msgId,
      type: "message",
      role: "assistant",
      content: [],
      model,
      stop_reason: null,
      stop_sequence: null,
      usage: { input_tokens: 10, output_tokens: 1 },
    },
  });
  const askToolId = nextToolId();
  sseEvent(res, "content_block_start", {
    type: "content_block_start",
    index: 0,
    content_block: {
      type: "tool_use",
      id: askToolId,
      name: "mcp__cydo__Ask",
      input: {},
      caller: { type: "direct" },
    },
  });
  sseEvent(res, "content_block_delta", {
    type: "content_block_delta",
    index: 0,
    delta: { type: "input_json_delta", partial_json: JSON.stringify(askInput) },
  });
  sseEvent(res, "content_block_stop", { type: "content_block_stop", index: 0 });

  const bash = anthropicTool(res, "Bash", { command: "echo post-ask-work" });
  const bashToolId = nextToolId();
  sseEvent(res, "content_block_start", {
    type: "content_block_start",
    index: 1,
    content_block: {
      type: "tool_use",
      id: bashToolId,
      name: bash.name,
      input: {},
      caller: { type: "direct" },
    },
  });
  const bashInput = JSON.stringify((piServer && res.socket?.server === piServer) || isOpencodeRequest(res) ? bash.input : {
    ...bash.input,
    // Long description → many small input_json_delta chunks. The asker must
    // demonstrably keep streaming turn work between the Ask dispatch and the
    // answer delivery, so the deltas have to tick faster than the answerer's
    // full answer cycle.
    description:
      "Work while the Ask is pending. ".repeat(16) + "End of description.",
  });
  const chunks = bashInput.match(/.{1,4}/g);
  // ~25s of trickle: long enough for the child to receive the question,
  // answer, run its post-answer work, and go idle — the deferred answer
  // delivery must land while this stream is still in flight.
  const interval = 25_000 / chunks.length;
  let i = 0;
  const timer = setInterval(() => {
    if (i < chunks.length) {
      sseEvent(res, "content_block_delta", {
        type: "content_block_delta",
        index: 1,
        delta: { type: "input_json_delta", partial_json: chunks[i++] },
      });
    } else {
      clearInterval(timer);
      sseEvent(res, "content_block_stop", {
        type: "content_block_stop",
        index: 1,
      });
      sseEvent(res, "message_delta", {
        type: "message_delta",
        delta: { stop_reason: "tool_use", stop_sequence: null },
        usage: { output_tokens: 40 },
      });
      sseEvent(res, "message_stop", { type: "message_stop" });
      res.end();
    }
  }, interval);
  res.on("close", () => clearInterval(timer));
}

function streamMultiToolUseResponse(
  res,
  toolNames,
  inputs,
  model = "claude-sonnet-4-20250514",
) {
  const msgId = nextMsgId();
  sseEvent(res, "message_start", {
    type: "message_start",
    message: {
      id: msgId,
      type: "message",
      role: "assistant",
      content: [],
      model,
      stop_reason: null,
      stop_sequence: null,
      usage: { input_tokens: 10, output_tokens: 1 },
    },
  });
  for (let i = 0; i < toolNames.length; i++) {
    const toolId = nextToolId();
    const { name, input } = anthropicTool(res, toolNames[i], inputs[i]);
    sseEvent(res, "content_block_start", {
      type: "content_block_start",
      index: i,
      content_block: {
        type: "tool_use",
        id: toolId,
        name,
        input: {},
        caller: { type: "direct" },
      },
    });
    sseEvent(res, "content_block_delta", {
      type: "content_block_delta",
      index: i,
      delta: {
        type: "input_json_delta",
        partial_json: JSON.stringify(input),
      },
    });
    sseEvent(res, "content_block_stop", {
      type: "content_block_stop",
      index: i,
    });
  }
  sseEvent(res, "message_delta", {
    type: "message_delta",
    delta: { stop_reason: "tool_use", stop_sequence: null },
    usage: { output_tokens: 20 },
  });
  sseEvent(res, "message_stop", { type: "message_stop" });
  res.end();
}

function streamMultiTextResponse(res, texts, model, releaseFile) {
  const msgId = nextMsgId();
  sseEvent(res, "message_start", {
    type: "message_start",
    message: {
      id: msgId, type: "message", role: "assistant", content: [], model,
      stop_reason: null, stop_sequence: null,
      usage: { input_tokens: 10, output_tokens: 1 },
    },
  });
  const finish = () => streamMultiTextBlocks(res, texts);
  if (releaseFile) holdResponseUntilFile(res, releaseFile, finish);
  else finish();
}

function streamMultiTextBlocks(res, texts) {
  for (let i = 0; i < texts.length; i++) {
    sseEvent(res, "content_block_start", {
      type: "content_block_start", index: i,
      content_block: { type: "text", text: "" },
    });
    sseEvent(res, "content_block_delta", {
      type: "content_block_delta", index: i,
      delta: { type: "text_delta", text: texts[i] },
    });
    sseEvent(res, "content_block_stop", { type: "content_block_stop", index: i });
  }
  sseEvent(res, "message_delta", {
    type: "message_delta",
    delta: { stop_reason: "end_turn", stop_sequence: null },
    usage: { output_tokens: 20 },
  });
  sseEvent(res, "message_stop", { type: "message_stop" });
  res.end();
}

// ---------------------------------------------------------------------------
// OpenAI Responses API helpers (Codex CLI)
// ---------------------------------------------------------------------------

function oaiSseEvent(res, event, data) {
  res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
}

async function oaiStreamTextResponse(
  res,
  text,
  totalTokensOverride,
  reasoningSummary,
  hold = false,
) {
  const respId = nextRespId();
  const msgId = nextMsgId();
  oaiSseEvent(res, "response.created", {
    type: "response.created",
    response: { id: respId },
  });
  if (reasoningSummary) {
    const item = {
      type: "reasoning",
      id: "rs_summary_fixture",
      summary: [],
      content: [],
    };
    oaiSseEvent(res, "response.output_item.added", {
      type: "response.output_item.added",
      output_index: 0,
      item,
    });
    for (const [summary_index, text] of reasoningSummary.entries()) {
      const part = { item_id: item.id, output_index: 0, summary_index };
      oaiSseEvent(res, "response.reasoning_summary_part.added", {
        type: "response.reasoning_summary_part.added",
        ...part,
        part: { type: "summary_text", text: "" },
      });
      for (const delta of [text.slice(0, 10), text.slice(10)]) {
        oaiSseEvent(res, "response.reasoning_summary_text.delta", {
          type: "response.reasoning_summary_text.delta",
          ...part,
          delta,
        });
      }
      oaiSseEvent(res, "response.reasoning_summary_text.done", {
        type: "response.reasoning_summary_text.done",
        ...part,
        text,
      });
    }
    // Give the browser a chance to assert on the streamed deltas.
    await new Promise((resolve) => setTimeout(resolve, 3000));
    oaiSseEvent(res, "response.output_item.done", {
      type: "response.output_item.done",
      output_index: 0,
      item: {
        ...item,
        summary: reasoningSummary.map((text) => ({ type: "summary_text", text })),
      },
    });
  }
  const outputIndex = reasoningSummary ? 1 : 0;
  const streamed = oaiStreamTextItem(res, msgId, text, outputIndex, hold);
  if (streamed) await streamed;
  if (res.destroyed) return;
  oaiSseEvent(res, "response.completed", {
    type: "response.completed",
    response: {
      id: respId,
      usage: {
        input_tokens: 10,
        input_tokens_details: null,
        output_tokens: text.length,
        output_tokens_details: null,
        total_tokens: totalTokensOverride ?? 10 + text.length,
      },
    },
  });
  res.end();
}

function oaiStreamTextItem(res, msgId, text, outputIndex, hold = false) {
  oaiSseEvent(res, "response.output_item.added", {
    type: "response.output_item.added",
    output_index: outputIndex,
    item: {
      type: "message",
      role: "assistant",
      id: msgId,
      content: [],
    },
  });
  const writeDelta = (delta) =>
    oaiSseEvent(res, "response.output_text.delta", {
      type: "response.output_text.delta",
      delta,
    });
  const finish = () => {
    oaiSseEvent(res, "response.output_item.done", {
      type: "response.output_item.done",
      output_index: outputIndex,
      item: {
        type: "message",
        role: "assistant",
        id: msgId,
        content: [{ type: "output_text", text }],
      },
    });
  };
  if (hold)
    return new Promise((resolve) => {
      holdHistoryResume(res, writeDelta, () => {
        finish();
        resolve();
      });
      res.once("close", resolve);
    });
  writeDelta(text);
  finish();
}

function oaiStreamLegacyMalformedTextResponse(res, text, totalTokensOverride) {
  const respId = nextRespId();
  const msgId = nextMsgId();
  oaiSseEvent(res, "response.created", {
    type: "response.created",
    response: { id: respId },
  });
  oaiSseEvent(res, "response.output_text.delta", {
    type: "response.output_text.delta",
    delta: text,
  });
  oaiSseEvent(res, "response.output_item.done", {
    type: "response.output_item.done",
    item: {
      type: "message",
      role: "assistant",
      id: msgId,
      content: [{ type: "output_text", text }],
    },
  });
  oaiSseEvent(res, "response.completed", {
    type: "response.completed",
    response: {
      id: respId,
      usage: {
        input_tokens: 10,
        input_tokens_details: null,
        output_tokens: text.length,
        output_tokens_details: null,
        total_tokens: totalTokensOverride ?? 10 + text.length,
      },
    },
  });
  res.end();
}

function oaiStreamShellCallResponse(res, command) {
  oaiStreamFunctionCallResponse(res, "exec_command", { cmd: command });
}

function oaiStreamFunctionCallResponse(
  res,
  name,
  args,
  totalTokensOverride,
  text,
  namespace,
) {
  const respId = nextRespId();
  const callId = nextCallId();
  const fn = namespace ? { name, namespace } : splitResponsesFunctionName(name);
  oaiSseEvent(res, "response.created", {
    type: "response.created",
    response: { id: respId },
  });
  if (text !== undefined) {
    oaiStreamTextItem(res, nextMsgId(), text, 0);
  }
  oaiSseEvent(res, "response.output_item.done", {
    type: "response.output_item.done",
    output_index: text === undefined ? 0 : 1,
    item: {
      type: "function_call",
      call_id: callId,
      ...fn,
      arguments: JSON.stringify(args),
    },
  });
  oaiSseEvent(res, "response.completed", {
    type: "response.completed",
    response: {
      id: respId,
      usage: {
        input_tokens: 10,
        input_tokens_details: null,
        output_tokens: 20,
        output_tokens_details: null,
        total_tokens: totalTokensOverride ?? 30,
      },
    },
  });
  res.end();
}

function oaiStreamMultiFunctionCallResponse(res, names, argsList) {
  const respId = nextRespId();
  oaiSseEvent(res, "response.created", {
    type: "response.created",
    response: { id: respId },
  });
  for (let i = 0; i < names.length; i++) {
    const callId = nextCallId();
    const fn = splitResponsesFunctionName(names[i]);
    oaiSseEvent(res, "response.output_item.done", {
      type: "response.output_item.done",
      output_index: i,
      item: {
        type: "function_call",
        call_id: callId,
        ...fn,
        arguments: JSON.stringify(argsList[i]),
      },
    });
  }
  oaiSseEvent(res, "response.completed", {
    type: "response.completed",
    response: {
      id: respId,
      usage: {
        input_tokens: 10,
        input_tokens_details: null,
        output_tokens: 20,
        output_tokens_details: null,
        total_tokens: 30,
      },
    },
  });
  res.end();
}

function oaiStreamCustomToolCallResponse(res, name, input) {
  const respId = nextRespId();
  const callId = nextCallId();
  // Extract raw patch string from the pattern's input object
  const rawInput =
    typeof input === "object" &&
    input !== null &&
    typeof input.input === "string"
      ? input.input
      : typeof input === "string"
        ? input
        : JSON.stringify(input);

  const itemId = `ctc_mock_${callId}`;

  oaiSseEvent(res, "response.created", {
    type: "response.created",
    response: { id: respId },
  });
  // 1. output_item.added — item in progress with empty input
  oaiSseEvent(res, "response.output_item.added", {
    type: "response.output_item.added",
    output_index: 0,
    item: {
      id: itemId,
      type: "custom_tool_call",
      status: "in_progress",
      call_id: callId,
      name,
      input: "",
    },
  });
  // 2. Single delta with full input (real API streams token by token)
  oaiSseEvent(res, "response.custom_tool_call_input.delta", {
    type: "response.custom_tool_call_input.delta",
    delta: rawInput,
    item_id: itemId,
    output_index: 0,
  });
  // 3. input.done with final assembled input
  oaiSseEvent(res, "response.custom_tool_call_input.done", {
    type: "response.custom_tool_call_input.done",
    input: rawInput,
    item_id: itemId,
    output_index: 0,
  });
  // 4. output_item.done — completed item with full input
  oaiSseEvent(res, "response.output_item.done", {
    type: "response.output_item.done",
    output_index: 0,
    item: {
      id: itemId,
      type: "custom_tool_call",
      status: "completed",
      call_id: callId,
      name,
      input: rawInput,
    },
  });
  oaiSseEvent(res, "response.completed", {
    type: "response.completed",
    response: {
      id: respId,
      usage: {
        input_tokens: 10,
        input_tokens_details: null,
        output_tokens: 20,
        output_tokens_details: null,
        total_tokens: 30,
      },
    },
  });
  res.end();
}

function oaiStreamWebSearchCallResponse(res, query, queries) {
  const respId = nextRespId();
  const wsId = `ws_mock_${nextCallId()}`;
  oaiSseEvent(res, "response.created", {
    type: "response.created",
    response: { id: respId },
  });
  // 1. Item added (in_progress, no action yet)
  oaiSseEvent(res, "response.output_item.added", {
    type: "response.output_item.added",
    output_index: 0,
    item: {
      id: wsId,
      type: "web_search_call",
      status: "in_progress",
    },
  });
  // 2. State: in_progress
  oaiSseEvent(res, "response.web_search_call.in_progress", {
    type: "response.web_search_call.in_progress",
    output_index: 0,
    item_id: wsId,
  });
  // 3. State: searching
  oaiSseEvent(res, "response.web_search_call.searching", {
    type: "response.web_search_call.searching",
    output_index: 0,
    item_id: wsId,
  });
  // 4. State: completed
  oaiSseEvent(res, "response.web_search_call.completed", {
    type: "response.web_search_call.completed",
    output_index: 0,
    item_id: wsId,
  });
  // 5. Final item with action containing query/queries
  oaiSseEvent(res, "response.output_item.done", {
    type: "response.output_item.done",
    output_index: 0,
    item: {
      id: wsId,
      type: "web_search_call",
      status: "completed",
      action: {
        type: "search",
        query: query,
        queries: queries || [query],
      },
    },
  });
  oaiSseEvent(res, "response.completed", {
    type: "response.completed",
    response: {
      id: respId,
      usage: {
        input_tokens: 10,
        input_tokens_details: null,
        output_tokens: 20,
        output_tokens_details: null,
        total_tokens: 30,
      },
    },
  });
  res.end();
}

// Extract the last user text from the Responses API input array.
function isCydoTaskReminderText(text) {
  return (
    typeof text === "string" &&
    text.trimStart().startsWith("[SYSTEM: Post-compaction task mode reminder]")
  );
}

function isCodexCompactionSummaryText(text) {
  return (
    typeof text === "string" &&
    text.includes("Conversation summary: previous context compacted.") &&
    text.trimStart().startsWith("Another language model started to solve")
  );
}

function asciiLowerCase(text) {
  return text.replace(/[A-Z]/g, (letter) => letter.toLowerCase());
}

// Rust str::trim uses Unicode White_Space, which differs from JavaScript trim.
function rustTrim(text) {
  return text.replace(/^\p{White_Space}+|\p{White_Space}+$/gu, "");
}

// context-fragments/src/fragment.rs: matches_marked_text.
function markedCodexContext(open, close) {
  return (text) =>
    asciiLowerCase(text.slice(0, open.length)) === open &&
    asciiLowerCase(text.slice(-close.length)) === close;
}

// Keep these matchers aligned with the pinned Codex version: rust-v0.171.0,
// codex-rs/core/src/context/contextual_user_message.rs.
const CODEX_CONTEXTUAL_USER_FRAGMENT_MATCHERS = {
  // core/src/context/user_instructions.rs
  userInstructions: markedCodexContext("# agents.md instructions", "</instructions>"),
  // core/src/context/world_state/environment.rs
  environmentsState: markedCodexContext("<environment_context>", "</environment_context>"),
  // context-fragments/src/additional_context.rs
  additionalContext(text) {
    const open = "<external_";
    if (!text.startsWith(open)) return false;
    const end = text.indexOf(">", open.length);
    if (end === -1) return false;
    const key = text.slice(open.length, end);
    return text.slice(end + 1).endsWith(`</external_${key}>`);
  },
  // core/src/context/agent_message_board_notification.rs
  agentMessageBoardNotification: markedCodexContext(
    "<agent_message_board_notification>",
    "</agent_message_board_notification>",
  ),
  // ext/skills/src/fragments.rs
  skillInstructions: markedCodexContext("<skill>", "</skill>"),
  // core/src/context/user_shell_command.rs
  userShellCommand: markedCodexContext("<user_shell_command>", "</user_shell_command>"),
  // core/src/context/turn_aborted.rs
  turnAborted: markedCodexContext("<turn_aborted>", "</turn_aborted>"),
  // core/src/context/subagent_notification.rs
  subagentNotification: markedCodexContext("<subagent_notification>", "</subagent_notification>"),
  // core/src/context/internal_model_context.rs
  internalModelContext(text) {
    return (
      (text.startsWith("<goal_context>") && text.endsWith("</goal_context>")) ||
      (/^<codex_internal_context source="[a-z][a-z0-9_]*">/.test(text) &&
        text.endsWith("</codex_internal_context>"))
    );
  },
  // core/src/context/recommended_plugins_instructions.rs
  recommendedPlugins: markedCodexContext("<recommended_plugins>", "</recommended_plugins>"),
  // core/src/context/legacy_unified_exec_process_limit_warning.rs
  legacyUnifiedExecProcessLimitWarning: (text) =>
    text.startsWith("Warning: The maximum number of unified exec processes you can keep open is"),
  // core/src/context/legacy_apply_patch_exec_command_warning.rs
  legacyApplyPatchExecCommandWarning: (text) =>
    text.startsWith("Warning: apply_patch was requested via ") &&
    text.endsWith("Use the apply_patch tool instead of exec_command."),
  // core/src/context/legacy_model_mismatch_warning.rs
  legacyModelMismatchWarning: (text) =>
    text.startsWith("Warning: Your account was flagged for potentially high-risk cyber activity"),
};
const codexContextualUserFragmentMatchers = Object.values(CODEX_CONTEXTUAL_USER_FRAGMENT_MATCHERS);

function isCodexContextualUserMessage(item) {
  return (
    item?.type === "message" &&
    item.role === "user" &&
    Array.isArray(item.content) &&
    item.content.some((part) => {
      if (part.type !== "input_text") return false;
      const text = rustTrim(part.text);
      return codexContextualUserFragmentMatchers.some((matches) => matches(text));
    })
  );
}

function isResponsesContextOnlyItem(item) {
  if (isCodexContextualUserMessage(item)) return true;
  const text = extractPromptTextSpan(item);
  return isCydoTaskReminderText(text) || isCodexCompactionSummaryText(text);
}

function isModeAReminderText(text) {
  return (
    isCydoTaskReminderText(text) &&
    text.includes("CYDO_SYSTEM_PROMPT_MODE_A_MARKER")
  );
}

function isModeBReminderText(text) {
  return (
    isCydoTaskReminderText(text) &&
    text.includes("CYDO_SYSTEM_PROMPT_MODE_B_MARKER")
  );
}

function promptItemTextBlocks(item) {
  if (item?.type === "agent_message") {
    const span = item.content.find((part) => part.type === "encrypted_content");
    return span ? [span.encrypted_content] : null;
  }
  if (!item || item.type !== "message" || item.role !== "user") return null;
  return responsesTextBlocks(item);
}

function extractPromptTextSpan(item) {
  if (item?.type === "agent_message") {
    return (
      item.content.find((span) => span.type === "encrypted_content")
        ?.encrypted_content ?? null
    );
  }
  if (!item || item.type !== "message" || item.role !== "user") return null;
  if (Array.isArray(item.content)) {
    for (const span of item.content) {
      if (span.type === "input_text") return span.text;
    }
  }
  if (typeof item.content === "string") return item.content;
  return "";
}

function lastPromptInputItem(input) {
  return input.findLast((item) => extractPromptTextSpan(item) !== null);
}

function isResponsesIntentItem(item) {
  return extractPromptTextSpan(item) !== null && !isResponsesContextOnlyItem(item);
}

function lastIntentInputItem(input) {
  return input.findLast(isResponsesIntentItem);
}

// Check if the input array contains tool output AFTER the last user message.
// Multi-turn inputs include tool outputs from previous turns, so we must only
// check for tool outputs that belong to the current (most recent) turn.
function hasToolOutput(input) {
  let lastUserIdx = -1;
  for (let i = input.length - 1; i >= 0; i--) {
    if (!isResponsesIntentItem(input[i])) continue;
    lastUserIdx = i;
    break;
  }
  if (lastUserIdx === -1) {
    for (let i = input.length - 1; i >= 0; i--) {
      const text = extractPromptTextSpan(input[i]);
      if (text === null) continue;
      lastUserIdx = i;
      break;
    }
  }
  return input
    .slice(lastUserIdx + 1)
    .some(
      (item) =>
        item.type === "local_shell_call_output" ||
        item.type === "function_call_output" ||
        item.type === "custom_tool_call_output" ||
        item.type === "mcp_tool_call_output",
    );
}

function handleResponses(req, res) {
  let body = "";
  req.on("data", (chunk) => (body += chunk));
  req.on("end", () => {
    let parsed;
    try {
      parsed = JSON.parse(body);
    } catch {
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "Invalid JSON" }));
      return;
    }

    const input = parsed.input || [];
    const requestedModel = parsed.model || "unknown";
    const userItem = lastPromptInputItem(input);
    const userText = extractPromptTextSpan(userItem);
    const intentItem = isResponsesContextOnlyItem(userItem)
      ? (lastIntentInputItem(input) ?? userItem)
      : userItem;
    const intentText = extractPromptTextSpan(intentItem);
    const isToolOutput = hasToolOutput(input);
    const usageFixture = isToolOutput ? null : (matchUsageHeadersFixture(userText) ?? null);
    const intent = intentText === null
      ? null
      : matchPattern(intentText, promptItemTextBlocks(intentItem), usageFixture);
    if (process.env.MOCK_OPENAI_CAPTURE) {
      appendFileSync(
        process.env.MOCK_OPENAI_CAPTURE,
        JSON.stringify({
          path: req.url || "/v1/responses",
          model: requestedModel,
          userText,
          input,
          threadId: req.headers["thread-id"] ?? null,
          isToolOutput,
          reasoningEffort: parsed.reasoning?.effort ?? null,
        }) + "\n",
      );
    }
    log(
      `[responses] model=${requestedModel} userText=${JSON.stringify(userText)} intentText=${JSON.stringify(intentText)} isToolOutput=${isToolOutput} inputLen=${input.length}`,
    );

    if (intent?.type === "stall" && intentText.includes(stallBeforeHeaders)) return;

    // Codex compaction reminder fixture:
    // `call switchmode check_old_user_absent` should only proceed when the
    // in-flight reminder already reached the model request.
    if (
      intent?.type === "tool_call" &&
      intent.name === "mcp__cydo__SwitchMode" &&
      intent.input?.continuation === "check_old_user_absent" &&
      !isModeAReminderText(userText)
    ) {
      oaiStreamTextResponse(res, "switchmode-reminder-missing");
      return;
    }

    if (intent?.type === "provider_http_400") {
      log("[responses] fixture returning HTTP 400");
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        error: { type: "invalid_request_error", message: "mock provider failure" },
      }));
      return;
    }

    // Terminal usage-limit failure: Codex maps a 429 with
    // {"error":{"type":"usage_limit_reached"}} to a fatal UsageLimitReached
    // turn error (no retries).
    if (intent?.type === "usage_limit_error") {
      res.writeHead(429, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          error: { type: "usage_limit_reached", resets_at: null },
        }),
      );
      return;
    }

    if (
      userText?.includes("CONTEXT CHECKPOINT COMPACTION") &&
      input.some((item) => extractPromptTextSpan(item)?.includes("COMPACT_FAILURE_FIXTURE"))
    ) {
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: { message: "COMPACT_PROBE_REFUSED", type: "invalid_request_error" } }));
      return;
    }

    if (intentText === "codex-model-reroute-probe") {
      res.setHeader("OpenAI-Model", "gpt-5.6-terra");
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      oaiStreamTextResponse(res, "codex-model-reroute-answer");
      return;
    }

    if (usageFixture) {
      const [slot, percent, minutes] = {
        "5h": ["primary", 42, 300],
        "7d": ["secondary", 71, 10080],
        "codex-week": ["primary", 70, 10080],
        "codex-spark": ["spark-primary", 13, 300],
      }[usageFixture];
      res.setHeader(`x-codex-${slot}-used-percent`, percent);
      res.setHeader(`x-codex-${slot}-window-minutes`, minutes);
      res.setHeader(`x-codex-${slot}-reset-at`, "2000000000");
      if (usageFixture === "codex-spark")
        res.setHeader("x-codex-spark-limit-name", "Spark");
    }

    res.writeHead(200, {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      Connection: "keep-alive",
    });

    if (
      intentText?.includes("Generate a concise title") &&
      intentText.includes("codex-child-end-title-fixture")
    ) {
      if (codexChildTitleResponse)
        throw new Error("The mock already holds a Codex child End title response");
      codexChildTitleResponse = res;
      res.once("close", () => {
        if (codexChildTitleResponse === res) codexChildTitleResponse = undefined;
      });
      return;
    }

    const fixtureInputIndex = input.findLastIndex(isResponsesIntentItem);
    const fixtureInput = input[fixtureInputIndex];
    const fixtureText = extractPromptTextSpan(fixtureInput);
    const fixtureIntent = fixtureText === intentText ? intent : null;

    if (fixtureIntent?.type === "spawn_child_then_wait") {
      const turn = input.slice(fixtureInputIndex + 1);
      const outputs = new Map(
        turn
          .filter((item) => item.type === "function_call_output")
          .map(({ call_id, output }) => [call_id, output]),
      );
      const calls = turn.filter(
        (item) => item.type === "function_call" && outputs.has(item.call_id),
      );
      const [spawn, wait] = calls;
      const target = spawn && JSON.parse(outputs.get(spawn.call_id)).agent_id;
      if (spawn && !target)
        throw new Error("Expected an agent_id from the collaboration spawn");
      const stages = [
        ["spawn_agent", { message: fixtureIntent.message }],
        ["wait_agent", { targets: [target], timeout_ms: 540_000 }],
        ["close_agent", { target }],
        ["resume_agent", { id: target }],
        ["send_input", { target, message: "SPIKE_CHILD" }],
        ["wait_agent", { targets: [target] }],
      ];
      if (calls.some((call, index) => call.name !== stages[index]?.[0]))
        throw new Error("Unexpected collaboration fixture tool sequence");
      const status = wait && JSON.parse(outputs.get(wait.call_id)).status[target];
      if (wait && (!status || !("completed" in status || "errored" in status)))
        throw new Error("Expected a completed or errored child after waiting");
      const stage = stages[calls.length];
      if (!stage || (calls.length === 3 && status.errored)) {
        oaiStreamTextResponse(res, "spawn child then wait done");
      } else {
        const [name, args] = stage;
        oaiStreamFunctionCallResponse(
          res, name, args, undefined, undefined, "multi_agent_v1",
        );
      }
      return;
    }

    if (fixtureIntent?.type === "spawn_child") {
      if (hasToolOutput(input.slice(fixtureInputIndex))) {
        oaiStreamTextResponse(res, "spawn child done");
      } else if (
        parsed.tools?.some((tool) => tool.name === "collaboration") ||
        input.some(
          (item) =>
            item.type === "additional_tools" &&
            item.role === "developer" &&
            item.tools.some(
              (tool) =>
                tool.type === "namespace" && tool.name === "collaboration",
            ),
        )
      ) {
        oaiStreamFunctionCallResponse(
          res,
          "spawn_agent",
          {
            message: fixtureIntent.message,
            task_name: "spike_child",
            fork_turns: "none",
          },
          undefined,
          undefined,
          "collaboration",
        );
      } else {
        oaiStreamFunctionCallResponse(
          res,
          "spawn_agent",
          { message: fixtureIntent.message },
          undefined,
          undefined,
          "multi_agent_v1",
        );
      }
      return;
    }

    if (fixtureText?.includes("follow up with child")) {
      if (hasToolOutput(input.slice(fixtureInputIndex))) {
        oaiStreamTextResponse(res, "Child follow-up delegated");
      } else {
        oaiStreamFunctionCallResponse(
          res,
          "followup_task",
          { target: "spike_child", message: "SPIKE_CHILD_FOLLOWUP" },
          undefined,
          undefined,
          "collaboration",
        );
      }
      return;
    }
    if (fixtureText === "SPIKE_CHILD_FOLLOWUP") {
      oaiStreamTextResponse(res, "Second child reply");
      return;
    }

    if (fixtureText === "SPIKE_CHILD") {
      oaiStreamTextResponse(res, "SPIKE_CHILD reply");
      return;
    }

    if (fixtureIntent?.type === "child_approval") {
      if (hasToolOutput(input.slice(fixtureInputIndex))) {
        oaiStreamTextResponse(res, "SPIKE_APPROVE reply");
      } else {
        oaiStreamFunctionCallResponse(res, "exec_command", {
          cmd: "printf spike-approval-marker",
          sandbox_permissions: "require_escalated",
          justification: "Verify approval routing for a harmless printf",
        });
      }
      return;
    }

    if (!isToolOutput && intent?.type === "history_resume") {
      void oaiStreamTextResponse(
        res,
        historyResumeText,
        undefined,
        undefined,
        true,
      );
      return;
    }

    if (
      isModeAReminderText(userText) &&
      (intentText === "hold turn for rejected steer" || isModeAReminderText(intentText))
    ) {
      oaiStreamTextResponse(res, "boundary-compaction-reminder-observed");
      return;
    }

    if (intentText === "hold turn for rejected steer") {
      if (rejectedSteerReleaseRequested) {
        rejectedSteerReleaseRequested = false;
        oaiStreamTextResponse(res, "original steer turn completed");
        return;
      }
      if (rejectedSteerCarrier)
        throw new Error("The mock already holds a steer carrier response");
      rejectedSteerCarrier = res;
      res.once("close", () => {
        if (rejectedSteerCarrier === res) rejectedSteerCarrier = undefined;
      });
      return;
    }

    if (
      !isToolOutput &&
      (intentText === "the carrier" || intentText === "the second carrier")
    ) {
      if (isModeAReminderText(userText)) {
        oaiStreamTextResponse(
          res,
          intentText === "the carrier"
            ? "rearmed-reminder-observed"
            : "second-reminder-observed",
        );
      } else {
        holdResponseUntilFile(res, "rearmed-reminder.release", () => {
          oaiStreamTextResponse(res, "carrier first sampling");
        });
      }
      return;
    }

    if (intentText === "rejected steer follow-up") {
      oaiStreamTextResponse(res, "manual steer retry reached model");
      return;
    }

    // If input contains tool output, check for multi-command flow before
    // defaulting to "Done."
    if (isToolOutput) {
      if (intent?.waitForExit || intent?.type === "timed_shell") {
        const result = input.findLast(
          (item) => item.type === "function_call_output",
        );
        if (!result || typeof result.output !== "string")
          throw new Error("Expected gated shell tool output to be a string");
        const session = result.output.match(
          /^Chunk ID: [^\n]+\nWall time: [^\n]+\nProcess running with session ID (\d+)\n/,
        );
        if (session) {
          oaiStreamFunctionCallResponse(res, "write_stdin", {
            session_id: Number(session[1]),
            chars: "",
            yield_time_ms: 10_000,
          });
          return;
        }
      }
      const origText = extractPromptTextSpan(lastIntentInputItem(input) ?? userItem);
      if (origText?.includes(stallOnFollowupMarker)) {
        oaiSseEvent(res, "response.created", {
          type: "response.created",
          response: { id: nextRespId() },
        });
        return;
      }
      // Multi-background-command: if original message was "run two background
      // commands" and we've only sent one exec_command so far, send the second.
      if (origText && /run two background commands/i.test(origText)) {
        const fcOutputCount = input.filter(
          (i) => i.type === "function_call_output",
        ).length;
        if (fcOutputCount < 2) {
          oaiStreamFunctionCallResponse(res, "exec_command", {
            cmd: waitForBackgroundCommandsRelease,
            yield_time_ms: 500,
          });
          return;
        }
      }
      if (
        origText &&
        /call waiting background resume fixture/i.test(origText) &&
        input.filter((item) => item.type === "function_call_output").length ===
          1
      ) {
        oaiStreamFunctionCallResponse(res, "mcp__cydo__Task", {
          tasks: [
            {
              task_type: "research",
              prompt:
                "run command with timeout 600000 until test -f /tmp/cydo-test-workspace/waiting-background-resume-child.release; do sleep 0.1; done && echo waiting-child-done",
              description: "Slow child",
            },
          ],
        });
        return;
      }
      if (origText && /codex filechange update fixture/i.test(origText)) {
        // Keep this path malformed on purpose: stderr-handling.spec.ts relies on
        // Codex surfacing a process/stderr payload for this fixture.
        oaiStreamLegacyMalformedTextResponse(res, "Done.");
        return;
      }
      oaiStreamTextResponse(res, "Done.");
      return;
    }

    if (userText === null) {
      oaiStreamTextResponse(res, "Done.");
      return;
    }

    // Detect compaction/summarization requests — Codex sends a summarization
    // prompt containing "CONTEXT CHECKPOINT COMPACTION" when compacting.
    if (userText.includes("CONTEXT CHECKPOINT COMPACTION")) {
      log("[responses] detected compaction summarization request");
      const releaseFile = input
        .map((item) => extractPromptTextSpan(item)?.match(/\bcompaction summary hold ([a-z0-9-]+\.release)\b/)?.[1])
        .find(Boolean);
      const respond = () => {
        if (releaseFile) log(`[responses] released compaction summary: ${releaseFile}`);
        oaiStreamTextResponse(res, "Conversation summary: previous context compacted.");
      };
      if (releaseFile) {
        log(`[responses] holding compaction summary: ${releaseFile}`);
        holdResponseUntilFile(res, releaseFile, respond);
      } else {
        respond();
      }
      return;
    }

    if (intent.type === "check_context") {
      const found = matchesContext(parsed, intent.contextChecks);
      oaiStreamTextResponse(
        res,
        found ? "context-check-passed" : "context-check-failed",
      );
      return;
    } else if (intent.type === "check_autonomous_reminder") {
      oaiStreamTextResponse(
        res,
        isModeBReminderText(userText)
          ? "autonomous-reminder-observed"
          : "autonomous-reminder-missing",
      );
      return;
    } else if (intent.type === "check_user_text") {
      const needle = Buffer.from(intent.needle, "base64").toString("utf-8");
      const found = typeof userText === "string" && userText.includes(needle);
      oaiStreamTextResponse(
        res,
        found ? "context-check-passed" : "context-check-failed",
      );
      return;
    } else if (intent.type === "stall") {
      // Send response.created to begin the stream, then stall indefinitely.
      // The session stays alive (waiting for LLM) so tests can kill it.
      oaiSseEvent(res, "response.created", {
        type: "response.created",
        response: { id: nextRespId() },
      });
      // Do NOT call res.end() — connection stays open until the process is killed.
    } else if (intent.type === "text") {
      respondUnlessHeld(res, intent, () =>
        oaiStreamTextResponse(
          res,
          intent.text,
          intent.totalTokens,
          intent.reasoningSummary,
        ),
      );
    } else if (intent.type === "text_then_tool") {
      oaiStreamFunctionCallResponse(
        res,
        "exec_command",
        { cmd: intent.input.command },
        undefined,
        intent.text,
      );
    } else if (intent.type === "quick_yield_shell") {
      oaiStreamFunctionCallResponse(res, "exec_command", {
        cmd: intent.command,
        yield_time_ms: 1,
      });
    } else if (intent.type === "background_shell") {
      // exec_command with short yield_time_ms — command keeps running after yield
      oaiStreamFunctionCallResponse(res, "exec_command", {
        cmd: intent.command,
        yield_time_ms: 500,
      });
    } else if (intent.type === "timed_shell") {
      oaiStreamFunctionCallResponse(res, "exec_command", {
        cmd: intent.command,
        yield_time_ms: intent.timeout,
      });
    } else if (intent.type === "shell") {
      oaiStreamShellCallResponse(res, intent.command);
    } else if (intent.type === "multi_tool_call") {
      // For the OpenAI/Codex protocol, only send the first tool call.
      // Codex doesn't support MCP + shell calls in parallel, and the
      // deferral mechanism is exercised even with a single Answer call.
      const first = intent.tool_calls[0];
      oaiStreamFunctionCallResponse(res, first.name, first.input);
    } else if (intent.type === "mixed_calls") {
      const calls = intent.tool_calls.map(({ name, input }) =>
        name === "Bash"
          ? { name: "exec_command", input: { cmd: input.command } }
          : { name, input },
      );
      oaiStreamMultiFunctionCallResponse(
        res,
        calls.map(({ name }) => name),
        calls.map(({ input }) => input),
      );
    } else if (intent.type === "autonomous_compaction_switchmode") {
      oaiStreamFunctionCallResponse(
        res,
        "mcp__cydo__SwitchMode",
        { continuation: "check_new_autonomous" },
        500000,
      );
    } else if (intent.name === "apply_patch") {
      oaiStreamCustomToolCallResponse(res, intent.name, intent.input);
    } else if (intent.type === "web_search") {
      oaiStreamWebSearchCallResponse(res, intent.query, [intent.query]);
    } else {
      // tool_call — names are already correct for the OpenAI/Codex protocol
      respondUnlessHeld(res, intent, () =>
        oaiStreamFunctionCallResponse(res, intent.name, intent.input),
      );
    }
  });
}

// ---------------------------------------------------------------------------
// Anthropic Messages API helpers (Claude Code)
// ---------------------------------------------------------------------------

// Claude prepends local-command context and can append a recovery instruction.
function userPromptText(content) {
  if (typeof content === "string") return content;
  const texts = (content ?? [])
    .filter(
      (block) =>
        block.type === "text" &&
        !block.text.trimStart().startsWith("<system-reminder>"),
    )
    .map((block) => block.text);
  let index = 0;
  if (texts.length > 1) {
    while (
      index + 1 < texts.length &&
      /^\[Request interrupted by user(?: for tool use)?\]$/.test(texts[index].trim())
    ) {
      index++;
    }
  }
  while (
    /^<local-command-caveat>[\s\S]*<\/local-command-caveat>$/.test(
      texts[index]?.trim() ?? "",
    ) &&
    /^<command-name>[^<]+<\/command-name>\s*<command-message>[^<]*<\/command-message>\s*<command-args>[\s\S]*<\/command-args>$/.test(
      texts[index + 1]?.trim() ?? "",
    ) &&
    /^<local-command-(stdout|stderr)>[\s\S]*<\/local-command-\1>$/.test(
      texts[index + 2]?.trim() ?? "",
    )
  ) {
    index += 3;
  }
  // A continuation summary can be the first block of the message that
  // carries the next real prompt.
  if (
    texts[index]?.trimStart().startsWith("This session is being continued from a previous conversation") &&
    index + 1 < texts.length
  ) {
    return texts.at(-1);
  }
  return texts[index];
}

// Extract the prompt from the most recent user message that has one.
function selectUserPrompt(messages) {
  for (let i = messages.length - 1; i >= 0; i--) {
    const msg = messages[i];
    if (msg.role !== "user") continue;
    const prompt = userPromptText(msg.content);
    if (prompt !== undefined) return { userText: prompt, messageBlocks: messageTextBlocks(msg.content) };
    // No user text found; signal tool_result if present
    if (
      Array.isArray(msg.content) &&
      msg.content.some((b) => b.type === "tool_result")
    ) {
      return { userText: null };
    }
  }
  return { userText: null };
}

function lastUserImages(messages) {
  const user = messages.findLast((message) => message.role === "user");
  return Array.isArray(user?.content)
    ? user.content.filter((block) => block.type === "image")
    : [];
}

function hasToolResult(messages) {
  for (let i = messages.length - 1; i >= 0; i--) {
    const msg = messages[i];
    if (msg.role !== "user") continue;
    if (Array.isArray(msg.content)) {
      // Don't signal tool_result if there's also user text (e.g. a steering message)
      if (userPromptText(msg.content) !== undefined) return false;
      return msg.content.some((b) => b.type === "tool_result");
    }
    return false;
  }
  return false;
}

function newAnthropicToolResults(messages) {
  const lastAssistant = messages.findLastIndex((message) => message.role === "assistant");
  const results = messages.slice(lastAssistant + 1)
    .filter((message) => message.role === "user" && Array.isArray(message.content))
    .flatMap((message) => message.content.filter((block) => block.type === "tool_result"));
  if (!results.length) return [];

  const calls = new Map(messages.slice(0, lastAssistant + 1)
    .filter((message) => message.role === "assistant" && Array.isArray(message.content))
    .flatMap((message) => message.content)
    .filter((block) => block.type === "tool_use")
    .map((block) => [block.id, block]));
  return results.map((result) => ({ result, call: calls.get(result.tool_use_id) }));
}

function parseToolResultJson(text) {
  try {
    return JSON.parse(text);
  } catch (error) {
    if (!(error instanceof SyntaxError)) throw error;
  }
}

// A result carrying inbox events comes from a call that worked: its error
// describes a killed child or an unanswered question.
function carriesIncomingEvent(content, openCode) {
  const text = Array.isArray(content)
    ? content.filter((part) => part.type === "text").map((part) => part.text).join("")
    : content;
  let payload = parseToolResultJson(text);
  if (openCode && typeof payload?.error?.message === "string")
    payload = parseToolResultJson(payload.error.message);
  return Array.isArray(payload?.events) && payload.events.length > 0;
}

function pendingUserTextBlocks(messages) {
  return messages
    .slice(messages.findLastIndex((message) => message.role === "assistant") + 1)
    .filter((message) => message.role === "user")
    .flatMap((message) => messageTextBlocks(message.content));
}

// Find the original (first) user text in the conversation — used to detect
// multi-step sequences when the last user message is a tool_result.
function findOriginalUserText(messages) {
  for (const msg of messages) {
    if (msg.role !== "user") continue;
    const prompt = userPromptText(msg.content);
    if (prompt !== undefined) return prompt;
  }
  return null;
}

function usageTestHeadersForText(userText) {
  if (typeof userText !== "string") return {};
  if (/usage headers fixture both/i.test(userText)) {
    const now = Math.floor(Date.now() / 1000);
    return {
      "anthropic-ratelimit-unified-status": "allowed_warning",
      "anthropic-ratelimit-unified-representative-claim": "five_hour",
      "anthropic-ratelimit-unified-5h-utilization": "0.42",
      "anthropic-ratelimit-unified-5h-reset": String(now + 3 * 3600),
      "anthropic-ratelimit-unified-5h-surpassed-threshold": "0.25",
      "anthropic-ratelimit-unified-7d-utilization": "0.71",
      "anthropic-ratelimit-unified-7d-reset": String(now + 6 * 86400),
    };
  }
  const fiveHour = /usage headers fixture 5h(?: (\d{1,2}|100)%)?/i.exec(userText);
  if (fiveHour) {
    return {
      "anthropic-ratelimit-unified-status": "allowed_warning",
      "anthropic-ratelimit-unified-representative-claim": "five_hour",
      "anthropic-ratelimit-unified-5h-utilization": fiveHour[1] === undefined
        ? "0.42" : String(Number(fiveHour[1]) / 100),
      "anthropic-ratelimit-unified-5h-reset": "2000000000",
      "anthropic-ratelimit-unified-5h-surpassed-threshold": "0.25",
    };
  }
  if (/usage headers fixture 7d/i.test(userText)) {
    return {
      "anthropic-ratelimit-unified-status": "allowed_warning",
      "anthropic-ratelimit-unified-representative-claim": "seven_day",
      "anthropic-ratelimit-unified-7d-utilization": "0.71",
      "anthropic-ratelimit-unified-7d-reset": "2000000000",
      "anthropic-ratelimit-unified-7d-surpassed-threshold": "0.5",
    };
  }
  return {};
}

// Auto mode (`--permission-mode auto`) asks the API to judge each tool call
// (`safeguards: [{type: "dangerous_tool_use"}]`) and reads the verdicts from
// `message_delta.delta.safeguard_results`; without one, Claude Code blocks
// the call. Flag the calls whose input mentions AUTO_MODE_FLAG.
function attachDangerousToolUseVerdicts(res) {
  const write = res.write.bind(res);
  const inputs = new Map(); // tool_use id → streamed input JSON
  const idsByIndex = new Map();
  res.write = (chunk, ...rest) => {
    const text = chunk.toString();
    const match = /^event: (\S+)\ndata: (.*)\n\n$/s.exec(text);
    if (!match) return write(chunk, ...rest);
    const data = JSON.parse(match[2]);
    if (
      data.type === "content_block_start" &&
      data.content_block.type === "tool_use"
    ) {
      idsByIndex.set(data.index, data.content_block.id);
      inputs.set(data.content_block.id, "");
    } else if (
      data.type === "content_block_delta" &&
      data.delta.type === "input_json_delta"
    ) {
      const id = idsByIndex.get(data.index);
      inputs.set(id, inputs.get(id) + data.delta.partial_json);
    } else if (data.type === "message_delta") {
      const toolUses = {};
      for (const [id, input] of inputs)
        toolUses[id] = input.includes("AUTO_MODE_FLAG")
          ? {
              type: "evaluated",
              outcome: "flagged",
              explanation: "mock classifier: the call mentions AUTO_MODE_FLAG",
            }
          : { type: "evaluated", outcome: "not_flagged" };
      data.delta.safeguard_results = [
        {
          type: "dangerous_tool_use",
          status: { type: "available", tool_uses: toolUses },
        },
      ];
      return write(`event: ${match[1]}\ndata: ${JSON.stringify(data)}\n\n`);
    }
    return write(chunk, ...rest);
  };
}

const piRetriedPrompts = new Set();

function handlePiFixture(res, prompt, model) {
  const text = prompt?.replace(/\n+\[\/SYSTEM\]\s*$/, "").trimEnd();
  const hold = /\bpi hold ([a-z0-9-]+)$/.exec(text ?? "");
  if (hold) {
    holdResponseUntilFile(res, `pi-${hold[1]}.release`, () => {
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      streamTextResponse(res, `Released ${hold[1]}`, model);
    });
    return true;
  }
  if (text?.endsWith("pi retry once")) {
    if (piRetriedPrompts.has(text)) {
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      streamTextResponse(res, "Pi retry succeeded", model);
    } else {
      piRetriedPrompts.add(text);
      messagesProviderError(res, 500, "api_error", "Pi fixture HTTP 500");
    }
    return true;
  }
  if (text?.endsWith("pi rate limit")) {
    messagesProviderError(res, 429, "rate_limit_error", "Pi fixture HTTP 429");
    return true;
  }
  return false;
}

function messagesProviderError(res, status, type, message) {
  res.writeHead(status, { "Content-Type": "application/json" });
  res.end(JSON.stringify({ type: "error", error: { type, message } }));
}

function handleMessages(req, res) {
  let body = "";
  req.on("data", (chunk) => (body += chunk));
  req.on("end", () => {
    let parsed;
    try {
      parsed = JSON.parse(body);
    } catch {
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "Invalid JSON" }));
      return;
    }

    const rawMessages = parsed.messages || [];
    // Claude Code ≥2.1.2xx interleaves system-role turns (skill/agent-type
    // listings) into the conversation. Step-sequencing gates below count
    // conversational messages only, so strip system turns up front.
    const messages = rawMessages.filter((m) => m.role !== "system");
    let { userText, messageBlocks } = selectUserPrompt(messages);
    // Claude may merge consecutive user prompts after an API error. In
    // that request the last prompt block controls this fixture.
    if (userText !== null && matchPattern(userText, messageBlocks).type === "provider_http_400")
      userText = messageBlocks.findLast((text) => !text.trimStart().startsWith("<system-reminder>"));
    if (process.env.MOCK_ANTHROPIC_CAPTURE) {
      const users = messages.filter((message) => message.role === "user");
      appendFileSync(
        process.env.MOCK_ANTHROPIC_CAPTURE,
        JSON.stringify({
          path: req.url || "/v1/messages",
          model: parsed.model || "unknown",
          messageCount: messages.length,
          messages,
          stream: parsed.stream ?? null,
          userText,
          systemText: messageTextBlocks(parsed.system),
          lastUserTextBlocks: messageTextBlocks(users.at(-1)?.content),
          systemTextBlocks: messageTextBlocks(parsed.system),
          priorUserTextBlocks: users
            .slice(0, -1)
            .flatMap((message) => messageTextBlocks(message.content)),
          isToolResult: hasToolResult(messages),
          effort: parsed.output_config?.effort ?? null,
          tools: Array.isArray(parsed.tools)
            ? parsed.tools.map((tool) => ({
                name: tool?.name ?? null,
                description:
                  typeof tool?.description === "string"
                    ? tool.description
                    : null,
                input_schema: tool?.input_schema ?? null,
              }))
            : [],
        }) + "\n",
      );
    }
    const requestedModel = parsed.model || "unknown";
    const isToolResult = hasToolResult(messages);
    const openCode = isOpencodeRequest(res);
    const listener = openCode ? "opencode" : piServer && res.socket?.server === piServer ? "pi" : "default";
    const names = (parsed.tools ?? []).map((tool) => tool.name);
    res.anthropicTools = { names, strict: listener !== "default" };

    const results = newAnthropicToolResults(messages);
    for (const { result, call } of results) {
      const body = JSON.stringify(result.content);
      log(`[messages:${listener}] tool_result name=${call?.name ?? "unknown"} id=${result.tool_use_id} is_error=${result.is_error ?? false} body=${body?.slice(0, 2000)}`);
    }
    // Requests with user text are resumed or interrupted turns, where an aborted
    // call is normal. Native tools are not checked: many tests cause non-zero
    // shell exits and permission denials on purpose.
    if (isToolResult) {
      const prompt = messages.findLast((message) =>
        message.role === "user" && userPromptText(message.content) !== undefined);
      if (!userPromptText(prompt?.content)?.includes(expectToolErrorMarker)) {
        for (const { result, call } of results) {
          if (result.is_error === true && call?.name.startsWith("mcp__cydo__") &&
              !carriesIncomingEvent(result.content, openCode))
            throw new Error(`Anthropic mock received error for ${call.name}. Input: ${JSON.stringify(call.input)}. Result: ${JSON.stringify(result.content)}. Declared tools: ${JSON.stringify(names)}`);
        }
      }
    }
    const images = lastUserImages(messages);
    if (images.length) {
      log(`image content detected`);
    }
    log(
      `model=${requestedModel} userText=${JSON.stringify(userText)} isToolResult=${isToolResult} msgCount=${messages.length}`,
    );
    const model = requestedModel;
    if (
      userText?.includes(stallBeforeHeaders) &&
      matchPattern(userText, messageBlocks).type === "stall"
    ) return;

    if (
      piServer && res.socket?.server === piServer &&
      userText?.startsWith("<conversation>") &&
      userText.includes("Create a structured context checkpoint summary")
    ) {
      if (userText.includes("COMPACT_FAILURE_FIXTURE")) {
        messagesProviderError(res, 400, "invalid_request_error", "COMPACT_PROBE_REFUSED");
      } else {
        res.writeHead(200, { "Content-Type": "text/event-stream" });
        streamTextResponse(res, "Pi compaction summary", model);
      }
      return;
    }
    const fixturePrompt = interruptedReplyPrompt(userText);
    if (
      piServer && res.socket?.server === piServer && parsed.tools?.length &&
      handlePiFixture(res, fixturePrompt, model)
    ) return;
    const interruptedReply =
      /^interrupted Claude reply (text|thinking|tool)(\n)?$/.exec(fixturePrompt);
    if (interruptedReply) {
      interruptClaudeReply(
        res,
        parsed.stream === true,
        model,
        interruptedReply[1],
        interruptedReply[2] !== undefined,
      );
      return;
    }
    if (
      fixturePrompt === "interrupted Claude reply follow-up" ||
      (isToolResult &&
        interruptedReplyPrompt(findOriginalUserText(messages)) ===
          "interrupted Claude reply tool")
    ) {
      const answer = isToolResult
        ? "streamed-after-tool"
        : "streamed-follow-up";
      console.log(`[mock-api] ${answer} stream=${parsed.stream}`);
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      streamTextResponse(res, answer, model);
      return;
    }
    if (
      userText?.startsWith("CRITICAL: Respond with TEXT ONLY.") &&
      userText.includes("COMPACT_FAILURE_FIXTURE")
    ) {
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ type: "error", error: { message: "COMPACT_PROBE_REFUSED", type: "invalid_request_error" } }));
      return;
    }
    if (!parsed.stream) {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        id: nextMsgId(),
        type: "message",
        role: "assistant",
        model,
        content: [{ type: "text", text: "Hello" }],
        stop_reason: "end_turn",
        stop_sequence: null,
        usage: { input_tokens: 10, output_tokens: 1 },
      }));
      return;
    }
    const usageTestHeaders = usageTestHeadersForText(userText);
    if (userText !== null && matchPattern(userText, messageBlocks).type === "provider_http_400") {
      log("[messages] fixture returning HTTP 400");
      messagesProviderError(res, 400, "invalid_request_error", "mock provider failure");
      return;
    }
    if (userText === "usage-model-overload-probe") {
      log(`[usage-model-overload-probe] ${model}`);
      if (model.startsWith("claude-opus")) {
        res.writeHead(529, { "content-type": "application/json" });
        res.end(JSON.stringify({
          type: "error",
          error: { type: "overloaded_error", message: "mock overloaded" },
        }));
      } else {
        res.writeHead(200, { "content-type": "text/event-stream" });
        streamTextResponse(res, "fallback-answer", model);
      }
      return;
    }
    res.writeHead(200, {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      Connection: "keep-alive",
      ...usageTestHeaders,
    });

    if (parsed.tools?.length) {
      const currentTurn = pendingUserTextBlocks(messages);
      const trigger = currentTurn
        .map((text) => /^Reply text-only with tool_use stop \((short|long)\)$/.exec(text.trim()))
        .find(Boolean);
      if (trigger) {
        const retryNotice =
          "The previous response failed to produce a valid tool call. Please retry the tool call now.";
        if (currentTurn.some((text) => text.includes(retryNotice))) {
          streamTextResponse(res, "Malformed tool call retry succeeded", model);
        } else {
          const withdrawn = "Withdrawn".repeat(trigger[1] === "long" ? 8192 : 1);
          streamTextResponse(res, withdrawn, model, "tool_use");
        }
        return;
      }
    }

    if (fixturePrompt === "send-now streaming hold" && parsed.tools?.length) {
      streamTextResponse(
        res, "send-now-streaming-prefix", model, "end_turn", false, "send-now-stream.release",
      );
      return;
    }

    if (fixturePrompt === "Claude joined Undo fixture" && parsed.tools?.length) {
      streamMultiTextResponse(
        res, ["joined-undo-first", "joined-undo-last"], model, "joined-undo-reply.release",
      );
      return;
    }

    if (
      Array.isArray(parsed.safeguards) &&
      parsed.safeguards.some((s) => s?.type === "dangerous_tool_use")
    ) {
      attachDangerousToolUseVerdicts(res);
    }

    if (fixturePrompt === "Claude background WaitUntil fixture" && names.includes("Agent")) {
      streamToolUseResponse(res, "Agent", {
        description: "Test background WaitUntil",
        prompt: "Claude child WaitUntil fixture expect-tool-error",
        subagent_type: "general-purpose",
        run_in_background: true,
      }, model);
      return;
    }

    if (fixturePrompt?.trim() === "Claude child WaitUntil fixture expect-tool-error") {
      holdResponseUntilFile(res, "claude-child-wait-until.release", () => {
        streamToolUseResponse(res, "mcp__cydo__WaitUntil", {
          description: "Condition remains unmet",
          command: "exit 1",
          interval: 1,
        }, model);
      });
      return;
    }

    const originalText = findOriginalUserText(messages);
    if (
      interruptedReplyPrompt(originalText)?.trim() === "Claude child WaitUntil fixture expect-tool-error" &&
      results.some(({ result, call }) =>
        call?.name === "mcp__cydo__WaitUntil" && result.is_error === true
      )
    ) {
      const handback = parsed.tools.find((tool) => tool.name === "SubagentHandback");
      if (!handback?.input_schema || handback.defer_loading)
        throw new Error(`Expected a loaded SubagentHandback schema, got ${JSON.stringify(handback)}`);
      streamToolUseResponse(res, "SubagentHandback", {
        message: "Background WaitUntil child finished.",
      }, model);
      return;
    }

    if (
      interruptedReplyPrompt(originalText) === "Claude background WaitUntil fixture" &&
      pendingUserTextBlocks(messages).some((text) =>
        text.includes('<agent-message from="') &&
        text.includes("[Subagent hand-back]") &&
        text.includes("\n  Background WaitUntil child finished.\n</agent-message>")
      )
    ) {
      streamTextResponse(res, "Received the background WaitUntil child result.", model);
      return;
    }

    if (
      interruptedReplyPrompt(originalText) === "Claude background WaitUntil fixture" &&
      userText?.startsWith("[SYSTEM: Background work still running]")
    ) {
      streamTextResponse(res, "Waiting for the background child.", model);
      return;
    }

    if (
      typeof userText === "string" &&
      userText.startsWith("[SYSTEM: Mode switch:") &&
      originalText?.includes("title-switch-overlap-fixture")
    ) {
      const released = titleSwitchOverlapFixture.release();
      log(
        `title-switch-overlap release=${released ? "completed" : "already-closed"}`,
      );
      streamTextResponse(res, "mode-switch-title-release", model);
      return;
    }

    // Reminded that background work it started is still running, the agent
    // that "forgot" it (see patterns.mjs) stops it. Any other agent is
    // waiting for it and just ends its turn again (the default for system
    // messages).
    if (
      typeof userText === "string" &&
      userText.includes("Background work still running]") &&
      /run forgotten command/i.test(originalText ?? "")
    ) {
      const taskId = userText.match(/\(task ID: (\w+)\)/)[1];
      streamToolUseResponse(res, "TaskStop", { task_id: taskId }, model);
      return;
    }

    // The primary model refuses (twice: the CLI first retries it once),
    // then the CLI retries the turn on its fallback model for the refusal's
    // category, which answers. (Only the conversation itself: a title
    // request quoting the prompt carries no tools.)
    if (
      userText?.includes("refuse-fallback-test") &&
      parsed.tools?.length > 0
    ) {
      if (model.startsWith("claude-opus-4-8")) {
        streamTextResponse(res, "fallback-answer", model);
      } else if (userText.includes("hold model refusal")) {
        holdResponseUntilFile(res, "model-refusal.release", () => {
          streamRefusalResponse(res, "refused-partial", model);
        });
      } else {
        streamRefusalResponse(res, "refused-partial", model);
      }
      return;
    }

    // If last message contains tool_result, check for multi-step sequences
    // before defaulting to "Done."
    if (isToolResult) {
      const origText = findOriginalUserText(messages);
      const wakeCommand = isOpencodeRequest(res) &&
        origText?.match(/call ask start opencode background wake (.+)/i)?.[1];
      if (wakeCommand && messages.length <= 3) {
        streamToolUseResponse(res, "Bash", {
          command: wakeCommand.trim(),
          description: "Running command",
          background: true,
        }, model);
        return;
      }
      if (origText && /fork multi-block rounds fixture/i.test(origText)) {
        if (messages.length <= 3) {
          streamMultiToolUseResponse(
            res, ["Bash", "Bash"],
            [{ command: "echo second-round-a" }, { command: "echo second-round-b" }],
            model,
          );
        } else {
          streamMultiTextResponse(
            res, ["fork-final-first-block", "fork-final-last-block"], model,
          );
        }
        return;
      }
      if (
        origText &&
        /sequential required commit children/i.test(origText) &&
        messages.length <= 3
      ) {
        streamToolUseResponse(
          res,
          "mcp__cydo__Task",
          {
            tasks: [
              {
                task_type: "test_commit_child_require",
                description: "second required commit",
                prompt:
                  "run command echo second > second-required.txt && git add second-required.txt && git commit -m second-required",
              },
            ],
          },
          model,
        );
        return;
      }
      if (origText && /run orphan then switchmode/i.test(origText)) {
        // Step 2: after the timed Bash command completes, call SwitchMode.
        // Only do this on the first tool_result (3 messages: user, assistant/bash, user/result).
        // Subsequent tool_results (from SwitchMode rejection etc.) get "Done."
        // so Claude can yield its turn and attempt to exit.
        if (messages.length <= 3) {
          streamToolUseResponse(
            res,
            "mcp__cydo__SwitchMode",
            { continuation: "plan" },
            model,
          );
          return;
        }
      }
      if (
        origText &&
        /switchmode after child asks/i.test(origText) &&
        messages.length <= 3
      ) {
        // Step 2: parent receives Task tool result containing the child's question.
        // Only fire on the first tool result (messages.length == 3: initial user,
        // assistant Task call, user Task result with question). Subsequent tool results
        // in the same session (e.g. the SwitchMode result itself at messages.length==5)
        // must fall through to "Done." so the session can exit and the mode switch fires.
        // The guard also prevents the plan_mode continuation (which carries over the full
        // history) from looping back and calling SwitchMode('plan') again.
        streamToolUseResponse(
          res,
          "mcp__cydo__SwitchMode",
          { continuation: "plan" },
          model,
        );
        return;
      }
      if (
        origText &&
        /handoff while child asks/i.test(origText) &&
        /Task prompt:.*test_handoff_with_children/.test(origText)
      ) {
        // This is the test_handoff_with_children child task (not the parent conversation).
        // Step 2: child receives Task result with grandchild question → try Handoff (rejected).
        // Step 3: child receives Handoff error → answer the pending question (qid=1).
        // Steps distinguished by message count.
        if (messages.length <= 3) {
          // First tool result: question arrived, try Handoff.
          streamToolUseResponse(
            res,
            "mcp__cydo__Handoff",
            { continuation: "done", prompt: "handoff-while-child-asks-prompt" },
            model,
          );
          return;
        } else if (messages.length <= 5) {
          // Second tool result: Handoff was rejected, answer the grandchild's question.
          // Extract the real qid from the prior Task tool result that delivered the question.
          const askedQid = (() => {
            for (const m of messages) {
              if (m.role !== "user" || !Array.isArray(m.content)) continue;
              for (const part of m.content) {
                if (part.type !== "tool_result") continue;
                const text =
                  typeof part.content === "string"
                    ? part.content
                    : Array.isArray(part.content)
                      ? part.content.map((c) => c.text ?? "").join("")
                      : "";
                const match = text.match(
                  /"status"\s*:\s*"question"[^}]*"qid"\s*:\s*(\d+)/,
                );
                if (match) return parseInt(match[1], 10);
              }
            }
            return null;
          })();
          if (askedQid === null) {
            streamTextResponse(res, "Done.", model);
            return;
          }
          streamToolUseResponse(
            res,
            "mcp__cydo__Answer",
            { qid: askedQid, message: "handoff-test-answered" },
            model,
          );
          return;
        }
      }
      streamTextResponse(res, "Done.", model);
      return;
    }

    if (userText === null) {
      streamTextResponse(res, "Done.", model);
      return;
    }

    // Regression (resume.spec.ts "resumed waiting parent can create a sub-task"):
    // a parent resumed to process sub-task batch results must be able to spawn
    // another sub-task. Keyed off a canary in the parent's original message so
    // this only affects that test's batch-result resume turn.
    const resumeOrig = findOriginalUserText(messages);
    if (
      userText.includes(
        "Continue your work using these results, as you would with a Task tool result.",
      ) &&
      resumeOrig &&
      resumeOrig.includes("RESPAWN-AFTER-RESUME")
    ) {
      streamToolUseResponse(
        res,
        "mcp__cydo__Task",
        {
          tasks: [
            {
              task_type: "research",
              description: "respawn child",
              prompt: 'reply with "respawn-child-done"',
            },
          ],
        },
        model,
      );
      return;
    }

    if (isOpencodeRequest(res)) {
      const lastText = pendingUserTextBlocks(messages)
        .map((text) => text.trim())
        .findLast((text) => !text.startsWith("[SYSTEM: Background work still running]"));
      if (/^<background-result kind="subagent"(?:\s|>)/.test(lastText ?? "")) {
        streamTextResponse(res, "parent wake reply", model);
        return;
      }
      const follow = /^spawn task again (.+)$/is.exec(lastText ?? "");
      if (follow && !isToolResult) {
        const sessionID = messages.flatMap((message) =>
          Array.isArray(message.content)
            ? message.content.filter((block) => block.type === "tool_result")
                .flatMap((block) => messageTextBlocks(block.content))
            : [],
        ).map((text) => /\(sessionID: (ses_\w+)\)/.exec(text)?.[1]).findLast(Boolean);
        if (!sessionID) throw new Error("OpenCode follow-up requires a prior subagent result");
        streamToolUseResponse(res, "Task", {
          sessionID,
          description: "subagent follow-up",
          prompt: follow[1].trim(),
        }, model);
        return;
      }
      const bgDoneNotice = lastText !== undefined && (() => {
        const open = /^<background-result(?=\s|>)([^>]*)>/.exec(lastText);
        if (!open || !lastText.endsWith("</background-result>")) return false;
        if (!/(?:^|\s)kind="shell"(?=\s|$)/.test(open[1])) return false;
        const inner = lastText.slice(open[0].length, -"</background-result>".length);
        if (inner.includes("<background-result") || inner.includes("</background-result>")) {
          return false;
        }
        return inner.split("\n").some((line) => line.trim() === "bg-done");
      })();
      if (bgDoneNotice) {
        const finish = () =>
          streamTextResponse(res, "Background command finished: bg-done", model);
        if (originalText?.includes("call ask start opencode background wake")) {
          // Keep the autonomous turn open while the harness releases the receipt.
          const release = "/tmp/cydo-test-workspace/opencode-wake-reply.release";
          const timer = setInterval(() => {
            if (!existsSync(release)) return;
            clearInterval(timer);
            finish();
          }, 15);
          res.on("close", () => clearInterval(timer));
        } else {
          finish();
        }
        return;
      }
    }

    const nativePreamble = "You are a subagent spawned by another session.\n";
    const prompt = isOpencodeRequest(res) && userText?.startsWith(nativePreamble)
      ? userText.slice(nativePreamble.length)
      : userText;
    const intent = matchPattern(prompt, messageBlocks);
    if (isOpencodeRequest(res) && intent.type === "tool_call" && intent.name === "Task"
        && !parsed.tools?.some((tool) => tool.name === "subagent")) {
      streamTextResponse(res, "Subagents are unavailable.", model);
      return;
    }
    if (images.length && intent.type === "text") {
      const details = images.map(({ source }) => {
        const prefix = Buffer.from(source.data, "base64")
          .subarray(0, 3)
          .toString("hex");
        return `${source.media_type} ${prefix}`;
      });
      intent.text = `image received: ${details.join(", ")}`;
    }

    if (intent.type === "history_resume") {
      streamTextResponse(res, historyResumeText, model, undefined, true);
    } else if (intent.type === "check_context") {
      const found = matchesContext(parsed, intent.contextChecks);
      streamTextResponse(
        res,
        found ? "context-check-passed" : "context-check-failed",
        model,
      );
      return;
    } else if (intent.type === "check_user_text") {
      const needle = Buffer.from(intent.needle, "base64").toString("utf-8");
      const found = typeof userText === "string" && userText.includes(needle);
      streamTextResponse(
        res,
        found ? "context-check-passed" : "context-check-failed",
        model,
      );
      return;
    } else if (
      intent.type === "stall" ||
      (userText.trim() === "[Request interrupted by user for tool use]" &&
        (originalText?.includes(stallOnFollowupMarker) ||
          messageTextBlocks(
            messages.findLast(({ role }) => role === "user")?.content,
          ).includes("stall session")))
    ) {
      // Send message_start to begin the stream, then stall indefinitely.
      // The session stays alive (waiting for LLM) so tests can Kill it.
      sseEvent(res, "message_start", {
        type: "message_start",
        message: {
          id: nextMsgId(),
          type: "message",
          role: "assistant",
          content: [],
          model,
          stop_reason: null,
          stop_sequence: null,
          usage: { input_tokens: 10, output_tokens: 0 },
        },
      });
      // Do NOT call res.end() — connection stays open until the process is killed.
    } else if (intent.type === "held_title") {
      titleSwitchOverlapFixture.hold(res, model, intent.text);
    } else if (intent.type === "switchmode_after_title_started") {
      titleSwitchOverlapFixture.started.then(() => {
        streamToolUseResponse(
          res,
          "mcp__cydo__SwitchMode",
          { continuation: intent.continuation },
          model,
        );
      });
    } else if (intent.type === "text") {
      respondUnlessHeld(res, intent, () =>
        streamTextResponse(res, intent.text, model),
      );
    } else if (intent.type === "text_then_tool") {
      streamToolUseResponse(res, "Bash", intent.input, model, intent.text);
    } else if (intent.type === "narration") {
      streamNarrationResponse(
        res,
        intent.reasoning,
        intent.narration,
        intent.text,
        model,
      );
    } else if (intent.type === "parallel_shell") {
      const toolNames = intent.commands.map(() => "Bash");
      const inputs = intent.commands.map((cmd) => ({
        command: cmd,
        description: "Running command",
      }));
      streamMultiToolUseResponse(res, toolNames, inputs, model);
    } else if (
      intent.type === "multi_tool_call" ||
      intent.type === "mixed_calls"
    ) {
      const toolNames = intent.tool_calls.map((tc) => tc.name);
      const inputs = intent.tool_calls.map((tc) => tc.input);
      streamMultiToolUseResponse(res, toolNames, inputs, model);
    } else if (intent.type === "eager_ask") {
      streamEagerAskThenSlowToolResponse(
        res,
        { tid: intent.tid, message: intent.message },
        model,
      );
    } else if (intent.type === "orphan_then_switchmode") {
      // Step 1: run a never-exiting command with a short timeout — the timeout
      // causes Claude to background it, then the tool_result triggers step 2
      // (SwitchMode). Not `sleep`: Claude ≥2.1.3xx refuses a foreground
      // `sleep N` with N ≥ 25 before running it.
      streamToolUseResponse(
        res,
        "Bash",
        { command: "tail -f /dev/null", timeout: 2000, description: "Running command" },
        model,
      );
    } else if (intent.type === "timed_shell") {
      streamToolUseResponse(
        res,
        "Bash",
        {
          command: intent.command,
          timeout: intent.timeout,
          description: "Running command",
        },
        model,
      );
    } else if (intent.type === "shell" || intent.type === "background_shell") {
      const shellInput = { command: intent.command, description: "Running command" };
      if (intent.type === "background_shell" && isOpencodeRequest(res)) {
        shellInput.background = true;
      }
      const respond = () =>
        streamToolUseResponse(
          res,
          "Bash",
          shellInput,
          model,
        );
      if (intent.delay) {
        const timer = setTimeout(respond, intent.delay);
        res.on("close", () => clearTimeout(timer));
      } else {
        respond();
      }
    } else {
      // tool_call — map generic names to Anthropic tool names
      let toolName = intent.name;
      let input = intent.input;
      if (intent.name === "write_file") {
        toolName = "Write";
        input = { file_path: intent.input.path, content: intent.input.content };
      } else if (intent.name === "read_file") {
        toolName = "Read";
        input = { file_path: intent.input.path };
      }
      respondUnlessHeld(res, intent, () =>
        streamToolUseResponse(res, toolName, input, model),
      );
    }
  });
}

// ---------------------------------------------------------------------------
// Gemini GenerateContent API (Antigravity CLI / agy)
// ---------------------------------------------------------------------------

function geminiResponse(model, parts, totalTokens, finishReason = "STOP") {
  const promptTokens = 10;
  const candidateTokens =
    totalTokens != null
      ? Math.max(1, totalTokens - promptTokens)
      : Math.max(
          1,
          parts.reduce((sum, p) => sum + (p.text ? p.text.length : 10), 0),
        );
  return {
    candidates: [
      {
        content: {
          role: "model",
          parts,
        },
        finishReason,
      },
    ],
    usageMetadata: {
      promptTokenCount: promptTokens,
      candidatesTokenCount: candidateTokens,
      totalTokenCount: promptTokens + candidateTokens,
    },
    modelVersion: model,
  };
}

function geminiSend(res, stream, model, parts, totalTokens) {
  const payload = { response: geminiResponse(model, parts, totalTokens) };
  if (stream) {
    res.writeHead(200, {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      Connection: "keep-alive",
    });
    res.write(`data: ${JSON.stringify(payload)}\n\n`);
    res.end();
  } else {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify(payload));
  }
}

function unwrapGeminiUserRequest(text) {
  const m = text.match(/^<USER_REQUEST>\r?\n?([\s\S]*?)\r?\n?<\/USER_REQUEST>/);
  return m ? m[1] : text;
}

const geminiMailboxPreamble =
  /^(?:The following is a <SYSTEM_MESSAGE>[^\r\n]*\r?\n\r?\n)?<SYSTEM_MESSAGE>(?:\r?\n|$)/;
const geminiConversationId = "[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}";

// Classifies one Antigravity mailbox envelope by its outer frame and sender.
// The payload is opaque: it is never searched for wrapper tags or markers.
function parseGeminiMailbox(text) {
  const preamble = text.match(geminiMailboxPreamble);
  if (!preamble) return null;
  const body = text
    .slice(preamble[0].length)
    .match(
      /^\[Message\] timestamp=\S+ sender=(\S+) priority=\S+ content=([\s\S]*?)\r?\n<\/SYSTEM_MESSAGE>$/,
    );
  if (!body) throw new Error(`Malformed Antigravity mailbox message: ${text}`);
  const [, sender, content] = body;
  if (sender === "system")
    return {
      kind: "system_notice",
      idle: /^Subagent \S+ has gone idle\./.test(content),
    };
  if (new RegExp(`^${geminiConversationId}$`, "i").test(sender))
    return { kind: "delegated_prompt", text: content, blocks: [content] };
  // Native background tasks append /task-N to the owning conversation ID.
  if (new RegExp(`^${geminiConversationId}/task-\\d+$`, "i").test(sender))
    return { kind: "background_notice" };
  throw new Error(`Unknown Antigravity mailbox sender: ${sender}`);
}

// One typed event per Gemini content entry.
function geminiEvent({ role, parts }) {
  if (role !== "user" && role !== "model")
    throw new Error(`Unknown Gemini content role: ${role}`);
  const response = parts.findLast(
    (part) => part.functionResponse != null,
  )?.functionResponse;
  if (response) return { kind: "response", name: response.name };
  if (role === "model") {
    if (parts.some((part) => part.functionCall != null))
      return { kind: "call" };
    const answered = parts.some(
      (part) => typeof part.text === "string" && part.text && !part.thought,
    );
    return { kind: answered ? "answer" : "thought" };
  }
  const blocks = geminiTextBlocks(parts);
  const text = blocks.join("\n");
  if (!text) throw new Error("Gemini user entry without text");
  const mailbox = parseGeminiMailbox(text);
  if (mailbox) return mailbox;
  const images = parts
    .filter((p) => p.inlineData?.data && p.inlineData?.mimeType)
    .map((p) => p.inlineData);
  return {
    kind: "user_prompt",
    text: unwrapGeminiUserRequest(text),
    blocks,
    images,
  };
}

// The pending turn is everything after the last answered model entry. Its
// prompt is the latest genuine prompt there; a response counts only when it
// follows that prompt; an idle notice matters only when neither exists.
function geminiPendingTurn(events) {
  const pending = events.slice(
    events.findLastIndex((event) => event.kind === "answer") + 1,
  );
  const promptIndex = pending.findLastIndex(
    (event) =>
      event.kind === "user_prompt" || event.kind === "delegated_prompt",
  );
  const owned = pending.slice(promptIndex + 1);
  return {
    prompt: pending[promptIndex],
    response: owned.findLast((event) => event.kind === "response"),
    idleNotice: owned.some(
      (event) => event.kind === "system_notice" && event.idle,
    ),
  };
}

function extractGeminiSystemText(parsed) {
  const parts = parsed.systemInstruction?.parts;
  if (!Array.isArray(parts)) return "";
  return geminiTextBlocks(parts).join("\n");
}

function extractGeminiWorkspaceDir(systemText) {
  const m = systemText.match(/Active Workspaces:\r?\n-\s+([^\r\n]+)/);
  return m ? m[1].trim() : null;
}

function resolveGeminiPath(p, workspaceDir) {
  if (p.startsWith("/")) return p;
  return `${workspaceDir.replace(/\/+$/, "")}/${p}`;
}

function mapGeminiToolCall(name, args, workspaceDir, declaredTools) {
  if (name === "Bash") {
    return {
      name: "run_command",
      args: {
        CommandLine: args.command,
        WaitMsBeforeAsync: args.timeout ?? 5000,
        toolSummary: args.description || "Run command",
      },
    };
  }
  if (name === "write_file") {
    return {
      name: "write_file",
      args: {
        Path: resolveGeminiPath(args.path, workspaceDir),
        Content: args.content,
        ...(args.append ? { Append: true } : { Overwrite: true }),
      },
    };
  }
  if (name === "Edit") {
    return {
      name: "edit_file",
      args: {
        Path: resolveGeminiPath(args.file_path, workspaceDir),
        Target: args.old_string,
        Replacement: args.new_string,
      },
    };
  }
  if (name === "read_file") {
    return {
      name: "read_file",
      args: {
        Path: resolveGeminiPath(args.path, workspaceDir),
      },
    };
  }
  if (name.startsWith("mcp__")) {
    const parts = name.split("__");
    if (parts.length !== 3 || !parts[1] || !parts[2]) {
      throw new Error(`Invalid MCP tool name: ${name}`);
    }
    const directName = `mcp_${parts[1]}_${parts[2]}`;
    if (declaredTools.has(directName)) {
      return { name: directName, args: { toolSummary: "Call MCP tool", ...args } };
    }
    if (!declaredTools.has("call_mcp_tool")) {
      throw new Error(
        `MCP tool ${name} requested, but neither ${directName} nor call_mcp_tool was declared (declared: ${JSON.stringify([...declaredTools])})`,
      );
    }
    return {
      name: "call_mcp_tool",
      args: {
        ServerName: parts[1],
        ToolName: parts[2],
        Arguments: args,
      },
    };
  }
  return { name, args };
}

function handleGeminiGenerateContent(req, res) {
  const stream = true;
  let body = "";
  req.on("data", (chunk) => (body += chunk));
  req.on("end", () => {
    let model, parsed, envelope;
    try {
      envelope = JSON.parse(body);
      ({ model, request: parsed } = envelope);
      if (!Array.isArray(parsed?.contents)) {
        throw new Error("Missing contents");
      }
    } catch {
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: { message: "Invalid JSON" } }));
      return;
    }

    const send = geminiSend.bind(null, res, stream, model);
    const declaredTools = new Set(
      (parsed.tools ?? []).flatMap((t) =>
        (t.functionDeclarations ?? []).map((fn) => fn.name),
      ),
    );
    const systemText = extractGeminiSystemText(parsed);
    const workspaceDir = extractGeminiWorkspaceDir(systemText);
    const contents = parsed.contents;
    const events = contents.map(geminiEvent);
    const { prompt, response, idleNotice } = geminiPendingTurn(events);
    const userText = prompt?.text ?? null;
    const isToolOutput = response != null;
    log(
      `[gemini] model=${model} stream=${stream} contents=${contents.length} toolOut=${isToolOutput} user=${JSON.stringify((userText ?? "").slice(0, 120))} rid=${envelope.requestId} tools=${JSON.stringify([...declaredTools])}`,
    );

    if (
      process.env.MOCK_GEMINI_CAPTURE &&
      !systemText.includes("conversation title generator")
    ) {
      const variant = cloudCodeVariants.get(model);
      const userEntries = contents.filter(
        (entry) =>
          entry.role === "user" &&
          !entry.parts.some((p) => p.functionResponse != null),
      );
      const priorUserTextBlocks = userEntries
        .slice(0, -1)
        .flatMap((entry) =>
          entry.parts
            .filter((p) => typeof p.text === "string" && p.text.length > 0)
            .map((p) => unwrapGeminiUserRequest(p.text)),
        );
      appendFileSync(
        process.env.MOCK_GEMINI_CAPTURE,
        JSON.stringify({
          model: variant?.model ?? model,
          userText,
          stream,
          isToolOutput,
          effort: variant?.effort ?? null,
          priorUserTextBlocks,
          contents,
          requestId: envelope.requestId,
          declaredTools: [...declaredTools],
          route: "cloud-code",
          routeModel: model,
        }) + "\n",
      );
    }

    // Antigravity runs a background title-generator call alongside user turns.
    if (systemText.includes("conversation title generator")) {
      const agyNativeTitle = (text) => {
        if (!text) return "Test Conversation";
        const replyMatch = text.match(/reply with "([^"]*)"/i);
        if (replyMatch) return `Native: ${replyMatch[1]}`;
        const sysMatch = text.match(
          /\[SYSTEM: (?:(?:Task prompt|Session start|Mode switch|Handoff)(?:: [^\]\n]+)?)\]\n\n([\s\S]*)\n{2,}\[\/SYSTEM\]/,
        );
        const body = (sysMatch ? sysMatch[1] : text)
          .replace(/\s+/g, " ")
          .trim()
          .slice(0, 60);
        return `Native: ${body}`;
      };
      const respond = () => send([{ text: agyNativeTitle(userText) }]);
      if (userText?.includes("hold native title")) {
        holdResponseUntilFile(res, "agy-native-title.release", respond);
      } else {
        respond();
      }
      return;
    }

    if (response) {
      if (response.name === "invoke_subagent") {
        send([{ text: "spawn child done" }]);
        return;
      }
      if (userText?.includes(stallOnFollowupMarker)) {
        res.writeHead(200, {
          "Content-Type": "text/event-stream",
          "Cache-Control": "no-cache",
          Connection: "keep-alive",
        });
        return;
      }
      const release = userText?.match(/hold-after-result ([\w.-]+)/)?.[1];
      respondUnlessHeld(res, { holdFile: release }, () =>
        send([{ text: "Done." }]),
      );
      return;
    }

    if (!prompt) {
      // Tell a daemon's completion turn apart from the turn that started it.
      const daemonFinished =
        events.at(-1).kind === "background_notice" &&
        events.some(
          (event) =>
            event.kind === "user_prompt" &&
            /run daemon command /i.test(event.text),
        );
      const text = daemonFinished ? "Daemon finished." : "Done.";
      send([{ text: idleNotice ? "subagent idle" : text }]);
      return;
    }

    const { blocks: messageBlocks, images = [] } = prompt;
    const sharedIntent = matchPattern(userText, messageBlocks);
    if (sharedIntent.type === "provider_http_400") {
      log("[gemini] fixture returning HTTP 400");
      res.writeHead(400, { "Content-Type": "application/json" });
      res.end(JSON.stringify({
        error: { code: 400, status: "INVALID_ARGUMENT", message: "mock provider failure" },
      }));
      return;
    }
    if (sharedIntent.type === "spawn_child") {
      if (!declaredTools.has("invoke_subagent")) {
        throw new Error(
          "spawn child requested, but invoke_subagent was not declared",
        );
      }
      const delegated = events[0].kind === "delegated_prompt";
      send([
        {
          functionCall: {
            id: nextCallId(),
            name: "invoke_subagent",
            args: {
              Prompt: sharedIntent.message,
              Role: delegated ? "agy grandchild" : "agy child",
              TypeName: delegated ? "research" : "self",
              Workspace: "inherit",
            },
          },
        },
      ]);
      return;
    }

    const malformedMcp = userText.match(
      /malformed call_mcp_tool (missing-server|empty-name|missing-arguments)/,
    );
    if (malformedMcp && declaredTools.has("call_mcp_tool")) {
      const cases = {
        "missing-server": { ToolName: "Task", Arguments: {} },
        "empty-name": { ServerName: "cydo", ToolName: "", Arguments: {} },
        "missing-arguments": { ServerName: "cydo", ToolName: "Task" },
      };
      send([
        {
          functionCall: {
            id: nextCallId(),
            name: "call_mcp_tool",
            args: cases[malformedMcp[1]],
          },
        },
      ]);
      return;
    }

    const append = userText.match(/^append to file (\S+) with content (.+)$/s);
    const intent = append
      ? {
          type: "tool_call",
          name: "write_file",
          input: { path: append[1], content: append[2], append: true },
        }
      : sharedIntent;
    if (images.length && intent.type === "text") {
      const details = images.map(({ data, mimeType }) => {
        const prefix = Buffer.from(data, "base64")
          .subarray(0, 3)
          .toString("hex");
        return `${mimeType} ${prefix}`;
      });
      intent.text = `image received: ${details.join(", ")}`;
    }

    if (intent.type === "check_context") {
      const found = matchesContext(parsed, intent.contextChecks);
      send([{ text: found ? "context-check-passed" : "context-check-failed" }]);
      return;
    }
    if (intent.type === "check_user_text") {
      const needle = Buffer.from(intent.needle, "base64").toString("utf-8");
      const found = userText.includes(needle);
      send([{ text: found ? "context-check-passed" : "context-check-failed" }]);
      return;
    }
    if (intent.type === "stall") {
      res.writeHead(200, {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        Connection: "keep-alive",
      });
      // Keep connection open until killed.
      return;
    }
    if (intent.type === "history_resume") {
      res.writeHead(200, {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        Connection: "keep-alive",
      });
      const write = (response) =>
        res.write(`data: ${JSON.stringify({ response })}\n\n`);
      holdHistoryResume(
        res,
        (text) => write(geminiResponse(model, [{ text }], undefined, null)),
        () => {
          write(geminiResponse(model, []));
          res.end();
        },
      );
      return;
    }
    if (intent.type === "text") {
      respondUnlessHeld(res, intent, () =>
        send([{ text: intent.text }], intent.totalTokens),
      );
      return;
    }
    if (intent.type === "narration") {
      send([
        { thought: true, text: intent.reasoning },
        { text: intent.text },
      ]);
      return;
    }
    if (intent.type === "parallel_shell") {
      const parts = intent.commands.map((command) => {
        const mapped = mapGeminiToolCall(
          "Bash",
          { command, description: "Running command" },
          workspaceDir,
          declaredTools,
        );
        return {
          functionCall: {
            id: nextCallId(),
            name: mapped.name,
            args: mapped.args,
          },
        };
      });
      send(parts);
      return;
    }
    if (intent.type === "multi_tool_call" || intent.type === "mixed_calls") {
      const parts = intent.tool_calls.map((tc) => {
        const mapped = mapGeminiToolCall(
          tc.name,
          tc.input,
          workspaceDir,
          declaredTools,
        );
        return {
          functionCall: {
            id: nextCallId(),
            name: mapped.name,
            args: mapped.args,
          },
        };
      });
      send(parts);
      return;
    }
    if (
      intent.type === "shell" ||
      intent.type === "background_shell" ||
      intent.type === "timed_shell"
    ) {
      const mapped = mapGeminiToolCall(
        "Bash",
        {
          command: intent.command,
          timeout:
            intent.type === "background_shell"
              ? 500
              : (intent.timeout ?? 5000),
          description: "Running command",
        },
        workspaceDir,
        declaredTools,
      );
      const respond = () =>
        send([
          {
            functionCall: {
              id: nextCallId(),
              name: mapped.name,
              args: mapped.args,
            },
          },
        ]);
      if (intent.delay) {
        const timer = setTimeout(respond, intent.delay);
        res.on("close", () => clearTimeout(timer));
      } else {
        respond();
      }
      return;
    }
    if (intent.type === "tool_call" || intent.type === "text_then_tool") {
      const name = intent.type === "text_then_tool" ? "Bash" : intent.name;
      const mapped = mapGeminiToolCall(
        name,
        intent.input,
        workspaceDir,
        declaredTools,
      );
      respondUnlessHeld(res, intent, () =>
        send([
          ...(intent.type === "text_then_tool" ? [{ text: intent.text }] : []),
          {
            functionCall: {
              id: nextCallId(),
              name: mapped.name,
              args: mapped.args,
            },
          },
        ]),
      );
      return;
    }

    send([{ text: "Done." }]);
  });
}

const cloudCodeModels = {};
const cloudCodeModelGroups = {};
const cloudCodeVariants = new Map();
// Variant enums from Antigravity 1.5.23's embedded Gemini model catalog.
for (const [id, displayName, variants, defaultLevel] of [
  ["gemini-4-hydrogen", "Gemini 4 Hydrogen", { low: 463, medium: 462, high: 461, xhigh: 464 }, "low"],
  ["gemini-4-carbon", "Gemini 4 Carbon", { low: 438, medium: 437, high: 427 }, "medium"],
  ["gemini-4-neon", "Gemini 4 Neon", { low: 465, medium: 466, high: 467, xhigh: 468 }, "high"],
  ["gemini-3.1-pro", "Gemini 3.1 Pro", { low: 36, high: 37 }, "high"],
]) {
  const supportedThinkingLevels = [];
  for (const [effort, enumId] of Object.entries(variants)) {
    const thinkingSuffix = `-${effort}`;
    const thinkingDisplayName = effort[0].toUpperCase() + effort.slice(1);
    const variantId = id + thinkingSuffix;
    supportedThinkingLevels.push({ thinkingSuffix, thinkingDisplayName });
    cloudCodeVariants.set(variantId, { model: id, effort });
    cloudCodeModels[variantId] = {
      displayName: `${displayName} (${thinkingDisplayName})`,
      model: `MODEL_PLACEHOLDER_M${enumId}`,
      apiProvider: "API_PROVIDER_GOOGLE_GEMINI",
      maxTokens: 100000,
      maxOutputTokens: 8192,
    };
  }
  cloudCodeModelGroups[id] = {
    displayName,
    supportedThinkingLevels,
    defaultThinkingSuffix: `-${defaultLevel}`,
  };
}
const cloudCodeResponses = {
  "/v1internal:loadCodeAssist": {
    currentTier: { id: "free-tier", name: "Free" },
    cloudaicompanionProject: "mock-project",
  },
  "/v1internal:fetchAvailableModels": {
    models: cloudCodeModels,
    groupedModels: cloudCodeModelGroups,
    defaultAgentModelId: "gemini-4-neon-high",
    agentModelSorts: [{ groups: [{ modelIds: Object.keys(cloudCodeModels) }] }],
  },
  "/v1internal:listExperiments": {
    flags: [
      // Task 64577’s Cloud Code MCP probe confirmed this flag enables MCP declarations under OAuth.
      { name: "enable-customization-kind-mcp", boolValue: true },
      {
        name: "invoke-subagent-config",
        stringValue: '{"enabled":true,"always_inherit_model":false}',
      },
      {
        name: "enable-resume-conversations-from-restart",
        // Spike 64547 found that OAuth ACP reads the gate before this refresh.
        boolValue: process.env.MOCK_AGY_RESUME_CONVERSATIONS === "1",
      },
    ],
  },
  "/v1internal:fetchUserInfo": {},
  "/v1internal:retrieveUserQuotaSummary": {
    groups: [
      {
        displayName: "Gemini Models",
        buckets: [
          {
            bucketId: "gemini-weekly",
            displayName: "Weekly Limit Remaining",
            window: "weekly",
            remainingFraction: 0.9,
            resetTime: new Date(
              (Math.floor(Date.now() / 1000) + 6 * 86400) * 1000,
            ).toISOString(),
          },
          {
            bucketId: "gemini-5h",
            displayName: "Five Hour Limit Remaining",
            window: "5h",
            remainingFraction: 0.95,
            resetTime: new Date(
              (Math.floor(Date.now() / 1000) + 4 * 3600) * 1000,
            ).toISOString(),
          },
        ],
      },
      {
        displayName: "Claude and GPT models",
        buckets: [
          {
            bucketId: "3p-weekly",
            displayName: "Weekly Limit Remaining",
            window: "weekly",
            remainingFraction: 1,
          },
          {
            bucketId: "3p-5h",
            displayName: "Five Hour Limit Remaining",
            window: "5h",
            remainingFraction: 1,
          },
        ],
      },
    ],
  },
  "/v1internal:fetchAdminControls": {},
};

const claudeUsageAuthority = "api.anthropic.com:443";
const claudeUsageResponses = new Map();
let claudeUsageRequests = 0;
const codexUsageResponses = new Map();
let codexUsageRequests = 0;
let previewReceiverHits = 0;

let claudeUsageTlsServer;

function createClaudeUsageTlsServer() {
  return createHttpsServer(
    {
      key: readFileSync(new URL("./certs/proxy.key", import.meta.url)),
      cert: readFileSync(new URL("./certs/proxy.crt", import.meta.url)),
    },
    (req, res) => {
      const path = req.url.split("?", 1)[0];
      log(`[claude-usage] HTTPS ${req.method} ${path}`);
      if (
        !["api.anthropic.com", claudeUsageAuthority].includes(req.headers.host) ||
        req.method !== "GET" ||
        path !== "/api/oauth/usage"
      ) {
        res.writeHead(404).end();
        return;
      }
      claudeUsageRequests++;
      const token = req.headers.authorization?.replace(/^Bearer /, "");
      const { status, body, fiveHourResetAfterSeconds } =
        claudeUsageResponses.get(token) ??
        claudeUsageResponses.get(undefined) ??
        { status: 404, body: {} };
      const responseBody =
        fiveHourResetAfterSeconds === undefined
          ? body
          : {
              ...body,
              five_hour: {
                ...body.five_hour,
                resets_at: new Date(
                  (Math.floor(Date.now() / 1000) + fiveHourResetAfterSeconds) *
                    1000,
                ).toISOString(),
              },
            };
      log(`[claude-usage] usage request #${claudeUsageRequests} => ${status}`);
      res.writeHead(status, { "Content-Type": "application/json" });
      res.end(JSON.stringify(responseBody));
    },
  );
}

async function setUsageResponse(req, res, responses) {
  let text = "";
  req.setEncoding("utf8");
  try {
    for await (const chunk of req) {
      text += chunk;
      if (text.length > 65536) {
        res.writeHead(413).end();
        return;
      }
    }
    const { token, status, body, fiveHourResetAfterSeconds } = JSON.parse(text);
    if (
      (token !== undefined && typeof token !== "string") ||
      !Number.isInteger(status) ||
      (status !== 200 && (status < 400 || status > 599)) ||
      body === null ||
      typeof body !== "object" ||
      Array.isArray(body) ||
      (fiveHourResetAfterSeconds !== undefined &&
        (!Number.isInteger(fiveHourResetAfterSeconds) ||
          fiveHourResetAfterSeconds <= 0))
    ) {
      res.writeHead(400).end();
      return;
    }
    responses.set(token, { status, body, fiveHourResetAfterSeconds });
    res.writeHead(204).end();
  } catch {
    res.writeHead(400).end();
  }
}

function handleRequest(req, res) {
  const url = new URL(req.url, `http://${req.headers.host}`);
  log(`${req.method} ${url.pathname}`);

  if (url.pathname === "/api/claude-usage" && req.method === "POST") {
    void setUsageResponse(req, res, claudeUsageResponses);
    return;
  }

  if (url.pathname === "/api/claude-usage/requests" && req.method === "GET") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ requests: claudeUsageRequests }));
    return;
  }

  if (url.pathname === "/api/codex-usage" && req.method === "POST") {
    void setUsageResponse(req, res, codexUsageResponses);
    return;
  }

  if (url.pathname === "/api/codex-usage/requests" && req.method === "GET") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ requests: codexUsageRequests }));
    return;
  }

  if (url.pathname === "/backend-api/wham/usage" && req.method === "GET") {
    codexUsageRequests++;
    const token = req.headers.authorization?.replace(/^Bearer /, "");
    const { status, body } =
      codexUsageResponses.get(token) ??
      codexUsageResponses.get(undefined) ??
      {
        status: 200,
        body: {
          plan_type: "plus",
          rate_limit: null,
          credits: null,
          additional_rate_limits: null,
        },
      };
    res.writeHead(status, { "Content-Type": "application/json" });
    res.end(JSON.stringify(body));
    return;
  }

  if (url.pathname === "/backend-api/wham/accounts/check" && req.method === "GET") {
    const accountId = "cydo-mock-chatgpt-account";
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({
      accounts: [{
        id: accountId,
        name: "Probe workspace",
        workspace_backend_origin: "https://chatgpt.com",
        account_routing_override: "NO_CONSTRAINT",
      }],
      default_account_id: accountId,
    }));
    return;
  }

  if (url.pathname === "/api/preview-receiver") {
    previewReceiverHits++;
    res.writeHead(204).end();
    return;
  }
  if (url.pathname === "/api/preview-receiver/hits" && req.method === "GET") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify(previewReceiverHits));
    return;
  }

  // Health check
  if (url.pathname === "/api/hello" && req.method === "GET") {
    res.writeHead(200, { "Content-Type": "text/plain" });
    res.end("ok");
    return;
  }

  if (
    url.pathname === "/api/release-rejected-steer-carrier" &&
    req.method === "POST"
  ) {
    const carrier = rejectedSteerCarrier;
    rejectedSteerCarrier = undefined;
    res.writeHead(204).end();
    if (carrier) oaiStreamTextResponse(carrier, "original steer turn completed");
    else rejectedSteerReleaseRequested = true;
    return;
  }

  if (url.pathname === "/api/codex-child-end-title") {
    if (req.method === "GET") {
      res.writeHead(codexChildTitleResponse ? 204 : 409).end();
      return;
    }
    if (req.method === "POST") {
      const pending = codexChildTitleResponse;
      codexChildTitleResponse = undefined;
      res.writeHead(pending ? 204 : 409).end();
      if (pending) oaiStreamTextResponse(pending, "Child End Title");
      return;
    }
  }

  // Messages API (handles /v1/messages and /v1/messages?beta=true)
  if (url.pathname === "/v1/messages" && req.method === "POST") {
    handleMessages(req, res);
    return;
  }

  // Responses API (OpenAI / Codex CLI)
  if (url.pathname === "/v1/responses" && req.method === "POST") {
    if (
      process.env.MOCK_OPENAI_REQUIRE_CHATGPT_AUTH === "1" &&
      req.headers.authorization !== "Bearer cydo-mock-chatgpt-access-token"
    ) {
      log("[responses] rejected request without mock ChatGPT bearer token");
      res.writeHead(401, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: { message: "Missing mock ChatGPT bearer token" } }));
      return;
    }
    handleResponses(req, res);
    return;
  }

  // Remote compact endpoint — Codex calls POST /v1/responses/compact when the
  // context window is exceeded. Return a minimal compacted history so Codex proceeds.
  if (url.pathname === "/v1/responses/compact" && req.method === "POST") {
    log("[responses/compact] remote compaction request");
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ output: [] }));
    return;
  }

  // Models list — Codex calls GET /v1/models on startup
  if (url.pathname === "/v1/models" && req.method === "GET") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(
      JSON.stringify({
        object: "list",
        data: [
          { id: "codex-mini-latest", object: "model", owned_by: "system" },
          { id: "o3", object: "model", owned_by: "system" },
          { id: "o4-mini", object: "model", owned_by: "system" },
        ],
      }),
    );
    return;
  }

  // Token counting — return a dummy count
  if (url.pathname === "/v1/messages/count_tokens" && req.method === "POST") {
    let body = "";
    req.on("data", (chunk) => (body += chunk));
    req.on("end", () => {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ input_tokens: 100 }));
    });
    return;
  }

  if (req.method === "POST" && url.pathname.startsWith("/v1internal:")) {
    if (url.pathname === "/v1internal:streamGenerateContent") {
      handleGeminiGenerateContent(req, res);
      return;
    }
    if (Object.hasOwn(cloudCodeResponses, url.pathname)) {
      const response = cloudCodeResponses[url.pathname];
      if (url.pathname === "/v1internal:listExperiments") {
        log(`[cloud-code] listExperiments: ${JSON.stringify(response)}`);
      }
      req.resume();
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify(response));
      return;
    }
  }

  // Catch-all: return 404
  res.writeHead(404, { "Content-Type": "application/json" });
  res.end(JSON.stringify({ error: "Not found" }));
}

const server = createServer(handleRequest);
const { MOCK_PI_TLS_CERT, MOCK_PI_TLS_KEY } = process.env;
const piServer = MOCK_PI_TLS_CERT && MOCK_PI_TLS_KEY
  ? createHttpsServer({
      cert: readFileSync(MOCK_PI_TLS_CERT),
      key: readFileSync(MOCK_PI_TLS_KEY),
    }, handleRequest)
  : undefined;
piServer?.listen(9002, "127.0.0.1", () => {
  log("Mock Pi API listening on https://127.0.0.1:9002");
});
const opencodeServer = OPENCODE_PORT !== undefined
  ? createServer(handleRequest)
  : undefined;
opencodeServer?.listen(OPENCODE_PORT, "127.0.0.1", () => {
  const actualPort = opencodeServer.address().port;
  log(`Mock OpenCode API listening on http://127.0.0.1:${actualPort}`);
});

monitorEventLoop(log);
server.on("connect", (req, socket, head) => {
  log(`[claude-usage] CONNECT ${req.url}`);
  if (req.url !== claudeUsageAuthority) {
    socket.end(
      "HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
    );
    return;
  }
  claudeUsageTlsServer ??= createClaudeUsageTlsServer();
  socket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
  if (head.length) socket.unshift(head);
  claudeUsageTlsServer.emit("connection", socket);
});

server.listen(PORT, "127.0.0.1", () => {
  const actualPort = server.address().port;
  log(
    `Mock API server (Anthropic + OpenAI + Gemini) listening on http://127.0.0.1:${actualPort}`,
  );
});
