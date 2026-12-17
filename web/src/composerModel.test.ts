import { describe, expect, it } from "vitest";
import {
  composerReady,
  makeComposer,
  reduceComposer,
  type ComposerEvent,
  type ComposerModel,
  type ComposerRequest,
  type PendingSeal,
  type ServerComposer,
} from "./composerModel";
import type {
  DraftSaveTrigger,
  DraftUpdatedMessage,
} from "./generated/protocol";

const tid = 42;
const image = { id: "image", name: "image.png", media_type: "image/png" };

function server(
  rev: number,
  text: string,
  outboxIds: string[] = [],
  imageIds: string[] = [],
): ServerComposer {
  return { rev, text, outboxIds, imageIds };
}

function item(
  id: string,
  text = id,
  fields: Partial<PendingSeal> = {},
): PendingSeal {
  return { id, text, images: [], ...fields };
}

function frame(
  fields: Omit<DraftUpdatedMessage, "type" | "tid">,
): ComposerEvent {
  return { type: "frame", frame: { type: "draft_updated", tid, ...fields } };
}

type ExpectedEffect =
  | { type: "write"; request: Partial<ComposerRequest> }
  | { type: "toast"; reason: string };

function write(fields: Partial<ComposerRequest>): ExpectedEffect {
  return { type: "write", request: { tid, ...fields } };
}

function set(
  base_rev: number,
  content: string,
  trigger: DraftSaveTrigger = "edit",
) {
  return write({ type: "set_draft", base_rev, content, trigger });
}

function seal(base_rev: number, queued: PendingSeal, composer: string) {
  return write({
    type: "seal_draft",
    base_rev,
    item_id: queued.id,
    text: queued.text,
    image_ids: queued.images.map(({ id }) => id),
    composer,
  });
}

function editor(initial: ComposerModel = makeComposer(true)) {
  let model = initial;
  let sequence = 0;
  let lastWrite: ComposerRequest | undefined;
  const dispatch = (
    event: ComposerEvent,
    expected: readonly ExpectedEffect[] = [],
  ) => {
    const correlation_id = String(++sequence);
    const result = reduceComposer(model, event, correlation_id);
    expect(result.effects).toEqual(
      expected.map((effect) =>
        effect.type === "write"
          ? { ...effect, request: { ...effect.request, correlation_id } }
          : effect,
      ),
    );
    const write = result.effects.find((effect) => effect.type === "write");
    if (write) lastWrite = write.request;
    model = result.model;
    return result;
  };
  return {
    dispatch,
    get model() {
      return model;
    },
    edit(text: string) {
      dispatch({ type: "edit", text });
    },
    flush(
      expected: readonly ExpectedEffect[] = [],
      trigger: "edit" | "blur" | "pagehide" = "edit",
    ) {
      dispatch({ type: "flush", trigger }, expected);
    },
    press(queued: PendingSeal, expected: readonly ExpectedEffect[] = []) {
      dispatch({ type: "press", item: queued }, expected);
    },
    refuse(error: string, expected: readonly ExpectedEffect[] = []) {
      dispatch(
        { type: "refused", correlation: model.op!.correlation, error },
        expected,
      );
    },
    echo(rev: number, expected: readonly ExpectedEffect[] = []) {
      const op = model.op!;
      const request = lastWrite!;
      const text =
        request.type === "set_draft"
          ? (request.content ?? "")
          : request.composer;
      dispatch(
        frame({ op: op.kind, rev, text, correlation_id: op.correlation }),
        expected,
      );
    },
  };
}

function bound(base: ServerComposer = server(1, "")) {
  return editor({ ...makeComposer(true, tid), base, local: base.text });
}

