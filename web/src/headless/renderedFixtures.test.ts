import { afterAll, expect, it } from "vitest";
import { ProbeView } from "./locator";
import { toolResult } from "./renderedTools";
import { closeSnapshots } from "./snapshot";

function fixture(calls: string) {
  return new ProbeView(
    async (label, find) => {
      const result = await find();
      if (result === false || result === undefined)
        throw new Error(`Unsatisfied view assertion: ${String(label)}`);
      return result;
    },
    () => `<main id="pane"><div class="message-list">${calls}</div></main>`,
    "#pane",
  );
}

afterAll(closeSnapshots);

it("reads the direct output of a call with a matching direct header", async () => {
  const view = fixture(`
    <div class="tool-call">
      <div class="tool-header"><span class="tool-name">mcp__cydo__Task</span></div>
      <div class="tool-content">Task input</div>
      <div class="tool-result-section" data-testid="tool-result">Task output</div>
    </div>
  `);

  expect(await toolResult(view, "Task").textContent()).toBe("Task output");
});

it("does not use a nested Ask output as the enclosing Task output", async () => {
  const view = fixture(`
    <div class="tool-call">
      <div class="tool-header"><span class="tool-name">Task</span></div>
      <div class="tool-content">
        <div class="tool-call">
          <div class="tool-header"><span class="tool-name">Ask</span></div>
          <div class="tool-result-section" data-testid="tool-result">Ask output</div>
        </div>
      </div>
    </div>
  `);

  expect(await toolResult(view, "Task").count()).toBe(0);
});

it("does not qualify a parent call by its nested Task header", async () => {
  const view = fixture(`
    <div class="tool-call">
      <div class="tool-header"><span class="tool-name">Ask</span></div>
      <div class="tool-content">
        <div class="tool-header"><span class="tool-name">Task</span></div>
      </div>
      <div class="tool-result-section" data-testid="tool-result">Ask output</div>
    </div>
  `);

  expect(await toolResult(view, "Task").count()).toBe(0);
});
