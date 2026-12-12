import { render } from "preact-render-to-string";
import { expect, it } from "vitest";
import { isAskBlock, readAskUserQuestion } from "../askUserQuestion";
import { toolInputView } from "../components/ToolCall";
import { dispatchServerFrame } from "../frameDispatch";
import type { AskData } from "../generated/protocol";
import type { AgnosticEvent } from "../protocol";
import { reduceMessage, resultTargetBlock } from "../sessionReducer";
import { makeTaskState, type TaskState } from "../types";
import vectors from "./ask-user-question-vectors.json";
import comments from "./ask-comment-vectors.json";
import identities from "./ask-identity-vectors.json";
import { replayReferenceRecorder } from "./replayReferences";

function replayAsk(driver: TaskState["driver"]) {
  const recorder = replayReferenceRecorder(driver);
  let state: TaskState = { ...makeTaskState(1), configuredDriver: driver };
  let seq = 0;
  return (event: AgnosticEvent, ask?: AskData) => {
    const refs = recorder.emit(event, seq, ask);
    state = reduceMessage(state, event, seq, seq, refs);
    seq++;
    const block = [...state.blocks.values()].find(isAskBlock);
    return block && readAskUserQuestion(block);
  };
}

it.each([...vectors, ...comments])(
  "reads published $name AskUserQuestion data",
  (vector) => {
    const replay = replayAsk(vector.driver as TaskState["driver"]);
    const { questions, answers } = vector.expected;
    const comment = (vector.expected as AskData).comment;
    let actual: ReturnType<typeof readAskUserQuestion>;
    for (const raw of vector.events) {
      const event = raw as AgnosticEvent;
      const ask =
        (event.type === "item/started" || event.type === "item/completed") &&
        event.input
          ? { questions }
          : event.type === "item/result" && answers
            ? { answers, comment }
            : undefined;
      actual = replay(event, ask);
    }
    expect(actual).toEqual({ questions, answers: answers ?? [], comment });
  },
);

it("shows complete questions from streamed JSON until input completion", () => {
  const replay = replayAsk("claude");
  const item_id = "streamed-ask";
  expect(
    replay({
      type: "item/started",
      item_type: "tool_use",
      item_id,
      name: "AskUserQuestion",
    }),
  ).toBeUndefined();
  expect(
    replay({
      type: "item/delta",
      item_id,
      delta_type: "input_json_delta",
      content:
        '{"questions":[{"question":"Which region?","options":[{"label":"East"}]},{"header":"Incomplete"',
    }),
  ).toMatchObject({
    questions: [{ question: "Which region?", options: [{ label: "East" }] }],
    answers: [],
  });
  expect(
    replay({
      type: "item/completed",
      item_id,
      input: {
        questions: [
          { question: "Which region?", options: [{ label: "East" }] },
          { header: "Incomplete" },
        ],
      },
    }),
  ).toBeUndefined();
});

it("stores published answers after denial and suppresses them in the reader", () => {
  const vector = vectors.find(({ name }) => name === "native")!;
  const [start, completion, result] = vector.events as AgnosticEvent[];
  const recorder = replayReferenceRecorder(vector.driver);
  const initial: TaskState = {
    ...makeTaskState(1),
    configuredDriver: vector.driver,
  };
  const denial: AgnosticEvent = {
    type: "item/denied",
    item_id: (start as Extract<AgnosticEvent, { type: "item/started" }>)
      .item_id,
    by: "settingsRule",
  };
  const facts = [
    undefined,
    { questions: vector.expected.questions },
    undefined,
    { answers: vector.expected.answers },
  ];
  const state = [start!, completion!, denial, result!].reduce(
    (state, event, seq) =>
      reduceMessage(
        state,
        event,
        seq,
        seq,
        recorder.emit(event, seq, facts[seq]),
      ),
    initial,
  );
  const block = [...state.blocks.values()].find(isAskBlock)!;
  expect(block.ask?.answers).toEqual(vector.expected.answers);
  expect(readAskUserQuestion(block)).toEqual({
    questions: vector.expected.questions,
    answers: [],
  });
});

