import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  draftedInputs,
  draftValue,
  formContent,
  readFormField,
  initialFormInputs,
  toLocalDateTime,
  type AgentFormInput,
} from "./agentForm";
const errorOf = (field: AgentFormField, input: AgentFormInput) =>
  readFormField(field, input).error;
import type { AgentFormField } from "./generated/protocol";
import { everyField } from "./test-support/agentFormFields";

const field = (key: string) => everyField.find((field) => field.key === key)!;

beforeEach(() => {
  // A zone with a half-hour offset and no daylight saving time.
  vi.stubEnv("TZ", "Asia/Kolkata");
});
afterEach(() => {
  vi.unstubAllEnvs();
});

describe("date-time", () => {
  it("shows an RFC 3339 time as local input text", () => {
    expect(toLocalDateTime("2026-01-02T03:04:05Z")).toBe("2026-01-02T08:34:05");
    expect(toLocalDateTime("2026-01-02T23:00:00+01:00")).toBe(
      "2026-01-03T03:30",
    );
  });

  it("prefills and sends a date-time field through local time", () => {
    const fields: AgentFormField[] = [
      { ...field("dt"), default: "2026-01-02T03:04:05Z" },
    ];
    const inputs = initialFormInputs(fields);
    expect(inputs).toEqual({ dt: "2026-01-02T08:34:05" });
    expect(formContent(fields, inputs)).toEqual({
      dt: "2026-01-02T03:04:05Z",
    });
  });
});

it("starts each control with the field's default or unanswered", () => {
  expect(initialFormInputs(everyField)).toEqual({
    "1": "",
    zstr: "abc",
    email: "",
    uri: "",
    date: "",
    dt: "",
    num: "1.5",
    int: "3",
    bool: true,
    enum1: "g",
    enumNames: undefined,
    oneOf: "r",
    multi: ["a"],
    multiT: ["b"],
    afirst: "",
  });
  expect(initialFormInputs([{ ...field("bool"), default: undefined }])).toEqual(
    { bool: false },
  );
});

it("sends prefilled defaults and omits unanswered fields", () => {
  expect(formContent(everyField, initialFormInputs(everyField))).toEqual({
    zstr: "abc",
    num: 1.5,
    int: 3,
    bool: true,
    enum1: "g",
    oneOf: "r",
    multi: ["a"],
    multiT: ["b"],
  });
});

it("sends answers in each field's type, including false and zero", () => {
  const fields: AgentFormField[] = [
    field("bool"),
    { key: "num", type: "number", label: "num" },
    { key: "int", type: "integer", label: "int" },
    field("enumNames"),
    field("date"),
  ];
  const inputs = {
    bool: false,
    num: "0",
    int: "-2",
    enumNames: "g",
    date: "2026-01-02",
  };
  expect(formContent(fields, inputs)).toEqual({
    bool: false,
    num: 0,
    int: -2,
    enumNames: "g",
    date: "2026-01-02",
  });
});

it("requires required text, number, choice and choices fields", () => {
  for (const [key, empty] of [
    ["zstr", ""],
    ["int", ""],
    ["enum1", undefined],
    ["multi", []],
  ] as const) {
    const required = { ...field(key), required: true };
    expect(errorOf(required, empty as string)).toBe("Required");
    expect(
      errorOf({ ...required, required: false }, empty as string),
    ).toBeUndefined();
  }
  expect(errorOf({ ...field("bool"), required: true }, false)).toBeUndefined();
});

it.each([
  ["zstr", "a", "At least 2 characters"],
  ["zstr", "abcdefghijk", "At most 10 characters"],
  ["zstr", "ab", undefined],
  ["zstr", "abcdefghij", undefined],
  // Two code points, four UTF-16 units.
  ["zstr", "😀😀", undefined],
  ["zstr", "😀", "At least 2 characters"],
  ["email", "a@example.com", undefined],
  ["email", "a.example.com", "Enter an email address"],
  ["uri", "urn:isbn:1", undefined],
  ["uri", "example.com", "Enter a full URL, with its scheme"],
  ["num", "0.4", "At least 0.5"],
  ["num", "9.6", "At most 9.5"],
  ["num", "0.5", undefined],
  ["num", "9.5", undefined],
  ["num", "1e999", "Enter a number"],
  ["int", "1.5", "Enter a whole number"],
  ["int", "0", "At least 1"],
  ["int", "6", "At most 5"],
  ["int", "5", undefined],
])("validates %s = %j", (key, input, error) => {
  expect(errorOf(field(key), input)).toBe(error);
});

