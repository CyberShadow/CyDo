// @vitest-environment jsdom
import type { ComponentChildren } from "preact";
import { useRef } from "preact/hooks";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import {
  RowActivationContext,
  useRowActivation,
} from "../messageRowActivation";
import { stubIntersectionObserver } from "../test-support/controlledIntersectionObserver";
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

let intersections: ReturnType<typeof stubIntersectionObserver>;
beforeEach(() => {
  intersections = stubIntersectionObserver();
  codeToTokens.mockClear();
});
afterEach(() => vi.unstubAllGlobals());

function ActivationRoot({ children }: { children: ComponentChildren }) {
  const ref = useRef<HTMLDivElement>(null);
  const activation = useRowActivation(ref);
  return (
    <div ref={ref}>
      <RowActivationContext.Provider value={activation}>
        {children}
      </RowActivationContext.Provider>
    </div>
  );
}

function setInView(box: Element, inView: boolean) {
  return actStep(() => {
    intersections.deliverByRootMargin("50% 0px", box, inView);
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

it("defers code highlighting while a forced message is outside the highlight margin", async () => {
  const root = roots.create();
  roots.render(
    <ActivationRoot>
      <MessageBox class="assistant">
        <Markdown text={markdown} />
      </MessageBox>
    </ActivationRoot>,
    root,
  );
  const box = root.querySelector(".message.assistant")!;
  const code = box.querySelector("pre code")!;
  await actStep(() => {
    intersections.deliverByRootMargin("150% 0px", box, true);
    intersections.deliverByRootMargin("50% 0px", box, false);
  });
  expect(box.hasAttribute("data-forced")).toBe(true);
  expect(code.textContent).toBe(source);
  expect(codeToTokens).toHaveBeenCalledTimes(0);

  await setInView(box, true);
  await expectHighlighted(code);
});

it("defers nested highlighting until both messages are in view", async () => {
  const root = roots.create();
  roots.render(
    <ActivationRoot>
      <MessageBox class="assistant">
        <MessageBox class="user">
          <Markdown text={markdown} />
        </MessageBox>
      </MessageBox>
    </ActivationRoot>,
    root,
  );
  const parent = root.querySelector(".message.assistant")!;
  const child = parent.querySelector(".message.user")!;
  const code = child.querySelector("pre code")!;

  await setInView(child, true);
  await actStep();
  expect(codeToTokens).toHaveBeenCalledTimes(0);

  await setInView(parent, true);
  await expectHighlighted(code);
});

it("reuses tokens across visibility changes and defers changed code while out of view", async () => {
  const root = roots.create();
  roots.render(
    <ActivationRoot>
      <MessageBox class="assistant">
        <Markdown text={markdown} />
      </MessageBox>
    </ActivationRoot>,
    root,
  );
  const box = root.querySelector(".message.assistant")!;
  const code = box.querySelector("pre code")!;
  await setInView(box, true);
  await expectHighlighted(code);

  await setInView(box, false);
  await setInView(box, true);
  await actStep();
  expect(code.querySelector("span")).not.toBeNull();
  expect(codeToTokens).toHaveBeenCalledTimes(1);

  await setInView(box, false);
  const changedSource = "const value = 2;\n";
  roots.render(
    <ActivationRoot>
      <MessageBox class="assistant">
        <Markdown text={"```javascript\n" + changedSource + "```"} />
      </MessageBox>
    </ActivationRoot>,
    root,
  );
  const changedCode = box.querySelector("pre code")!;
  await actStep();
  expect(changedCode.textContent).toBe(changedSource);
  expect(changedCode.querySelector("span")).toBeNull();
  expect(codeToTokens).toHaveBeenCalledTimes(1);

  await setInView(box, true);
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

it("keeps code unhighlighted without an activation provider", async () => {
  const root = roots.create();
  roots.render(
    <MessageBox class="assistant">
      <Markdown text={markdown} />
    </MessageBox>,
    root,
  );
  await actStep();
  const box = root.querySelector(".message.assistant")!;
  expect(intersections.has(box)).toBe(false);
  expect(box.querySelector("pre code")?.textContent).toBe(source);
  expect(codeToTokens).not.toHaveBeenCalled();
});
