import {
  arrayOf,
  boolean,
  InputFields,
  object,
  string,
} from "./lib/inputFields";
import type { AskQuestionData } from "./generated/protocol";
import {
  cydoAskQuestionKey,
  nativeAskQuestionKey,
  toolIs,
} from "./toolIdentity";
import { toolInput } from "./toolInput";
import type { Block } from "./types";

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

export function decodeStreamingAskQuestions(
  value: unknown,
): AskQuestionData[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const questions: AskQuestionData[] = [];
  for (const item of value) {
    const question = decodeAskQuestion(item);
    if (question === undefined) break;
    const { rest, options, ...fields } = question;
    questions.push({
      ...fields,
      ...(Object.keys(rest).length ? { extra: rest } : {}),
      options: options.map(({ rest, ...option }) => ({
        ...option,
        ...(Object.keys(rest).length ? { extra: rest } : {}),
      })),
    });
  }
  return questions;
}

export function isAskBlock(block: Block): boolean {
  return (
    block.type === "tool_use" &&
    toolIs(
      block.name ?? "",
      block.driver,
      block.toolServer,
      nativeAskQuestionKey,
      cydoAskQuestionKey,
    )
  );
}

export function readAskUserQuestion(block: Block) {
  if (!isAskBlock(block)) return;
  const questions =
    block.ask?.questions ??
    (block.completed || block.input != null
      ? undefined
      : new InputFields(toolInput(block)).take(
          "questions",
          decodeStreamingAskQuestions,
        ));
  if (!questions?.length) return;
  const result = block.completed && !block.denial ? block.ask : undefined;
  return {
    questions,
    answers: result?.answers ?? [],
    comment: result?.comment ?? undefined,
  };
}