it("validates how many choices are selected", () => {
  expect(errorOf(field("multi"), ["a", "b", "c"])).toBe("Select at most 2");
  expect(errorOf({ ...field("multi"), min_items: 2 }, ["a"])).toBe(
    "Select at least 2",
  );
  expect(errorOf(field("multi"), ["a", "b"])).toBeUndefined();
});

it.each([
  ["num", "Enter a number"],
  ["int", "Enter a whole number"],
  ["date", "Enter a complete date"],
  ["dt", "Enter a complete date and time"],
  ["email", "Invalid value"],
  ["1", "Invalid value"],
])("reports input the browser cannot read for %s", (key, error) => {
  expect(errorOf(field(key), null)).toBe(error);
});

it("takes an offered empty string as an answer to a choice", () => {
  const options = [{ value: "", label: "No value" }];
  for (const required of [true, false]) {
    const choice: AgentFormField = {
      key: "c",
      type: "choice",
      label: "c",
      required,
      options,
    };
    expect(errorOf(choice, "")).toBeUndefined();
    expect(formContent([choice], { c: "" })).toEqual({ c: "" });
    expect(formContent([choice], initialFormInputs([choice]))).toEqual({});
    expect(initialFormInputs([{ ...choice, default: "" }])).toEqual({ c: "" });
  }
});

describe("an untouched default", () => {
  const dateTime = (value: string): AgentFormField => ({
    ...field("dt"),
    default: value,
  });

  it.each([
    "2026-01-02T03:04:05.321Z",
    "2026-01-02T03:04:05+05:45",
    "2026-01-02T03:04:00-08:00",
    // 01:30 happens twice in London that night; this is the second time.
    "2026-10-25T01:30:00+00:00",
    "2026-10-25T01:30:00+01:00",
    "2026-01-02t03:04:05z",
    "2026-01-02T03:04:05-23:59",
  ])("goes back exactly as given: %s", (value) => {
    vi.stubEnv("TZ", "Europe/London");
    const fields = [dateTime(value)];
    expect(formContent(fields, initialFormInputs(fields))).toEqual({
      dt: value,
    });
  });

  it("is replaced once the input changes", () => {
    const fields = [dateTime("2026-01-02T03:04:05.321Z")];
    expect(formContent(fields, { dt: "2026-01-02T08:34:06" })).toEqual({
      dt: "2026-01-02T03:04:06.000Z",
    });
  });

  it("is omitted when it leaves the field unanswered", () => {
    const fields: AgentFormField[] = [
      { ...field("afirst"), default: "" },
      { ...field("email"), default: "" },
      { ...field("multi"), default: [] },
    ];
    const inputs = initialFormInputs(fields);
    for (const each of fields)
      expect(errorOf(each, inputs[each.key])).toBeUndefined();
    expect(formContent(fields, inputs)).toEqual({});
  });

  it.each([
    ["dt", "not a date"],
    ["dt", "2026-02-30T00:00:00Z"],
    ["dt", "2026-01-02"],
    ["dt", "2026-01-02T24:00:00Z"],
    ["dt", "2026-01-02T03:04"],
    ["dt", "2026-01-02T03:04:05"],
    ["dt", "2026-01-02T03:04Z"],
    ["dt", "2026-01-02 03:04:05Z"],
    ["dt", "2026-01-02T03:04:05+24:00"],
    ["dt", "2026-01-02T03:04:05+01:60"],
    ["dt", "2026-01-02T03:04:05+0100"],
    ["dt", "10000-01-02T03:04:05Z"],
    ["date", "10000-01-02"],
    ["date", "not a date"],
    ["date", "2026-02-30"],
    ["date", "2026-1-2"],
    ["1", "two\nlines"],
    ["email", " a@example.com"],
    ["uri", "https://example.com "],
    ["multi", ["a", "a"]],
  ])("is dropped when the control cannot show it: %s %j", (key, value) => {
    const fields: AgentFormField[] = [{ ...field(key), default: value }];
    expect(initialFormInputs(fields)).toEqual(
      initialFormInputs([{ ...field(key), default: undefined }]),
    );
    expect(formContent(fields, initialFormInputs(fields))).toEqual({});
  });

  it("is dropped when the number is out of the browser's range", () => {
    const fields = [{ ...field("num"), default: Infinity }];
    expect(initialFormInputs(fields)).toEqual({ num: "" });
  });
});

