// Run npm run generate:ask-vectors in web/. The base decoder and its imports
// are loaded from Git into memory. The events in the fixture are the seeds.
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import ts from "typescript";

const base = "dd1448542";
const baseFiles = new Map();
function loadModule(filename, revision, cache) {
  if (cache.has(filename)) return cache.get(filename).exports;
  const source = revision
    ? execFileSync("git", ["show", `${revision}:web/src/${filename}`], {
        encoding: "utf8",
      })
    : readFileSync(path.join("src", filename), "utf8");
  const { outputText } = ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS },
  });
  const module = { exports: {} };
  cache.set(filename, module);
  const require = (specifier) =>
    loadModule(
      path.posix.join(path.posix.dirname(filename), specifier) + ".ts",
      revision,
      cache,
    );
  new Function("require", "module", "exports", outputText)(
    require,
    module,
    module.exports,
  );
  return module.exports;
}

const { decodeAskQuestions, ...oracle } = loadModule(
  "askUserQuestion.ts",
  base,
  baseFiles,
);
const { toolIs, nativeAskQuestionKey, cydoAskQuestionKey } = loadModule(
  "toolIdentity.ts",
  undefined,
  new Map(),
);

function withExtra({ rest, ...fields }) {
  return Object.keys(rest).length ? { ...fields, extra: rest } : fields;
}

const fixture = "src/testing/ask-user-question-vectors.json";
const cases = JSON.parse(readFileSync(fixture, "utf8"))
  .filter(
    ({ name }) =>
      ![
        "large-exponent-in-answer",
        "large-exponent-in-input",
        "lone-surrogate",
        "distinct-native-surrogate-keys",
        "distinct-legacy-surrogate-keys",
        "typed-surrogate-question-mismatch",
        "distinct-surrogate-option-label",
        "nested-surrogate-extras",
      ].includes(name),
  )
  .map(({ name, driver, events }) => ({ name, driver, events }));

const typed = (answers) =>
  JSON.stringify({
    type: "ask_user_question_answers",
    answers,
  });
const emptyQuestion = {
  question: "",
  header: "",
  options: [{ label: "", description: "" }],
};
for (const [name, server, result] of [
  [
    "empty-native-fields",
    undefined,
    { content: "", tool_result: { answers: { "": "" } } },
  ],
  [
    "native-unreadable-answer-map",
    undefined,
    { content: "", tool_result: { answers: true } },
  ],
  [
    "empty-structured-fields",
    "cydo",
    {
      content: typed([
        {
          question: "",
          selectedOptions: [""],
          customText: "",
        },
      ]),
    },
  ],
  [
    "typed-after-empty-text-blocks",
    "cydo",
    {
      content: [
        { type: "text" },
        { type: "text", text: null },
        {
          type: "text",
          text: typed([{ question: "", selectedOptions: [""] }]),
        },
      ],
    },
  ],
  [
    "legacy-after-empty-text-blocks",
    "cydo",
    {
      content: [
        { type: "text", text: null },
        { type: "text" },
        {
          type: "text",
          text: 'User has answered your questions: ""="one".',
        },
      ],
    },
  ],
]) {
  if (cases.some((entry) => entry.name === name)) continue;
  cases.push({
    name,
    driver: "claude",
    events: [
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "empty",
        name: "AskUserQuestion",
        tool_server: server,
        input: { questions: [emptyQuestion] },
      },
      { type: "item/completed", item_id: "empty" },
      { type: "item/result", item_id: "empty", ...result },
    ],
  });
}

const generated = cases.map(({ name, driver, events }) => {
  const start = events.find((event) => event.type === "item/started");
  const result = events.find((event) => event.type === "item/result");
  const input = events.findLast((event) => event.input != null)?.input;
  const questions = decodeAskQuestions(input.questions, false);
  const key = start.tool_server ? cydoAskQuestionKey : nativeAskQuestionKey;
  const answers =
    result && !result.is_error
      ? oracle.askAnswerReaders[key](questions, {
          content: result.content,
          toolResult: result.tool_result,
        }).map((answer) =>
          answer == null || "joined" in answer
            ? (answer ?? null)
            : withExtra(answer),
        )
      : undefined;
  return {
    name,
    driver,
    events,
    expected: {
      questions: questions.map(({ options, ...question }) =>
        withExtra({ ...question, options: options.map(withExtra) }),
      ),
      // Stage 2c normalizes unreadable native maps to an empty answer list.
      answers:
        answers &&
        key === nativeAskQuestionKey &&
        (!result.tool_result?.answers ||
          typeof result.tool_result.answers !== "object" ||
          Array.isArray(result.tool_result.answers))
          ? []
          : answers,
    },
  };
});

const identities = [];
for (const driver of [null, "", "claude", "codex", "copilot", "pi", "agy"]) {
  for (const server of [null, "", "cydo", "other"]) {
    for (const name of ["AskUserQuestion", "askUserQuestion", "Read"]) {
      identities.push({
        name,
        server,
        driver,
        expected: toolIs(name, driver, server, nativeAskQuestionKey)
          ? "native"
          : toolIs(name, driver, server, cydoAskQuestionKey)
            ? "cydo"
            : "none",
      });
    }
  }
}

const commentOracle = loadModule("askUserQuestion.ts", "6a5b622be", new Map());
const commentQuestion = {
  question: "When?",
  header: "Timing",
  options: [{ label: "Now" }],
};
const commentAnswer = {
  question: commentQuestion.question,
  selectedOptions: ["Now"],
};
const comments = [
  ["notes", { comment: '  Remember "East".\n' }],
  ["empty notes", { comment: "" }],
  ["missing notes", {}],
  [
    "notes without a selected option",
    {
      comment: "Later",
      answers: [{ ...commentAnswer, selectedOptions: [] }],
    },
  ],
  ["null notes", { comment: null }],
  ["non-string notes", { comment: ["Later"] }],
  [
    "notes with invalid custom text",
    {
      comment: "Later",
      answers: [{ ...commentAnswer, customText: null }],
    },
  ],
  [
    "notes with mismatched question",
    {
      comment: "Later",
      answers: [{ ...commentAnswer, question: "Where?" }],
    },
  ],
].map(([name, fields]) => {
  const content = JSON.stringify({
    type: "ask_user_question_answers",
    answers: [commentAnswer],
    ...fields,
  });
  const questions = commentOracle.decodeAskQuestions([commentQuestion], false);
  const { answers, comment } = commentOracle.askAnswerReaders[
    cydoAskQuestionKey
  ](questions, { content });
  return {
    name,
    driver: "claude",
    events: [
      {
        type: "item/started",
        item_type: "tool_use",
        item_id: "notes",
        name: "AskUserQuestion",
        tool_server: "cydo",
        input: { questions: [commentQuestion] },
      },
      { type: "item/completed", item_id: "notes" },
      { type: "item/result", item_id: "notes", content },
    ],
    expected: {
      questions: questions.map(({ options, ...question }) =>
        withExtra({ ...question, options: options.map(withExtra) }),
      ),
      answers: answers.map(withExtra),
      comment,
    },
  };
});

for (const [file, value] of [
  [fixture, generated],
  ["src/testing/ask-comment-vectors.json", comments],
  ["src/testing/ask-identity-vectors.json", identities],
]) {
  writeFileSync(file, JSON.stringify(value, null, 2) + "\n");
}
