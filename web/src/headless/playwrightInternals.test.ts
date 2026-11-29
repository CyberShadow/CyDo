import { Window } from "happy-dom";
import { expect, it } from "vitest";
import { Locator, source } from "./playwrightInternals";

it("builds locator chains with the pinned Playwright client", () => {
  expect(new Locator({ _platform: {} }, "p").last()._selector).toBe(
    "p >> nth=-1",
  );
});

it("constructs the pinned injected script on an isolated Window", async () => {
  const window = new Window({
    settings: { disableJavaScriptEvaluation: true },
  });
  const constructors = [
    "MutationObserver",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLInputElement",
    "HTMLFormElement",
    "HTMLTextAreaElement",
    "HTMLSelectElement",
    "SVGElement",
    "ShadowRoot",
    "Document",
    "CSS",
  ] as const;
  // Evaluate the pinned dependency, independent of snapshot markup.
  // eslint-disable-next-line @typescript-eslint/no-implied-eval
  const load = new Function(
    ...constructors,
    `const module = {};\n${source}\nreturn module.exports.InjectedScript()`,
  ) as (
    ...bindings: unknown[]
  ) => new (window: Window, options: object) => object;
  try {
    const Injected = load(...constructors.map((key) => window[key]));
    expect(
      new Injected(window, {
        sdkLanguage: "javascript",
        testIdAttributeName: "data-testid",
        stableRafCount: 1,
        browserName: "chromium",
        customEngines: [],
        isUtilityWorld: true,
      }),
    ).toBeDefined();
  } finally {
    await window.happyDOM.close();
  }
});
