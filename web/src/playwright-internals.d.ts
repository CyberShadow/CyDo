declare module "cydo-playwright-core/lib/generated/injectedScriptSource.js" {
  export const source: string;
}

declare module "cydo-playwright-core/lib/client/locator.js" {
  interface LocatorOptions {
    hasText?: string | RegExp;
    has?: Locator;
  }

  export class Locator {
    constructor(
      frame: { _platform: object },
      selector: string,
      options?: LocatorOptions,
    );
    readonly _selector: string;
    locator(selector: string, options?: LocatorOptions): Locator;
    getByText(text: string | RegExp, options?: { exact?: boolean }): Locator;
    filter(options: LocatorOptions): Locator;
    nth(index: number): Locator;
    first(): Locator;
    last(): Locator;
  }
}

declare module "cydo-playwright-core/lib/utils/isomorphic/locatorUtils.js" {
  export function getByTextSelector(
    text: string | RegExp,
    options?: { exact?: boolean },
  ): string;
}

declare module "cydo-playwright-core/lib/utils/isomorphic/cssTokenizer.js" {
  export function tokenize(
    css: string,
  ): { tokenType: string; value?: string }[];
}
