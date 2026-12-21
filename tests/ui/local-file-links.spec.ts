import { serverEndpoints } from "../../web/src/serverEndpoints";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { FrameLocator, Request } from "@playwright/test";
import { taskDirPath } from "../lib/backend";
import {
  assistantText,
  enterSession,
  expect,
  expectNativeIcons,
  sendMessage,
  test,
} from "./fixtures";

const png =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==";

test(
  "Local Markdown links expand inline and open live in the file viewer",
  async ({ page, backend }) => {
    const screenshotPath = join(backend.wsDir, "shot.png");
    const notesPath = join(backend.wsDir, "linked.md");
    writeFileSync(screenshotPath, Buffer.from(png, "base64"));
    writeFileSync(notesPath, "# First heading\n");

    await enterSession(page);
    await sendMessage(
      page,
      `reply with "- ![shot](${screenshotPath})\n- See [notes](linked.md) for details.\n- [\`File\` *label* **bold**](linked.md)\n\nTry <suggestion>Read the notes</suggestion>."`,
    );

    const reply = assistantText(page, "notes");
    const shot = reply.getByRole("listitem").filter({
      has: page.getByRole("button", {
        name: `Collapse ${screenshotPath}`,
        exact: true,
      }),
    });
    const shotPanel = shot.locator(".local-file-expansion");
    await shotPanel.scrollIntoViewIfNeeded();
    const image = shotPanel.locator("img.tool-result-image");
    await expect(image).toHaveAttribute("src", /^data:image\/png;base64,/);
    await expect(image).toHaveJSProperty("naturalWidth", 1);

    const richLabel = reply.getByRole("link", { name: "File label bold" });
    const styleOf = (element: Element) => {
      const style = getComputedStyle(element);
      return { color: style.color, family: style.fontFamily };
    };
    const pathStyle = await shotPanel.locator("figcaption").evaluate(styleOf);
    const labelStyle = await richLabel.evaluate(styleOf);
    expect(labelStyle.family).not.toBe(pathStyle.family);
    const code = richLabel.locator("code");
    await expect(code).toHaveCSS("font-size", "13px");
    await expect(code).toHaveCSS("font-weight", "400");
    await expect(code).toHaveCSS("font-family", pathStyle.family);
    await expect(code).toHaveCSS("color", pathStyle.color);
    for (const tag of ["em", "strong"]) {
      const text = richLabel.locator(tag);
      await expect(text).toHaveCSS("font-size", "13px");
      await expect(text).toHaveCSS("font-family", labelStyle.family);
      await expect(text).toHaveCSS("color", labelStyle.color);
    }

    const notes = reply.getByRole("listitem").filter({
      has: page.getByText("notes", { exact: true }),
    });
    const notesPanel = notes.locator(".local-file-expansion");
    const notesChip = notes.locator(".file-reference-chip");
    const expandNotes = notesChip.getByRole("button", {
      name: `Expand ${notesPath}`,
      exact: true,
    });
    const openNotes = notesChip.getByRole("button", {
      name: `Open ${notesPath} in the file viewer`,
      exact: true,
    });
    await expectNativeIcons(expandNotes);
    await expectNativeIcons(openNotes);
    await expectNativeIcons(notesChip);
    const suggestion = reply.getByRole("button", { name: "Read the notes" });
    await expect(suggestion).toBeVisible();
    await expectNativeIcons(suggestion);

    await expect(expandNotes).toHaveAttribute("aria-expanded", "false");
    await expect(notesPanel).toHaveCount(0);
    const label = notesChip.getByRole("link", { name: "notes", exact: true });
    await label.scrollIntoViewIfNeeded();
    const chipBox = (await notesChip.boundingBox())!;
    const labelBox = (await label.boundingBox())!;
    const midline = labelBox.y + labelBox.height / 2;
    await page.mouse.move(chipBox.x - 5, midline);
    await page.mouse.down();
    await page.mouse.move(labelBox.x + labelBox.width - 1, midline, {
      steps: 12,
    });
    await page.mouse.up();
    expect(await page.evaluate(() => window.getSelection()?.toString())).toContain(
      "note",
    );
    await expect(notesPanel).toHaveCount(0);
    await label.click();
    await notesPanel.scrollIntoViewIfNeeded();
    const firstHeading = { name: "First heading", level: 1, exact: true };
    await expect(notesPanel.getByRole("heading", firstHeading)).toBeVisible();
    const collapseNotes = notesChip.getByRole("button", {
      name: `Collapse ${notesPath}`,
      exact: true,
    });
    await expectNativeIcons(collapseNotes);

    await openNotes.click();
    const viewer = page.locator(".file-viewer");
    await expect(
      viewer.getByRole("button", { name: "Live", exact: true }),
    ).toHaveClass(/\bactive\b/);
    await expect(
      viewer.locator(".content-viewer-body").getByRole("heading", firstHeading),
    ).toBeVisible();

    await expectNativeIcons(
      viewer.getByRole("button", { name: "Close", exact: true }),
    );

    writeFileSync(notesPath, "# Second heading\n");
    await viewer.getByRole("button", { name: "Close", exact: true }).click();
    await notesPanel.locator("figcaption").click();
    await expect(expandNotes).toHaveAttribute("aria-expanded", "false");
    await expect(notesPanel).toHaveCount(0);
    await expandNotes.click();
    await notesPanel.scrollIntoViewIfNeeded();
    await expect(
      notesPanel.getByRole("heading", {
        name: "Second heading",
        level: 1,
        exact: true,
      }),
    ).toBeVisible();
  },
);

