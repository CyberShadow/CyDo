import { copyFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  currentTaskTid,
  enterSession,
  expect,
  sendMessage,
  taskDetailsToggle,
  test as base,
} from "./fixtures";

import type { Page } from "@playwright/test";

type Configuration = "stock" | "long" | "pathological";
const longMcpName =
  "analytics-reporting-production-us-east-services-observability-and-data-warehouse";
const longAlias = "claude-sonnet-4-5-20250929";
const pathologicalTitle =
  "Review the proposal for the next quarterly planning meeting and the associated implementation status";
const pathologicalAlias = "claude-sonnet-" + "model-".repeat(12) + "20250929";
const boundaryWidths = [390, 768, 769, 800, 1024, 1077, 1200, 1440];
const widths = [
  ...new Set([
    ...Array.from({ length: 263 }, (_, index) => 390 + index * 4),
    ...boundaryWidths,
  ]),
].sort((a, b) => a - b);

function configuredTest(modelAlias?: string) {
  return base.extend({
    cydoConfig: async ({ agentType }, use) => {
      const prefix = agentType === "opencode" ? "anthropic/" : "";
      const aliases =
        modelAlias === undefined
          ? ""
          : `    model_aliases:
      large: ${prefix}${modelAlias}
      medium: ${prefix}${modelAlias}
      small: ${prefix}${modelAlias}
`;
      await use(`default_agent: ${agentType}
agents:
  ${agentType}:
    driver: ${agentType}
${aliases}    sandbox:
      allow_privileged_task_overrides: true
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`);
    },
  });
}