it.each([
  ["date", "10000-01-02"],
  ["dt", "10000-01-02T03:04"],
  ["dt", "275761-01-01T00:00"],
  // In New York this is already the year 10000 in UTC.
  ["dt", "9999-12-31T23:00"],
])("rejects a year RFC 3339 cannot write: %s %s", (key, input) => {
  vi.stubEnv("TZ", "America/New_York");
  expect(errorOf(field(key), input)).toBe("Enter a year from 1 to 9999");
});

it.each([
  [
    { min_length: 20, max_length: 24 },
    "2026-01-02T08:34",
    { value: "2026-01-02T03:04:00.000Z" },
  ],
  [{ max_length: 20 }, "2026-01-02T08:34", { error: "At most 20 characters" }],
  [
    { min_length: 25 },
    "2026-01-02T08:34:05",
    { error: "At least 25 characters" },
  ],
  [
    { max_length: 20, default: "2026-01-02T03:04:05Z" },
    "2026-01-02T08:34:05",
    { value: "2026-01-02T03:04:05Z" },
  ],
  [{}, "0001-01-01T00:00", { error: "Enter a year from 1 to 9999" }],
])("limits the sent date-time %j %s", (limits, input, answer) => {
  expect(readFormField({ ...field("dt"), ...limits }, input)).toEqual(answer);
});

it("sends a time the clocks skipped as the instant after the gap", () => {
  vi.stubEnv("TZ", "Europe/London");
  expect(readFormField(field("dt"), "2026-03-29T01:30")).toEqual({
    value: "2026-03-29T01:30:00.000Z",
  });
});

describe("drafted inputs", () => {
  it.each([
    ["text", "abc", "abc"],
    ["emptied text", "", ""],
    ["unreadable text", null, ""],
    ["a deselected choice", undefined, null],
    ["an unchecked box", false, false],
    ["choices", ["a"], ["a"]],
  ])("drafts %s", (_name, input, draft) => {
    expect(draftValue(input)).toEqual(draft);
  });

  it("keeps the defaults of fields the draft does not name", () => {
    const fields = [
      { ...field("dt"), default: "2026-01-02T03:04:05.321Z" },
      { ...field("num"), default: 1.5 },
      { ...field("zstr"), default: "abc" },
    ];
    const inputs = draftedInputs(initialFormInputs(fields), { zstr: "typed" });
    expect(formContent(fields, inputs)).toEqual({
      dt: "2026-01-02T03:04:05.321Z",
      num: 1.5,
      zstr: "typed",
    });
  });

  it("applies deselection, unchecking and emptied choices", () => {
    expect(
      draftedInputs(
        { one: "a", box: true, many: ["a"] },
        { one: null, box: false, many: [] },
      ),
    ).toEqual({ one: undefined, box: false, many: [] });
  });

  it("leaves an unreadable input unreadable under its own draft", () => {
    const inputs = { num: null, many: ["a"] };
    expect(draftedInputs(inputs, { num: "", many: ["a"] })).toBe(inputs);
    expect(draftedInputs(inputs, { num: "", many: [] }).num).toBeNull();
  });

  it("shows input another holder could not read as empty, not the default", () => {
    const fields = [{ ...field("num"), default: 1.5 }];
    const inputs = draftedInputs(initialFormInputs(fields), {
      num: draftValue(null),
    });
    expect(inputs.num).toBe("");
    expect(formContent(fields, inputs)).toEqual({});
  });
});
