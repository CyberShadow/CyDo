import { expect, type Locator, type Page } from "./fixtures";

export function toolCallForCommand(
  page: Page,
  command: string,
  // Only the shell renderer uses SourceNodeView and its source-tree-input marker.
  marker: string | RegExp = /^(?:semantic-shell-script|shell-command-raw|source-tree-input)$/,
): Locator {
  return page.locator(".tool-call").filter({
    has: page.getByTestId(marker).filter({ hasText: command }),
  });
}

export async function expandResultIfHidden(resultHeader: Locator) {
  await resultHeader.evaluate((header) => {
    const container = header
      .closest("[data-testid='tool-result']")
      ?.querySelector(".tool-result-container");
    if (container instanceof HTMLElement) return;
    (header as HTMLElement).click();
  });
}

// Semantic classification is asynchronous and collapses read/diff results
// once it lands, possibly after a check saw them expanded. The predicates
// below therefore only sample the DOM: a waiting assertion inherits the
// suite's whole expect budget, so toPass would never get to re-click.
export async function expectExpandedResultContent(
  toolCall: Locator,
  selector: string,
  timeout: number,
) {
  const resultHeader = toolCall.locator(".tool-result-header");
  const resultContainer = toolCall.locator(".tool-result-container");
  const semanticContent = toolCall.locator(selector);
  await expect(async () => {
    await expandResultIfHidden(resultHeader);
    expect(await resultContainer.isVisible()).toBe(true);
    expect(await semanticContent.isVisible()).toBe(true);
  }).toPass({ timeout });
}

export async function expectExpandedRawResultText(
  toolCall: Locator,
  expected: string | RegExp,
  timeout: number,
) {
  const resultHeader = toolCall.locator(".tool-result-header");
  const resultContainer = toolCall.locator(".tool-result-container");
  const rawResult = toolCall.locator(".tool-result").first();
  await expect(async () => {
    await expandResultIfHidden(resultHeader);
    expect(await resultContainer.isVisible()).toBe(true);
    expect((await rawResult.allTextContents()).join("")).toMatch(expected);
  }).toPass({ timeout });
}
