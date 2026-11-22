import type { BrowserContext, Page } from "@playwright/test";
import { execFileSync, spawnSync } from "child_process";
import { readFileSync, writeFileSync } from "fs";
import { join } from "path";
import { test, expect } from "./fixtures";

const password = "pw-auth-browser";
const projectPath = "/local/cydo-test-workspace";
const claudeOnly = { tag: "@claude-only" };

const passwordTest = test.extend({ auth: { mode: "password", password } });
// Let the unauthenticated upgrade reach the server through the login page CSP.
const passwordWebSocketTest = passwordTest.extend({ bypassCSP: true });
const lockedTest = test.extend({ auth: { mode: "locked" } });
const disabledTest = test.extend({ auth: { mode: "disabled" } });

function newTask(page: Page) {
  return page.getByRole("link", { name: "New Task", exact: true });
}

function accountTrigger(page: Page) {
  return page
    .locator(".welcome-corner-controls")
    .getByRole("button", { name: "Signed in", exact: true });
}

async function submitPassword(page: Page, value = password) {
  await page.getByLabel("Password").fill(value);
  await page.getByRole("button", { name: "Log in" }).click();
}

async function sessionCookies(context: BrowserContext) {
  return (await context.cookies()).filter(({ name }) =>
    name.startsWith("cydo-session-"),
  );
}

function changePassword(
  backend: { executable: string; cwd: string; env: NodeJS.ProcessEnv },
  value: string,
) {
  const { executable, cwd, env } = backend;
  const output = execFileSync(executable, ["passwd"], {
    cwd,
    env,
    input: value + "\n",
    encoding: "utf8",
  });
  expect(output.trim()).toBe(
    "Password saved and applied to the running server. Other sessions were signed out.",
  );
}

function launcherURL(
  backend: {
    executable: string;
    cwd: string;
    env: NodeJS.ProcessEnv;
    controlSocket: string;
    wsDir: string;
  },
  next: string,
) {
  const { executable, cwd, env, controlSocket, wsDir } = backend;
  if (spawnSync("sh", ["-c", "command -v chromium"], { env }).status === 0) {
    // The launcher prefers Chromium's app mode over BROWSER.
    const reply = execFileSync(
      "curl",
      [
        "--fail",
        "--silent",
        "--show-error",
        "--unix-socket",
        controlSocket,
        "--json",
        JSON.stringify({ next }),
        "http://localhost/control/login-link",
      ],
      { env, encoding: "utf8" },
    );
    return JSON.parse(reply).url as string;
  }

  const browser = join(cwd, "record-browser-url");
  const output = join(cwd, "browser-url");
  writeFileSync(
    browser,
    '#!/bin/sh\nprintf "%s\\n" "$1" > "$CYDO_TEST_BROWSER_URL"\n',
    { mode: 0o700 },
  );
  // The stub inherits stdout, so the capture pipe closes after it writes the URL.
  execFileSync(executable, ["open", wsDir], {
    cwd,
    env: { ...env, BROWSER: browser, CYDO_TEST_BROWSER_URL: output },
  });
  return readFileSync(output, "utf8").trim();
}

async function canOpenWebSocket(page: Page, url: string) {
  return page.evaluate(
    (url) =>
      new Promise<boolean>((resolve) => {
        const socket = new WebSocket(url);
        socket.addEventListener("open", () => {
          socket.close();
          resolve(true);
        });
        socket.addEventListener("error", () => resolve(false));
        socket.addEventListener("close", () => resolve(false));
      }),
    url,
  );
}