it("clears questions when completion replaces a valid committed input", () => {
  const replay = replayAsk("copilot");
  const item_id = "replaced-ask";
  const questions = [{ question: "Choose", options: [] }];
  expect(
    replay(
      {
        type: "item/started",
        item_type: "tool_use",
        item_id,
        name: "AskUserQuestion",
        tool_server: "cydo",
        input: { questions },
      },
      { questions },
    ),
  ).toEqual({ questions, answers: [] });
  expect(
    replay({
      type: "item/completed",
      item_id,
      input: { questions: false },
    }),
  ).toBeUndefined();
  expect(
    replay({
      type: "item/result",
      item_id,
      content: "User has answered your questions",
    }),
  ).toBeUndefined();
});

it("updates and clears the original block on duplicate starts", () => {
  const replay = replayAsk("claude");
  const item_id = "repeated-ask";
  const questions = [{ question: "Choose", options: [] }];
  const start = {
    type: "item/started",
    item_type: "tool_use",
    item_id,
    name: "AskUserQuestion",
  } as const;
  expect(replay(start)).toBeUndefined();
  expect(replay({ ...start, input: { questions } }, { questions })).toEqual({
    questions,
    answers: [],
  });
  expect(
    replay({ ...start, input: { questions: [...questions, null] } }),
  ).toBeUndefined();
  expect(replay({ type: "item/completed", item_id })).toBeUndefined();
});

it("renders committed extras in the old decoder's order", () => {
  const vector = vectors.find(({ name }) => name === "ordered-extras")!;
  const input = vector.events[0]!.input!;
  const html = render(
    toolInputView("AskUserQuestion", "cydo", "codex", input, {
      streaming: false,
      ask: { questions: vector.expected.questions },
    }).body,
  );
  expect(
    [...html.matchAll(/class="field-label">([a-z]+):/g)].map(
      (match) => match[1],
    ),
  ).toEqual(["zeta", "alpha", "gamma", "beta"]);
});

it.each([
  [{ type: "item/completed", item_id: "read", input: {} }, { questions: [] }],
  [{ type: "item/result", item_id: "read", content: "" }, { answers: [] }],
] satisfies [AgnosticEvent, AskData][])(
  "rejects ask data on in-window Read (%j)",
  (event, ask) => {
    const initial: TaskState = {
      ...makeTaskState(1),
      configuredDriver: "claude",
    };
    const state = reduceMessage(
      initial,
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "read",
        name: "Read",
      },
      0,
      0,
      { rowBase: 0 },
    );
    expect(() => reduceMessage(state, event, 1, 1, { base: 0, ask })).toThrow(
      "Unexpected ask for item read",
    );
    const cut = { ...initial, historyWindowStart: 1 };
    expect(reduceMessage(cut, event, 1, 1, { base: 0, ask }).blocks.size).toBe(
      0,
    );
  },
);

it("rejects a native ask identity for a non-Claude task", () => {
  const initial: TaskState = { ...makeTaskState(1), configuredDriver: "codex" };
  expect(() =>
    reduceMessage(
      initial,
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "ask",
        name: "AskUserQuestion",
        input: { questions: [] },
      },
      0,
      0,
      { rowBase: 0, ask: { questions: [] } },
    ),
  ).toThrow("Unexpected ask for item ask");
});