function sweep(config: Configuration) {
  return async ({ page, agentType }: { page: Page; agentType: string }) => {
    const layoutMcp = config === "stock" && agentType === "claude";
    if (layoutMcp) {
      const repo = "/tmp/cydo-test-workspace";
      const script = join(repo, "third-party-mcp-fixture.mjs");
      copyFileSync("third-party-mcp-fixture.mjs", script);
      writeFileSync(
        join(repo, ".mcp.json"),
        JSON.stringify({
          mcpServers: {
            [longMcpName]: { command: process.execPath, args: [script] },
          },
        }),
      );
      writeFileSync(
        join(repo, ".claude/settings.local.json"),
        JSON.stringify({ enableAllProjectMcpServers: true }),
      );
    }
    await page.setViewportSize({ width: 1440, height: 900 });
    await enterSession(page);
    await page.locator("button.task-type-row", { hasText: "blank" }).click();
    await taskDetailsToggle(page).click();
    await page.evaluate(() => document.fonts.ready.then(() => undefined));
    const form = page.getByRole("group", {
      name: "Task settings",
      exact: true,
    });
    const model = form.getByRole("combobox", { name: "Model", exact: true });
    const effort = form.locator('input[id$="-effort"]');
    const title = form.getByRole("textbox", { name: "Title", exact: true });
    const failures = [];
    const allowedClipping = [];

    const states = ["inherited", "custom", "overridden"];
    if (config === "stock")
      states.push("creator draft", "existing", "existing edit");
    let samples = 0;
    const panel = page.getByRole("region", {
      name: "Task details",
      exact: true,
    });
    const toggle = taskDetailsToggle(page);
    for (const state of states) {
      await page.setViewportSize({ width: 1440, height: 900 });
      if (state === "creator draft") {
        await enterSession(page);
        await sendMessage(
          page,
          "call create task Layout probe|reply with layout-probe-ready",
        );
        await page.getByTestId("cydo-create-task-open").click();
        await toggle.click();
        await expect(panel.getByTestId("banner-created-by")).toBeVisible();
        await expect(
          panel.getByRole("checkbox", { name: "Native subagents" }),
        ).toBeDisabled();
        await expect(
          panel.getByText("Disabled by the current configuration"),
        ).toBeVisible();
      }
      if (state === "existing") {
        await toggle.click();
        await page.locator(".btn-send:visible").click();
        await expect(page.getByTestId("assistant-text").last()).toContainText(
          "layout-probe-ready",
        );
        await toggle.click();
        await expect(panel.getByTestId("banner-created-by")).toBeVisible();
        await expect(panel.getByText("Session", { exact: true })).toBeVisible();
        await expect(
          panel
            .getByRole("group", { name: "Task settings", exact: true })
            .getByRole("combobox", { name: "Model", exact: true }),
        ).toBeVisible();
      }
      if (state === "existing edit") {
        await panel.getByText("Session", { exact: true }).click();
        if (layoutMcp) {
          const row = panel
            .getByRole("listitem")
            .filter({ hasText: longMcpName });
          await expect(
            row.getByText("Connected", { exact: true }),
          ).toBeVisible();
          await expect(row.getByRole("button")).toHaveCount(2);
          for (const width of [320, 390]) {
            await page.setViewportSize({ width, height: 844 });
            const geometry = await row.evaluate((element) => {
              const port = element.closest(".task-panel-body")!;
              const { left, right } = port.getBoundingClientRect();
              const state = document.createRange();
              state.selectNodeContents(
                element.querySelector(".mcp-server-state > span")!,
              );
              return {
                overflow: port.scrollWidth - port.clientWidth,
                statusLines: state.getClientRects().length,
                visibleActions: [...element.querySelectorAll("button")].filter(
                  (button) => {
                    const bounds = button.getBoundingClientRect();
                    return bounds.left >= left && bounds.right <= right;
                  },
                ).length,
              };
            });
            expect(geometry, `MCP row at ${width}px`).toEqual({
              overflow: 0,
              statusLines: 1,
              visibleActions: 2,
            });
          }
          await page.setViewportSize({ width: 1440, height: 900 });
          const desktop = await row.evaluate((element) => {
            const name =
              element.querySelector<HTMLElement>(".mcp-server-name")!;
            const text = document.createRange();
            text.selectNodeContents(name);
            const natural = name.cloneNode(true) as HTMLElement;
            natural.style.position = "absolute";
            natural.style.inlineSize = "max-content";
            natural.style.whiteSpace = "nowrap";
            element.append(natural);
            const naturalWidth = natural.getBoundingClientRect().width;
            natural.remove();

            const nameStart = name.getBoundingClientRect().left;
            const gap = parseFloat(
              getComputedStyle(element.parentElement!).columnGap,
            );
            const state = element
              .querySelector(".mcp-server-state")!
              .getBoundingClientRect();
            const reconnect = element
              .querySelector(".mcp-server-reconnect")!
              .getBoundingClientRect();
            const toggle = element
              .querySelector(".mcp-server-toggle")!
              .getBoundingClientRect();
            const reconnectStart =
              nameStart + naturalWidth + state.width + 2 * gap;
            return {
              nameLines: text.getClientRects().length,
              reconnectShift: Math.round(reconnect.left - reconnectStart),
              toggleShift: Math.round(
                toggle.left - (reconnectStart + reconnect.width + gap),
              ),
            };
          });
          expect(desktop, "MCP row with space for its natural width").toEqual({
            nameLines: 1,
            reconnectShift: 0,
            toggleShift: 0,
          });
        }

        await expect(
          panel.getByText("Session ID", { exact: true }),
        ).toBeVisible();
        await panel
          .getByRole("button", { name: "Edit title", exact: true })
          .click();
      }
      if (state === "custom") {
        await model.selectOption("custom");
        const custom = form.getByRole("textbox", { name: "Custom model" });
        const modelName =
          config === "pathological"
            ? pathologicalAlias
            : "claude-haiku-4-5-20251001";
        const customValue =
          agentType === "opencode" ? `anthropic/${modelName}` : modelName;
        await custom.fill(customValue);
        await custom.blur();
        await expect(model).toHaveAttribute("title", customValue);
      }
      if (state === "overridden") {
        await title.fill(
          config === "pathological" ? pathologicalTitle : "Layout probe title",
        );
        await effort.fill("high");
        await effort.blur();
        await form
          .getByRole("combobox", { name: "Unsandboxed commands" })
          .selectOption("yes");
        for (const box of await form.getByRole("checkbox").all()) {
          await box.setChecked(!(await box.isChecked()));
        }
        await expect(form.locator(".task-settings-modified")).toHaveCount(10);
        await form
          .getByRole("button", { name: "Edit template", exact: true })
          .click();
        await form
          .getByRole("textbox", { name: "Prompt template" })
          .fill("Layout probe template");
        await expect(
          form.getByRole("button", { name: "Reset template", exact: true }),
        ).toBeVisible();
      }

      if (state === "inherited") await expect(model).toBeEnabled();

      const stateWidths = [
        "creator draft",
        "existing",
        "existing edit",
      ].includes(state)
        ? boundaryWidths
        : widths;
      for (const width of stateWidths) {
        samples++;
        await page.setViewportSize({
          width,
          height: width <= 768 ? 844 : 900,
        });
        const result = await panel.evaluate((panel, state) => {
          const rect = (node: Element) => node.getBoundingClientRect();
          const center = (node: Element) =>
            rect(node).top + rect(node).height / 2;
          const visibleInPanel = (node: Element) =>
            node.getClientRects().length > 0 &&
            (node.matches("summary") || !node.closest("details:not([open])"));
          const rows = [
            ...panel.querySelectorAll(
              ".task-panel-row, section div:has(> [data-testid='banner-created-by']), .task-settings-prompt div:has(> .task-settings-actions)",
            ),
          ].filter(visibleInPanel);
          const renderedStacked =
            getComputedStyle(rows[0]).gridTemplateColumns.split(" ").length ===
            1;
          const panelWidth = parseFloat(getComputedStyle(panel).width);
          const rem = parseFloat(
            getComputedStyle(document.documentElement).fontSize,
          );
          const stacked = panelWidth < 48 * rem;
          const labelAxis = rect(rows[0].firstElementChild!).left;
          const controlAxis = rect(rows[0].children[1]).left;
          const axis = rows.flatMap((row) => {
            const label = row.firstElementChild!;
            const control = row.classList.contains("task-settings-check")
              ? row.querySelector("input")!
              : row.children[1];
            const checkboxFirst =
              stacked && row.classList.contains("task-settings-check");
            // The stacked permission pair starts on the shared axis, with its label inset.
            const labelOffset = checkboxFirst
              ? rect(control).width +
                parseFloat(getComputedStyle(row).columnGap)
              : 0;
            const coordinates = [
              rect(label).left - labelAxis - labelOffset,
              rect(control).left - controlAxis,
            ];
            return coordinates.some((delta) => Math.abs(delta) > 0.5)
              ? [{ label: label.textContent, coordinates }]
              : [];
          });
          if (stacked && Math.abs(labelAxis - controlAxis) > 0.5) {
            axis.push({
              label: "stacked axes",
              coordinates: [labelAxis, controlAxis],
            });
          }

          const canvas = document.createElement("canvas").getContext("2d")!;
          const controls = [
            ...panel.querySelectorAll<HTMLInputElement | HTMLSelectElement>(
              "select, input.text-input",
            ),
          ].flatMap((node) => {
            const input = node instanceof HTMLInputElement;
            const style = getComputedStyle(node);
            const font =
              input && !node.value
                ? getComputedStyle(node, "::placeholder")
                : style;
            const text = input
              ? node.value || node.placeholder
              : node.selectedOptions[0].text;
            canvas.font = font.font;
            const indicator = input ? (node.list ? 20 : 0) : 20;
            const available =
              node.clientWidth -
              parseFloat(style.paddingLeft) -
              parseFloat(style.paddingRight) -
              indicator;
            const ink = canvas.measureText(text).width;
            return {
              id: node.id || node.getAttribute("aria-label") || "",
              ink,
              available,
              text,
              ellipsis: style.textOverflow === "ellipsis",
              fullTitle: node.title.includes(text),
            };
          });

          const labels = [
            ...panel.querySelectorAll(
              ".task-settings-label,.task-settings-choice",
            ),
          ].flatMap((group) => {
            const text =
              group.querySelector("label > span") ??
              group.querySelector("label");
            const marker = group.querySelector(".task-settings-modified");
            if (!text || !marker) return [];
            // A Range measures the marker's text line independently of its button.
            const range = document.createRange();
            range.selectNode(marker.firstChild!);
            const bounds = range.getBoundingClientRect();
            const centers = [
              center(text),
              bounds.top + bounds.height / 2,
              center(marker.querySelector("button")!),
            ];
            const delta = Math.max(...centers) - Math.min(...centers);
            return delta > 1 ? [{ label: text.textContent, delta }] : [];
          });
          const pairing = [
            ...panel.querySelectorAll<HTMLInputElement>(
              ".task-settings-choice input, .task-settings-check input",
            ),
          ].flatMap((input) => {
            if (!stacked && !input.closest(".task-settings-choice")) return [];
            const label =
              input.labels![0].querySelector("span") ?? input.labels![0];
            const gap = rect(label).left - rect(input).right;
            const delta = Math.abs(center(label) - center(input));
            return gap < 0 || gap > 12 || delta > 1
              ? [{ label: label.textContent, gap, delta }]
              : [];
          });
          const isolation = panel.querySelector(".task-settings-isolation-row");
          const isolationLayout =
            !isolation ||
            (() => {
              const label = isolation.firstElementChild!;
              const choices = isolation.querySelector(
                ".task-settings-choices",
              )!;
              const firstChoice = choices.querySelector("label > span")!;
              return (
                Math.abs(rect(choices).left - controlAxis) <= 0.5 &&
                (stacked
                  ? rect(firstChoice).top >= rect(label).bottom
                  : Math.abs(center(firstChoice) - center(label)) <= 1)
              );
            })();
          const detachedReasons = stacked
            ? [
                ...panel.querySelectorAll<HTMLInputElement>(
                  ".task-settings-check input",
                ),
              ].flatMap((checkbox) => {
                const row = checkbox.closest(".task-settings-check")!;
                const label = checkbox.labels![0].textContent;
                const ids =
                  checkbox.getAttribute("aria-describedby")?.split(/\s+/) ?? [];
                if (!ids.length) {
                  return checkbox.disabled ||
                    (state === "creator draft" &&
                      checkbox.id.endsWith("-allow_native_subagents"))
                    ? [label]
                    : [];
                }
                const nextRow = rows[rows.indexOf(row) + 1];
                return ids.flatMap((id) => {
                  const note = document.getElementById(id);
                  if (!note?.getClientRects().length) return [label];
                  if (id.endsWith("-settings-lock")) return [];
                  if (id.endsWith("-permissions-lock")) {
                    const section = checkbox.closest("section");
                    return checkbox.disabled &&
                      section === note.closest("section") &&
                      !section!.querySelector(
                        ":is(button, input, select, textarea):enabled",
                      )
                      ? []
                      : [label];
                  }
                  const ownGap = Math.abs(
                    rect(note).top - rect(checkbox).bottom,
                  );
                  const nextGap = Math.abs(
                    rect(nextRow).top - rect(note).bottom,
                  );
                  return ownGap >= nextGap ? [label] : [];
                });
              })
            : [];
          const firstLineOffsets = stacked
            ? []
            : rows.flatMap((row) => {
                const label = row.firstElementChild!;
                const control = row.children[1];
                const firstLine = control.matches("dd")
                  ? (control.firstElementChild ?? control)
                  : control.matches(
                        ".task-panel-title-control, .task-settings-actions",
                      )
                    ? control.firstElementChild!
                    : (control.querySelector(
                        ".task-settings-choice label > span",
                      ) ?? control);
                const text = document.createRange();
                const isTextOnly =
                  !firstLine.children.length && firstLine.textContent?.trim();
                if (isTextOnly) text.selectNodeContents(firstLine);
                const line =
                  (isTextOnly && text.getClientRects()[0]) || rect(firstLine);
                const delta = Math.abs(
                  center(label) - (line.top + line.height / 2),
                );
                return delta > 1 ? [{ label: label.textContent, delta }] : [];
              });
          const body = panel.querySelector(".task-settings-prompt-body");
          const promptBodySpans =
            !body ||
            (Math.abs(rect(body).left - labelAxis) <= 0.5 &&
              Math.abs(rect(body).right - rect(rows[0]).right) <= 0.5);
          const contentBounds = (row: Element) => {
            if (row.matches("summary")) {
              const text = document.createRange();
              text.selectNodeContents(row);
              return text.getBoundingClientRect();
            }
            const content = [...row.children]
              .flatMap((child) =>
                getComputedStyle(child).display === "contents"
                  ? [...child.children]
                  : [child],
              )
              .filter((child) => child.getClientRects().length > 0)
              .map(rect);
            return {
              top: Math.min(...content.map(({ top }) => top)),
              bottom: Math.max(...content.map(({ bottom }) => bottom)),
            };
          };
          const rowGaps = rows.flatMap((row) => {
            const next = row.nextElementSibling;
            if (!next || !rows.includes(next)) return [];
            const gap = contentBounds(next).top - contentBounds(row).bottom;
            const expected = parseFloat(
              getComputedStyle(row.parentElement!).rowGap,
            );
            return Math.abs(gap - expected) > 1
              ? [{ label: row.firstElementChild!.textContent, gap, expected }]
              : [];
          });
          const infoSection = panel.querySelector(".task-panel-info");
          const infoRows = infoSection
            ? [
                ...infoSection.parentElement!.querySelectorAll(
                  ".task-panel-info > .task-panel-row, :scope > details > summary",
                ),
              ].filter(visibleInPanel)
            : [];
          if (infoSection) {
            const expected = parseFloat(getComputedStyle(infoSection).rowGap);
            for (const [index, row] of infoRows.entries()) {
              const next = infoRows[index + 1];
              if (
                !next ||
                (row.parentElement === next.parentElement &&
                  row.nextElementSibling === next)
              )
                continue;
              const gap = contentBounds(next).top - contentBounds(row).bottom;
              if (Math.abs(gap - expected) > 1) {
                rowGaps.push({ label: row.textContent, gap, expected });
              }
            }
          }
          const headings = [...panel.querySelectorAll("h3")];
          const headingTexts = headings.map((heading) => heading.textContent);
          const infoLabels = [...panel.querySelectorAll(".task-panel-info dt")]
            .filter(visibleInPanel)
            .map((label) => label.textContent);
          const uniqueHeadings =
            !headingTexts.includes("Task") &&
            new Set(headingTexts).size === headingTexts.length &&
            headings.every((heading) => {
              const label = heading.nextElementSibling?.firstElementChild;
              return (
                heading.textContent !==
                (label?.firstElementChild ?? label)?.textContent
              );
            });
          const uniqueInfo = new Set(infoLabels).size === infoLabels.length;
          const scrollport = panel.querySelector(".task-panel-body")!;
          return {
            axis,
            mode: { panelWidth, stacked, renderedStacked },
            isolationLayout,
            promptBodySpans,
            rowGaps,
            firstLineOffsets,
            uniqueHeadings,
            uniqueInfo,
            detachedReasons,
            fit: controls.filter(({ ink, available }) => ink > available),
            labels,
            pairing,
            overflow: {
              panel: panel.scrollWidth - panel.clientWidth,
              body: scrollport.scrollWidth - scrollport.clientWidth,
            },
          };
        }, state);
        const fit = result.fit.filter((entry) => {
          // OpenCode's required provider prefix can make the long model alias clip.
          const openCodeAlias =
            agentType === "opencode" &&
            config === "long" &&
            entry.id.endsWith("-model_class") &&
            entry.text.includes(`anthropic/${longAlias}`);
          return (
            (config !== "pathological" && !openCodeAlias) ||
            !entry.ellipsis ||
            !entry.fullTitle
          );
        });
        if (fit.length !== result.fit.length)
          allowedClipping.push({ state, width, fit: result.fit });
        if (
          result.mode.stacked !== result.mode.renderedStacked ||
          result.axis.length ||
          !result.isolationLayout ||
          !result.promptBodySpans ||
          result.rowGaps.length ||
          result.firstLineOffsets.length ||
          !result.uniqueHeadings ||
          !result.uniqueInfo ||
          result.detachedReasons.length ||
          fit.length ||
          result.labels.length ||
          result.pairing.length ||
          result.overflow.panel > 0 ||
          result.overflow.body > 0
        ) {
          failures.push({ state, width, ...result, fit });
        }
      }
    }

    const counts = {
      mode: failures.filter(({ mode }) => mode.stacked !== mode.renderedStacked)
        .length,
      axis: failures.filter(({ axis }) => axis.length).length,
      isolation: failures.filter(({ isolationLayout }) => !isolationLayout)
        .length,
      rowGaps: failures.filter(({ rowGaps }) => rowGaps.length).length,
      firstLine: failures.filter(
        ({ firstLineOffsets }) => firstLineOffsets.length,
      ).length,
      headings: failures.filter(({ uniqueHeadings }) => !uniqueHeadings).length,
      info: failures.filter(({ uniqueInfo }) => !uniqueInfo).length,
      detachedReasons: failures.filter(
        ({ detachedReasons }) => detachedReasons.length,
      ).length,
      fit: failures.filter(({ fit }) => fit.length).length,
      labels: failures.filter(({ labels }) => labels.length).length,
      pairing: failures.filter(({ pairing }) => pairing.length).length,
      overflow: failures.filter(
        ({ overflow }) => overflow.panel > 0 || overflow.body > 0,
      ).length,
    };
    console.log(
      JSON.stringify({
        config,
        samples,
        failureCount: failures.length,
        counts,
        allowedClipping: allowedClipping.length,
      }),
    );
    if (failures.length > 0) console.log(JSON.stringify({ config, failures }));
    expect(failures).toEqual([]);
    if (config === "pathological") {
      const clippedAt390 = allowedClipping
        .filter(({ width }) => width === 390)
        .flatMap(({ fit }) => fit.map(({ id }) => id));
      expect(clippedAt390.some((id) => id.endsWith("-model_class"))).toBe(true);
      expect(clippedAt390.some((id) => id.endsWith("-title"))).toBe(true);
      expect(clippedAt390).toContain("Custom model");
    }
  };
}

