import {
  arrayOf,
  boolean,
  InputFields,
  object,
  oneOf,
  string,
} from "./lib/inputFields";
import type { AskUserQuestionAnswer, AskUserQuestionAnswers } from "./protocol";
import {
  cydoAskQuestionKey,
  nativeAskQuestionKey,
  qualifiedToolKey,
} from "./toolIdentity";
import { toolInput } from "./toolInput";
import { extractResultText } from "./toolResultFields";
import type { Block, ToolResult } from "./types";

const decodeAskOption = object((fields) => {
  const label = fields.take("label", string);
  if (label === undefined) return undefined;
  return { label, description: fields.take("description", string) };
});

const decodeAskQuestion = object((fields) => {
  const question = fields.take("question", string);
  const options = fields.take("options", arrayOf(decodeAskOption));
  if (question === undefined || options === undefined) return undefined;
  return {
    question,
    options,
    header: fields.take("header", string),
    multiSelect: fields.take("multiSelect", boolean),
  };
});

export type AskQuestions = NonNullable<ReturnType<typeof decodeAskQuestions>>;
export function decodeAskQuestions(value: unknown, streaming: boolean) {
  if (!Array.isArray(value)) return undefined;
  const questions: NonNullable<ReturnType<typeof decodeAskQuestion>>[] = [];
  for (const item of value) {
    const question = decodeAskQuestion(item);
    if (question === undefined) return streaming ? questions : undefined;
    questions.push(question);
  }
  return questions;
}
export type AskAnswer = { joined: string } | AskUserQuestionAnswer | undefined;

type AskResult = Pick<AskUserQuestionAnswers, "comment"> & {
  answers: AskAnswer[];
};

function nativeAskAnswers(
  questions: AskQuestions,
  result?: ToolResult,
): AskResult {
  if (!result || result.isError) return { answers: [] };
  const tur = result.toolResult as Record<string, unknown> | undefined;
  const answers =
    tur?.answers && typeof tur.answers === "object"
      ? new Map(Object.entries(tur.answers))
      : undefined;
  return {
    answers: questions.map(({ question }) => {
      const joined: unknown = answers?.get(question);
      return typeof joined === "string" ? { joined } : undefined;
    }),
  };
}

function legacyAskAnswers(questions: string[], body: string) {
  const answers = new Map<string, string>();

  if (questions.length > 0) {
    for (const question of questions) {
      const marker = `"${question}"="`;
      const start = body.indexOf(marker);
      if (start < 0) continue;
      const valueStart = start + marker.length;
      for (let i = valueStart; i < body.length; i++) {
        if (body[i] !== '"') continue;
        const next = body[i + 1];
        if (next === "." || next === undefined) {
          answers.set(question, body.slice(valueStart, i));
          break;
        }
      }
    }
    if (answers.size > 0) return answers;
  }

  let cursor = 0;
  while (cursor < body.length) {
    const start = body.indexOf('"', cursor);
    if (start < 0) break;
    const keyValueSep = body.indexOf('"="', start + 1);
    if (keyValueSep < 0) break;

    const key = body.slice(start + 1, keyValueSep);
    const valueStart = keyValueSep + 3;
    let valueEnd = -1;
    for (let i = valueStart; i < body.length; i++) {
      if (body[i] !== '"') continue;
      const next = body[i + 1];
      if (next === "." || next === undefined) {
        valueEnd = i;
        break;
      }
    }
    if (valueEnd < 0) break;

    const value = body.slice(valueStart, valueEnd);
    answers.set(key, value);

    cursor = valueEnd + 1;
    if (body[cursor] === ".") cursor++;
    if (body[cursor] === " ") cursor++;
  }
  return answers;
}

const decodeAskAnswer = object<AskUserQuestionAnswer>((fields) => {
  const question = fields.take("question", string);
  const selectedOptions = fields.take("selectedOptions", arrayOf(string));
  const customText = fields.take("customText", string);
  if (question === undefined || selectedOptions === undefined) return undefined;
  return { question, selectedOptions, customText };
});

const decodeAskResult = object<AskUserQuestionAnswers>((fields) => {
  const type = fields.take(
    "type",
    oneOf<AskUserQuestionAnswers["type"]>("ask_user_question_answers"),
  );
  if (type === undefined) return undefined;
  const answers = fields.take("answers", arrayOf(decodeAskAnswer));
  if (
    answers === undefined ||
    answers.some(({ rest }) => Object.hasOwn(rest, "customText"))
  )
    return undefined;
  return { type, answers, comment: fields.take("comment", string) };
});

function cydoAskAnswers(
  questions: AskQuestions,
  result?: ToolResult,
): AskResult {
  if (!result || result.isError) return { answers: [] };
  const resultText = extractResultText(result.content);
  if (resultText == null) return { answers: [] };
  const prefix = "User has answered your questions: ";
  if (resultText.startsWith(prefix)) {
    const answers = legacyAskAnswers(
      questions.map(({ question }) => question),
      resultText.slice(prefix.length),
    );
    return {
      answers: questions.map(({ question }) => {
        const joined = answers.get(question);
        return joined === undefined ? undefined : { joined };
      }),
    };
  }

  let value: unknown;
  try {
    value = JSON.parse(resultText);
  } catch {
    return { answers: [] };
  }
  const decoded = decodeAskResult(value);
  if (
    decoded?.answers.length !== questions.length ||
    Object.hasOwn(decoded.rest, "comment") ||
    decoded.answers.some(
      ({ question }, i) => question !== questions[i]!.question,
    )
  )
    return { answers: [] };
  return decoded;
}

export const askAnswerReaders = {
  [nativeAskQuestionKey]: nativeAskAnswers,
  [cydoAskQuestionKey]: cydoAskAnswers,
};

export function readAskUserQuestion(block: Block) {
  if (block.type !== "tool_use" || !block.name) return;
  const key = qualifiedToolKey(block.name, block.toolServer, block.driver);
  if (key !== nativeAskQuestionKey && key !== cydoAskQuestionKey) return;
  const questions = new InputFields(toolInput(block)).take(
    "questions",
    (value) => decodeAskQuestions(value, !block.completed),
  );
  if (!questions?.length) return;
  const { answers, comment } =
    block.completed && !block.denial
      ? askAnswerReaders[key](questions, block.result)
      : { answers: [] };
  return { questions, answers, comment };
}