async function expectLoginPwaAssets(page: Page) {
  const cdp = await page.context().newCDPSession(page);
  try {
    const { data } = await cdp.send("Page.getAppManifest");
    expect(data).toBeTruthy();
    const { icons } = JSON.parse(data!) as { icons: { src: string }[] };
    expect(icons.map(({ src }) => src)).toEqual([
      "/icon-192.png",
      "/icon-512.png",
    ]);
    const linkedIcons = await page
      .locator('link[rel="icon"], link[rel="apple-touch-icon"]')
      .evaluateAll((links: HTMLLinkElement[]) =>
        links.map((link) => link.href),
      );
    expect(linkedIcons).toHaveLength(2);
    for (const icon of [...icons.map(({ src }) => src), ...linkedIcons]) {
      expect((await page.request.get(icon)).status(), icon).toBe(200);
    }
  } finally {
    await cdp.detach();
  }
}

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "login returns to the requested project and sets a Strict HTTP-only cookie",
  claudeOnly,
  async ({ page, context, baseURL }) => {
    const target = projectPath + "?auth-test=1";
    await page.emulateMedia({ colorScheme: "dark" });
    await page.goto(target);
    await expect(page).toHaveURL(
      baseURL + "/auth/login?next=" + encodeURIComponent(target),
    );

    await expectLoginPwaAssets(page);
    await expect(
      page.locator('link[rel="stylesheet"][href="/login.css"]'),
    ).toHaveCount(1);
    await expect(page.locator("body")).toHaveCSS(
      "background-color",
      "rgb(17, 17, 17)",
    );
    await expect(
      page.getByRole("img", { name: "CyDo", exact: true }),
    ).toHaveAttribute("src", "/logo-banner.svg");
    for (const [path, contentType] of [
      ["/login.css", "text/css"],
      ["/logo-banner.svg", "image/svg+xml"],
    ]) {
      const response = await page.request.get(path);
      expect(response.status(), path).toBe(200);
      expect(response.headers()["content-type"], path).toContain(contentType);
    }
    await expect(page.locator("script")).toHaveCount(0);
    await submitPassword(page, "wrong-password");
    await expect(page.getByRole("alert")).toHaveText("Incorrect password.");
    expect(await context.cookies()).toEqual([]);

    await submitPassword(page);
    await expect(page).toHaveURL(baseURL + target);
    await expect(newTask(page)).toBeVisible();
    expect(await sessionCookies(context)).toEqual([
      expect.objectContaining({
        sameSite: "Strict",
        httpOnly: true,
        secure: false,
      }),
    ]);
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordWebSocketTest(
  "a visitor without a session cannot open a WebSocket",
  claudeOnly,
  async ({ page, request }) => {
    await page.goto("/");
    await expect(page).toHaveURL(/\/auth\/login\?/);
    expect(await canOpenWebSocket(page, "/ws")).toBe(false);
    expect((await request.get("/auth/status")).status()).toBe(401);
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "a same-site page on another origin cannot open an authenticated WebSocket",
  claudeOnly,
  async ({ page, baseURL }) => {
    await page.goto(projectPath);
    await submitPassword(page);
    await expect(newTask(page)).toBeVisible();

    const socketURL = new URL("/ws", baseURL);
    socketURL.protocol = "ws:";
    expect(await canOpenWebSocket(page, socketURL.href)).toBe(true);

    // The ports differ, so this is cross-origin while remaining same-site.
    const otherOrigin = "http://localhost:9555/evil";
    await page.route(otherOrigin, (route) =>
      route.fulfill({
        contentType: "text/html",
        body: "<title>Other origin</title>",
      }),
    );
    await page.goto(otherOrigin);
    expect(await canOpenWebSocket(page, socketURL.href)).toBe(false);
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "login displays an error when the peer's attempt budget is exhausted",
  claudeOnly,
  async ({ page }) => {
    await page.goto("/");
    for (let attempt = 0; attempt < 10; attempt++) {
      await submitPassword(page, "wrong-password");
      await expect(page.getByRole("alert")).toHaveText("Incorrect password.");
    }

    const responsePromise = page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname === "/auth/login" &&
        response.request().method() === "POST",
    );
    await submitPassword(page);
    const response = await responsePromise;
    expect(response.status()).toBe(429);
    expect(Number(response.headers()["retry-after"])).toBeGreaterThan(0);
    await expect(page.getByRole("alert")).toContainText("Too many attempts");
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
lockedTest(
  "locked startup allows launcher login and enables password login after passwd",
  claudeOnly,
  async ({ page, context, request, baseURL, backend }) => {
    await page.goto("/");
    await expect(page).toHaveURL(/\/auth\/login\?/);
    await expect(page.getByText(/No password is set/)).toBeVisible();
    await expectLoginPwaAssets(page);
    await expect(page.locator('input[type="password"]')).toHaveCount(0);

    const response = await request.post("/auth/login", {
      headers: { Origin: baseURL! },
      form: { password: "x" },
    });
    expect(response.status()).toBe(403);
    expect(await response.text()).toContain("No password is set");

    const launcherPage = await context.newPage();
    await launcherPage.goto(launcherURL(backend, projectPath));
    await expect(launcherPage).toHaveURL(baseURL + projectPath);
    await expect(newTask(launcherPage)).toBeVisible();
    await launcherPage.close();
    await context.clearCookies();

    changePassword(backend, password);
    await page.reload();
    await expect(page.getByLabel("Password")).toBeVisible();
    await submitPassword(page);
    await expect(page).toHaveURL(baseURL + "/");
    const corner = page.locator(".welcome-corner-controls");
    const account = accountTrigger(page);
    await expect(account).toBeVisible();
    await expect(corner.locator(".theme-toggle")).toBeVisible();

    await account.press("Space");
    await expect(account).toHaveAttribute("aria-expanded", "true");
    const sessionsAction = page.getByRole("button", {
      name: "Sessions…",
      exact: true,
    });
    await sessionsAction.press("Space");
    const sessions = page.getByRole("dialog", { name: "Sessions" });
    await expect(sessions).toBeVisible();
    await page.keyboard.press("Escape");
    await expect(sessions).toBeHidden();
    await expect(account).toBeFocused();
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
disabledTest(
  "explicit opt-out opens the app without a session",
  claudeOnly,
  async ({ page, context, request, baseURL }) => {
    await page.goto(projectPath);
    await expect(page).toHaveURL(baseURL + projectPath);
    await expect(newTask(page)).toBeVisible();
    expect(await sessionCookies(context)).toEqual([]);
    expect((await request.get("/auth/status")).status()).toBe(204);
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "Log out revokes the current session",
  claudeOnly,
  async ({ page, context, baseURL }) => {
    await page.goto("/");
    await submitPassword(page);
    await expect(page).toHaveURL(baseURL + "/");
    const cookies = await sessionCookies(context);
    expect(cookies).toHaveLength(1);

    await accountTrigger(page).click();
    await page.getByRole("button", { name: "Log out", exact: true }).click();
    await expect(page).toHaveURL(baseURL + "/auth/login");
    expect(await sessionCookies(context)).toEqual([]);

    await page.goto("/");
    await expect(page).toHaveURL(baseURL + "/auth/login?next=%2F");
    await context.addCookies(cookies);
    await page.goto("/");
    await expect(page).toHaveURL(baseURL + "/auth/login?next=%2F");
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "Log out everywhere signs out a second browser and preserves its return path",
  claudeOnly,
  async ({ page, browser, baseURL }) => {
    const otherContext = await browser.newContext({ baseURL });
    try {
      const otherPage = await otherContext.newPage();
      const otherPath = projectPath + "?browser=second";
      await page.goto("/");
      await submitPassword(page);
      await expect(page).toHaveURL(baseURL + "/");
      await otherPage.goto(otherPath);
      await submitPassword(otherPage);
      await expect(otherPage).toHaveURL(baseURL + otherPath);
      await expect(newTask(otherPage)).toBeVisible();

      await accountTrigger(page).click();
      await page
        .getByRole("button", { name: "Log out everywhere", exact: true })
        .click();
      await expect(page).toHaveURL(baseURL + "/auth/login");
      await expect(
        otherPage.getByText("Signed out", { exact: true }),
      ).toBeVisible();
      await otherPage
        .getByRole("link", { name: "Log in", exact: true })
        .click();
      await expect(otherPage).toHaveURL(
        baseURL + "/auth/login?next=" + encodeURIComponent(otherPath),
      );
      await submitPassword(otherPage);
      await expect(otherPage).toHaveURL(baseURL + otherPath);
      await expect(newTask(otherPage)).toBeVisible();
    } finally {
      await otherContext.close();
    }
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "changing the password signs out the open app and replaces the login password",
  claudeOnly,
  async ({ page, baseURL, backend }) => {
    const newPassword = "pw-auth-rotated";
    await page.goto(projectPath);
    await submitPassword(page);
    await expect(newTask(page)).toBeVisible();

    await expect(page.getByText("Connecting…", { exact: true })).toBeHidden();
    changePassword(backend, newPassword);
    await expect(page.getByText("Signed out", { exact: true })).toBeVisible();
    await page.getByRole("link", { name: "Log in", exact: true }).click();
    await submitPassword(page);
    await expect(page.getByRole("alert")).toHaveText("Incorrect password.");
    await submitPassword(page, newPassword);
    await expect(page).toHaveURL(baseURL + projectPath);
    await expect(newTask(page)).toBeVisible();
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "a launcher login link sets a Strict cookie on redirect and works only once",
  claudeOnly,
  async ({ page, context, baseURL, backend }) => {
    const url = launcherURL(backend, projectPath);
    const response = await page.goto(url);
    await expect(page).toHaveURL(baseURL + projectPath);
    await expect(newTask(page)).toBeVisible();
    const cookies = await sessionCookies(context);
    expect(cookies).toEqual([expect.objectContaining({ sameSite: "Strict" })]);
    const redirectedRequest = response!.request();
    expect(redirectedRequest.redirectedFrom()?.url()).toBe(url);
    expect(await redirectedRequest.headerValue("cookie")).toContain(
      `${cookies[0].name}=${cookies[0].value}`,
    );

    await context.clearCookies();
    await page.goto(url);
    await expect(page).toHaveURL(baseURL + "/auth/login");
    await expect(page.getByLabel("Password")).toBeVisible();
    expect(await sessionCookies(context)).toEqual([]);
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "Sessions revokes another browser while keeping this device signed in",
  claudeOnly,
  async ({ page, context, browser, baseURL }) => {
    const otherContext = await browser.newContext({ baseURL });
    try {
      await page.goto("/");
      await expect(page.getByLabel("Keep me signed in")).not.toBeChecked();
      await submitPassword(page);
      await expect(page).toHaveURL(baseURL + "/");
      const cookies = await sessionCookies(context);
      expect(cookies).toHaveLength(1);
      expect(cookies[0].expires).toBe(-1);

      const otherPage = await otherContext.newPage();
      await otherPage.goto(projectPath);
      await otherPage.getByLabel("Keep me signed in").check();
      await submitPassword(otherPage);
      await expect(newTask(otherPage)).toBeVisible();
      await expect(
        otherPage.getByText("Connecting…", { exact: true }),
      ).toBeHidden();
      const otherCookies = await sessionCookies(otherContext);
      expect(otherCookies).toHaveLength(1);
      expect(otherCookies[0].expires).toBeGreaterThan(Date.now() / 1000);

      const account = accountTrigger(page);
      await account.click();
      await page
        .getByRole("button", { name: "Sessions…", exact: true })
        .click();
      const sessions = page.getByRole("dialog", { name: "Sessions" });
      await expect(sessions).toBeInViewport({ ratio: 1 });
      await expect(
        sessions.getByText("This device", { exact: true }),
      ).toBeVisible();
      const revoke = sessions.getByRole("button", { name: "Revoke" });
      await revoke.click();
      await expect(revoke).toHaveCount(0);
      await expect(
        otherPage.getByText("Signed out", { exact: true }),
      ).toBeVisible();

      await sessions
        .getByRole("button", { name: "Close", exact: true })
        .click();
      await expect(sessions).toBeHidden();
      await expect(account).toBeFocused();

      await page.reload();
      await expect(page).toHaveURL(baseURL + "/");
      await expect(account).toBeVisible();

      await page.goto(projectPath);
      await expect(page).toHaveURL(baseURL + projectPath);
      await expect(newTask(page)).toBeVisible();
    } finally {
      await otherContext.close();
    }
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "the welcome account menu supports keyboard navigation and dismissal on mobile",
  claudeOnly,
  async ({ page, baseURL }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto("/");
    await submitPassword(page);
    await expect(page).toHaveURL(baseURL + "/");

    const account = accountTrigger(page);
    const logOut = page.getByRole("button", { name: "Log out", exact: true });
    await expect(account).toHaveAttribute("aria-expanded", "false");
    await expect(logOut).toBeHidden();

    await account.press("Enter");
    await expect(account).toHaveAttribute("aria-expanded", "true");
    for (const name of ["Log out", "Log out everywhere", "Sessions…"]) {
      await page.keyboard.press("Tab");
      await expect(
        page.getByRole("button", { name, exact: true }),
      ).toBeFocused();
    }
    await page.keyboard.press("Escape");
    await expect(account).toHaveAttribute("aria-expanded", "false");
    await expect(account).toBeFocused();
    await expect(logOut).toBeHidden();

    await account.press("Space");
    await expect(account).toHaveAttribute("aria-expanded", "true");
    await page.keyboard.press("Tab");
    await expect(logOut).toBeFocused();
    await page.mouse.click(380, 820);
    await expect(account).toHaveAttribute("aria-expanded", "false");
    await expect(account).toBeFocused();

    await account.press("Enter");
    await page.keyboard.press("Tab");
    await expect(logOut).toBeFocused();
    const row = (await logOut.boundingBox())!;
    await page.mouse.move(row.x + row.width / 2, row.y + row.height / 2);
    await page.mouse.down();
    await page.mouse.move(380, 820);
    await page.mouse.up();
    await expect(account).toHaveAttribute("aria-expanded", "false");
    await expect(account).toBeFocused();

    await account.press("Enter");
    await page.keyboard.press("Tab");
    await expect(logOut).toBeFocused();
    const filter = page.getByPlaceholder("Filter projects...");
    await filter.click({ position: { x: 10, y: 10 } });
    await expect(account).toHaveAttribute("aria-expanded", "false");
    await expect(filter).toBeFocused();
    await expect(logOut).toBeHidden();
  },
);

// Default agent only: authenticates against CyDo without relying on an agent.
passwordTest(
  "the mobile workspace sidebar omits the account strip when no usage is available",
  claudeOnly,
  async ({ page, baseURL }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto("/");
    await submitPassword(page);
    await expect(accountTrigger(page)).toBeVisible();
    await page.locator(`.project-card-title[href="${projectPath}"]`).click();
    await expect(page).toHaveURL(baseURL + projectPath);
    await page.getByRole("button", { name: "Toggle sidebar" }).click();
    await expect(newTask(page)).toBeVisible();

    const sidebar = page.locator(".sidebar");
    expect(
      await sidebar
        .getByRole("button", { name: "Signed in", exact: true })
        .count(),
    ).toBe(0);
    expect(await sidebar.locator(".sidebar-account").count()).toBe(0);
  },
);
