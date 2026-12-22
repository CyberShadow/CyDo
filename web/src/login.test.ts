// @vitest-environment jsdom
import {
  afterEach,
  beforeEach,
  expect,
  it,
  vi,
  type MockInstance,
} from "vitest";

const marker = "cydo-login-continuation";
const next = "/project?one=1&two=2";
const page = document.documentElement;
const replace = vi.fn();
const fetchStatus = vi.fn<typeof fetch>();
let password: HTMLInputElement;
let visibility: DocumentVisibilityState;
let listeners: MockInstance<Document["addEventListener"]>;

beforeEach(() => {
  vi.resetModules();
  vi.useFakeTimers();
  sessionStorage.clear();
  page.dataset.next = next;
  document.body.innerHTML =
    '<form><input id="password" type="password"></form>';
  password = document.querySelector<HTMLInputElement>("#password")!;
  visibility = "visible";
  vi.spyOn(document, "visibilityState", "get").mockImplementation(
    () => visibility,
  );
  listeners = vi.spyOn(document, "addEventListener");
  fetchStatus
    .mockReset()
    .mockResolvedValue(new Response(null, { status: 401 }));
  replace.mockReset();
  vi.stubGlobal("fetch", fetchStatus);
  vi.stubGlobal("location", { replace });
});

