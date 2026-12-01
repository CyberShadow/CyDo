// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { afterEach, expect, it, vi } from "vitest";
import { HighlightGateContext } from "../highlight";
import { actPoll, actStep, ownedRoots } from "../test-support/preactAct";
import { Markdown } from "./Markdown";

const roots = ownedRoots();
afterEach(() => vi.unstubAllGlobals());

it.each(["", "\n"])(
  "renders and copies exact chat fence text with trailing blank %j",
  async (blank) => {
    const root = roots.create();
    const text = "```\n  const alpha = 2;\n" + blank + "```";
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    await act(() => {
      roots.render(<Markdown text={text} enableSourceToggle={false} />, root);
    });

    const code = root.querySelector("pre code")!;
    expect(code.textContent).toBe("  const alpha = 2;\n");
    const copy = root.querySelector<HTMLButtonElement>(
      'button[title="Copy to clipboard"]',
    )!;
    await act(() => {
      copy.click();
    });
    expect(writeText).toHaveBeenCalledExactlyOnceWith(code.textContent);
  },
);

it.each(["foobar", "txt"])(
  "settles a %s fence as undimmed plain text",
  async (lang) => {
    const root = roots.create();
    const source = "const alpha = 2;\n";
    const view = (gate: boolean) => (
      <HighlightGateContext.Provider value={gate}>
        <Markdown text={"```" + lang + "\n" + source + "```"} />
      </HighlightGateContext.Provider>
    );
    roots.render(view(false), root);

    const code = root.querySelector("pre code")!;
    expect(code.classList.contains("syntax-code")).toBe(true);
    await actStep(() => {
      roots.render(view(true), root);
    });
    await actPoll({
      description: "plain text fence to stop dimming",
      ready: () => !code.classList.contains("syntax-code"),
    });
    expect(code.textContent).toBe(source);
    expect(code.querySelector("span[style*='color:']")).toBeNull();
  },
);

it("dims a JavaScript fence while highlighting is gated and undims it once colored", async () => {
  const root = roots.create();
  const view = (gate: boolean) => (
    <HighlightGateContext.Provider value={gate}>
      <Markdown text={"```js\nconst alpha = 2;\n```"} />
    </HighlightGateContext.Provider>
  );
  await actStep(() => {
    roots.render(view(false), root);
  });

  const code = root.querySelector("pre code")!;
  const coloredToken = () => code.querySelector("span[style*='color:']");
  expect(code.classList.contains("syntax-code")).toBe(true);
  expect(coloredToken()).toBeNull();

  await actStep(() => {
    roots.render(view(true), root);
  });
  await actPoll({
    description: "JavaScript fence highlighting",
    ready: () => coloredToken() !== null,
  });
  expect(code.classList.contains("syntax-code")).toBe(false);
});
