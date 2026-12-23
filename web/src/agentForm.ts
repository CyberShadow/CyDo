import type { AgentFormField } from "./generated/protocol";
import type { AgentDialogDraft } from "./types";

/** What a form answers for one field. */
export type AgentFormValue = NonNullable<AgentFormField["default"]>;

/**
 * What a field's control holds: the text of an input, a checkbox, the chosen
 * option or options, undefined while unanswered, or null when the browser
 * cannot read the input.
 */
export type AgentFormInput = string | boolean | string[] | null | undefined;

export type AgentFormInputs = Partial<Record<string, AgentFormInput>>;

const pad = (value: number) => String(value).padStart(2, "0");

/** An RFC 3339 time as the value of a `datetime-local` input. */
export function toLocalDateTime(time: string): string {
  const date = new Date(time);
  const seconds = date.getSeconds();
  return (
    `${String(date.getFullYear()).padStart(4, "0")}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}` +
    `T${pad(date.getHours())}:${pad(date.getMinutes())}` +
    (seconds ? `:${pad(seconds)}` : "")
  );
}

/** Whether `text` is a day as a `date` input writes it. */
function isDate(text: string): boolean {
  const match = /^(\d{4})-(\d\d)-(\d\d)$/.exec(text);
  if (!match) return false;
  const [year, month, day] = match.slice(1).map(Number) as [
    number,
    number,
    number,
  ];
  const date = new Date(0);
  date.setUTCFullYear(year, month - 1, day);
  return (
    year > 0 && date.getUTCMonth() === month - 1 && date.getUTCDate() === day
  );
}

