import type { AgentFormField } from "../generated/protocol";

// The fields of the form dialog that tests/harness/elicitation.test.ts receives
// from Claude for a schema with every field type.
const redGreen = [
  { value: "r", label: "Red" },
  { value: "g", label: "Green" },
];

export const everyField: AgentFormField[] = [
  { key: "1", type: "text", label: "1" },
  {
    key: "zstr",
    type: "text",
    label: "Str",
    description: "A string",
    required: true,
    min_length: 2,
    max_length: 10,
    default: "abc",
  },
  { key: "email", type: "text", label: "email", format: "email" },
  { key: "uri", type: "text", label: "uri", format: "uri" },
  { key: "date", type: "text", label: "date", format: "date" },
  { key: "dt", type: "text", label: "dt", format: "date-time" },
  {
    key: "num",
    type: "number",
    label: "num",
    minimum: 0.5,
    maximum: 9.5,
    default: 1.5,
  },
  {
    key: "int",
    type: "integer",
    label: "int",
    required: true,
    minimum: 1,
    maximum: 5,
    default: 3,
  },
  { key: "bool", type: "boolean", label: "bool", default: true },
  {
    key: "enum1",
    type: "choice",
    label: "enum1",
    options: [
      { value: "r", label: "r" },
      { value: "g", label: "g" },
    ],
    default: "g",
  },
  {
    key: "enumNames",
    type: "choice",
    label: "enumNames",
    options: redGreen,
  },
  {
    key: "oneOf",
    type: "choice",
    label: "oneOf",
    options: redGreen,
    default: "r",
  },
  {
    key: "multi",
    type: "choices",
    label: "multi",
    options: [
      { value: "a", label: "a" },
      { value: "b", label: "b" },
      { value: "c", label: "c" },
    ],
    min_items: 1,
    max_items: 2,
    default: ["a"],
  },
  {
    key: "multiT",
    type: "choices",
    label: "Multi titled",
    options: [
      { value: "a", label: "Aye" },
      { value: "b", label: "Bee" },
    ],
    min_items: 1,
    max_items: 2,
    default: ["b"],
  },
  { key: "afirst", type: "text", label: "afirst" },
];