it("uses the explicit session driver and retains the native ask across a driver switch", () => {
  const recorder = replayReferenceRecorder("codex");
  let task: TaskState = { ...makeTaskState(1), configuredDriver: "codex" };
  let seq = 0;
  function replay(event: AgnosticEvent, ask?: AskData) {
    task = reduceMessage(task, event, seq, seq, recorder.emit(event, seq, ask));
    seq++;
    const block = resultTargetBlock(task, "ask");
    return block && readAskUserQuestion(block);
  }
  const session: Extract<AgnosticEvent, { type: "session/init" }> = {
    type: "session/init",
    session_id: "claude",
    model: "sonnet",
    cwd: "/project",
    tools: [],
    agent_version: "1",
    permission_mode: "default",
    agent: "claude",
  };
  replay(session);
  const item_id = "ask";
  const questions = [{ question: "Original", options: [] }];
  expect(
    replay(
      {
        type: "item/started",
        item_type: "tool_use",
        item_id,
        name: "AskUserQuestion",
        input: { questions },
      },
      { questions },
    ),
  ).toEqual({ questions, answers: [] });
  replay({ ...session, session_id: "codex", model: "codex", agent: "codex" });
  replay({
    type: "item/started",
    item_type: "tool_use",
    item_id: "later",
    name: "AskUserQuestion",
    input: { questions },
  });
  const fresh = resultTargetBlock(task, "later")!;
  expect(fresh.driver).toBe("codex");
  expect(isAskBlock(fresh)).toBe(false);
  expect(fresh.ask).toBeUndefined();
  const replacement = [{ question: "Replacement", options: [] }];
  expect(
    replay(
      { type: "item/completed", item_id, input: { questions: replacement } },
      { questions: replacement },
    ),
  ).toEqual({ questions: replacement, answers: [] });
  const answers = [{ joined: "new" }];
  expect(
    replay(
      {
        type: "item/result",
        item_id,
        content: "",
        tool_result: { answers: { Replacement: "new" } },
      },
      { answers },
    ),
  ).toEqual({ questions: replacement, answers });
});

it("resolves duplicate ask identity on the original block and ignores it outside the window", () => {
  const initial: TaskState = {
    ...makeTaskState(1),
    configuredDriver: "claude",
  };
  const duplicate = {
    type: "item/started",
    item_type: "text",
    item_id: "ask",
    name: "Read",
    tool_server: "other",
    input: { questions: [] },
  } as const;
  const refs = { base: 0, rowBase: 0, ask: { questions: [] } };
  const cut = { ...initial, historyWindowStart: 1 };
  expect(reduceMessage(cut, duplicate, 1, 1, refs).blocks.size).toBe(0);
  const started = reduceMessage(
    initial,
    {
      type: "item/started",
      item_type: "tool_use",
      item_id: "ask",
      name: "AskUserQuestion",
    },
    0,
    0,
    { rowBase: 0 },
  );
  const result = reduceMessage(started, duplicate, 1, 1, refs);
  expect([...result.blocks.values()]).toMatchObject([
    { ask: { questions: [] }, input: duplicate.input },
  ]);
});

it("checks TypeScript ask-block identity against the index's generated table", () => {
  for (const { name, server, driver, expected } of identities) {
    expect(
      isAskBlock({
        type: "tool_use",
        itemId: "ask",
        text: "",
        completed: true,
        creationOrder: 0,
        name,
        toolServer: server ?? undefined,
        driver: driver ?? undefined,
      }),
      JSON.stringify({ name, server, driver }),
    ).toBe(expected !== "none");
  }
});

it.each(["claude", "codex", "copilot", "pi", "agy"])(
  "resolves the opening ask identity for %s",
  (driver) => {
    const initial: TaskState = {
      ...makeTaskState(1),
      configuredDriver: driver,
    };
    for (const tool_server of [undefined, "cydo", "other"]) {
      const start = () =>
        reduceMessage(
          initial,
          {
            type: "item/started",
            item_type: "tool_use",
            item_id: "ask",
            name: "AskUserQuestion",
            tool_server,
            input: { questions: [] },
          },
          0,
          0,
          { rowBase: 0, ask: { questions: [] } },
        );
      if (
        tool_server === "cydo" ||
        (tool_server === undefined && driver === "claude")
      )
        expect([...start().blocks.values()]).toMatchObject([
          { ask: { questions: [] } },
        ]);
      else expect(start).toThrow("Unexpected ask for item ask");
    }
  },
);

