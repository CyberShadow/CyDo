import type { BrowserContext, Page, Response } from "@playwright/test";
import { execFileSync } from "child_process";
import { writeFileSync } from "fs";
import { join } from "path";
import { test, expect } from "./fixtures";

const password = "pw-auth-browser";
const projectPath = "/local/cydo-test-workspace";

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

function launcherURL(backend: {
  executable: string;
  cwd: string;
  env: NodeJS.ProcessEnv;
  wsDir: string;
}) {
  const { executable, cwd, env, wsDir } = backend;
  writeFileSync(
    join(cwd, "chromium"),
    '#!/bin/sh\nprintf "%s\\n" "${1#--app=}"\n',
    { mode: 0o700 },
  );
  return execFileSync(executable, ["open", wsDir], {
    cwd,
    env: { ...env, PATH: cwd + ":" + env.PATH },
    encoding: "utf8",
  }).trim();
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

passwordTest(
  "login returns to the requested project and sets a Strict HTTP-only cookie",
  async ({ page, context, baseURL }) => {
    const target = projectPath + "?auth-test=1";
    await page.emulateMedia({ colorScheme: "dark" });
    const login = await page.goto(target);
    await expect(page).toHaveURL(
      baseURL + "/_/auth/login?next=" + encodeURIComponent(target),
    );
    await expect(page.getByLabel("Password")).toBeFocused();
    expect(login!.headers()["content-security-policy"].split("; ")).toEqual(
      expect.arrayContaining(["script-src 'self'", "connect-src 'self'"]),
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
      ["/login.js", "javascript"],
      ["/logo-banner.svg", "image/svg+xml"],
    ]) {
      const response = await page.request.get(path);
      expect(response.status(), path).toBe(200);
      expect(response.headers()["content-type"], path).toContain(contentType);
    }
    await expect(page.locator("script")).toHaveCount(1);
    await expect(page.locator('head > script[src="/login.js"]')).toHaveCount(1);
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

passwordTest(
  "cross-site visits resume the same signed-in session on repeated navigation",
  async ({ page, context, baseURL }) => {
    await page.goto("/");
    await page.getByLabel("Keep me signed in").check();
    await submitPassword(page);
    await expect(accountTrigger(page)).toBeVisible();
    const cookies = await sessionCookies(context);
    expect(cookies).toEqual([expect.objectContaining({ sameSite: "Strict" })]);
    expect(cookies[0].expires).toBeGreaterThan(Date.now() / 1000);

    const target = projectPath + "?auth-test=cross-site";
    const appURL = baseURL + target;
    const loginURL =
      baseURL + "/_/auth/login?next=" + encodeURIComponent(target);
    const otherSite = "http://127.0.0.1:9555/link";
    await page.route(otherSite, (route) =>
      route.fulfill({
        contentType: "text/html",
        body: `<a href="${appURL}">Open CyDo</a>`,
      }),
    );

    for (let visit = 1; visit <= 2; visit++) {
      await test.step(`Cross-site visit ${visit}`, async () => {
        await page.goto(otherSite);
        const [login] = await Promise.all([
          page.waitForResponse(
            (response) =>
              response.url() === loginURL &&
              response.request().isNavigationRequest(),
            { timeout: 5000 },
          ),
          page.getByRole("link", { name: "Open CyDo" }).click(),
        ]);
        expect(login.status()).toBe(200);
        expect(login.request().redirectedFrom()?.url()).toBe(appURL);
        await expect(page).toHaveURL(appURL, { timeout: 5000 });
        await expect(newTask(page)).toBeVisible();
        expect(await sessionCookies(context)).toEqual([
          expect.objectContaining({
            name: cookies[0].name,
            value: cookies[0].value,
            sameSite: "Strict",
          }),
        ]);
      });
    }
  },
);

passwordTest(
  "password sign-in works when the login script cannot load",
  async ({ page, baseURL }) => {
    await page.route("**/login.js", (route) => route.abort());
    await Promise.all([
      page.waitForEvent("requestfailed", {
        predicate: (request) => new URL(request.url()).pathname === "/login.js",
        timeout: 5000,
      }),
      page.goto(projectPath),
    ]);
    await expect(page.getByLabel("Password")).toBeVisible();
    await submitPassword(page);
    await expect(page).toHaveURL(baseURL + projectPath);
    await expect(newTask(page)).toBeVisible();
  },
);

passwordWebSocketTest(
  "a visitor without a session cannot open a WebSocket",
  async ({ page, request }) => {
    await page.goto("/");
    await expect(page).toHaveURL(/\/_\/auth\/login\?/);
    expect(await canOpenWebSocket(page, "/_/ws")).toBe(false);
    expect((await request.get("/_/auth/status")).status()).toBe(401);
  },
);

passwordTest(
  "a same-site page on another origin cannot open an authenticated WebSocket",
  async ({ page, baseURL }) => {
    await page.goto(projectPath);
    await submitPassword(page);
    await expect(newTask(page)).toBeVisible();

    const socketURL = new URL("/_/ws", baseURL);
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

passwordTest(
  "login displays an error when the peer's attempt budget is exhausted",
  async ({ page }) => {
    await page.goto("/");
    const loginResponse = () =>
      page.waitForResponse(
        (response) =>
          new URL(response.url()).pathname === "/_/auth/login" &&
          response.request().method() === "POST",
      );
    // The peer budget refills over time, so keep trying until it runs out.
    let accepted = 0;
    let response: Response;
    for (;;) {
      const responsePromise = loginResponse();
      await submitPassword(page, "wrong-password");
      response = await responsePromise;
      if (response.status() === 429) break;
      expect(response.status()).toBe(401);
      await expect(page.getByRole("alert")).toHaveText("Incorrect password.");
      accepted++;
    }
    // Refill only adds attempts, so the burst is a lower bound.
    expect(accepted).toBeGreaterThanOrEqual(10);
    expect(Number(response.headers()["retry-after"])).toBeGreaterThan(0);
    await expect(page.getByRole("alert")).toContainText("Too many attempts");
  },
);

lockedTest(
  "locked startup allows launcher login and enables password login after passwd",
  async ({ page, context, request, baseURL, backend }) => {
    await page.goto("/");
    await expect(page).toHaveURL(/\/_\/auth\/login\?/);
    await expect(page.getByText(/No password is set/)).toBeVisible();
    await expectLoginPwaAssets(page);
    await expect(page.locator('input[type="password"]')).toHaveCount(0);

    const response = await request.post("/_/auth/login", {
      headers: { Origin: baseURL! },
      form: { password: "x" },
    });
    expect(response.status()).toBe(403);
    expect(await response.text()).toContain("No password is set");

    const launcherPage = await context.newPage();
    await launcherPage.goto(launcherURL(backend));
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

disabledTest(
  "explicit opt-out opens the app without a session",
  async ({ page, context, request, baseURL }) => {
    await page.goto(projectPath);
    await expect(page).toHaveURL(baseURL + projectPath);
    await expect(newTask(page)).toBeVisible();
    expect(await sessionCookies(context)).toEqual([]);
    expect((await request.get("/_/auth/status")).status()).toBe(204);
  },
);

passwordTest(
  "Log out revokes the current session",
  async ({ page, context, baseURL }) => {
    await page.goto("/");
    await submitPassword(page);
    await expect(page).toHaveURL(baseURL + "/");
    const cookies = await sessionCookies(context);
    expect(cookies).toHaveLength(1);

    await accountTrigger(page).click();
    await page.getByRole("button", { name: "Log out", exact: true }).click();
    await expect(page).toHaveURL(baseURL + "/_/auth/login");
    expect(await sessionCookies(context)).toEqual([]);

    await page.goto("/");
    await expect(page).toHaveURL(baseURL + "/_/auth/login?next=%2F");
    await context.addCookies(cookies);
    await page.goto("/");
    await expect(page).toHaveURL(baseURL + "/_/auth/login?next=%2F");
  },
);

passwordTest(
  "Log out everywhere signs out a second browser and preserves its return path",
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
      await expect(page).toHaveURL(baseURL + "/_/auth/login");
      await expect(
        otherPage.getByRole("heading", {
          name: "Your session has ended.",
          exact: true,
        }),
      ).toBeVisible();
      const login = otherPage.getByRole("link", {
        name: "Log in",
        exact: true,
      });
      const loginPath = "/_/auth/login?next=" + encodeURIComponent(otherPath);
      await expect(login).toHaveAttribute("href", loginPath);
      const [loginTab] = await Promise.all([
        otherContext.waitForEvent("page"),
        login.click({ button: "middle" }),
      ]);
      await expect(loginTab).toHaveURL(baseURL + loginPath);
      await expect(loginTab.getByLabel("Password")).toBeVisible();
      await expect(otherPage).toHaveURL(baseURL + otherPath);
      await loginTab.close();

      await login.click();
      await expect(otherPage).toHaveURL(baseURL + loginPath);
      await submitPassword(otherPage);
      await expect(otherPage).toHaveURL(baseURL + otherPath);
      await expect(newTask(otherPage)).toBeVisible();
    } finally {
      await otherContext.close();
    }
  },
);

passwordTest(
  "changing the password signs out the open app and replaces the login password",
  async ({ page, baseURL, backend }) => {
    const newPassword = "pw-auth-rotated";
    await page.goto(projectPath);
    await submitPassword(page);
    await expect(newTask(page)).toBeVisible();

    await expect(page.getByText("Connecting…", { exact: true })).toBeHidden();
    changePassword(backend, newPassword);
    await expect(
      page.getByRole("heading", {
        name: "Your session has ended.",
        exact: true,
      }),
    ).toBeVisible();
    const login = page.getByRole("link", { name: "Log in", exact: true });
    await expect(login).toHaveAttribute(
      "href",
      "/_/auth/login?next=" + encodeURIComponent(projectPath),
    );
    await login.click();
    await submitPassword(page);
    await expect(page.getByRole("alert")).toHaveText("Incorrect password.");
    await submitPassword(page, newPassword);
    await expect(page).toHaveURL(baseURL + projectPath);
    await expect(newTask(page)).toBeVisible();
  },
);

passwordTest(
  "a launcher login link sets a Strict cookie on redirect and works only once",
  async ({ page, context, baseURL, backend }) => {
    const url = launcherURL(backend);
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
    await expect(page).toHaveURL(baseURL + "/_/auth/login");
    await expect(page.getByLabel("Password")).toBeVisible();
    expect(await sessionCookies(context)).toEqual([]);
  },
);

passwordTest(
  "Sessions revokes another browser while keeping this device signed in",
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
        otherPage.getByRole("heading", {
          name: "Your session has ended.",
          exact: true,
        }),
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

passwordTest(
  "the welcome account menu supports keyboard navigation and dismissal on mobile",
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

passwordTest(
  "the mobile workspace sidebar omits the account strip when no usage is available",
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
