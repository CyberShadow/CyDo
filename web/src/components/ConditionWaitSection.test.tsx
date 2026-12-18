// @vitest-environment jsdom
import renderToString from "preact-render-to-string";
import { describe, expect, it, vi } from "vitest";
import type { ConditionWaitView } from "../generated/protocol";
import { ConditionWaitSection, ToolCall } from "./ToolCall";

const startedAt = Date.UTC(2026, 0, 1, 12);
const wait: ConditionWaitView = {
  description: "Test marker is ready",
  command: "test -e ready",
  interval_seconds: 30,
  started_at: startedAt,
  deadline_at: startedAt + 120_000,
  last_check_at: startedAt + 30_000,
  next_check_at: startedAt + 60_000,
  checking: false,
  check_count: 1,
  consecutive_errors: 1,
  last_check: {
    outcome: "error",
    finished_at: startedAt + 30_000,
    exit_code: 2,
    output: "probe reported an error",
  },
};

describe("ConditionWaitSection", () => {
  function renderPanel({
    paused = false,
    checking = false,
    waking = false,
    disconnected = false,
  } = {}) {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      <ConditionWaitSection
        wait={{ ...wait, checking }}
        paused={paused}
        waking={waking}
        disconnected={disconnected}
        onCheck={vi.fn()}
      />,
    );
    return root;
  }

  it("shows the description and interval in the header, command and fields in the body, and error output open", () => {
    const panel = renderPanel();
    const header = panel.querySelector(".task-waiting-header")!;
    expect(header.querySelector(".tool-subtitle")?.textContent).toBe(
      wait.description,
    );
    expect(header.querySelector(".tool-subtitle-tag")?.textContent).toBe(
      "every 30s",
    );
    const body = panel.querySelector(".tool-input-formatted")!;
    expect(body.textContent).toContain("next check:");
    expect(body.textContent).toContain("deadline:");
    expect(body.textContent).toContain(wait.command);
    expect(body.querySelectorAll("time")).toHaveLength(3);
    expect(
      body.querySelector('[data-testid="condition-wait-last-check"]')
        ?.textContent,
    ).toMatch(/#1,\s*error/i);
    expect(
      body.querySelector('[data-testid="condition-wait-error"]')?.textContent,
    ).toMatch(/exit(?: code)?\s+2/i);
    const details = panel.querySelector("details");
    expect(details?.open).toBe(true);
    expect(details?.querySelector("summary")?.textContent).toMatch(
      /last output/i,
    );
    expect(details?.querySelector("pre.tool-result")?.textContent).toBe(
      wait.last_check?.output,
    );
  });

  it("keeps unmet probe output in a separate collapsed section and omits it when empty", () => {
    const unmet = document.createElement("div");
    unmet.innerHTML = renderToString(
      <ConditionWaitSection
        wait={{
          ...wait,
          consecutive_errors: 0,
          last_check: {
            outcome: "unmet",
            finished_at: startedAt + 30_000,
            exit_code: 1,
            output: "still waiting",
          },
        }}
        waking={false}
        onCheck={vi.fn()}
      />,
    );
    expect(unmet.querySelector(".tool-input-formatted")?.textContent).toContain(
      wait.command,
    );
    const details = unmet.querySelector("details");
    expect(details?.open).toBe(false);
    expect(details?.querySelector("summary")?.textContent).toMatch(
      /last output/i,
    );
    expect(details?.textContent).not.toContain(wait.command);
    expect(details?.querySelector("pre.tool-result")?.textContent).toBe(
      "still waiting",
    );

    const empty = document.createElement("div");
    empty.innerHTML = renderToString(
      <ConditionWaitSection
        wait={{
          ...wait,
          consecutive_errors: 0,
          last_check: {
            outcome: "unmet",
            finished_at: startedAt + 30_000,
            exit_code: 1,
            output: "",
          },
        }}
        waking={false}
        onCheck={vi.fn()}
      />,
    );
    expect(empty.querySelector("details")).toBeNull();
  });

  it.each([
    {
      props: {},
      reason: null,
      disabled: false,
      title: "Run the condition check now",
      icon: "Waiting for next check",
      spinner: false,
    },
    {
      props: { paused: true },
      reason: "Paused",
      disabled: true,
      title: "Paused",
      icon: "Paused",
      spinner: false,
    },
    {
      props: { checking: true },
      reason: "Checking…",
      disabled: true,
      title: "Checking…",
      icon: "Checking…",
      spinner: true,
    },
    {
      props: { waking: true },
      reason: "Waking…",
      disabled: true,
      title: "Waking…",
      icon: "Waking…",
      spinner: true,
    },
    {
      props: { disconnected: true },
      reason: null,
      disabled: true,
      title: "Disconnected",
      icon: "Waiting for next check",
      spinner: false,
    },
  ])(
    "exposes the wait header, icon, and Check now control for $icon (disabled=$disabled)",
    ({ props, reason, disabled, title, icon, spinner }) => {
      const panel = renderPanel(props);
      const header = panel.querySelector(".task-waiting-header")!;
      expect(header.querySelector(".tool-name")?.textContent).toBe(
        "Waiting until",
      );
      expect(
        header.querySelector(".tool-icon .tool-icon-spinner") !== null,
      ).toBe(spinner);
      const iconTitle = spinner
        ? header.querySelector(".tool-icon svg title")?.textContent
        : header
            .querySelector(".tool-icon .action-icon")
            ?.getAttribute("title");
      expect(iconTitle).toBe(icon);
      const buttons = [...header.querySelectorAll("button")];
      expect(buttons.map((button) => button.textContent.trim())).toEqual([
        "Check now",
      ]);
      expect(buttons.map((button) => button.disabled)).toEqual([disabled]);
      expect(buttons.map((button) => button.title)).toEqual([title]);
      expect(panel.querySelector('[role="status"]')?.textContent ?? null).toBe(
        reason,
      );
    },
  );
});

