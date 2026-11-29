import { describe, expect, it } from "vitest";
import { arrayOf, InputFields, number, object, text } from "./inputFields";

describe("InputFields", () => {
  it("consumes accepted fields and preserves rejected fields", () => {
    const fields = new InputFields({ accepted: "value", rejected: null });
    expect(fields.take("accepted", text)).toBe("value");
    expect(fields.take("rejected", text)).toBeUndefined();
    expect(fields.take("missing", text)).toBeUndefined();
    expect(fields.rest()).toEqual({ rejected: null });
  });

  it("keeps remaining fields in input order", () => {
    const fields = new InputFields({ zebra: 1, consumed: 2, apple: 3 });
    fields.take("consumed", number);
    expect(Object.keys(fields.rest())).toEqual(["zebra", "apple"]);
  });

  it("rejects a second take even when the first was rejected", () => {
    const fields = new InputFields({ key: 1 });
    expect(fields.take("key", text)).toBeUndefined();
    expect(() => fields.take("key", number)).toThrow();
  });

  it("rejects a take after reading the rest", () => {
    const fields = new InputFields({ key: "value" });
    fields.rest();
    expect(() => fields.take("key", text)).toThrow();
  });

  it("leaves an unused alternative in the rest", () => {
    const fields = new InputFields({ primary: "first", alternative: "second" });
    expect(
      fields.take("primary", text) ?? fields.take("alternative", text),
    ).toBe("first");
    expect(fields.rest()).toEqual({ alternative: "second" });
  });
});

describe("field decoders", () => {
  it.each(["", " \t  ", "\r\n", "\u00a0"])(
    "keeps blank text %j in the remainder",
    (value) => {
      const fields = new InputFields({ value });
      expect(fields.take("value", text)).toBeUndefined();
      expect(fields.rest()).toEqual({ value });
    },
  );

  it("preserves whitespace around nonblank text", () => {
    expect(text(" \tword\n ")).toBe(" \tword\n ");
  });

  it("rejects an entire array when one element fails to decode", () => {
    const decode = arrayOf(text);
    expect(decode(["first", "second"])).toEqual(["first", "second"]);
    expect(decode(["first", null, "second"])).toBeUndefined();
  });

  it("returns decoded object fields with the nested rest", () => {
    const decode = object((fields) => ({ name: fields.take("name", text) }));
    expect(decode({ name: "sample", extra: 5 })).toEqual({
      name: "sample",
      rest: { extra: 5 },
    });
  });

  it.each([
    { name: "null", value: null },
    { name: "an array", value: [] },
  ])("rejects $name as a plain object", ({ value }) => {
    const decode = object(() => ({}));
    expect(decode(value)).toBeUndefined();
  });
});