it("cross-checks result publication against the questions on the resolved block", () => {
  const question = { question: "", options: [] };
  const ask = { questions: [question] };
  const initial: TaskState = {
    ...makeTaskState(1),
    configuredDriver: "claude",
  };
  const start = {
    type: "item/started",
    item_type: "tool_use",
    item_id: "ask",
    name: "AskUserQuestion",
    input: { questions: [question] },
  } as const;

  const noQuestions = reduceMessage(initial, { ...start, input: false }, 0, 0, {
    rowBase: 0,
  });
  const withQuestions = reduceMessage(initial, start, 0, 0, {
    rowBase: 0,
    ask,
  });
  const result = {
    type: "item/result",
    item_id: "ask",
    content: "",
    tool_result: { answers: { "": "" } },
  } as const;
  const refs = { base: 0, ask: { answers: [{ joined: "" }] } };
  expect(() => reduceMessage(noQuestions, result, 1, 1, refs)).toThrow(
    "Unexpected ask answers",
  );
  expect(() => reduceMessage(withQuestions, result, 1, 1, { base: 0 })).toThrow(
    "Unexpected ask answers",
  );
  const answered = reduceMessage(withQuestions, result, 1, 1, refs);
  expect([...answered.blocks.values()]).toMatchObject([
    { ask: { questions: [question], answers: [{ joined: "" }] } },
  ]);
});

it("checks duplicates after resolving the original block and the replay window", () => {
  const initial: TaskState = {
    ...makeTaskState(1),
    configuredDriver: "claude",
  };
  const open = {
    type: "item/started",
    item_type: "tool_use",
    item_id: "ask",
    name: "AskUserQuestion",
    input: { questions: [] },
  } as const;
  const read = reduceMessage(initial, { ...open, name: "Read" }, 0, 0, {
    rowBase: 0,
  });
  const ask = reduceMessage(initial, open, 0, 0, {
    rowBase: 0,
    ask: { questions: [] },
  });
  const cut = { ...initial, historyWindowStart: 1 };
  const base = { base: 0, rowBase: 0 };
  const questions = [{ question: "Replacement", options: [] }];
  const duplicate = { ...open, input: { questions } };
  const refs = { ...base, ask: { questions } };

  expect(() => reduceMessage(read, duplicate, 1, 1, refs)).toThrow(
    "Unexpected ask for item ask",
  );
  for (const input of [duplicate.input, null, false]) {
    expect(
      reduceMessage(
        cut,
        { ...duplicate, input },
        1,
        1,
        input === duplicate.input ? refs : base,
      ).blocks.size,
    ).toBe(0);
  }
  expect([
    ...reduceMessage(
      ask,
      { ...duplicate, input: null },
      1,
      1,
      base,
    ).blocks.values(),
  ]).toMatchObject([{ ask: { questions: [] } }]);
});

it("replaces or preserves the committed questions on completion", () => {
  const questions = vectors.find(({ name }) => name === "empty-native-fields")!
    .expected.questions;
  const replacement = vectors.find(({ name }) => name === "native")!.expected
    .questions;
  for (const input of [null, { questions: replacement }]) {
    const replay = replayAsk("copilot");
    replay(
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "ask",
        name: "AskUserQuestion",
        tool_server: "cydo",
        input: { questions },
      },
      { questions },
    );
    const updated = replay(
      { type: "item/completed", item_id: "ask", input },
      input ?? undefined,
    );
    expect(updated).toEqual({
      questions: input?.questions ?? questions,
      answers: [],
    });
  }
});

it("dispatches a valid ask result and ignores its out-of-window target", () => {
  const vector = vectors.find(({ name }) => name === "native")!;
  const event = vector.events.find(({ type }) => type === "item/result")!;
  let state: TaskState = {
    ...makeTaskState(1),
    configuredDriver: "claude",
    historyWindowStart: 1,
  };
  let handled = false;
  dispatchServerFrame(
    {
      tid: 1,
      seq: 2,
      base: 0,
      event,
      ask: { answers: vector.expected.answers },
    },
    {
      onTaskMessage: (_tid, event, seq, ts, refs) => {
        handled = true;
        state = reduceMessage(state, event, seq, ts, refs);
      },
      onUnconfirmedUserMessage: null,
      onHistoryBoundaryReplaced: null,
      onControlMessage: null,
      reportClientError: (message) => {
        throw new Error(message);
      },
    },
  );
  expect(handled).toBe(true);
  expect(state.blocks.size).toBe(0);
});
