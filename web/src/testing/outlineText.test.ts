import { expect, it } from "vitest";
import {
  isOutlineWhitespaceOnly,
  outlineAnswerText,
  outlinePreview,
  outlineTextPrefix,
} from "../conversationOutline";
import vectors from "./outline-text-vectors.json";

// The D decoder rejects lone surrogates. These vectors contain valid Unicode
// only, so the prefix boundary agrees with JavaScript's for-of code points.
it.each(vectors)("takes the raw prefix of $name", ({ text, prefix }) => {
  expect(outlineTextPrefix(text)).toBe(prefix);
});

it.each(vectors)("classifies whitespace in $name", ({ text, whitespace }) => {
  expect(isOutlineWhitespaceOnly(text)).toBe(whitespace);
});

it("selects raw answer parts before taking a prefix", () => {
  const text = outlineAnswerText({
    questions: [],
    answers: [
      null,
      { joined: "", selectedOptions: ["ignored"] },
      { joined: "  legacy\t", customText: "ignored" },
      { selectedOptions: ["\uFEFF", "East", ""], customText: "after\nreview" },
    ],
    comment: " note\u00A0",
  });
  expect(text).toBe("  legacy\t · East · after\nreview ·  note\u00A0");
});

it("formats the visible preview after joining raw answer parts", () => {
  const text = outlineAnswerText({
    questions: [],
    answers: [{ selectedOptions: ["a".repeat(77), "\u2028", "🦊\t🦊"] }],
    comment: "outside the preview",
  });
  expect(outlinePreview(text)).toBe("a".repeat(77) + " · ");
});
