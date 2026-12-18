import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { markerCommand, waitPrompt, waitUntilOptions } from "../lib/wait-until";
import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

test.use({
  cydoConfig: async ({ agentType }, use) => {
    await use(waitUntilOptions.cydoConfig(agentType));
  },
});

test("Check now wakes the task when the marker exists", async ({
  page,
  agentType,
  backend,
}) => {
  const marker = join(backend.wsDir, "ui-check-now-ready");
  await enterSession(page);
  await sendMessage(page, waitPrompt(markerCommand(marker), 3_600));
  const check = page.getByTestId("condition-wait").getByRole("button", {
    name: "Check now",
    exact: true,
  });
  await expect(check).toBeEnabled({ timeout: responseTimeout(agentType) });
  await expect(check).toHaveAttribute("title", "Run the condition check now");

  writeFileSync(marker, "");
  await check.click();
  await expect(
    assistantText(
      page,
      "woke: The condition you were waiting for is met: Test marker is ready",
    ),
  ).toBeVisible({ timeout: responseTimeout(agentType) });
});

test("open wait details leave room for the transcript and composer", async ({
  page,
  agentType,
}) => {
  const shortViewport = { width: 700, height: 333 };
  await enterSession(page);
  await sendMessage(page, waitPrompt("seq 90; exit 1", 3_600));

  const panel = page.getByTestId("condition-wait");
  const check = panel.getByRole("button", { name: "Check now", exact: true });
  await expect(check).toBeEnabled({ timeout: responseTimeout(agentType) });
  await check.click();
  await expect(panel.getByTestId("condition-wait-last-check")).toContainText(
    "not met",
    { timeout: responseTimeout(agentType) },
  );

  const transcript = page.locator(".session-body");
  const composer = page.locator(".input-box");
  const details = panel.locator("details > .tool-result-container");
  await expect(
    page.locator('.message-list [data-testid="condition-wait"]'),
  ).toBeVisible();
  const settleLayout = () =>
    page.evaluate(async () => {
      await document.fonts.ready;
      await new Promise<void>((resolve) =>
        requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
      );
    });

  await page.setViewportSize(shortViewport);
  await panel.getByText("Last output", { exact: true }).click();
  await expect(details.locator("pre.tool-result")).toContainText(/89\s+90/);
  await composer
    .locator("textarea")
    .fill("First line\nSecond line\nThird line");
  await settleLayout();

  const [transcriptBox, composerBox, panelBox, checkBox] = await Promise.all(
    [transcript, composer, panel, check].map((item) => item.boundingBox()),
  );
  if (!transcriptBox || !composerBox || !panelBox || !checkBox) {
    throw new Error(
      `Missing short viewport geometry: ${JSON.stringify({ transcriptBox, composerBox, panelBox, checkBox })}`,
    );
  }

  expect
    .soft(
      transcriptBox.height,
      `short viewport transcript height: ${JSON.stringify({ transcriptBox, composerBox, panelBox, checkBox })}`,
    )
    .toBeGreaterThanOrEqual(64);
  expect
    .soft(composerBox.y + composerBox.height, "composer bottom")
    .toBeLessThanOrEqual(shortViewport.height);
  expect
    .soft(checkBox.x, "Check now left")
    .toBeGreaterThanOrEqual(Math.max(0, panelBox.x));
  expect.soft(checkBox.y, "Check now top").toBeGreaterThanOrEqual(panelBox.y);
  expect
    .soft(checkBox.x + checkBox.width, "Check now right")
    .toBeLessThanOrEqual(
      Math.min(shortViewport.width, panelBox.x + panelBox.width),
    );
  expect
    .soft(checkBox.y + checkBox.height, "Check now bottom")
    .toBeLessThanOrEqual(panelBox.y + panelBox.height);

  await page.setViewportSize({ width: 1440, height: 900 });
  await settleLayout();
  const wideDetailsBox = await details.boundingBox();
  const wideTranscriptBox = await transcript.boundingBox();
  if (!wideDetailsBox || !wideTranscriptBox) {
    throw new Error(
      `Missing wide viewport geometry: ${JSON.stringify({ wideDetailsBox, wideTranscriptBox })}`,
    );
  }
  expect
    .soft(wideDetailsBox.height, "wide viewport details height")
    .toBeLessThanOrEqual(400);
  expect
    .soft(wideTranscriptBox.height, "wide viewport transcript height")
    .toBeGreaterThanOrEqual(64);
});
