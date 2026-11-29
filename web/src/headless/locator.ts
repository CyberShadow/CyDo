import type { Element } from "happy-dom";
import type { HarnessClient } from "./client";
import { getByTextSelector, Locator, tokenize } from "./playwrightInternals";
import {
  snapshot,
  UnsupportedProbeOperation,
  type CssComplexSelector,
  type MatcherOptions,
  type ParsedSelector,
} from "./snapshot";
import rescopeLedger from "./rescopeLedger.json";
import { stylesheetHidden } from "./stylesheetHidden";

type Text = string | RegExp;
type Filter = { hasText?: Text; has?: ProbeLocator };

export { UnsupportedProbeOperation } from "./snapshot";

export class VisibleAmbiguity extends Error {}
export class VisibleHidden extends Error {}

function validateCss(
  selectors: CssComplexSelector[],
  nested: boolean,
  fail: (reason: string) => never,
) {
  let visible = false;
  for (const { simples } of selectors) {
    for (const [index, simple] of simples.entries()) {
      if (simple.selector.css) validateNativeCss(simple.selector.css, fail);
      for (const fn of simple.selector.functions) {
        if (!["not", "visible", "scope"].includes(fn.name))
          fail(`unsupported CSS function :${fn.name}`);
        if (fn.name === "visible") {
          if (nested) fail("nested :visible");
          if (
            index !== simples.length - 1 &&
            (selectors.length !== 1 ||
              simples.length !== 2 ||
              !["", ">"].includes(simple.combinator))
          )
            fail(":visible on an unsupported non-subject compound");
          visible = true;
        }
        validateCss(
          fn.args.filter((arg) => typeof arg === "object"),
          true,
          fail,
        );
      }
    }
  }
  return visible;
}

const nativePseudos = new Set(["first-child", "only-child"]);

function validateNativeCss(css: string, fail: (reason: string) => never) {
  const tokens = tokenize(css).filter(
    (token) => token.tokenType !== "WHITESPACE",
  );
  for (const [index, token] of tokens.entries()) {
    const next = tokens[index + 1];
    if (
      token.tokenType === "[" &&
      next?.tokenType === "IDENT" &&
      next.value?.toLowerCase() === "style"
    )
      fail("selectors on the style attribute");
    if (token.tokenType !== ":") continue;
    if (next?.tokenType !== "IDENT" && next?.tokenType !== "FUNCTION") continue;
    const name = next.value!.toLowerCase();
    if (tokens[index - 1]?.tokenType === ":" || !nativePseudos.has(name))
      fail(`unsupported native pseudo :${name}`);
  }
}

function visibleParts(
  parsed: ParsedSelector,
  fail: (reason: string) => never,
  nested = false,
): number[] {
  return parsed.parts.flatMap((part, index) => {
    if (
      ![
        "css",
        "internal:text",
        "internal:has-text",
        "internal:has",
        "nth",
      ].includes(part.name)
    )
      fail(`unsupported selector engine ${part.name}`);
    if (typeof part.body === "object" && "parsed" in part.body)
      visibleParts(part.body.parsed, fail, true);
    return Array.isArray(part.body) && validateCss(part.body, nested, fail)
      ? [index]
      : [];
  });
}

function requireMarkupVisible(element: Element, selector: string) {
  for (
    let ancestor: Element | null = element;
    ancestor;
    ancestor = ancestor.parentElement
  ) {
    const style =
      "style" in ancestor
        ? (ancestor.style as { display: string; visibility: string })
        : undefined;
    const summary =
      ancestor.localName === "details"
        ? [...ancestor.children].find((child) => child.localName === "summary")
        : undefined;
    if (
      ancestor.hasAttribute("hidden") ||
      style?.display === "none" ||
      style?.visibility === "hidden" ||
      style?.visibility === "collapse" ||
      (ancestor.localName === "details" &&
        !ancestor.hasAttribute("open") &&
        element !== ancestor &&
        !summary?.contains(element)) ||
      stylesheetHidden.some((rule) => ancestor.matches(rule))
    )
      throw new VisibleHidden(
        `${selector}: matched a markup-hidden element in ${ancestor.tagName}; keep this assertion in Chromium`,
      );
  }
}

export class ProbeView {
  private readonly frame = { _platform: {} };