describe("WaitUntil tool call", () => {
  it.each([
    { interval: 30, timeout: 120, tags: ["every 30s", "timeout 2m"] },
    { interval: 3_600, timeout: 86_400, tags: ["every 1h", "timeout 1d"] },
    {
      interval: undefined,
      timeout: 120,
      tags: ["default interval", "timeout 2m"],
    },
    { interval: 0, timeout: 120, tags: ["default interval", "timeout 2m"] },
    { interval: 30, timeout: 0, tags: ["every 30s"] },
    { interval: 0, timeout: 0, tags: ["default interval"] },
  ])(
    "renders the tags for interval $interval and timeout $timeout",
    ({ interval, timeout, tags }) => {
      const root = document.createElement("div");
      root.innerHTML = renderToString(
        <ToolCall
          name="WaitUntil"
          toolServer="cydo"
          driver="claude"
          toolUseId="wait-1"
          input={{
            description: wait.description,
            command: wait.command,
            ...(interval === undefined ? {} : { interval }),
            timeout,
          }}
          result={undefined}
        />,
      );

      const renderedTags = [...root.querySelectorAll(".tool-subtitle-tag")].map(
        (tag) => tag.textContent,
      );
      expect(renderedTags).toEqual(tags);
    },
  );

  it("renders collapsed by default for input and an armed acknowledgement", () => {
    const root = document.createElement("div");
    root.innerHTML = renderToString(
      <ToolCall
        name="WaitUntil"
        toolServer="cydo"
        driver="claude"
        toolUseId="wait-1"
        input={{
          description: wait.description,
          command: wait.command,
          interval: 30,
        }}
        result={{
          toolUseId: "wait-1",
          content:
            "Waiting until: Test marker is ready. CyDo checks every 30 seconds. " +
            "Yield your turn IMMEDIATELY: do not call any more tools or generate output. " +
            "Your session will end and resume when the condition is met, the wait times out, or a message arrives.",
          toolResult: { status: "armed" },
          isError: false,
        }}
      />,
    );

    expect(
      root.querySelector(".tool-header")?.getAttribute("aria-expanded"),
    ).toBe("false");
    expect(root.querySelector(".tool-input-formatted")).toBeNull();
    expect(root.querySelector(".tool-result-container")).toBeNull();
  });
});
