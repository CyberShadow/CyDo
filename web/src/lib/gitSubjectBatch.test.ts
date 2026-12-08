// @vitest-environment jsdom
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { GitCommitSubjectsRequest } from "../generated/protocol";
import { stubIntersectionObserver } from "../test-support/controlledIntersectionObserver";
import { waitFor } from "../test-support/waitFor";
import { chunkReferences, GitSubjectBatch } from "./gitSubjectBatch";

const first = { hash: "abcd", repositories: ["/w"] };
const second = { hash: "beef", repositories: ["/w"] };
const third = { hash: "cafe", repositories: ["/w"] };
const fetchMock = vi.fn<typeof fetch>();
const endpoint = "/_/api/git-commit-subjects?tid=7";

let observed: ReturnType<typeof stubIntersectionObserver>;
let batch: GitSubjectBatch;

beforeEach(() => {
  observed = stubIntersectionObserver();
  fetchMock.mockReset();
  vi.stubGlobal("fetch", fetchMock);
  batch = new GitSubjectBatch(7);
});

afterEach(() => {
  batch.dispose();
  vi.unstubAllGlobals();
});

function subscribe(reference: typeof first) {
  const element = document.createElement("span");
  const listener = vi.fn(() => batch.state(reference));
  const unsubscribe = batch.subscribe(reference, element, listener);
  return { element, listener, unsubscribe };
}

function resolved(hash: string, subject?: string) {
  return { status: "resolved", hash, repository: "/w", subject };
}

function respond(...results: ReturnType<typeof resolved>[]) {
  fetchMock.mockResolvedValueOnce(Response.json({ results }));
}

function expectPost(index: number, references: (typeof first)[]) {
  const [url, request] = fetchMock.mock.calls[index]!;
  expect(url).toBe(endpoint);
  expect(request?.method).toBe("POST");
  expect(new Headers(request?.headers).get("Content-Type")).toBe(
    "application/json",
  );
  const body = JSON.parse(request?.body as string) as GitCommitSubjectsRequest;
  expect(body.references).toHaveLength(references.length);
  expect(body.references).toEqual(expect.arrayContaining(references));
}

it("waits for a visible chip and sends one POST for distinct subscribed references", async () => {
  const a = subscribe(first);
  const duplicate = subscribe({ ...first, repositories: ["/w"] });
  subscribe(second);
  respond(resolved(first.hash, "First"), resolved(second.hash, "Second"));

  const intersect = observed.get(a.element)!;
  intersect(false);
  await Promise.resolve();
  expect(fetchMock).not.toHaveBeenCalled();

  intersect(true);
  await waitFor(() => {
    for (const { listener } of [a, duplicate]) {
      expect(listener).toHaveLastReturnedWith({
        kind: "resolved",
        hash: first.hash,
        repository: "/w",
        subject: "First",
      });
    }
  });
  expect(fetchMock).toHaveBeenCalledTimes(1);
  expectPost(0, [first, second]);
});

it("ignores later intersections with nothing pending and sends new references on demand", async () => {
  const { element } = subscribe(first);
  const intersect = observed.get(element)!;
  respond(resolved(first.hash));
  intersect(true);
  await waitFor(() => {
    expect(batch.state(first).kind).toBe("resolved");
  });

  intersect(true); // Simulate an observer notification already queued for delivery.
  await Promise.resolve();
  expect(fetchMock).toHaveBeenCalledTimes(1);

  const added = subscribe(third);
  await Promise.resolve();
  expect(fetchMock).toHaveBeenCalledTimes(1);
  respond(resolved(third.hash));
  observed.get(added.element)!(true);
  await waitFor(() => {
    expect(batch.state(third).kind).toBe("resolved");
  });
  expect(fetchMock).toHaveBeenCalledTimes(2);
  expectPost(1, [third]);
});

it("omits a reference whose last subscriber leaves before the flush", async () => {
  const active = subscribe(first);
  const removed = subscribe(second);
  respond(resolved(first.hash));

  observed.get(active.element)!(true);
  removed.unsubscribe();
  await waitFor(() => {
    expect(batch.state(first).kind).toBe("resolved");
  });
  expect(fetchMock).toHaveBeenCalledTimes(1);
  expectPost(0, [first]);
  expect(removed.listener).not.toHaveBeenCalled();
});

