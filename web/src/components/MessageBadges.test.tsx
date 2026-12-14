import { expect, it } from "vitest";
import type { DisplayMessage } from "../types";
import { messageBadges } from "./MessageBadges";

const cases: [
  string,
  Partial<DisplayMessage>,
  ReturnType<typeof messageBadges>,
][] = [
  ["plain user", {}, []],
  ["plain assistant", { type: "assistant" }, []],
  [
    "compact summary",
    { isCompactSummary: true },
    [{ class: "compact-summary", label: "compact summary" }],
  ],
  ["meta", { isMeta: true }, [{ class: "meta", label: "meta" }]],
  [
    "meta with an empty kind",
    { isMeta: true, isCompactSummary: true, metaKinds: [""] },
    [
      { class: "compact-summary", label: "compact summary" },
      { class: "meta", label: "meta" },
    ],
  ],
  [
    "ordered meta kinds",
    {
      isMeta: true,
      metaKinds: ["plugins.recommendations", "agents_md.instructions"],
    },
    [
      { class: "meta meta-kind", label: "plugins.recommendations" },
      { class: "meta meta-kind", label: "agents_md.instructions" },
    ],
  ],
  [
    "steering",
    { isSteering: true },
    [{ class: "steering", label: "steering" }],
  ],
  [
    "meta takes precedence over steering",
    { isSteering: true, isMeta: true },
    [{ class: "meta", label: "meta" }],
  ],
  [
    "removed steering message",
    { isSteering: true, removed: true },
    [
      { class: "steering", label: "steering" },
      { class: "removed", label: "not delivered" },
    ],
  ],
  [
    "synthetic",
    { isSynthetic: true },
    [{ class: "synthetic", label: "synthetic" }],
  ],
  [
    "meta takes precedence over synthetic",
    { isMeta: true, isSynthetic: true },
    [{ class: "meta", label: "meta" }],
  ],
  [
    "steering takes precedence over synthetic",
    { isSteering: true, isSynthetic: true },
    [{ class: "steering", label: "steering" }],
  ],
  [
    "compact summary takes precedence over synthetic",
    { isCompactSummary: true, isSynthetic: true },
    [{ class: "compact-summary", label: "compact summary" }],
  ],
  [
    "assistant badges in order",
    {
      type: "assistant",
      isSidechain: true,
      model: "<synthetic>",
      retracted: true,
    },
    [
      { class: "sidechain", label: "sub-agent" },
      { class: "synthetic", label: "synthetic" },
      {
        class: "retracted",
        label: "retracted",
        title: "Withdrawn by the agent: the model no longer sees this response",
      },
    ],
  ],
  ["result", { type: "result", isMeta: true }, []],
  ["system", { type: "system", isMeta: true }, []],
];

it.each(cases)("derives badges for %s", (_, message, expected) => {
  expect(
    messageBadges({ id: "message", type: "user", content: [], ...message }),
  ).toEqual(expected);
});
