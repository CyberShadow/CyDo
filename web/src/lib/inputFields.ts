export type Decoder<T> = (value: unknown) => T | undefined;

export class InputFields {
  private readonly taken = new Set<string>();
  private readonly consumed = new Set<string>();
  private sealed = false;

  constructor(private readonly input: Record<string, unknown>) {}

  take<T>(key: string, decode: Decoder<T>): T | undefined {
    if (this.sealed) throw new Error("InputFields is sealed");
    if (this.taken.has(key))
      throw new Error(`Input field already taken: ${key}`);
    this.taken.add(key);
    if (!Object.hasOwn(this.input, key)) return undefined;

    const value = decode(this.input[key]);
    if (value !== undefined) this.consumed.add(key);
    return value;
  }

  withDecoders<Values>(decoders: { [K in keyof Values]: Decoder<Values[K]> }) {
    return {
      take: <K extends string & keyof Values>(key: K) =>
        this.take(key, decoders[key]),
    };
  }

  rest(): Record<string, unknown> {
    this.sealed = true;
    return Object.fromEntries(
      Object.entries(this.input).filter(([key]) => !this.consumed.has(key)),
    );
  }
}

export const string: Decoder<string> = (value) =>
  typeof value === "string" ? value : undefined;
export const text: Decoder<string> = (value) =>
  typeof value === "string" && value.trim() !== "" ? value : undefined;
export const number: Decoder<number> = (value) =>
  typeof value === "number" ? value : undefined;
export const boolean: Decoder<boolean> = (value) =>
  typeof value === "boolean" ? value : undefined;

export function oneOf<const T extends string | number | boolean | null>(
  ...literals: T[]
): Decoder<T> {
  return (value) => literals.find((literal) => literal === value);
}

export function arrayOf<T>(
  decode: Decoder<T>,
  { nonEmpty = false } = {},
): Decoder<T[]> {
  return (value) => {
    if (!Array.isArray(value) || (nonEmpty && value.length === 0))
      return undefined;
    const items: T[] = [];
    for (const element of value) {
      const item = decode(element);
      if (item === undefined) return undefined;
      items.push(item);
    }
    return items;
  };
}

export function object<T extends object>(
  read: (fields: InputFields) => T | undefined,
): Decoder<T & { rest: Record<string, unknown> }> {
  return (value) => {
    if (value === null || typeof value !== "object") return undefined;
    const prototype: unknown = Object.getPrototypeOf(value);
    if (prototype !== Object.prototype && prototype !== null) return undefined;
    const fields = new InputFields(value as Record<string, unknown>);
    const decoded = read(fields);
    return decoded === undefined
      ? undefined
      : { ...decoded, rest: fields.rest() };
  };
}
