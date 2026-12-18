import { liveBoundaryPatches } from "../lib/history-wire";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  endSession,
  killSession,
  responseTimeout,
  assistantText,
} from "./fixtures";

async function activeHistory(page: import("@playwright/test").Page) {
  return page
    .locator("[style*='display: contents'] .message-wrapper")
    .evaluateAll((wrappers) =>
      wrappers
        .filter((wrapper) =>
          wrapper.querySelector(".message:not(.meta-message)"),
        )
        .map((wrapper) => (wrapper.textContent ?? "").trimEnd())
        .filter((text) => text.length > 0),
    );
}

test("tool result with Bash output renders correctly", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, "Please run command echo tool-result-test");

  const toolName =
    agentType === "codex"
      ? "commandExecution"
      : agentType === "pi"
        ? "bash"
        : agentType === "agy"
          ? "run_command"
          : agentType === "opencode"
            ? "shell"
            : "Bash";
  await expect(page.locator(".tool-name", { hasText: toolName })).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await expect(
    page.locator(".tool-result", { hasText: "tool-result-test" }),
  ).toBeVisible({ timeout: responseTimeout(agentType) });

  // Tool subtitle only present for Claude (description field)
  if (agentType === "claude") {
    await expect(
      page.locator(".tool-subtitle", { hasText: "Running command" }),
    ).toBeVisible();

    const tool = page.locator(".tool-call").filter({
      has: page.locator(".tool-name", { hasText: toolName }),
    });
    const output = tool.locator("pre.tool-result", {
      hasText: /^tool-result-test$/,
    });
    const command = tool.locator("pre.write-content", {
      hasText: /echo\s+tool-result-test/,
    });
    await expect(output).toBeVisible({ timeout: responseTimeout(agentType) });
    await expect(command).toBeVisible();

    const commandFontFamily = await command.evaluate((pre) => {
      const style = getComputedStyle(pre);
      const themeFont = document.createElement("span").style;
      themeFont.fontFamily = style.getPropertyValue("--font-mono");
      return { actual: style.fontFamily, theme: themeFont.fontFamily };
    });
    const { fontFamily, narrowWidth, wideWidth } = await output.evaluate(
      async (pre) => {
        await document.fonts.ready;
        const { fontFamily, fontSize, fontStyle, fontWeight } =
          getComputedStyle(pre);
        const context = document.createElement("canvas").getContext("2d")!;
        context.font = `${fontStyle} ${fontWeight} ${fontSize} ${fontFamily}`;
        return {
          fontFamily,
          narrowWidth: context.measureText("iiii").width,
          wideWidth: context.measureText("MMMM").width,
        };
      },
    );
    expect(commandFontFamily.actual).toBe(commandFontFamily.theme);
    expect(fontFamily).toBe(commandFontFamily.actual);
    expect(narrowWidth).toBeCloseTo(wideWidth);
  }
});