afterEach(() => {
  for (const [type, listener] of listeners.mock.calls) {
    if (type === "DOMContentLoaded" || type === "visibilitychange") {
      document.removeEventListener(type, listener);
    }
  }
  page.classList.remove("login-checking");
  delete page.dataset.next;
  delete page.dataset.loginError;
  document.body.replaceChildren();
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

async function loadLogin() {
  // @ts-expect-error The browser loads this entry as a classic script.
  await import("./login");
}

async function startLogin() {
  document.dispatchEvent(new Event("DOMContentLoaded"));
  await vi.advanceTimersByTimeAsync(0);
}

async function changeVisibility(state: DocumentVisibilityState) {
  visibility = state;
  document.dispatchEvent(new Event("visibilitychange"));
  await vi.advanceTimersByTimeAsync(0);
}

function deferredResponse() {
  let resolve!: (response: Response) => void;
  const promise = new Promise<Response>((complete) => {
    resolve = complete;
  });
  return { promise, resolve };
}

it("shows and focuses the form when the visitor is signed out", async () => {
  await loadLogin();
  expect(page.classList.contains("login-checking")).toBe(true);
  expect(document.activeElement).not.toBe(password);

  await startLogin();
  expect(fetchStatus).toHaveBeenCalledWith(
    "/_/auth/status",
    expect.objectContaining({ cache: "no-store" }),
  );
  expect(page.classList.contains("login-checking")).toBe(false);
  expect(document.activeElement).toBe(password);
  expect(replace).not.toHaveBeenCalled();
});

it("skips automatic continuation when a previous continuation returned to login", async () => {
  sessionStorage.setItem(marker, "1");
  await loadLogin();
  await startLogin();
  await changeVisibility("visible");

  expect(page.classList.contains("login-checking")).toBe(false);
  expect(fetchStatus).not.toHaveBeenCalled();
  expect(replace).not.toHaveBeenCalled();
});

it("keeps a login error visible on load even if a session is available", async () => {
  page.dataset.loginError = "";
  fetchStatus.mockResolvedValue(new Response(null, { status: 204 }));
  await loadLogin();
  await startLogin();

  expect(page.classList.contains("login-checking")).toBe(false);
  expect(fetchStatus).not.toHaveBeenCalled();
  expect(replace).not.toHaveBeenCalled();
});

it("shows and focuses the form after a network error", async () => {
  fetchStatus.mockRejectedValue(new TypeError("Network error"));
  await loadLogin();
  await startLogin();

  expect(page.classList.contains("login-checking")).toBe(false);
  expect(document.activeElement).toBe(password);
  expect(replace).not.toHaveBeenCalled();
});

it("aborts a stalled check after three seconds and focuses the form", async () => {
  fetchStatus.mockImplementation(
    (_url, options) =>
      new Promise((_resolve, reject) => {
        const signal = options!.signal!;
        signal.addEventListener("abort", () => {
          reject(new DOMException("Aborted", "AbortError"));
        });
      }),
  );
  await loadLogin();
  await startLogin();

  await vi.advanceTimersByTimeAsync(2999);
  expect(page.classList.contains("login-checking")).toBe(true);
  expect(fetchStatus.mock.calls[0]![1]!.signal!.aborted).toBe(false);

  await vi.advanceTimersByTimeAsync(1);
  expect(fetchStatus.mock.calls[0]![1]!.signal!.aborted).toBe(true);
  expect(page.classList.contains("login-checking")).toBe(false);
  expect(document.activeElement).toBe(password);
  expect(replace).not.toHaveBeenCalled();
});

it("continues without hiding the form when a returning tab has gained a session", async () => {
  await loadLogin();
  await startLogin();
  await changeVisibility("hidden");
  expect(fetchStatus).toHaveBeenCalledTimes(1);

  const { promise, resolve } = deferredResponse();
  fetchStatus.mockReturnValueOnce(promise);
  replace.mockImplementation(() => {
    expect(sessionStorage.getItem(marker)).toBe("1");
  });
  await changeVisibility("visible");
  expect(fetchStatus).toHaveBeenCalledTimes(2);
  expect(page.classList.contains("login-checking")).toBe(false);
  resolve(new Response(null, { status: 204 }));
  await vi.advanceTimersByTimeAsync(0);

  expect(replace).toHaveBeenCalledExactlyOnceWith(next);
});

it.each(["on-load", "visibility"])(
  "rechecks when the tab becomes visible during a pending %s check",
  async (pending) => {
    const old = deferredResponse();
    const fresh = deferredResponse();
    if (pending === "on-load") fetchStatus.mockReturnValueOnce(old.promise);

    await loadLogin();
    await startLogin();
    if (pending === "visibility") {
      fetchStatus.mockReturnValueOnce(old.promise);
      await changeVisibility("hidden");
      await changeVisibility("visible");
    }

    const requestsBeforeReturn = fetchStatus.mock.calls.length;
    fetchStatus.mockReturnValueOnce(fresh.promise);
    await changeVisibility("hidden");
    await changeVisibility("visible");
    expect(fetchStatus).toHaveBeenCalledTimes(requestsBeforeReturn + 1);

    old.resolve(new Response(null, { status: 401 }));
    await vi.advanceTimersByTimeAsync(0);
    expect(page.classList.contains("login-checking")).toBe(false);
    expect(document.activeElement).toBe(password);
    expect(replace).not.toHaveBeenCalled();

    fresh.resolve(new Response(null, { status: 204 }));
    await vi.advanceTimersByTimeAsync(0);
    expect(replace).toHaveBeenCalledExactlyOnceWith(next);
  },
);

it.each(["typing", "submitting"])(
  "preserves the form when the user starts %s during a returning tab check",
  async (action) => {
    await loadLogin();
    await startLogin();
    await changeVisibility("hidden");

    const { promise, resolve } = deferredResponse();
    fetchStatus.mockReturnValueOnce(promise);
    await changeVisibility("visible");
    expect(fetchStatus).toHaveBeenCalledTimes(2);

    if (action === "typing") {
      password.value = "password in progress";
    } else {
      password.form!.dispatchEvent(new Event("submit", { cancelable: true }));
    }
    resolve(new Response(null, { status: 204 }));
    await vi.advanceTimersByTimeAsync(0);
    expect(replace).not.toHaveBeenCalled();
    expect(sessionStorage.getItem(marker)).toBeNull();

    await changeVisibility("hidden");
    await changeVisibility("visible");
    expect(fetchStatus).toHaveBeenCalledTimes(2);
  },
);
