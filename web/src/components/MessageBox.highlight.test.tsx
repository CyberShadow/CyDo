// @vitest-environment jsdom
import { beforeEach, expect, it, vi } from "vitest";
import { actPoll, actStep, ownedRoots } from "../test-support/preactAct";
import { Markdown } from "./Markdown";
import { MessageBox } from "./MessageBox";

const { codeToTokens } = vi.hoisted(() => ({
  codeToTokens: vi.fn((code: string) => ({
    tokens: code.split("\n").map((content) => [{ content }]),
  })),
}));

vi.mock("shiki", () => ({
  createHighlighter: () =>
    Promise.resolve({
      loadLanguage: () => Promise.resolve(),
      codeToTokens,
    }),
}));

const roots = ownedRoots();
const source = "const value = 1;\n";
const markdown = "```javascript\n" + source + "```";

beforeEach(() => {
  codeToTokens.mockClear();
});

function setSkipped(box: Element, skipped: boolean) {
  return actStep(() => {
    box.dispatchEvent(
      Object.assign(
        new Event("contentvisibilityautostatechange", { bubbles: true }),
        {
          skipped,
        },
      ),
    );
  });
}

async function expectHighlighted(code: Element) {
  await actPoll({
    description: "highlighted code to render",
    ready: () => code.querySelector("span") !== null,
  });
  expect(code.textContent).toBe(source);
  expect(codeToTokens).toHaveBeenCalledExactlyOnceWith(source, {
    lang: "javascript",
    theme: "github-dark",
  });
}

it("defers code highlighting until the message unskips", async () => {
  const root = roots.create();
  roots.render(
    <MessageBox class="assistant">
      <Markdown text={markdown} />
    </MessageBox>,
    root,
  );
  const box = root.querySelector(".message.assistant")!;
  const code = box.querySelector("pre code")!;
  await actStep();
  expect(code.textContent).toBe(source);
  expect(codeToTokens).toHaveBeenCalledTimes(0);

  await setSkipped(box, false);
  await expectHighlighted(code);
});

it("keeps an unskipped nested message deferred until its parent unskips", async () => {
  const root = roots.create();
  roots.render(
    <MessageBox class="assistant">
      <MessageBox class="user">
        <Markdown text={markdown} />
      </MessageBox>
    </MessageBox>,
    root,
  );
  const parent = root.querySelector(".message.assistant")!;
  const child = parent.querySelector(".message.user")!;
  const code = child.querySelector("pre code")!;

  await setSkipped(child, false);
  await actStep();
  expect(codeToTokens).toHaveBeenCalledTimes(0);

  await setSkipped(parent, false);
  await expectHighlighted(code);
});

it("reuses existing tokens across a skip and defers changed code until unskip", async () => {
  const root = roots.create();
  roots.render(
    <MessageBox class="assistant">
      <Markdown text={markdown} />
    </MessageBox>,
    root,
  );
  const box = root.querySelector(".message.assistant")!;
  const code = box.querySelector("pre code")!;
  await setSkipped(box, false);
  await expectHighlighted(code);

  await setSkipped(box, true);
  await setSkipped(box, false);
  await actStep();
  expect(code.querySelector("span")).not.toBeNull();
  expect(codeToTokens).toHaveBeenCalledTimes(1);

  await setSkipped(box, true);
  const changedSource = "const value = 2;\n";
  roots.render(
    <MessageBox class="assistant">
      <Markdown text={"```javascript\n" + changedSource + "```"} />
    </MessageBox>,
    root,
  );
  const changedCode = box.querySelector("pre code")!;
  await actStep();
  expect(changedCode.textContent).toBe(changedSource);
  expect(changedCode.querySelector("span")).toBeNull();
  expect(codeToTokens).toHaveBeenCalledTimes(1);

  await setSkipped(box, false);
  await actPoll({
    description: "changed code to render with highlighting",
    ready: () => changedCode.querySelector("span") !== null,
  });
  expect(changedCode.textContent).toBe(changedSource);
  expect(codeToTokens).toHaveBeenCalledTimes(2);
  expect(codeToTokens).toHaveBeenLastCalledWith(changedSource, {
    lang: "javascript",
    theme: "github-dark",
  });
});
