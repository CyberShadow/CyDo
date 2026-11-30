// @vitest-environment node
import renderToString from "preact-render-to-string";
import { expect, it } from "vitest";
import { Markdown } from "./Markdown";

it("renders a disclosure synchronously without a browser DOM", () => {
  const text = "<details>\n<summary>Details</summary>\n\nBody.\n\n</details>";
  const result = renderToString(
    <Markdown text={text} documentMode enableSourceToggle={false} />,
  );

  expect(result).toMatch(
    /<details\b(?:"[^"]*"|[^">])*>\s*<summary>Details<\/summary>/,
  );
  expect(result).toMatch(/<p\b[^>]*>Body\.<\/p>/);
});
