import { readFileSync } from "node:fs";
import type { Locator, Page } from "@playwright/test";
import {
  locatorCases,
  type LocatorStep,
} from "../../web/src/headless/locatorCases";
import { stylesheetHidden } from "../../web/src/headless/stylesheetHidden";
import { expect, test } from "../playwright-fixtures";

const appCss = readFileSync("../web/src/styles.css", "utf8");

function chain(page: Page, steps: LocatorStep[], scope?: string) {
  let locator: Locator | undefined = scope ? page.locator(scope) : undefined;
  for (const step of steps) {
    switch (step[0]) {
      case "locator": {
        const options = step[2];
        locator = (locator ?? page).locator(step[1], {
          hasText: options?.hasText,
          has: options?.has && chain(page, options.has),
        });
        break;
      }
      case "getByText":
        locator = (locator ?? page).getByText(step[1], step[2]);
        break;
      case "filter":
        locator = locator!.filter({
          hasText: step[1].hasText,
          has: step[1].has && chain(page, step[1].has),
        });
        break;
      case "first":
        locator = locator!.first();
        break;
      case "last":
        locator = locator!.last();
        break;
      case "nth":
        locator = locator!.nth(step[1]);
        break;
      case "rescope":
        throw new Error(
          "A rescope case needs a Chromium outcome without the waiver",
        );
    }
  }
  if (!locator) throw new Error("Empty parity locator chain");
  return locator;
}

for (const definition of locatorCases) {
  const { browser = definition.node, css, html, name } = definition;
  if (browser === "n/a") continue;
  test(name, async ({ page }) => {
    await page.setContent(html);
    expect(await page.evaluate(() => document.readyState)).toBe("complete");
    if (css === "app") await page.addStyleTag({ content: appCss });
    const locator = chain(page, definition.chain, definition.scope);
    async function evaluate() {
      if (browser === "n/a") throw new Error("Expected a Chromium outcome");
      switch (browser.op) {
        case "ids":
          return locator.evaluateAll((elements) =>
            elements.map((element) => element.id),
          );
        case "allTextContents":
          return locator.allTextContents();
        case "count":
          return locator.count();
        case "textContent":
          return locator.textContent();
        case "isVisible":
          return locator.isVisible();
        case "getAttribute":
          return locator.getAttribute(browser.args![0] as string);
        case "property":
          return locator.evaluate(
            (element, property) => Reflect.get(element, property),
            browser.args![0] as string,
          );
        case "waitFor":
          await locator.waitFor({ state: "visible" });
          return true;
        default: {
          const matcher = expect(locator);
          const target =
            Boolean(browser.not) !== (browser.pass === false)
              ? matcher.not
              : matcher;
          switch (browser.op) {
            case "toHaveCount":
              return target.toHaveCount(browser.args![0] as number);
            case "toHaveText":
              return target.toHaveText(browser.args![0] as string | RegExp);
            case "toContainText":
              return target.toContainText(browser.args![0] as string | RegExp);
            case "toHaveAttribute":
              return target.toHaveAttribute(
                browser.args![0] as string,
                browser.args![1] as string | RegExp,
              );
            case "toBeVisible":
              return target.toBeVisible();
            case "toBeEnabled":
              return target.toBeEnabled();
            case "toBeDisabled":
              return target.toBeDisabled();
          }
        }
      }
    }
    if ("error" in browser) {
      expect(browser.error).toBe("strict");
      await expect(evaluate()).rejects.toThrow(/strict mode violation/);
    } else if ("value" in browser) {
      expect(await evaluate()).toEqual(browser.value);
    } else {
      await evaluate();
    }
  });
}

test("desktop stylesheet hiding rules match the adapter", async ({ page }) => {
  await page.addStyleTag({ content: appCss });
  const selectors = await page.evaluate(() => {
    function hiddenSelectors(
      rules: CSSRuleList,
      property: "display" | "visibility",
      value: "none" | "hidden",
    ): string[] {
      return Array.from(rules).flatMap((rule) => {
        if (rule instanceof CSSMediaRule)
          return matchMedia(rule.conditionText).matches
            ? hiddenSelectors(rule.cssRules, property, value)
            : [];
        if (rule instanceof CSSStyleRule)
          return rule.style[property] === value ? [rule.selectorText] : [];
        // Container conditions depend on layout the adapter can't evaluate.
        if (rule instanceof CSSContainerRule) return [];
        if (rule instanceof CSSGroupingRule)
          return hiddenSelectors(rule.cssRules, property, value);
        return [];
      });
    }
    const sheets = Array.from(document.styleSheets);
    return {
      display: sheets
        .flatMap((sheet) => hiddenSelectors(sheet.cssRules, "display", "none"))
        .sort(),
      visibility: sheets
        .flatMap((sheet) =>
          hiddenSelectors(sheet.cssRules, "visibility", "hidden"),
        )
        .sort(),
    };
  });
  expect(selectors).toEqual({
    display: [...stylesheetHidden.display].sort(),
    visibility: [...stylesheetHidden.visibility].sort(),
  });
});