const galleryPassword = "gallery-test-password";
const galleryTest = test.extend({
  auth: { mode: "password", password: galleryPassword },
  // Playwright's browserContext.js shim reads navigator.serviceWorker in every
  // frame. The browser denies that property in the opaque preview frame.
  serviceWorkers: "allow",
});

galleryTest(
  "HTML gallery renders relative assets in the inline frame and wrapper tab",
  async ({ page, context, backend }) => {
    const directory = join(backend.wsDir, "gallery");
    mkdirSync(directory);
    const navigationTarget = backend.baseURL + "/api/preview-navigation";
    const externalImage = "http://127.0.0.1:9000/api/preview-receiver";
    const images = Array.from({ length: 16 }, (_, index) => {
      const name = "tile-" + index + ".png";
      writeFileSync(join(directory, name), Buffer.from(png, "base64"));
      return '<img src="' + name + '" alt="">';
    });
    writeFileSync(
      join(directory, "gallery.css"),
      `
        body { margin: 24px; font: 16px system-ui; color: #202428; }
        #tiles {
          display: grid;
          grid-template-columns: repeat(4, minmax(0, 1fr));
          gap: 8px;
          max-width: 720px;
        }
        #tiles img {
          width: 100%;
          height: 68px;
          box-sizing: border-box;
          object-fit: contain;
          padding: 14px;
          background: #e7edf5;
        }
        #tiles img:nth-child(4n + 2) { background: #e1ecdf; }
        #tiles img:nth-child(4n + 3) { background: #f3ebdb; }
        #tiles img:nth-child(4n + 4) { background: #ede4ef; }
      `,
    );
    writeFileSync(
      join(directory, "index.html"),
      `<!doctype html><meta charset="utf-8"><title>Gallery</title>
      <link rel="stylesheet" href="gallery.css">
      <h1>Gallery</h1><div id="tiles">${images.join("")}</div>
      <p><a id="out" href="${navigationTarget}">Outside the preview</a></p>
      <img src="${externalImage}" alt="" hidden>
      <script>document.body.dataset.scriptRan = "yes";</script>`,
    );

    await page.goto("/_/auth/login");
    await page.getByLabel("Password").fill(galleryPassword);
    await page.getByRole("button", { name: "Log in" }).click();
    await expect(page).toHaveURL(backend.baseURL + "/");
    expect(
      (await context.cookies(backend.baseURL)).some(({ name }) =>
        name.startsWith("cydo-session-"),
      ),
    ).toBe(true);

    await enterSession(page);
    await sendMessage(
      page,
      'reply with "[gallery](gallery/index.html) and [gallery files](gallery/)"',
    );
    const reply = assistantText(page, "gallery files");
    const label = reply.getByRole("link", {
      name: "gallery",
      exact: true,
    });
    const contentHostname = "cydo-content.localhost";
    const contentOrigin = `http://${contentHostname}:${backend.port}`;
    const requests: Request[] = [];
    const failedRequests = new Map<Request, string>();
    const responses = new Set<Request>();
    context.on("request", (request) => {
      requests.push(request);
    });
    context.on("requestfailed", (request) => {
      failedRequests.set(request, request.failure()!.errorText);
    });
    context.on("response", (response) => {
      responses.add(response.request());
    });

    async function expectGallery(frame: FrameLocator) {
      const tiles = frame.locator("#tiles img");
      await expect(tiles).toHaveCount(16);
      await expect
        .poll(() =>
          tiles.evaluateAll((elements) =>
            elements.every(
              (element) => (element as HTMLImageElement).naturalWidth > 0,
            ),
          ),
        )
        .toBe(true);
      await expect
        .poll(() =>
          frame
            .locator("#tiles")
            .evaluate(
              (grid) =>
                getComputedStyle(grid).gridTemplateColumns.split(" ").length,
            ),
        )
        .toBe(4);
      await expect(frame.locator("[data-script-ran]")).toHaveCount(0);
    }

    await label.click();
    const galleryPanel = page.locator(".local-file-expansion").filter({
      has: page.getByTitle(join(directory, "index.html"), { exact: true }),
    });
    await expect(galleryPanel).toHaveCount(1);
    await galleryPanel.scrollIntoViewIfNeeded();
    const preview = page
      .frameLocator(".live-file-frame iframe")
      .frameLocator("iframe");
    await expectGallery(preview);
    const inlineFrame = page
      .frames()
      .find((frame) => frame.url().startsWith(contentOrigin + "/"))!;
    const contentUrl = inlineFrame.url();
    await preview.locator("#out").click();
    expect([contentUrl, "chrome-error://chromewebdata/"]).toContain(
      inlineFrame.url(),
    );
    expect(context.pages()).toEqual([page]);

    await reply
      .getByRole("link", { name: "gallery files", exact: true })
      .click();
    const listingPanel = page.locator(".local-file-expansion").filter({
      has: page.getByTitle(directory, { exact: true }),
    });
    await listingPanel.scrollIntoViewIfNeeded();
    const listedFile = listingPanel.getByRole("link", {
      name: "index.html",
      exact: true,
    });
    const previewHref = (await label.getAttribute("href"))!;
    expect(previewHref).toMatch(/^\/_\/preview\?tid=\d+&path=/);
    await expect(listedFile).toHaveAttribute("href", previewHref);

    const [tab] = await Promise.all([
      context.waitForEvent("page"),
      listedFile.click({ modifiers: ["ControlOrMeta"] }),
    ]);
    await expect(tab).toHaveURL(new URL(previewHref, backend.baseURL).href);
    await expectGallery(tab.frameLocator("iframe"));
    const tabFrame = tab
      .frames()
      .find((frame) => frame.url().startsWith(contentOrigin + "/"))!;

    const [download] = await Promise.all([
      tab.waitForEvent("download"),
      expect(tab.goto(contentUrl)).rejects.toThrow(/Download is starting/),
    ]);
    expect(await download.failure()).toBeNull();

    const contentRequests = [];
    for (const request of requests) {
      const url = new URL(request.url());
      if (url.hostname === contentHostname) {
        contentRequests.push(request);
        continue;
      }
      if (url.protocol !== "http:" && url.protocol !== "https:") continue;

      let fromPreview = [navigationTarget, externalImage].includes(
        request.url(),
      );
      if (!fromPreview) {
        try {
          fromPreview = [inlineFrame, tabFrame].includes(request.frame());
        } catch {
          // A new top-level navigation can start before Playwright has its frame.
          continue;
        }
      }
      if (fromPreview) {
        await expect.poll(() => failedRequests.get(request)).toMatch(/\S/);
        expect(responses.has(request)).toBe(false);
      }
    }
    expect(contentRequests.length).toBeGreaterThanOrEqual(18);
    expect(
      (
        await Promise.all(
          contentRequests.map((request) => request.headerValue("cookie")),
        )
      ).every((cookie) => cookie === null),
    ).toBe(true);

    const receiverHits = async () =>
      (await context.request.get(externalImage + "/hits")).json();
    expect(await receiverHits()).toBe(0);
    expect((await context.request.get(externalImage)).ok()).toBe(true);
    expect(await receiverHits()).toBe(1);

    const [directTab] = await Promise.all([
      context.waitForEvent("page"),
      label.click({ button: "middle" }),
    ]);
    await expect(directTab).toHaveURL(/\/_\/preview\?tid=\d+&path=/);
    await directTab.close();
  },
);

