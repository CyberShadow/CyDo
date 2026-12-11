import askVectors from "./ask-user-question-vectors.json";
import { insertOptimisticUserInput } from "../taskFrames";
import type { HistoryReferences } from "../frameDispatch";
import type { AgnosticEvent, ItemStartedEvent } from "../protocol";
import { makeTaskState, type TaskState } from "../types";
import { replayReferenceRecorder } from "./replayReferences";
import bashEditDiff from "../testFixtures/claude-bash-edit-diff.json";

type BoundaryEvent = AgnosticEvent & {
  history_boundary?: NonNullable<ItemStartedEvent["history_boundary"]>;
};

export type ReplayOperation =
  | {
      kind: "event";
      event: AgnosticEvent;
      seq: number;
      ts: number;
      refs?: HistoryReferences;
    }
  | { kind: "boundary"; event: BoundaryEvent; seq: number }
  | { kind: "reject"; nonce: string };

type Driver = "claude" | "codex" | "pi";
type AskUserQuestionOutcome =
  | "pending"
  | "free-text"
  | "whitespace"
  | "mixed-whitespace"
  | "structured"
  | "legacy"
  | "native"
  | "cancelled"
  | "denied";
const queuedMessages = ["reject", "replay", "pending-replay"] as const;

export function replayInitialState(driver: Driver): TaskState {
  return insertOptimisticUserInput(
    {
      ...makeTaskState(1),
      driver,
      messages: queuedMessages.slice(1).map((nonce, index) => ({
        id: `opt-${index + 2}`,
        type: "user",
        content: [{ type: "text", text: nonce }],
        ackState: 3,
        pending: true,
        nonce,
        isProvisional: true,
      })),
      msgIdCounter: queuedMessages.length,
    },
    {
      id: "opt-1",
      nonce: "reject",
      content: [{ type: "text", text: "reject" }],
    },
    0,
  );
}