  constructor(
    readonly wait: HarnessClient["waitFor"],
    readonly render: () => string,
    readonly pane?: string,
    readonly validate?: (
      document: ReturnType<typeof snapshot>["document"],
    ) => void,
  ) {}

  locator(selector: string, options?: Filter) {
    return new ProbeLocator(this, new Locator(this.frame, selector)).filter(
      options ?? {},
    );
  }

  getByText(text: Text, options?: { exact?: boolean }) {
    return this.locator(getByTextSelector(text, options));
  }

  get activePane() {
    if (!this.pane) throw new Error("The welcome view has no task pane");
    return this.locator(this.pane);
  }
}

export const locatorView = Symbol("locatorView");
export const navigationIdentity = Symbol("navigationIdentity");
const expectVisible = Symbol("expectVisible");
const matchExpression = Symbol("matchExpression");
const applyWaiver = Symbol("applyWaiver");

export class ProbeLocator {
  #waivedPrefix?: string;

  get [locatorView]() {
    return this.view;
  }

  constructor(
    private readonly view: ProbeView,
    private readonly inner: Locator,
  ) {}

  private with(locator: Locator) {
    const next = new ProbeLocator(this.view, locator);
    next.#waivedPrefix = this.#waivedPrefix;
    return next;
  }

  private options({ has, hasText }: Filter = {}) {
    return { has: has?.inner, hasText };
  }

  locator(selector: string, options?: Filter) {
    return this.with(this.inner.locator(selector, this.options(options)));
  }

  getByText(text: Text, options?: { exact?: boolean }) {
    return this.with(this.inner.getByText(text, options));
  }

  filter(options: Filter) {
    return this.with(this.inner.filter(this.options(options)));
  }

  first() {
    return this.with(this.inner.first());
  }
  last() {
    return this.with(this.inner.last());
  }
  nth(index: number) {
    return this.with(this.inner.nth(index));
  }

  [applyWaiver]() {
    const next = this.with(this.inner);
    next.#waivedPrefix = this.inner._selector;
    return next;
  }

