import assert from "node:assert/strict";
import type { DisplayMessage } from "../../web/src/types";
import type { TestBackend } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import { rawSource } from "../lib/raw-source";

type NativeNotification = {
  method?: string;
  params?: { turn?: { itemsView?: string } };
};

type CodexSource = NativeNotification & {
  cydo_primary?: NativeNotification;
  cydo_attached?: NativeNotification[];
  itemsView?: string;
  startedAtMs?: unknown;
  item?: unknown;
};

function messageSources(
  backend: TestBackend,
  tid: number,
  messages: DisplayMessage[],
) {
  const seqs = messages.flatMap(({ seq }) => seq ?? []);
  return Promise.all(
    seqs.map(
      async (seq) => (await rawSource(backend, tid, seq)) as CodexSource | null,
    ),
  );
}

// Checks the Codex app-server wire text in View source.
harnessTest(
  "Codex View source keeps unmodeled native fields",
  {
    only: ["codex"],
    because: "Checks the Codex app-server wire text in View source",
    cydoConfig: `
default_agent: codex
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  codex:
    model_aliases:
      large: codex-mini-latest
`,
  },
  async ({ client, backend, agentType }) => {
    const ownerTid = await client.createTask(
      agentType,
      "spawn child reply with child-wire-probe",
      undefined,
      "blank",
    );
    await client.waitForTurnIdle(ownerTid, undefined, (task) =>
      task.messages.some((message) => message.type === "result"),
    );
    const owner = client.tasks.get(ownerTid);
    assert.ok(owner);
    const ownerSources = await messageSources(
      backend,
      ownerTid,
      owner.messages.filter((message) => message.type === "result"),
    );
    const completion = ownerSources.find(
      (source) => source?.method === "turn/completed",
    );
    assert.ok(completion, "owner result has its live Codex completion");
    assert.equal(completion.params?.turn?.itemsView, "summary");
    assert.ok(!Object.hasOwn(completion, "jsonrpc"));

    const child = await client.waitFor("Codex child task", () =>
      [...client.tasks.values()].find(
        (task) =>
          task.parentTid === ownerTid && task.resourceKind === "codex_thread",
      ),
    );
    const childTid = child.tid;
    assert.ok(childTid !== null);
    await client.waitForTurnIdle(
      childTid,
      undefined,
      (task) => task.messages.some((message) => message.type === "result"),
    );
    const childIdle = client.tasks.get(childTid);
    assert.ok(childIdle);
    const childSources = await messageSources(
      backend,
      childTid,
      childIdle.messages.filter((message) => message.type === "result"),
    );
    const childCompletion = childSources.find(
      (source) => source?.cydo_primary?.method === "turn/completed",
    );
    assert.ok(childCompletion, "child result has its live Codex completion");
    assert.equal(
      childCompletion.cydo_primary?.params?.turn?.itemsView,
      "summary",
    );
    assert.equal(
      childCompletion.cydo_attached?.[0]?.params?.turn?.itemsView,
      "notLoaded",
    );

    client.disconnect();
    await backend.restart();
    await client.reconnect();

    for (const [route, tid] of [
      ["owner", ownerTid],
      ["child", childTid],
    ] as const) {
      const history = await client.reloadHistory(tid);
      const turnSources = await messageSources(
        backend,
        tid,
        history.messages.filter((message) => message.type === "result"),
      );
      assert.ok(
        turnSources.some(
          (source) =>
            source?.itemsView === "summary" && !Object.hasOwn(source, "method"),
        ),
        `${route} history result has its Codex turns-list row`,
      );
      const itemSources = await messageSources(
        backend,
        tid,
        history.messages.filter((message) => message.type === "assistant"),
      );
      assert.ok(
        itemSources.some(
          (source) =>
            typeof source?.startedAtMs === "number" &&
            typeof source.item === "object" &&
            source.item !== null,
        ),
        `${route} history message has its Codex items-list entry`,
      );
    }
  },
);