/** Whether `text` is an RFC 3339 `date-time`, leap seconds aside. */
function isDateTime(text: string): boolean {
  const match =
    /^(\d{4}-\d\d-\d\d)[Tt](?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:[Zz]|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/.exec(
      text,
    );
  return match !== null && isDate(match[1]!);
}

/** A default as its control holds it, unless the control cannot show it. */
function defaultInput(field: AgentFormField): AgentFormInput {
  const value = field.default;
  if (value === undefined) return undefined;
  switch (field.type) {
    case "boolean":
    case "choice":
      return value as boolean | string;
    case "choices": {
      const chosen = value as string[];
      return new Set(chosen).size === chosen.length ? chosen : undefined;
    }
    case "number":
    case "integer":
      return Number.isFinite(value) ? String(value) : undefined;
    case "text": {
      const text = value as string;
      // Inputs drop line breaks, and email and URL ones outer spaces too.
      switch (field.format) {
        case "date":
          return isDate(text) ? text : undefined;
        case "date-time": {
          if (!isDateTime(text)) return undefined;
          const local = toLocalDateTime(text);
          return isDate(local.split("T")[0]!) ? local : undefined;
        }
        case "email":
        case "uri":
          return /[\r\n]|^[\t\f ]|[\t\f ]$/.test(text) ? undefined : text;
        default:
          return /[\r\n]/.test(text) ? undefined : text;
      }
    }
  }
}

export function initialFormInputs(fields: AgentFormField[]): AgentFormInputs {
  return Object.fromEntries(
    fields.map((field): [string, AgentFormInput] => {
      const shown = defaultInput(field);
      if (shown !== undefined) return [field.key, shown];
      switch (field.type) {
        case "boolean":
          return [field.key, false];
        case "choice":
          return [field.key, undefined];
        case "choices":
          return [field.key, []];
        case "text":
        case "number":
        case "integer":
          return [field.key, ""];
      }
    }),
  );
}

// The pattern the HTML standard gives for `<input type="email">`.
const emailPattern =
  /^[a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$/;

const unreadable: Record<string, string> = {
  number: "Enter a number",
  integer: "Enter a whole number",
  date: "Enter a complete date",
  "date-time": "Enter a complete date and time",
};

/** How an input is drafted: what the browser cannot read is drafted empty. */
export function draftValue(input: AgentFormInput): AgentDialogDraft[string] {
  return input === null ? "" : (input ?? null);
}

/** The inputs showing `draft`. One that already holds its drafted value is
 * left alone, so an unreadable input stays unreadable. */
export function draftedInputs(
  inputs: AgentFormInputs,
  draft: AgentDialogDraft,
): AgentFormInputs {
  const changed = Object.entries(draft).filter(
    ([key, value]) =>
      JSON.stringify(draftValue(inputs[key])) !== JSON.stringify(value),
  );
  if (!changed.length) return inputs;
  return Object.fromEntries([
    ...Object.entries(inputs),
    ...changed.map(([key, value]): [string, AgentFormInput] => [
      key,
      value ?? undefined,
    ]),
  ]);
}

/** A field's answer: the exact value to send, why there is none, or neither
 * while the field is unanswered. */
export type AgentFormAnswer = { value?: AgentFormValue; error?: string };

/** The value a control's input stands for. */
function inputValue(
  field: AgentFormField,
  input: NonNullable<AgentFormInput>,
): AgentFormValue {
  // An untouched default goes back as given: the control may show less.
  if (JSON.stringify(input) === JSON.stringify(defaultInput(field)))
    return field.default!;
  if (field.type === "number" || field.type === "integer") return Number(input);
  // A longer year is left as typed, for the format check to refuse.
  if (field.format === "date-time" && isDate((input as string).split("T")[0]!))
    return new Date(input as string).toISOString();
  return input;
}

/** Why a value may not be sent. */
function valueError(
  field: AgentFormField,
  value: AgentFormValue,
): string | undefined {
  switch (field.type) {
    case "text": {
      const text = value as string;
      if (field.format === "email" && !emailPattern.test(text))
        return "Enter an email address";
      if (field.format === "uri" && !URL.canParse(text))
        return "Enter a full URL, with its scheme";
      // The browser hands over only real dates, but of any year.
      if (
        (field.format === "date" && !isDate(text)) ||
        (field.format === "date-time" && !isDateTime(text))
      )
        return "Enter a year from 1 to 9999";
      // JSON Schema counts code points.
      const { length } = Array.from(text);
      if (field.min_length != null && length < field.min_length)
        return `At least ${field.min_length} characters`;
      if (field.max_length != null && length > field.max_length)
        return `At most ${field.max_length} characters`;
      return undefined;
    }
    case "number":
    case "integer": {
      const number = value as number;
      if (!Number.isFinite(number)) return unreadable[field.type];
      if (field.type === "integer" && !Number.isInteger(number))
        return unreadable.integer;
      if (field.minimum != null && number < field.minimum)
        return `At least ${field.minimum}`;
      if (field.maximum != null && number > field.maximum)
        return `At most ${field.maximum}`;
      return undefined;
    }
    case "choices": {
      const { length } = value as string[];
      if (field.min_items != null && length < field.min_items)
        return `Select at least ${field.min_items}`;
      if (field.max_items != null && length > field.max_items)
        return `Select at most ${field.max_items}`;
      return undefined;
    }
    case "boolean":
    case "choice":
      return undefined;
  }
}

/** Read what a field's control holds. Only `value` may be sent or checked. */
export function readFormField(
  field: AgentFormField,
  input: AgentFormInput,
): AgentFormAnswer {
  if (input === null)
    return { error: unreadable[field.format ?? field.type] ?? "Invalid value" };
  // An offered choice may be the empty string.
  if (
    input === undefined ||
    (field.type !== "choice" &&
      (input === "" || (input as string[]).length === 0))
  )
    return field.required ? { error: "Required" } : {};
  const value = inputValue(field, input);
  const error = valueError(field, value);
  return error === undefined ? { value } : { error };
}

/** The answers to send, from inputs that have no errors. */
export function formContent(
  fields: AgentFormField[],
  inputs: AgentFormInputs,
): Record<string, AgentFormValue> {
  return Object.fromEntries(
    fields.flatMap((field): [string, AgentFormValue][] => {
      const { value } = readFormField(field, inputs[field.key]);
      return value === undefined ? [] : [[field.key, value]];
    }),
  );
}
