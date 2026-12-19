/** @vitest-environment jsdom */
import { expect, test } from "vitest";

const icons = import.meta.glob<string>("./*.svg", {
  query: "?raw",
  import: "default",
  eager: true,
});
const wholeUnits = /^-?[0-9]+$/;
const variantSuffix = /-(13|14)\.svg$/;
const variants = Object.entries(icons).filter(([path]) =>
  variantSuffix.test(path),
);

test.each(variants)(
  "%s declares its native size and has an original",
  (path, source) => {
    const size = Number(path.slice(-6, -4));
    const svg = new DOMParser().parseFromString(
      source,
      "image/svg+xml",
    ).documentElement;

    expect(svg.localName).toBe("svg");
    for (const attribute of ["width", "height"]) {
      const value = svg.getAttribute(attribute);
      expect(value).toMatch(wholeUnits);
      expect(Number(value)).toBe(size);
    }

    const viewBox = svg
      .getAttribute("viewBox")
      ?.replace(/^[ \t\r\n]+|[ \t\r\n]+$/g, "")
      .split(/[ \t\r\n]*,[ \t\r\n]*|[ \t\r\n]+/);
    expect(viewBox).toHaveLength(4);
    for (const token of viewBox!) {
      expect(token).toMatch(wholeUnits);
      expect(Number.isFinite(Number(token))).toBe(true);
    }
    expect(viewBox!.slice(2).map(Number)).toEqual([size, size]);
    expect(icons).toHaveProperty([path.replace(variantSuffix, ".svg")]);
  },
);