it("maps results by request position, including unresolved and absent subjects", async () => {
  const { element } = subscribe(first);
  subscribe(second);
  subscribe(third);
  fetchMock.mockResolvedValueOnce(
    Response.json({
      results: [
        resolved("abcd1234", "First"),
        { status: "not_found", reason: "/w: unknown object" },
        resolved("cafe1234"),
      ],
    }),
  );

  observed.get(element)!(true);
  await waitFor(() => {
    expect(
      [first, second, third].map((reference) => batch.state(reference)),
    ).toEqual([
      {
        kind: "resolved",
        hash: "abcd1234",
        repository: "/w",
        subject: "First",
      },
      { kind: "unresolved", reason: "/w: unknown object" },
      { kind: "resolved", hash: "cafe1234", repository: "/w", subject: "" },
    ]);
  });
});

it.each([
  [
    "a result count mismatch",
    () => Response.json({ results: [resolved(first.hash)] }),
    "malformed subjects response",
  ],
  [
    "a 422 response",
    () => new Response("Git unavailable", { status: 422 }),
    "Git unavailable",
  ],
] as const)(
  "marks the whole chunk unresolved after %s",
  async (_case, response, reason) => {
    const a = subscribe(first);
    subscribe(second);
    fetchMock.mockResolvedValueOnce(response());

    observed.get(a.element)!(true);
    await waitFor(() => {
      for (const reference of [first, second]) {
        expect(batch.state(reference)).toEqual({
          kind: "unresolved",
          reason,
        });
      }
    });
  },
);

it("aborts an in-flight request and suppresses notifications from its eventual result", async () => {
  const { element, listener } = subscribe(first);
  let resolve!: (response: Response) => void;
  const promise = new Promise<Response>((complete) => {
    resolve = complete;
  });
  fetchMock.mockReturnValueOnce(promise);

  observed.get(element)!(true);
  await waitFor(() => {
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });
  const signal = fetchMock.mock.calls[0]![1]?.signal;
  expect(signal?.aborted).toBe(false);
  listener.mockClear();

  batch.dispose();
  expect(signal?.aborted).toBe(true);
  // Let a response finish even though the request was aborted.
  resolve(Response.json({ results: [resolved(first.hash)] }));
  await new Promise<void>((done) => setTimeout(done, 0));
  expect(listener).not.toHaveBeenCalled();
});

it.each([
  ["reference count", 65, () => "/w", [64, 1]],
  ["distinct repositories", 17, (index: number) => `/repo/${index}`, [16, 1]],
  ["UTF-8 body size", 17, () => "/" + "界".repeat(5300), [16, 1]],
] as const)(
  "splits by %s while preserving request order",
  (_limit, count, repository, sizes) => {
    const references = Array.from({ length: count }, (_, index) => ({
      hash: (0xabcd + index).toString(16),
      repositories: [repository(index)],
    }));
    const chunks = chunkReferences(references);
    expect(chunks.map((chunk) => chunk.length)).toEqual(sizes);
    expect(chunks.flat()).toEqual(references);
    for (const chunk of chunks) {
      expect(
        new TextEncoder().encode(JSON.stringify({ references: chunk })).length,
      ).toBeLessThanOrEqual(256 * 1024);
    }
  },
);

it("ignores a queued intersection after its target is unobserved", async () => {
  const a = subscribe(first);
  const deliver = observed.get(a.element)!;
  a.unsubscribe();
  subscribe(second);
  deliver(true);
  await Promise.resolve();
  expect(fetchMock).not.toHaveBeenCalled();
});

it("ignores a queued intersection after the same element is observed for a new reference", async () => {
  const a = subscribe(first);
  const deliver = observed.get(a.element)!;
  const oldTime = performance.now();
  a.unsubscribe();
  const clock = vi.spyOn(performance, "now").mockReturnValue(oldTime + 1);
  try {
    batch.subscribe(second, a.element, vi.fn());
    subscribe(third);
  } finally {
    clock.mockRestore();
  }

  deliver(true, oldTime);
  await Promise.resolve();
  expect(fetchMock).not.toHaveBeenCalled();

  respond(resolved(second.hash), resolved(third.hash));
  observed.get(a.element)!(true, oldTime + 1);
  await Promise.resolve();
  expect(fetchMock).toHaveBeenCalledTimes(1);
  expectPost(0, [second, third]);
});

it("does not start work when a chip subscribes after an unused batch was disposed", async () => {
  batch.dispose();
  const { element } = subscribe(first);
  const intersect = observed.get(element);
  intersect?.(true);
  await Promise.resolve();
  expect(intersect).toBeUndefined();
  expect(fetchMock).not.toHaveBeenCalled();
});
