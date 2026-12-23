import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Locator } from "@playwright/test";
import {
  assistantText,
  enterSession,
  expect,
  sendMessage,
  test,
} from "./fixtures";

const password = "media-test-password";
const passwordTest = test.extend({ auth: { mode: "password", password } });

const sampleRate = 8000;
const seconds = 5;

/** A mono 16-bit PCM tone, which every test browser can decode. */
function toneWav(): Buffer {
  const dataLength = sampleRate * seconds * 2;
  const wav = Buffer.alloc(44 + dataLength);
  wav.write("RIFF", 0);
  wav.writeUInt32LE(36 + dataLength, 4);
  wav.write("WAVEfmt ", 8);
  wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20);
  wav.writeUInt16LE(1, 22);
  wav.writeUInt32LE(sampleRate, 24);
  wav.writeUInt32LE(sampleRate * 2, 28);
  wav.writeUInt16LE(2, 32);
  wav.writeUInt16LE(16, 34);
  wav.write("data", 36);
  wav.writeUInt32LE(dataLength, 40);
  for (let i = 0; i < sampleRate * seconds; i++)
    wav.writeInt16LE(
      Math.round(8000 * Math.sin((2 * Math.PI * 440 * i) / sampleRate)),
      44 + 2 * i,
    );
  return wav;
}

function expectDuration(player: Locator) {
  return expect
    .poll(() =>
      player.evaluate((element) => (element as HTMLMediaElement).duration),
    )
    .toBe(seconds);
}

async function expectPlayback(player: Locator) {
  await player.evaluate((element) => (element as HTMLMediaElement).play());
  await expect
    .poll(() =>
      player.evaluate((element) => (element as HTMLMediaElement).currentTime),
    )
    .toBeGreaterThan(0);
}

passwordTest(
  "A signed-in user plays a local audio file inline and in a new tab",
  async ({ page, context, backend }) => {
    const path = join(backend.wsDir, "tone.wav");
    writeFileSync(path, toneWav());

    await page.goto("/_/auth/login");
    await page.getByLabel("Password").fill(password);
    await page.getByRole("button", { name: "Log in" }).click();
    await expect(page).toHaveURL(backend.baseURL + "/");

    await enterSession(page);
    await sendMessage(page, `reply with "![tone](${path})"`);
    const reply = assistantText(page, "tone");
    const panel = reply.locator(".local-file-expansion");
    await panel.scrollIntoViewIfNeeded();
    await expectDuration(panel.locator("audio"));
    await expectPlayback(panel.locator("audio"));

    const [tab] = await Promise.all([
      context.waitForEvent("page"),
      reply
        .getByRole("link", { name: "tone", exact: true })
        .click({ button: "middle" }),
    ]);
    // Chromium shows top-level audio in a video element.
    const player = tab.locator("video, audio");
    await expectDuration(player);
    await expectPlayback(player);
  },
);

test("Clicking Download on a binary file saves it and stays on the task", async ({
  page,
  backend,
}) => {
  const path = join(backend.wsDir, "data.bin");
  const data = Buffer.from([0xff, 0xfe, 0x00, 0x01]);
  writeFileSync(path, data);

  await enterSession(page);
  await sendMessage(page, `reply with "![data](${path})"`);
  const panel = assistantText(page, "data").locator(".local-file-expansion");
  await panel.scrollIntoViewIfNeeded();
  const link = panel.getByRole("link", { name: "Download", exact: true });
  await expect(link).toBeVisible();
  const taskUrl = page.url();

  const downloading = page.waitForEvent("download");
  await link.click();
  // The router would have changed the URL while handling the click.
  expect(page.url()).toBe(taskUrl);
  const download = await downloading;
  expect(download.suggestedFilename()).toBe("data.bin");
  expect(readFileSync(await download.path())).toEqual(data);
});