const claudeOnly = { tag: "@claude-only" };
const agents = { tag: ["@claude-only", "@opencode-only"] };
const stock = configuredTest();
const long = configuredTest(longAlias);
const pathological = configuredTest(pathologicalAlias);

// Both drivers support the creator and draft used by the stock sweep.
stock("sweep task settings with stock model aliases", agents, sweep("stock"));
// Both drivers expose the long Anthropic model aliases in their task settings.
long("sweep task settings with long model aliases", agents, sweep("long"));
// Both drivers expose the pathological aliases used to measure clipping.
pathological(
  "sweep task settings with pathological model aliases",
  agents,
  sweep("pathological"),
);

// Use the same Claude creator and child as the stock sweep.
stock(
  "align the existing child Agent row while task settings load",
  claudeOnly,
  async ({ page }) => {
    const pendingSettings: (() => void)[] = [];
    let heldTask: number | undefined;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        server.onMessage((raw) => {
          const frame = JSON.parse(raw.toString());
          if (frame.type === "task_settings" && frame.tid === heldTask) {
            pendingSettings.push(() => socket.send(raw));
            return;
          }
          socket.send(raw);
        });
      },
    );

    await page.setViewportSize({ width: 1440, height: 900 });
    await enterSession(page);
    await sendMessage(
      page,
      "call create task Layout probe|reply with layout-probe-ready",
    );
    await page.getByTestId("cydo-create-task-open").click();
    heldTask = currentTaskTid(page);
    await page.locator(".btn-send:visible").click();
    await expect(page.getByTestId("assistant-text").last()).toContainText(
      "layout-probe-ready",
    );
    await taskDetailsToggle(page).click();

    const panel = page.getByRole("region", {
      name: "Task details",
      exact: true,
    });
    await expect(panel.getByTestId("banner-created-by")).toBeVisible();
    await expect(panel.getByText("Session", { exact: true })).toBeVisible();
    await expect.poll(() => pendingSettings.length).toBeGreaterThan(0);
    const loading = [];
    for (const [width, height] of [
      [390, 844],
      [1440, 900],
    ]) {
      await page.setViewportSize({ width, height });
      loading.push(
        await panel.evaluate((panel) => {
          const title = panel.querySelector(".task-panel-title")!;
          const form = panel.querySelector(".task-settings-form")!;
          const agent = form.querySelector("label.task-panel-row")!;
          const left = (row: Element, index: number) =>
            row.children[index].getBoundingClientRect().left;
          const panelWidth = parseFloat(getComputedStyle(panel).width);
          const rem = parseFloat(
            getComputedStyle(document.documentElement).fontSize,
          );
          return {
            label: agent.firstElementChild!.textContent,
            coordinates: [
              left(agent, 0) - left(title, 0),
              left(agent, 1) - left(title, 1),
            ],
            borderTopWidth: getComputedStyle(form).borderTopWidth,
            modelCount: panel.querySelectorAll('select[id$="-model_class"]')
              .length,
            panelWidth,
            stacked: panelWidth < 48 * rem,
            renderedStacked:
              getComputedStyle(title).gridTemplateColumns.split(" ").length ===
              1,
          };
        }),
      );
    }

    heldTask = undefined;
    for (const deliver of pendingSettings) deliver();
    await expect(
      panel.getByRole("combobox", { name: "Model", exact: true }),
    ).toBeVisible();

    expect(loading).toEqual([
      {
        label: "Agent",
        coordinates: [0, 0],
        borderTopWidth: "1px",
        modelCount: 0,
        panelWidth: 390,
        stacked: true,
        renderedStacked: true,
      },
      {
        label: "Agent",
        coordinates: [0, 0],
        borderTopWidth: "1px",
        modelCount: 0,
        panelWidth: expect.any(Number),
        stacked: false,
        renderedStacked: false,
      },
    ]);
  },
);
