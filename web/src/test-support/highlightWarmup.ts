import { afterAll, afterEach, beforeAll, expect } from "vitest";
import { tokenize } from "../highlight";
import { observeShikiLanguageLoads } from "./shikiFullTokenization";

// Call during collection. One act step can join cached tokenization because
// its remaining work runs through microtasks. Cold grammars can require I/O.
export function warmHighlighting(...languages: readonly string[]): void {
  const warmed = new Set(languages);
  const unexpected = new Set<string>();
  let stopObserving: (() => void) | undefined;

  beforeAll(async () => {
    for (const language of warmed) {
      expect(await tokenize("probe", language), language).not.toBeNull();
    }
    stopObserving = observeShikiLanguageLoads((language) => {
      if (!warmed.has(language)) unexpected.add(language);
    });
  });

  function assertWarmed() {
    const missing = [...unexpected];
    unexpected.clear();
    if (missing.length > 0) {
      throw new Error(
        `Shiki highlight warmup: add ${missing.join(", ")} to warmHighlighting()`,
      );
    }
  }

  afterEach(assertWarmed);
  afterAll(() => {
    stopObserving?.();
    assertWarmed();
  });
}