  private resolve() {
    const { document, injected } = snapshot(this.view.render());
    this.view.validate?.(document);
    const selector = this.inner._selector;
    const parsed = injected.parseSelector(selector);
    const fail = (reason: string): never => {
      throw new UnsupportedProbeOperation(selector, reason);
    };
    const steps = visibleParts(parsed, fail);
    let waivedIndex: number | undefined;
    if (this.#waivedPrefix) {
      const prefix = injected.parseSelector(this.#waivedPrefix);
      const waived = visibleParts(prefix, fail);
      if (waived.length !== 1 || prefix.parts[0]?.source !== this.view.pane)
        fail("rescope requires the active pane and exactly one :visible step");
      [waivedIndex] = waived;
    }
    for (const index of steps) {
      let end = index + 1;
      while (
        ["internal:has-text", "internal:has"].includes(
          parsed.parts[end]?.name ?? "",
        )
      )
        end++;
      const candidates = injected.querySelectorAll(
        { parts: parsed.parts.slice(0, end) },
        document,
      );
      const css = parsed.parts[index]!.body as CssComplexSelector[];
      const [ancestor, subject] = css[0]!.simples;
      let operandGroups = [candidates];
      if (
        css.length === 1 &&
        subject &&
        ancestor!.selector.functions.some((fn) => fn.name === "visible")
      ) {
        const ancestors = injected.querySelectorAll(
          {
            parts: [
              ...parsed.parts.slice(0, index),
              {
                name: "css",
                body: [{ simples: [{ ...ancestor!, combinator: "" }] }],
              },
            ],
          },
          document,
        );
        operandGroups = [
          ancestors.filter((element) =>
            candidates.some((candidate) =>
              ancestor!.combinator === ">"
                ? candidate.parentElement === element
                : element !== candidate && element.contains(candidate),
            ),
          ),
        ];
        if (subject.selector.functions.some((fn) => fn.name === "visible"))
          operandGroups.push(candidates);
      }
      const waived = index === waivedIndex;
      if (waived && operandGroups.length !== 1)
        fail("rescope requires a single :visible compound");
      for (const operands of operandGroups) {
        if (!waived && operands.length > 1)
          throw new VisibleAmbiguity(
            `${selector}: :visible matched ${operands.length} elements before positional selection`,
          );
        for (const element of operands) requireMarkupVisible(element, selector);
      }
    }
    const elements = injected.querySelectorAll(parsed, document);
    return {
      injected,
      elements,
      strict() {
        if (elements.length > 1)
          throw injected.strictModeViolationError(parsed, elements);
        return elements[0];
      },
    };
  }

  count() {
    return Promise.resolve().then(() => this.resolve().elements.length);
  }

  private visible(absent = false) {
    const element = this.resolve().strict();
    if (element) requireMarkupVisible(element, this.inner._selector);
    return absent ? element === undefined : element !== undefined;
  }

  isVisible() {
    return Promise.resolve().then(() => this.visible());
  }

  waitFor(options: { state: "visible" }): Promise<void>;
  async waitFor({ state }: { state: string }) {
    if (state !== "visible")
      throw new UnsupportedProbeOperation(
        this.inner._selector,
        `state ${state}`,
      );
    await this[expectVisible]();
  }

  [expectVisible](absent = false) {
    return this.view.wait(this.inner._selector, () => this.visible(absent));
  }

  [navigationIdentity](attribute: "href" | "data-tid") {
    return this.view.wait(this.inner._selector, () => {
      const element = this.resolve().strict();
      if (!element) return;
      requireMarkupVisible(element, this.inner._selector);
      const target = element.closest(
        attribute === "href" ? "a[href]" : ".sidebar-item[data-tid]",
      );
      if (!target)
        throw new Error(
          `Navigation identity ${attribute} missing for ${this.inner._selector}`,
        );
      return target.getAttribute(attribute)!;
    });
  }

  private read<T>(read: (element: Element) => T) {
    return this.view
      .wait(this.inner._selector, () => {
        const element = this.resolve().strict();
        return element ? { value: read(element) } : undefined;
      })
      .then(({ value }) => value);
  }

  textContent() {
    return this.read((element) => element.textContent);
  }
  getAttribute(name: string) {
    return this.read((element) => element.getAttribute(name));
  }

  [matchExpression](options: MatcherOptions) {
    return this.view.wait(
      `${this.inner._selector} ${options.expression}`,
      async () => {
        const result = this.resolve();
        const element =
          options.expression === "to.have.count" ? undefined : result.strict();
        return (await result.injected.expect(element, options, result.elements))
          .matches;
      },
    );
  }
}

export function rescope(locator: ProbeLocator, ledgerId: string) {
  const record = (rescopeLedger as Readonly<Record<string, string>>)[ledgerId];
  if (!Object.hasOwn(rescopeLedger, ledgerId))
    throw new Error(`Unknown V1 waiver ${ledgerId}`);
  const frame = new Error().stack?.split("\n")[2]?.trimEnd();
  if (!frame?.endsWith(`/${record})`) && !frame?.endsWith(`/${record}`))
    throw new Error(`V1 waiver ${ledgerId} is not authorized at ${frame}`);
  return locator[applyWaiver]();
}

function expectedText(text: Text) {
  return typeof text === "string"
    ? { string: text }
    : {
        regexSource: text.source,
        regexFlags: text.flags,
      };
}

export function expect(locator: ProbeLocator) {
  return {
    toBeVisible: () => locator[expectVisible](),
    not: { toBeVisible: () => locator[expectVisible](true) },
    toHaveCount: (expectedNumber: number) =>
      locator[matchExpression]({
        expression: "to.have.count",
        expectedNumber,
        isNot: false,
      }),
    // Playwright 1.58.2 playwright/lib/matchers/matchers.js:144–168.
    toHaveText: (text: Text) =>
      locator[matchExpression]({
        expression: "to.have.text",
        expectedText: [{ ...expectedText(text), normalizeWhiteSpace: true }],
      }),
    toContainText: (text: Text) =>
      locator[matchExpression]({
        expression: "to.have.text",
        expectedText: [
          {
            ...expectedText(text),
            normalizeWhiteSpace: true,
            matchSubstring: true,
          },
        ],
      }),
    toHaveAttribute: (expressionArg: string, text: Text) =>
      locator[matchExpression]({
        expression: "to.have.attribute.value",
        expressionArg,
        expectedText: [expectedText(text)],
      }),
    toBeEnabled: () =>
      locator[matchExpression]({ expression: "to.be.enabled" }),
    toBeDisabled: () =>
      locator[matchExpression]({ expression: "to.be.disabled" }),
  };
}