test("A parent expands a relative file link in a child worktree report", async ({
  page,
}) => {
  await enterSession(page);
  await sendMessage(page, 'reply with "Parent ready"');
  await expect(assistantText(page, "Parent ready")).toBeVisible();
  const parentPath = new URL(page.url()).pathname;
  const parentTid = Number(parentPath.split("/").at(-1));

  await sendMessage(
    page,
    'call task spike reply with "[Spike findings](findings.md)"',
  );
  const report = page
    .locator(
      `div[data-tid="${parentTid}"] .tool-result-container .cydo-task-spec`,
    )
    .filter({ hasText: "Spike findings" });
  const child = report.getByTestId("cydo-task-spec-open");
  await expect(child).toHaveAttribute("href", /\/task\/\d+$/);
  const childTid = Number(
    (await child.getAttribute("href"))!.split("/").at(-1),
  );

  // The linked file exists only in the child's checkout.
  const path = join(taskDirPath(childTid), "worktree", "findings.md");
  writeFileSync(path, "# Findings from the child checkout\n");

  await page.locator(`.sidebar-item[data-tid="${parentTid}"]`).click();
  await expect(page).toHaveURL(new RegExp(`/task/${parentTid}$`));
  const previewRequest = page.waitForRequest((request) => {
    const url = new URL(request.url());
    return (
      url.pathname === serverEndpoints.liveFile &&
      url.searchParams.get("path") === path
    );
  });
  await report
    .getByRole("link", { name: "Spike findings", exact: true })
    .click();
  await report.locator(".local-file-expansion").scrollIntoViewIfNeeded();
  expect(new URL((await previewRequest).url()).searchParams.get("tid")).toBe(
    String(childTid),
  );
  await expect(
    report.getByRole("heading", {
      name: "Findings from the child checkout",
      exact: true,
    }),
  ).toBeVisible();
});