// Pi and agy do not support conversation forks.
// OpenCode does not support conversation forks.
test(
  "fork stays focused on forked session",
  { tag: ["@no-pi", "@no-agy", "@no-opencode"] },
  async ({ page, agentType }) => {
    const nativeFork = agentType === "codex" || agentType === "copilot";
    const forkMechanism =
      agentType === "codex"
        ? "codex_native"
        : agentType === "copilot"
          ? "copilot_native"
          : "jsonl";
    const frames: any[] = [];
    let postReloadFrameStart = 0;
    page.on("websocket", (ws) => {
      ws.on("framereceived", (event) => {
        try {
          frames.push(JSON.parse(event.payload.toString()));
        } catch {}
      });
    });
    await enterSession(page);
    await sendMessage(page, 'Please reply with "fork-bootstrap"');

    await expect(assistantText(page, "fork-bootstrap")).toBeVisible({
      timeout: responseTimeout(agentType),
    });

    const parentTid = await page
      .locator(".sidebar-item.active[data-tid]")
      .getAttribute("data-tid");
    expect(parentTid).toBeTruthy();

    const waitForSuccessfulTurns = (count: number) =>
      expect
        .poll(
          () =>
            frames.filter(
              (frame) =>
                frame.tid === Number(parentTid) &&
                frame.event?.type === "turn/result" &&
                frame.event.subtype === "success",
            ).length,
        )
        .toBe(count);

    await waitForSuccessfulTurns(1);
    const targetPrompt = 'Please reply with "fork-source"';
    await sendMessage(page, targetPrompt);

    await expect(assistantText(page, "fork-source")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await waitForSuccessfulTurns(2);
    await sendMessage(page, 'Please reply with "fork-tail"');
    await waitForSuccessfulTurns(3);
    await expect(assistantText(page, "fork-tail")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    // End can trigger a Codex replay before the explicit reload below.
    const preStopFrameEnd = frames.length;
    if (nativeFork) {
      // Let the driver finish writing its history before reloading.
      await endSession(page);
      postReloadFrameStart = frames.length;
      await page.reload();
      await expect(assistantText(page, "fork-source")).toBeVisible({
        timeout: responseTimeout(agentType),
      });
    }

    const metaUserMsg = page.locator(".message-wrapper").filter({
      has: page.locator(".message.user-message.meta-message", {
        hasText: "fork-source",
      }),
    });
    await expect(metaUserMsg).toHaveCount(0);

    if (agentType === "claude") {
      await expect(async () => {
        const completedTurns = liveBoundaryPatches(frames).filter(
          ({ patch }) => patch.event.boundary?.kind === "agent_turn",
        );
        expect(completedTurns).toHaveLength(3);
      }).toPass();
    }

    const parentHistory = await activeHistory(page);

    const userMsg = page.locator(".message-wrapper").filter({
      has: page.locator(
        ".message.user-message:not(.meta-message):not(.system-user-message):not(.pending)",
        { hasText: "fork-source" },
      ),
    });
    await expect(userMsg).toHaveCount(1);
    await expect(async () => {
      // Codex names a turn when it accepts the message that starts it, so the
      // live message arrives with its boundary; the other agents' is read from
      // their history file afterwards. (The replay after the reload carries
      // every agent's boundaries.)
      const liveFrames =
        nativeFork ? frames.slice(0, preStopFrameEnd) : frames;
      const targetUsers = liveFrames.filter(
        (frame) =>
          frame?.event?.type === "item/started" &&
          frame?.event?.item_type === "user_message" &&
          !frame?.event?.is_meta &&
          !frame?.event?.is_synthetic &&
          !frame?.event?.pending &&
          (frame?.event?.history_boundary?.kind === "user") ===
            nativeFork &&
          frame?.event?.content?.[0]?.text === targetPrompt,
      );
      expect(targetUsers).toHaveLength(1);
      const target = targetUsers[0];
      const targetReplacements = liveBoundaryPatches(frames).filter(
        ({ patch, target: original }) =>
          original === target && patch.event.boundary?.kind === "user",
      );
      expect(targetReplacements).toHaveLength(nativeFork ? 0 : 1);
      if (nativeFork) {
        const stateIdx = frames.findIndex(
          (frame, i) =>
            i >= postReloadFrameStart && frame?.type === "task_state",
        );
        expect(stateIdx).toBeGreaterThan(postReloadFrameStart);
        expect(typeof frames[stateIdx - 1]?.seq).toBe("number");
        expect(frames[stateIdx + 1]?.type).toBe("task_history_end");
        expect(frames[stateIdx]?.history_operations?.fork?.user).toBe(
          forkMechanism,
        );
      } else {
        expect(
          frames.slice(postReloadFrameStart).some(
            (frame) =>
              frame?.type === "history_operations" &&
              frame?.history_operations?.fork?.user === "jsonl",
          ),
        ).toBe(true);
      }
    }).toPass();
    await userMsg.hover();
    const forkBtn = userMsg.locator(".fork-btn");
    await expect(forkBtn).toBeVisible();

    await forkBtn.click();

    const forkEntry = page.locator(".sidebar-item .sidebar-label", {
      hasText: "(fork)",
    });
    await expect(forkEntry).toBeVisible();

    const forkSidebarItem = page.locator(".sidebar-item.active", {
      hasText: "(fork)",
    });
    await expect(forkSidebarItem).toBeVisible();

    await expect(
      page.locator(".message.user-message:visible", {
        hasText: "fork-bootstrap",
      }),
    ).toBeVisible();
    const forkSource = page.locator(".message.user-message:visible", {
      hasText: "fork-source",
    });
    // Native forks cut before the selected turn and restores its prompt as a draft.
    if (nativeFork) {
      await expect(forkSource).toHaveCount(0);
      await expect(page.locator(".input-textarea:visible")).toHaveValue(
        targetPrompt,
      );
    } else {
      await expect(forkSource).toBeVisible();
    }
    await expect(assistantText(page, "fork-source")).toHaveCount(0);
    await expect(
      page.locator(".message.user-message:visible", { hasText: "fork-tail" }),
    ).toHaveCount(0);
    await expect(assistantText(page, "fork-tail")).toHaveCount(0);

    if (agentType === "claude") {
      await expect(
        page.locator(".btn-banner-resume:visible").first(),
      ).toBeVisible();
    }

    const parentItem = page.locator(`.sidebar-item[data-tid="${parentTid}"]`);
    await parentItem.click();
    await expect(assistantText(page, "fork-tail")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    expect(await activeHistory(page)).toEqual(parentHistory);

    if (agentType === "claude") {
      await endSession(page);
      await page.reload();
      await expect(assistantText(page, "fork-tail")).toBeVisible({
        timeout: responseTimeout(agentType),
      });
      const repeatSource = page.locator(
        "[style*='display: contents'] .message-wrapper",
        {
          has: page.locator(
            ".message.user-message:not(.meta-message):not(.system-user-message):not(.pending)",
            { hasText: "fork-source" },
          ),
        },
      );
      await expect(repeatSource).toHaveCount(1);
      await repeatSource.hover();
      const repeatFork = repeatSource.locator(".fork-btn");
      await expect(repeatFork).toBeVisible();
      await repeatFork.click();
      await expect(forkSidebarItem).toBeVisible();
      await expect(
        page.locator(".message.user-message:visible", {
          hasText: "fork-source",
        }),
      ).toBeVisible();
      await expect(assistantText(page, "fork-source")).toHaveCount(0);
      await expect(assistantText(page, "fork-tail")).toHaveCount(0);
    }
  },
);

test("assistant messages do not render literal undefined", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, 'reply with "hello"');
  await expect(assistantText(page, "hello")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  // Ensure no text block renders literal "undefined"
  const undefinedBlocks = page.locator(".text-content", {
    hasText: /^undefined$/,
  });
  await expect(undefinedBlocks).toHaveCount(0);
});
