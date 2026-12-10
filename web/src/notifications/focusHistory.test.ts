import { expect, it } from "vitest";
import { FocusHistory, type FocusStore } from "./focusHistory";

function setup() {
  const times = new Map<string, Parameters<FocusStore["record"]>[1]>();
  let time = 0;
  const store: FocusStore = {
    record(id, change) {
      times.set(id, { ...times.get(id), ...change });
      return Promise.resolve();
    },
    retainAndRead(liveIds) {
      for (const id of times.keys()) {
        if (!liveIds.has(id)) times.delete(id);
      }
      return Promise.resolve(new Map(times));
    },
  };
  const history = new FocusHistory(store, () => ++time);
  const rank = async (...ids: string[]) =>
    (
      await history.rank(ids.map((id) => ({ id, url: "https://cydo.test/" })))
    ).map(({ client }) => client.id);
  return { history, rank };
}

it("ranks newest focus first and preserves the order of unknown clients", async () => {
  const { history, rank } = setup();
  await history.recordFocus("older");
  await history.recordFocus("newer");
  expect(await rank("unknown-b", "older", "unknown-a", "newer")).toEqual([
    "newer",
    "older",
    "unknown-b",
    "unknown-a",
  ]);
});

it("forgets clients that are no longer live", async () => {
  const { history, rank } = setup();
  await history.recordFocus("remaining");
  await history.recordFocus("departed");
  await rank("remaining");
  expect(await rank("departed", "remaining")).toEqual([
    "remaining",
    "departed",
  ]);
});

it("ranks a refocused client by its latest focus time", async () => {
  const { history, rank } = setup();
  await history.recordFocus("first");
  await history.recordFocus("second");
  await history.recordFocus("first");
  expect(await rank("second", "first")).toEqual(["first", "second"]);
});

it("keeps the reported path when focus changes and forgets it on pruning", async () => {
  const { history } = setup();
  const client = { id: "tab", url: "https://cydo.test/old" };
  await history.recordPath(client.id, "/new");
  await history.recordFocus(client.id);
  expect(await history.rank([client])).toEqual([
    { client, signedOut: false, path: "/new" },
  ]);
  await history.rank([]);
  expect(await history.rank([client])).toEqual([
    { client, signedOut: false, path: "/old" },
  ]);
});

it("keeps signed-out, focus, and route in one record and prunes them together", async () => {
  const { history } = setup();
  const client = { id: "tab", url: "https://cydo.test/old" };
  const other = { id: "other", url: "https://cydo.test/" };
  await history.recordFocus(other.id);
  await history.recordFocus(client.id);
  await history.recordPath(client.id, "/new");
  await history.recordSignedOut(client.id);
  expect(await history.rank([other, client])).toEqual([
    { client, signedOut: true, path: "/new" },
    { client: other, signedOut: false, path: "/" },
  ]);

  await history.recordFocus(client.id);
  await history.recordPath(client.id, "/newer");
  expect(await history.rank([other, client])).toEqual([
    { client, signedOut: true, path: "/newer" },
    { client: other, signedOut: false, path: "/" },
  ]);

  await history.rank([other]);
  expect(await history.rank([client, other])).toEqual([
    { client: other, signedOut: false, path: "/" },
    { client, signedOut: false, path: "/old" },
  ]);
});
