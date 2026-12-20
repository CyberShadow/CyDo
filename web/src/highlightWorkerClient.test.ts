import { afterEach, expect, it, vi } from "vitest";
import { tokenizeInProcess } from "./highlightEngine";
import { createWorkerTokenizer } from "./highlightWorkerClient";
import {
  serveTokenRequests,
  type TokenReply,
  type TokenRequest,
} from "./highlightWorkerServer";

const closeChannels: Array<() => void> = [];

afterEach(() => {
  for (const close of closeChannels.splice(0)) close();
  vi.restoreAllMocks();
});

function connectedTokenizer() {
  const { port1, port2 } = new MessageChannel();
  closeChannels.push(() => {
    port1.close();
    port2.close();
  });
  const posted: string[] = [];
  const postsAtReply: string[][] = [];
  port1.addEventListener("message", () => {
    postsAtReply.push([...posted]);
  });
  const { tokenize } = createWorkerTokenizer({
    addEventListener: port1.addEventListener.bind(port1),
    postMessage(request) {
      posted.push(request.code);
      port1.postMessage(request);
    },
  });
  port1.start();
  serveTokenRequests(port2);
  return { tokenize, posted, postsAtReply };
}

function expectCode(tokens: TokenReply["tokens"], code: string) {
  expect(
    tokens
      ?.flat()
      .map(({ content }) => content)
      .join(""),
  ).toBe(code);
}

it.each([
  { lang: "typescript", code: "// count\nconst count: number = 1;" },
  { lang: "jq", code: ".a | select(.b)\n| map(.c)" },
])(
  "preserves Shiki tokens for $lang across the message channel",
  async ({ lang, code }) => {
    const { tokenize } = connectedTokenizer();
    const expected = await tokenizeInProcess(code, lang, "github-light");
    expect(expected).not.toBeNull();
    expect(
      new Set(expected?.flat().map(({ color }) => color)).size,
    ).toBeGreaterThan(1);
    await expect(tokenize(code, lang, "github-light")).resolves.toStrictEqual(
      expected,
    );
  },
);

it("posts one request per reply and resolves requests in FIFO order", async () => {
  const { tokenize, posted, postsAtReply } = connectedTokenizer();
  const codes = ["let a = 1;", "let b = 2;", "let c = 3;"];
  const resolved: string[] = [];
  const results = codes.map((code) =>
    tokenize(code, "typescript").then((tokens) => {
      expectCode(tokens, code);
      resolved.push(code);
    }),
  );

  expect(posted).toEqual(codes.slice(0, 1));
  await Promise.all(results);
  expect(postsAtReply).toEqual([codes.slice(0, 1), codes.slice(0, 2), codes]);
  expect(resolved).toEqual(codes);
});

it("rejects a cancelled queued request without posting it", async () => {
  const { tokenize, posted } = connectedTokenizer();
  const controller = new AbortController();
  const first = tokenize("let a = 1;", "typescript");
  const cancelled = tokenize(
    "let b = 2;",
    "typescript",
    "github-dark",
    controller.signal,
  );
  const last = tokenize("let c = 3;", "typescript");

  const reason = new Error("queued request cancelled");
  controller.abort(reason);
  await expect(cancelled).rejects.toBe(reason);
  expect(posted).toEqual(["let a = 1;"]);

  const [firstTokens, lastTokens] = await Promise.all([first, last]);
  expectCode(firstTokens, "let a = 1;");
  expectCode(lastTokens, "let c = 3;");
  expect(posted).toEqual(["let a = 1;", "let c = 3;"]);
});

it("rejects an in-flight request before its reply and discards the reply", async () => {
  const { tokenize, posted, postsAtReply } = connectedTokenizer();
  const controller = new AbortController();
  const cancelled = tokenize(
    "let stale = 1;",
    "typescript",
    "github-dark",
    controller.signal,
  );
  const next = tokenize("let current = 2;", "typescript");

  const reason = new Error("in-flight request cancelled");
  controller.abort(reason);
  await expect(cancelled).rejects.toBe(reason);
  expect(postsAtReply).toEqual([]);
  expect(posted).toEqual(["let stale = 1;"]);

  expectCode(await next, "let current = 2;");
  expect(postsAtReply).toEqual([
    ["let stale = 1;"],
    ["let stale = 1;", "let current = 2;"],
  ]);
});

it("continues tokenizing after an unknown language returns null", async () => {
  const { tokenize } = connectedTokenizer();
  const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
  await expect(tokenize("source", "not-a-shiki-language")).resolves.toBeNull();
  expect(warn).toHaveBeenCalledWith(
    'Shiki: failed to load language "not-a-shiki-language"',
    expect.anything(),
  );
  expectCode(await tokenize("let x = 1;", "typescript"), "let x = 1;");
});

it.each(["error", "messageerror"])(
  "resolves pending and future requests to null after %s and warns once",
  async (type) => {
    class WorkerPort extends EventTarget {
      postMessage = vi.fn<(request: TokenRequest) => void>();
    }
    const port = new WorkerPort();
    const { tokenize } = createWorkerTokenizer(port);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const pending = ["first", "second", "third"].map((code) =>
      tokenize(code, "typescript"),
    );
    const failure = new Event(type);
    port.dispatchEvent(failure);
    port.dispatchEvent(new Event(type));

    await expect(Promise.all(pending)).resolves.toEqual([null, null, null]);
    await expect(tokenize("later", "typescript")).resolves.toBeNull();
    expect(port.postMessage).toHaveBeenCalledTimes(1);
    expect(warn).toHaveBeenCalledExactlyOnceWith(
      "Shiki: highlighting worker failed",
      failure,
    );
  },
);