describe("composer transitions", () => {
  it("seals immediately, clears local and retains one pending item until its echo", () => {
    const view = bound(server(1, "prompt", [], [image.id]));
    const pressed = item("send", "prompt", { images: [image] });
    expect(composerReady(view.model)).toBe(true);
    view.press(pressed, [seal(1, pressed, "")]);
    expect(view.model.local).toBe("");
    expect(view.model.op).toMatchObject({ kind: "seal", item: pressed });
    expect(composerReady(view.model)).toBe(false);
    view.edit("after press");
    view.flush();
    view.echo(2, [set(2, "after press")]);
    expect(composerReady(view.model)).toBe(false);
    view.echo(3);
    expect(composerReady(view.model)).toBe(true);
  });

  it.each([
    makeComposer(true),
    makeComposer(true, tid),
    makeComposer(false, tid),
  ])("requires a connected task with an authoritative entry", (model) => {
    expect(composerReady(model)).toBe(false);
    expect(() =>
      reduceComposer(model, { type: "press", item: item("send") }, "press"),
    ).toThrow("Cannot seal before the composer is ready");
  });

  it("saves A after the receipt for an intervening B write", () => {
    const view = bound(server(1, "A"));
    view.edit("B");
    view.flush([set(1, "B")]);
    view.edit("A");
    view.flush();
    view.echo(2, [set(2, "A")]);
    view.echo(3);
    expect(view.model.local).toBe("A");
  });

  it("adopts peer sets only while clean", () => {
    const view = bound(server(1, "initial"));
    view.dispatch(frame({ op: "set", rev: 2, text: "peer" }));
    expect(view.model.local).toBe("peer");
    view.edit("local");
    view.dispatch(frame({ op: "set", rev: 3, text: "another peer edit" }));
    expect(view.model.local).toBe("local");
    view.flush([set(3, "local")]);
  });

  it("retries a seal after a peer seal without changing the frozen payload", () => {
    const view = bound();
    const queued = item("send");
    view.press(queued, [seal(1, queued, "")]);
    view.edit("after send");
    view.dispatch(
      frame({
        op: "seal",
        rev: 2,
        text: "peer",
        outbox: [
          { id: "peer", text: "peer prompt", images: [], state: "queued" },
        ],
      }),
    );
    expect(view.model.op).toMatchObject({ kind: "seal", item: queued });
    view.refuse("draft_conflict", [seal(2, queued, "after send")]);
    expect(view.model.base?.outboxIds).toEqual(["peer"]);
  });

  it.each(["recall", "return"] as const)(
    "adopts the exact server %s when clean",
    (op) => {
      const view = bound(server(1, "\u0085draft"));
      const text = "returned\n\ndraft";
      view.dispatch(frame({ op, rev: 2, text, prefix: "returned" }));
      expect(view.model.local).toBe(text);
    },
  );

  it.each(["recall", "return"] as const)(
    "prepends a dirty %s and signals the editor",
    (op) => {
      const view = bound(server(1, "base"));
      view.edit("local");
      const result = view.dispatch(
        frame({ op, rev: 2, text: "returned\n\nbase", prefix: "returned" }),
        [set(2, "returned\n\nlocal")],
      );
      expect(result.prepended).toBe(true);
      expect(view.model.local).toBe("returned\n\nlocal");
    },
  );

  it.each(["drain", "sent"] as const)("updates only the outbox on %s", (op) => {
    const view = bound(server(1, "base", ["previous"]));
    view.edit("local");
    view.flush([set(1, "local")]);
    const before = view.model;
    view.dispatch(frame({ op, rev: 1, text: "base", outbox: [] }));
    expect(view.model).toEqual({ ...before, base: server(1, "base") });
  });

  it("retries a conflicting set against the peer revision with its save trigger", () => {
    const view = bound();
    view.edit("local");
    view.flush([set(1, "local", "blur")], "blur");
    view.dispatch(frame({ op: "set", rev: 2, text: "peer" }));
    view.refuse("draft_conflict", [set(2, "local", "blur")]);
  });

  it.each(["caption", ""])(
    "filters a conflicting seal's missing image with caption %j",
    (caption) => {
      const view = bound(server(1, "", [], [image.id]));
      const queued = item("send", caption, { images: [image] });
      view.press(queued, [seal(1, queued, "")]);
      view.dispatch(
        frame({
          op: "seal",
          rev: 2,
          text: "",
          draft_images: { seq: 1, images: [] },
        }),
      );
      const filtered = { ...queued, images: [] };
      view.refuse("draft_conflict", [
        { type: "toast", reason: "A pending image could not be attached" },
        ...(caption ? [seal(2, filtered, "")] : []),
      ]);
      expect(view.model.op?.kind).toBe(caption ? "seal" : undefined);
    },
  );

  it("restores a definitively refused seal ahead of later typing and saves it", () => {
    const view = bound(server(1, "prompt"));
    const pressed = item("send", "prompt");
    view.press(pressed, [seal(1, pressed, "")]);
    view.edit("new typing");
    view.refuse("paused", [
      { type: "toast", reason: "paused" },
      set(1, "prompt\n\nnew typing"),
    ]);
    expect(view.model.local).toBe("prompt\n\nnew typing");
    expect(view.model.op?.kind).toBe("set");
  });

  it("keeps local text after a definitive set refusal", () => {
    const view = bound();
    view.edit("typed");
    view.flush([set(1, "typed")]);
    view.refuse("paused", [{ type: "toast", reason: "paused" }]);
    expect(view.model.local).toBe("typed");
    expect(composerReady(view.model)).toBe(true);
  });

  it("rejects a draft frame before the task entry", () => {
    const view = editor(makeComposer(true, tid));
    expect(() =>
      view.dispatch(frame({ op: "set", rev: 1, text: "early" })),
    ).toThrow("Composer frame before task entry");
  });
});