export function* replayStream(
  driver: Driver,
  seed: number,
  {
    windowed = false,
    topLevelSidechain,
    firstSeq = windowed ? 0 : 1,
    askUserQuestion,
  }: {
    windowed?: boolean;
    topLevelSidechain?: "block" | "turn";
    firstSeq?: number;
    askUserQuestion?: AskUserQuestionOutcome;
  } = {},
): Generator<ReplayOperation> {
  let seq = firstSeq - 1;
  const references = replayReferenceRecorder(driver);
  function* emit(
    event: BoundaryEvent,
    ask?: HistoryReferences["ask"],
  ): Generator<ReplayOperation> {
    const eventSeq = ++seq;
    const refs = references.emit(event, eventSeq, ask);
    yield {
      kind: "event",
      event,
      seq: eventSeq,
      ts: 1_700_000_000_000 + eventSeq,
      refs,
    };
    if (event.history_boundary)
      yield { kind: "boundary", event, seq: eventSeq };
  }

  yield* emit({
    type: "session/init",
    session_id: "test-session",
    cwd: "/tmp/project",
    model: "initial-model",
    tools: [],
    agent_version: "1.0",
    permission_mode: "default",
    agent: driver,
  });
  yield* emit({ type: "session/metadata", model: "updated-model" });
  yield { kind: "reject", nonce: "reject" };
  yield* emit({
    type: "item/started",
    item_type: "user_message",
    item_id: "enqueue-replay",
    uuid: "enqueue-replay",
    browser_nonce: "replay",
    pending: true,
    content: [{ type: "text", text: "replay" }],
  });
  yield* emit({
    type: "item/started",
    item_type: "user_message",
    item_id: "replay-user",
    uuid: "replay-user",
    browser_nonce: "replay",
    content: [{ type: "text", text: "replay" }],
    is_replay: true,
    history_boundary: { kind: "user", anchor: "replay-user" },
  });
  yield* emit({
    type: "item/started",
    item_type: "user_message",
    item_id: "pending-replay-user",
    uuid: "pending-replay-user",
    browser_nonce: "pending-replay",
    content: [{ type: "text", text: "pending-replay" }],
    pending: true,
    is_replay: true,
  });
  for (const consumed_as of ["steering", "removed", "cancelled"]) {
    const uuid = `enqueue-${consumed_as}`;
    yield* emit({
      type: "item/started",
      item_type: "user_message",
      item_id: uuid,
      uuid,
      pending: true,
      content: [{ type: "text", text: consumed_as }],
    });
    yield* emit({
      type: "user_message/consumed",
      uuid,
      consumed_as,
    });
  }
  yield* emit({
    type: "item/started",
    item_type: "user_message",
    item_id: "pending-user",
    uuid: "enqueue-1",
    pending: true,
    content: [{ type: "text", text: "queued" }],
    history_boundary: { kind: "provisional_user", anchor: "enqueue-1" },
  });
  yield* emit({
    type: "user_message/consumed",
    uuid: "enqueue-1",
    native_uuid: "native-1",
    consumed_as: "turn_start",
  });
  yield* emit({
    type: "item/started",
    item_type: "user_message",
    item_id: "native-1",
    uuid: "native-1",
    is_replay: true,
    content: [{ type: "text", text: "queued" }],
  });

  yield* emit({ type: "agent/unrecognized", reason: "top-level data" });
  yield* emit({
    type: "agent/notice",
    severity: "warning",
    subject: "Notice",
    body: "Top-level notice",
  });
  yield* emit({
    type: "cydo/task_diagnostic",
    severity: "warning",
    subject: "Diagnostic",
    body: "Top-level diagnostic",
  });
  yield* emit({ type: "agent/command_output", text: "Command output" });
  yield* emit({
    type: "control/response",
    response: { subtype: "success", request_id: "control-1" },
  });
  yield* emit({ type: "session/cost", total_cost_usd: 0.02 });

  const backgroundTool = "background-tool";
  const backgroundTask = "background-task";
  const backgroundThinking = "background-thinking";
  let firstUser: Extract<ReplayOperation, { kind: "boundary" }> | undefined;
  for (let turn = 0; ; turn++) {
    seed = (Math.imul(1664525, seed) + 1013904223) >>> 0;
    const prefix = `turn-${turn}`;
    const item = `${prefix}-item`;
    const task = `${prefix}-task`;
    const text = `Generated text ${seed}`;
    if (windowed && turn === 0) {
      yield* emit({ type: "task/started", task_id: "standalone" });
    }
    const user = {
      type: "item/started",
      item_type: "user_message",
      item_id: `${prefix}-user`,
      uuid: `${prefix}-user`,
      content: [{ type: "text", text }],
      history_boundary: { kind: "user", anchor: `${prefix}-user` },
    } satisfies BoundaryEvent;
    yield* emit(user);
    const userSeq = seq;
    if (windowed && turn === 0) {
      firstUser = {
        kind: "boundary",
        event: user,
        seq: userSeq,
      };
    }
    if (windowed && turn === 2) {
      yield* emit({
        type: "task/notification",
        task_id: "standalone",
        status: "completed",
      });
      yield* emit({
        type: "task/notification",
        task_id: "never-started",
        status: "completed",
      });
      yield* emit({ type: "item/permission", item_id: item, stage: "asked" });
      yield* emit({
        type: "task/updated",
        task_id: backgroundTask,
        status: "waiting",
      });
      for (const boundary of [
        firstUser!,
        { kind: "boundary" as const, event: user, seq: userSeq },
      ]) {
        yield {
          ...boundary,
          event: {
            ...boundary.event,
            history_boundary: {
              kind: "user",
              anchor: `${boundary.event.history_boundary!.anchor}-replaced`,
            },
          },
        };
      }
      yield* emit({
        type: "item/delta",
        item_id: backgroundTool,
        delta_type: "output_delta",
        content: "late output",
      });
      yield* emit({ type: "item/completed", item_id: backgroundTool });
      yield* emit({
        type: "item/result",
        item_id: backgroundTool,
        content: "late result",
      });
      yield* emit({ type: "item/abandoned", item_id: backgroundThinking });
      yield* emit({
        type: "cydo/item_enriched",
        item_id: backgroundTask,
        target_tid: 100,
      });
      yield* emit({
        type: "task/notification",
        task_id: backgroundTask,
        status: "completed",
        summary: "Background work finished",
      });
    }
    yield* emit({
      type: "item/started",
      item_type: "thinking",
      item_id: `${prefix}-thinking`,
      text,
    });
    yield* emit({ type: "item/completed", item_id: `${prefix}-thinking` });
    yield* emit({
      type: "item/started",
      item_type: "text",
      item_id: item,
      text,
    });
    yield* emit({
      type: "item/delta",
      item_id: item,
      delta_type: "text_delta",
      content: " delta",
    });
    yield* emit({ type: "item/completed", item_id: item });
    if (askUserQuestion && turn === 0) {
      const vector = askVectors.find(({ name }) => name === askUserQuestion)!;
      const askQuestions = { questions: vector.expected.questions };
      const askAnswers = { answers: vector.expected.answers };
      const item_id = "overview-question";
      const region = "Which regions?";
      const schedule = "Which schedule?";
      const freeText = askUserQuestion === "free-text";
      const regionQuestion = {
        header: "Regions",
        question: region,
        options: freeText
          ? []
          : [
              { label: "East", description: "Eastern region" },
              { label: "East, Central", description: "Combined region" },
              { label: "West", description: "Western region" },
            ],
        multiSelect: true,
      };
      const scheduleQuestion = {
        header: "Schedule",
        question: schedule,
        options: [
          { label: "Daily", description: "Run every day" },
          { label: "Weekly", description: "Run every week" },
        ],
        multiSelect: false,
      };
      const questions = freeText
        ? [regionQuestion]
        : [regionQuestion, scheduleQuestion];
      const native =
        askUserQuestion === "native" ||
        askUserQuestion === "cancelled" ||
        askUserQuestion === "denied";
      yield* emit(
        {
          type: "item/started",
          item_type: "tool_use",
          item_id,
          name: "AskUserQuestion",
          ...(native ? {} : { tool_server: "cydo", tool_source: "mcp" }),
          ...(driver === "codex" ? { input: { questions } } : {}),
        },
        driver === "codex" ? askQuestions : undefined,
      );
      if (driver !== "codex") {
        const deltas = [`{"questions":[${JSON.stringify(regionQuestion)}`];
        if (!freeText) {
          const { header, question, options, multiSelect } = scheduleQuestion;
          const [daily, weekly] = options;
          const dailyJson = JSON.stringify(daily);
          const escapeAt = dailyJson.lastIndexOf("ay");
          deltas.push(
            `,{"header":${JSON.stringify(header)}`,
            `,"question":${JSON.stringify(question)},"options":[`,
            "{",
            dailyJson.slice(1, escapeAt),
            "\\u00",
            `61${dailyJson.slice(escapeAt + 1)},${JSON.stringify(weekly)}],"multiSelect":${multiSelect}}`,
          );
        }
        deltas.push("]}");
        for (const content of deltas) {
          yield* emit({
            type: "item/delta",
            item_id,
            delta_type: "input_json_delta",
            content,
          });
        }
      }
      const commitsInputOnCompletion = driver === "claude" || driver === "pi";
      yield* emit(
        {
          type: "item/completed",
          item_id,
          ...(commitsInputOnCompletion ? { input: { questions } } : {}),
        },
        commitsInputOnCompletion ? askQuestions : undefined,
      );
      if (driver === "claude") {
        // Claude closes the assistant message before the user tool result.
        yield* emit({ type: "turn/stop", uuid: prefix, api_block_count: 3 });
      }
      const joinedRegions = "East, Central, West";
      switch (askUserQuestion) {
        case "pending":
          break;
        case "free-text":
        case "whitespace":
        case "mixed-whitespace":
        case "structured": {
          const answers = [
            {
              question: region,
              selectedOptions:
                askUserQuestion === "structured"
                  ? ["East, Central", "West"]
                  : askUserQuestion === "mixed-whitespace"
                    ? ["East"]
                    : [],
              customText:
                askUserQuestion === "structured"
                  ? undefined
                  : freeText
                    ? "East only"
                    : " \t\n ",
            },
          ];
          if (!freeText) {
            answers.push({
              question: schedule,
              selectedOptions:
                askUserQuestion === "mixed-whitespace" ? ["Weekly"] : [],
              customText:
                askUserQuestion === "structured"
                  ? "After\nreview"
                  : askUserQuestion === "whitespace"
                    ? " \n\t "
                    : undefined,
            });
          }
          const result = { type: "ask_user_question_answers", answers };
          const resultText = JSON.stringify(result);
          yield* emit(
            {
              type: "item/result",
              item_id,
              content: [{ type: "text", text: resultText }],
              ...(driver === "codex" ? { tool_result: result } : {}),
              ...(driver === "claude"
                ? {
                    tool_result: {
                      content: resultText,
                      structuredContent: result,
                    },
                  }
                : {}),
            },
            askAnswers,
          );
          break;
        }
        case "legacy":
          yield* emit(
            {
              type: "item/result",
              item_id,
              content: [
                {
                  type: "text",
                  text: `User has answered your questions: "${schedule}"="Weekly". "${region}"="${joinedRegions}".`,
                },
              ],
            },
            askAnswers,
          );
          break;
        case "native":
          yield* emit(
            {
              type: "item/result",
              item_id,
              content: [
                { type: "text", text: "User has answered your questions" },
              ],
              tool_result: {
                answers: { [schedule]: "Weekly", [region]: joinedRegions },
              },
            },
            askAnswers,
          );
          break;
        case "denied":
          yield* emit({ type: "item/denied", item_id, by: "settingsRule" });
          yield* emit({
            type: "item/result",
            item_id,
            content: [{ type: "text", text: "Tool use was denied." }],
            is_error: true,
          });
          break;
        case "cancelled":
          yield* emit({
            type: "item/result",
            item_id,
            content: [
              {
                type: "text",
                text: "The user doesn't want to proceed with this tool use.",
              },
            ],
            is_error: true,
          });
          break;
      }
      if (driver !== "claude") {
        yield* emit({ type: "turn/stop", model: "updated-model" });
      }
      return;
    }
    if (topLevelSidechain === "block" && turn === 0) {
      yield* emit({
        type: "item/started",
        item_type: "text",
        item_id: "top-level-sidechain",
        text: "Sidechain text",
        is_sidechain: true,
      });
      yield* emit({ type: "item/completed", item_id: "top-level-sidechain" });
    }
    if (windowed && turn === 0) {
      for (const [item_id, name] of [
        [backgroundTool, "Bash"],
        [backgroundTask, "Task"],
      ] as const) {
        yield* emit({
          type: "item/started",
          item_type: "tool_use",
          item_id,
          name,
        });
      }
      yield* emit({
        type: "task/started",
        task_id: backgroundTask,
        tool_use_id: backgroundTask,
      });
      yield* emit({
        type: "item/started",
        item_type: "thinking",
        item_id: backgroundThinking,
        text: "later abandoned",
      });
    }
    if (windowed && turn <= 2) {
      yield* emit({
        type: "item/started",
        item_type: "text",
        item_id: `background-child-${turn}`,
        text,
        parent_tool_use_id: backgroundTask,
        is_sidechain: true,
      });
      if (turn === 2) {
        yield* emit({
          type: "turn/stop",
          parent_tool_use_id: backgroundTask,
          is_sidechain: true,
        });
      }
    }
    yield* emit({
      type: "item/started",
      item_type: "tool_use",
      item_id: task,
      name: "Task",
      tool_server: "cydo",
    });
    yield* emit({
      type: "cydo/item_enriched",
      item_id: task,
      spawned_child: { spec_index: 0, child_tid: 2 * turn + 2 },
    });
    yield* emit({
      type: "cydo/item_enriched",
      item_id: task,
      spawned_child: { spec_index: 1, child_tid: 2 * turn + 3 },
    });
    yield* emit({
      type: "cydo/item_enriched",
      item_id: task,
      waiting: {
        batches: [
          {
            batch_id: 2 * turn + 2,
            running: [2 * turn + 2, 2 * turn + 3],
            finished: 0,
          },
        ],
        questions: [],
        queued_events: 0,
      },
    });
    yield* emit({ type: "task/started", task_id: task, tool_use_id: task });
    yield* emit({ type: "task/updated", task_id: task, status: "running" });
    yield* emit({
      type: "item/started",
      item_type: "text",
      item_id: `${prefix}-child`,
      text,
      parent_tool_use_id: task,
      is_sidechain: true,
    });
    yield* emit({
      type: "turn/stop",
      parent_tool_use_id: task,
      is_sidechain: true,
    });
    yield* emit({
      type: "task/notification",
      task_id: task,
      status: "completed",
    });
    yield* emit({ type: "item/completed", item_id: task });
    yield* emit({ type: "item/result", item_id: task, content: "done" });

    const ask = `${prefix}-ask`;
    yield* emit({
      type: "item/started",
      item_type: "tool_use",
      item_id: ask,
      name: "Ask",
      tool_server: "cydo",
    });
    yield* emit({
      type: "cydo/item_enriched",
      item_id: ask,
      target_tid: 2 * turn + 2,
    });
    yield* emit({ type: "item/completed", item_id: ask });
    yield* emit({ type: "item/result", item_id: ask, content: "answered" });
    yield* emit({
      type: "cydo/item_enriched",
      item_id: ask,
      spawned_child: { spec_index: 0, child_tid: 2 * turn + 3 },
    });

    const read = `${prefix}-read`;
    yield* emit({
      type: "item/started",
      item_type: "tool_use",
      item_id: read,
      name: "Read",
    });
    yield* emit({
      type: "item/delta",
      item_id: read,
      delta_type: "text_delta",
      content: '{"file_path":"original"}',
    });
    yield* emit({
      type: "item/completed",
      item_id: read,
      text: '{"file_path":"replacement"}',
    });

    if (driver === "claude") {
      const bash = `${prefix}-bash`;
      yield* emit({
        type: "item/started",
        item_type: "tool_use",
        item_id: bash,
        name: "Bash",
        input: { command: "echo hello" },
      });
      yield* emit({ type: "item/permission", item_id: bash, stage: "asked" });
      yield* emit({
        type: "item/delta",
        item_id: bash,
        delta_type: "stdin_delta",
        content: "hello",
      });
      yield* emit({
        type: "item/delta",
        item_id: bash,
        delta_type: "output_delta",
        content: "hello",
      });
      yield* emit({ type: "item/completed", item_id: bash });
      yield* emit({
        type: "item/result",
        item_id: bash,
        content: "done",
        tool_result: { bashEditDiff },
      });
      for (const name of ["Edit", "Write"]) {
        const tool = `${prefix}-${name}`;
        yield* emit({
          type: "item/started",
          item_type: "tool_use",
          item_id: tool,
          name,
          input: {
            file_path: `/tmp/project/${name}.txt`,
            ...(name === "Write"
              ? { content: text }
              : { old_string: "old", new_string: text }),
          },
        });
        yield* emit({ type: "item/completed", item_id: tool });
        yield* emit({ type: "item/result", item_id: tool, content: "done" });
      }
    } else {
      const change = `${prefix}-change`;
      const patch = `${prefix}-patch`;
      yield* emit({
        type: "item/started",
        item_type: "tool_use",
        item_id: change,
        name: "fileChange",
        input: {
          changes: [
            { path: `${change}.md`, kind: { type: "add" }, diff: text },
          ],
        },
      });
      yield* emit({ type: "item/completed", item_id: change });
      yield* emit({
        type: "item/started",
        item_type: "tool_use",
        item_id: patch,
        name: "apply_patch",
        input: {
          input: `*** Begin Patch\n*** Update File: ${patch}.md\n@@ -1 +1 @@\n-old\n+${text}\n*** End Patch\n`,
        },
      });
      if (turn % 2 === 0)
        yield* emit({ type: "item/completed", item_id: patch });
    }

    const denied = `${prefix}-denied`;
    yield* emit({
      type: "item/started",
      item_type: "tool_use",
      item_id: denied,
      name: "Bash",
    });
    yield* emit({ type: "item/denied", item_id: denied, by: "settingsRule" });
    if (driver === "claude") {
      // Abandoned next to committed blocks: the message survives.
      const abandoned = `${prefix}-abandoned`;
      yield* emit({
        type: "item/started",
        item_type: "text",
        item_id: abandoned,
        text,
      });
      yield* emit({
        type: "item/delta",
        item_id: abandoned,
        delta_type: "text_delta",
        content: " discarded",
      });
      yield* emit({ type: "item/completed", item_id: abandoned });
      yield* emit({ type: "item/abandoned", item_id: abandoned });
    }
    yield* emit({ type: "agent/unrecognized", reason: "mid-turn data" });
    yield* emit({
      type: "agent/notice",
      severity: "warning",
      subject: "Notice",
      body: "Mid-turn notice",
    });
    yield* emit({
      type: "cydo/task_diagnostic",
      severity: "warning",
      subject: "Diagnostic",
      body: "Mid-turn diagnostic",
    });
    yield* emit({ type: "process/stderr", text: "stderr line 1" });
    yield* emit({ type: "process/stderr", text: "stderr line 2" });
    yield* emit({
      type: "turn/delta",
      model: "updated-model",
      uuid: prefix,
      ...(topLevelSidechain === "turn" && turn === 0
        ? { is_sidechain: true }
        : {}),
    });
    yield* emit({
      type: "turn/stop",
      uuid: prefix,
      history_boundary: { kind: "agent_turn", anchor: prefix },
    });
    yield* emit({
      type: "turn/result",
      subtype: "success",
      is_error: turn % 2 === 1,
      num_turns: 1,
      duration_ms: 10,
      total_cost_usd: 0.03,
      usage: { input_tokens: 10, output_tokens: 5 },
    });
    if (driver === "claude") {
      // Abandoned as the only block: the message is removed.
      const lone = `${prefix}-lone`;
      yield* emit({
        type: "item/started",
        item_type: "tool_use",
        item_id: lone,
        name: "Bash",
      });
      yield* emit({ type: "item/abandoned", item_id: lone });
      yield* emit({ type: "turn/stop", uuid: `${prefix}-capped` });
    }
    if (turn % 4 === 3) {
      yield* emit({
        type: "turn/retracted",
        uuids: [prefix],
        notice: {
          type: "cydo/task_diagnostic",
          severity: "warning",
          subject: "Retracted",
          body: "Retrying turn",
        },
      });
    }
  }
}
