import { expect, it } from "vitest";
import { hasNonblankText, prepend, trimD } from "./composerModel";
import table from "./testing/composer-whitespace.json";

it("matches the D server whitespace code points", () => {
  for (const codePoint of table.white) {
    const space = String.fromCodePoint(codePoint);
    expect(prepend("prefix" + space, space + "tail")).toBe("prefix\n\ntail");
    expect(trimD(space + "item" + space)).toBe("item");
  }
  for (const codePoint of table.nonwhite) {
    const scalar = String.fromCodePoint(codePoint);
    expect(prepend("prefix" + scalar, scalar + "tail")).toBe(
      "prefix" + scalar + "\n\n" + scalar + "tail",
    );
    expect(trimD(scalar + "item" + scalar)).toBe(scalar + "item" + scalar);
  }
});

it.each(table.prepend)(
  "prepends $prefix to $composer",
  ({ prefix, composer, result }) => {
    expect(prepend(prefix, composer)).toBe(result);
  },
);

it.each(table.returned)("joins returned items $items", ({ items, prefix }) => {
  expect(
    items
      .map((text) => (hasNonblankText(text) ? trimD(text) : text))
      .reduce(prepend, ""),
  ).toBe(prefix);
});

it("scans long whitespace runs without backtracking", () => {
  const whitespace = " ".repeat(100_000);
  const text = "a" + whitespace + "x";
  const start = performance.now();

  expect(trimD(whitespace + "x")).toBe("x");
  expect(trimD(text)).toBe(text);
  expect(hasNonblankText(whitespace + "x")).toBe(true);
  expect(hasNonblankText(whitespace)).toBe(false);
  expect(performance.now() - start).toBeLessThan(1_000);
});