describe("composer recovery", () => {
  function reconnect(
    view: ReturnType<typeof editor>,
    snapshot: ServerComposer,
    local: string,
  ) {
    view.dispatch({ type: "disconnect" });
    expect(view.model.op).toBeUndefined();
    view.dispatch({ type: "disconnect" });
    view.dispatch(
      { type: "recover", snapshot },
      local === snapshot.text ? [] : [set(snapshot.rev, local, "recovery")],
    );
    expect(view.model.local).toBe(local);
  }

  it("keeps both texts when a clean composer cannot explain the snapshot", () => {
    reconnect(bound(server(1, "old")), server(2, "peer"), "peer\n\nold");
  });

  it("prepends the returned prefix to unsaved local edits", () => {
    const view = bound(server(1, "old"));
    view.edit("local");
    reconnect(view, server(2, "returned\n\nold"), "returned\n\nlocal");
  });

  it("persists a return applied after an unacknowledged set", () => {
    const view = bound(server(4, "acknowledged text", ["item"]));
    view.edit("committed edit");
    view.flush([set(4, "committed edit")]);
    view.edit("later typing");
    reconnect(
      view,
      server(6, "returned prompt\n\ncommitted edit"),
      "returned prompt\n\nlater typing",
    );
    view.echo(7);
    expect(view.model.base?.text).toBe("returned prompt\n\nlater typing");
  });

  it("keeps newer typing when the snapshot already contains its outstanding set", () => {
    const view = bound(server(4, ""));
    view.edit("committed edit");
    view.flush([set(4, "committed edit")]);
    view.edit("later typing");
    reconnect(view, server(5, "committed edit"), "later typing");
  });

  it("prefers the outstanding set over a longer acknowledged-base match", () => {
    const view = bound(server(4, "tail", ["item"]));
    view.edit("extra\n\ntail");
    view.flush([set(4, "extra\n\ntail")]);
    view.edit("later typing");
    reconnect(
      view,
      server(6, "returned\n\nextra\n\ntail"),
      "returned\n\nlater typing",
    );
  });

  it("keeps both texts if no candidate explains the snapshot", () => {
    const view = bound(server(1, "old"));
    view.edit("local");
    reconnect(view, server(2, "unrelated"), "unrelated\n\nlocal");
  });

  it("saves the returned text and follow-up when a seal retry never lands", () => {
    const view = bound(server(4, "prompt", ["earlier"]));
    const pressed = item("send", "prompt");
    view.press(pressed, [seal(4, pressed, "")]);
    view.edit("follow-up");
    view.dispatch(
      frame({
        op: "return",
        rev: 5,
        text: "returned\n\nprompt",
        prefix: "returned",
        outbox: [],
      }),
    );
    view.refuse("draft_conflict", [seal(5, pressed, "returned\n\nfollow-up")]);

    reconnect(view, server(5, "returned\n\nprompt"), "returned\n\nfollow-up");
    view.echo(6);
  });

  it("uses the empty seal result to recover returned items before later typing", () => {
    const view = bound(server(4, "saved draft", ["first"]));
    const pressed = item("second", "second prompt");
    view.press(pressed, [seal(4, pressed, "")]);
    view.edit("later typing");
    reconnect(
      view,
      server(6, "first prompt\n\nsecond prompt"),
      "first prompt\n\nsecond prompt\n\nlater typing",
    );
  });

  it("recovers a saved prompt ahead of later typing when the seal never arrived", () => {
    const view = bound(server(4, "saved draft"));
    const pressed = item("send", "saved draft");
    view.press(pressed, [seal(4, pressed, "")]);
    view.edit("later typing");
    reconnect(view, server(4, "saved draft"), "saved draft\n\nlater typing");
  });

  it("uses the resulting set before the empty acknowledged base after recall", () => {
    const view = bound(server(4, "", ["item"]));
    view.edit("Old");
    view.flush([set(4, "Old")]);
    view.edit("New");
    reconnect(view, server(6, "recalled\n\nOld"), "recalled\n\nNew");
  });

  it.each(["", "saved draft"])(
    "adopts the server text after a lost seal: %j",
    (serverText) => {
      const view = bound(server(1, "saved draft"));
      const pressed = item("send", "saved draft");
      view.press(pressed, [seal(1, pressed, "")]);
      reconnect(view, server(2, serverText), serverText);
      expect(view.model.op).toBeUndefined();
    },
  );
});
