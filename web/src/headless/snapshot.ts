import { Window, type Element } from "happy-dom";
import { source } from "./playwrightInternals";

interface CssFunction {
  name: string;
  args: (string | number | CssComplexSelector)[];
}

export class UnsupportedProbeOperation extends Error {
  constructor(selector: string, reason: string) {
    super(`${selector}: ${reason}; keep this assertion in Chromium`);
    this.name = "UnsupportedProbeOperation";
  }
}

export interface CssComplexSelector {
  simples: {
    combinator: string;
    selector: { css?: string; functions: CssFunction[] };
  }[];
}

interface SelectorPart {
  name: string;
  source?: string;
  body: string | CssComplexSelector[] | { parsed: ParsedSelector };
}

export interface ParsedSelector {
  parts: SelectorPart[];
}

interface ExpectedText {
  string?: string;
  regexSource?: string;
  regexFlags?: string;
  matchSubstring?: boolean;
  normalizeWhiteSpace?: boolean;
}

export interface MatcherOptions {
  expression: string;
  expectedText?: ExpectedText[];
  expressionArg?: string;
  expectedNumber?: number;
  isNot?: boolean;
}

interface InjectedScript {
  _evaluator: { _engines: Map<string, { matches(): boolean }> };
  parseSelector(selector: string): ParsedSelector;
  querySelectorAll(
    selector: ParsedSelector,
    root: Window["document"] | Element,
  ): Element[];
  strictModeViolationError(
    selector: ParsedSelector,
    elements: Element[],
  ): Error;
  expect(
    element: Element | undefined,
    options: MatcherOptions,
    elements: Element[],
  ): Promise<{ matches: boolean }>;
}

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

// Evaluate the pinned build-time Playwright payload, never snapshot markup.
// eslint-disable-next-line @typescript-eslint/no-implied-eval
const loadInjected = new Function(
  ...constructors,
  `const module = {};\n${source}\nreturn module.exports.InjectedScript()`,
) as (
  ...bindings: unknown[]
) => new (window: Window, options: object) => InjectedScript;

let current: { window: Window; injected: InjectedScript } | undefined;

export function snapshot(html: string) {
  if (!current) {
    const window = new Window({
      url: "http://localhost",
      settings: { disableJavaScriptEvaluation: true },
    });
    const Injected = loadInjected(...constructors.map((key) => window[key]));
    const injected = new Injected(window, {
      sdkLanguage: "javascript",
      testIdAttributeName: "data-testid",
      stableRafCount: 1,
      browserName: "chromium",
      customEngines: [],
      isUtilityWorld: true,
    });
    // :visible means presence in the snapshot. The locator checks ambiguity
    // and markup-hidden ancestors before consuming a presence match.
    injected._evaluator._engines.set("visible", { matches: () => true });
    current = { window, injected };
  }
  const { window, injected } = current;
  window.document.body.innerHTML = html;
  // Chromium closes the first button before parsing a nested button.
  if (window.document.querySelector("button button"))
    throw new UnsupportedProbeOperation(
      "button button",
      "happy-dom and Chromium parse nested buttons differently",
    );
  return { document: window.document, injected };
}

export async function closeSnapshots() {
  const closing = current;
  current = undefined;
  await closing?.window.happyDOM.close();
}
