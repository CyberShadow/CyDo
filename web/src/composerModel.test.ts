import { describe, expect, it } from "vitest";
import {
  composerAcceptsPress,
  makeComposer,
  pendingSeal,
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

function editor(initial: ComposerModel = makeComposer()) {
  let model = initial;
  let connected = true;
  let sequence = 0;
  let lastWrite: ComposerRequest | undefined;
  const dispatch = (
    event: ComposerEvent,
    expected: readonly ExpectedEffect[] = [],
  ) => {
    const correlation_id = String(++sequence);
    if (event.type === "disconnect") connected = false;
    else if (event.type === "recover") connected = true;
    const result = reduceComposer(model, event, correlation_id, connected);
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
    acceptsPress() {
      return composerAcceptsPress(model, connected);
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
      return dispatch(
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
  return editor({ ...makeComposer(tid), base, local: base.text });
}

describe("composer transitions", () => {
  it("seals immediately, clears local and retains one pending item until its echo", () => {
    const view = bound(server(1, "prompt", [], [image.id]));
    const pressed = item("send", "prompt", { images: [image] });
    expect(view.acceptsPress()).toBe(true);
    view.press(pressed, [seal(1, pressed, "")]);
    expect(view.model.local).toBe("");
    expect(view.model.op).toMatchObject({ kind: "seal", item: pressed });
    expect(view.acceptsPress()).toBe(false);
    view.edit("after press");
    view.flush();
    view.echo(2, [set(2, "after press")]);
    expect(view.acceptsPress()).toBe(true);
    view.echo(3);
    expect(view.acceptsPress()).toBe(true);
  });

  it.each([
    { model: makeComposer(), connected: true },
    { model: makeComposer(tid), connected: true },
    { model: { ...makeComposer(tid), base: server(1, "") }, connected: false },
  ])(
    "requires a connected task with an authoritative entry",
    ({ model, connected }) => {
      expect(composerAcceptsPress(model, connected)).toBe(false);
      expect(() =>
        reduceComposer(
          model,
          { type: "press", item: item("send") },
          "press",
          connected,
        ),
      ).toThrow("Cannot accept Send before the composer is ready");
    },
  );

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
    view.refuse("Task is paused", [
      { type: "toast", reason: "Task is paused" },
      set(1, "prompt\n\nnew typing"),
    ]);
    expect(view.model.local).toBe("prompt\n\nnew typing");
    expect(view.model.op?.kind).toBe("set");
  });

  it("restores a queued Send when its seal conflicts after End", () => {
    const view = bound();
    const pressed = item("send", "prompt");
    view.edit(pressed.text);
    view.flush([set(1, pressed.text)]);
    view.press(pressed);
    view.echo(2, [seal(2, pressed, "")]);
    view.edit("later typing");
    view.dispatch({ type: "end" });
    expect(pendingSeal(view.model)).toBe(pressed);
    view.dispatch(
      frame({
        op: "recall",
        rev: 3,
        text: "returned\n\nprompt",
        prefix: "returned",
      }),
    );
    const restored = "prompt\n\nreturned\n\nlater typing";
    const result = view.refuse("draft_conflict", [
      { type: "toast", reason: "draft_conflict" },
      set(3, restored),
    ]);
    expect(result.prepended).toBe(true);
    expect(view.model.local).toBe(restored);
    expect(pendingSeal(view.model)).toBeUndefined();
  });

  it("keeps local text after a definitive set refusal", () => {
    const view = bound();
    view.edit("typed");
    view.flush([set(1, "typed")]);
    view.refuse("Task is paused", [
      { type: "toast", reason: "Task is paused" },
    ]);
    expect(view.model.local).toBe("typed");
    expect(view.acceptsPress()).toBe(true);
  });

  it("rejects a draft frame before the task entry", () => {
    const view = editor(makeComposer(tid));
    expect(() =>
      view.dispatch(frame({ op: "set", rev: 1, text: "early" })),
    ).toThrow("Composer frame before task entry");
  });
});

describe("Send behind an outstanding save", () => {
  const pressed = item("send", "prompt");

  function saving(base: ServerComposer = server(1, "")) {
    const view = bound(base);
    view.edit(pressed.text);
    view.flush([set(base.rev, pressed.text)]);
    return view;
  }

  it("accepts one press and waits for the matching save echo", () => {
    const view = saving();
    expect(view.acceptsPress()).toBe(true);
    view.press(pressed);
    expect(view.model.local).toBe("");
    expect(pendingSeal(view.model)).toEqual(pressed);
    expect(view.acceptsPress()).toBe(false);
    view.echo(2, [seal(2, pressed, "")]);
    view.echo(3);
    expect(pendingSeal(view.model)).toBeUndefined();
  });

  it("carries later typing in the seal ahead of any further save", () => {
    const view = saving();
    view.press(pressed);
    view.edit("later typing");
    view.flush();
    view.echo(2, [seal(2, pressed, "later typing")]);
    view.echo(3);
    expect(view.model.local).toBe("later typing");
  });

  it("seals at the peer revision when the outstanding save conflicts", () => {
    const view = saving();
    view.press(pressed);
    view.edit("later typing");
    view.dispatch(frame({ op: "set", rev: 2, text: "peer" }));
    view.refuse("draft_conflict", [seal(2, pressed, "later typing")]);
  });

  it("drops a removed image when the queued seal itself conflicts", () => {
    const view = saving(server(1, "", [], [image.id]));
    const withImage = { ...pressed, images: [image] };
    view.press(withImage);
    view.dispatch(
      frame({
        op: "set",
        rev: 2,
        text: "peer",
        draft_images: { seq: 1, images: [] },
      }),
    );
    view.refuse("draft_conflict", [seal(2, withImage, "")]);
    view.refuse("draft_conflict", [
      { type: "toast", reason: "A pending image could not be attached" },
      seal(2, pressed, ""),
    ]);
  });

  it("restores and saves the pressed text before later typing on refusal", () => {
    const view = saving();
    view.press(pressed);
    view.edit("later typing");
    const result = view.refuse("validation", [
      { type: "toast", reason: "validation" },
      set(1, "prompt\n\nlater typing"),
    ]);
    expect(result.prepended).toBe(true);
    expect(view.model.local).toBe("prompt\n\nlater typing");
    expect(pendingSeal(view.model)).toBeUndefined();
  });

  it.each([
    { scenario: "the save landed", base: "", snapshot: server(2, "prompt") },
    { scenario: "the first save was lost", base: "", snapshot: server(1, "") },
    {
      scenario: "a save after a partial draft was lost",
      base: "pro",
      snapshot: server(1, "pro"),
    },
  ])(
    "restores the text once after disconnect when $scenario",
    ({ base, snapshot }) => {
      const view = saving(server(1, base, [], [image.id]));
      view.press({ ...pressed, images: [image] });
      view.edit("later typing");
      view.dispatch({ type: "disconnect" });
      expect(pendingSeal(view.model)).toBeUndefined();
      view.dispatch({ type: "recover", snapshot }, [
        set(snapshot.rev, "prompt\n\nlater typing", "recovery"),
      ]);
      expect(view.model.local).toBe("prompt\n\nlater typing");
    },
  );

  it("rejects a second press while one is queued", () => {
    const view = saving();
    view.press(pressed);
    expect(() => {
      view.press(item("second"));
    }).toThrow("Cannot accept Send before the composer is ready");
    view.echo(2, [seal(2, pressed, "")]);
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

  it.each(["peer", "", "old extended", "returned\n\nold"])(
    "adopts server text %j without writing from a clean composer",
    (text) => {
      reconnect(bound(server(1, "old")), server(2, text), text);
    },
  );

  it("adopts a saved whitespace draft when no local text was entered", () => {
    reconnect(editor(makeComposer(tid)), server(2, "  "), "  ");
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

  it("recovers a whitespace-only return after an unacknowledged set", () => {
    const view = bound(server(4, "old", ["item"]));
    view.edit("  committed edit");
    view.flush([set(4, "  committed edit")]);
    view.edit("local");
    reconnect(view, server(6, " \n   committed edit"), " \n local");
    view.echo(7);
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

  it("uses the acknowledged draft after a lost clear", () => {
    const view = bound(server(4, "saved draft", ["earlier"]));
    view.edit("");
    view.flush([set(4, "")]);
    view.edit("later typing");

    reconnect(
      view,
      server(5, "returned prompt\n\nsaved draft"),
      "returned prompt\n\nlater typing",
    );
  });

  it("restores a queued prompt ahead of later typing after a lost clear", () => {
    const suggestion = "run the tests";
    const view = bound(server(4, suggestion));
    view.edit("");
    view.flush([set(4, "")]);
    view.press(item("send", suggestion));
    view.edit("later typing");

    reconnect(view, server(4, suggestion), "run the tests\n\nlater typing");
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

    reconnect(
      view,
      server(5, "returned\n\nprompt"),
      "prompt\n\nreturned\n\nfollow-up",
    );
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
  it.each([
    {
      scenario: "the server was unchanged",
      base: server(4, "run the tests"),
      snapshot: server(4, "run the tests"),
      expected: "run the tests\n\nlater typing",
    },
    {
      scenario: "a return intervened",
      base: server(4, "run the tests", ["item"]),
      snapshot: server(5, " \n run the tests"),
      expected: " \n run the tests\n\nlater typing",
    },
  ])(
    "restores a queued suggestion once when a whitespace-only save never landed and $scenario",
    ({ base, snapshot, expected }) => {
      const view = bound(base);
      view.edit(" \t\u00a0");
      view.flush([set(4, " \t\u00a0")]);
      view.press(item("send", "run the tests"));
      view.edit("later typing");
      reconnect(view, snapshot, expected);
    },
  );

  it.each([
    { scenario: "and Send was queued", press: true },
    { scenario: "without a queued Send", press: false },
  ])(
    "keeps a deleted paragraph deleted when the shortening save never landed $scenario",
    ({ press }) => {
      const view = bound(server(4, "deleted paragraph\n\nkept"));
      view.edit("kept");
      view.flush([set(4, "kept")]);
      if (press) view.press(item("send", "kept"));
      view.edit(press ? "later typing" : "kept\n\nlater typing");
      reconnect(
        view,
        server(4, "deleted paragraph\n\nkept"),
        "kept\n\nlater typing",
      );
    },
  );

  it("keeps the whole returned item when a clear landed before the return", () => {
    const view = bound(server(4, "draft tail", ["older"]));
    view.edit("");
    view.flush([set(4, "")]);
    view.press(item("send", "suggestion"));
    reconnect(
      view,
      server(6, "older outbox text\n\ndraft tail"),
      "older outbox text\n\ndraft tail\n\nsuggestion",
    );
  });

  it("removes nothing when a shortening save landed and a return followed", () => {
    const view = bound(server(4, "deleted paragraph\n\nkept"));
    view.edit("kept");
    view.flush([set(4, "kept")]);
    view.edit("kept more");
    reconnect(view, server(6, "returned\n\nkept"), "returned\n\nkept more");
  });

  it("restores a queued prompt once when its seal is lost after the save landed", () => {
    const view = bound(server(1, ""));
    view.edit("promp");
    view.flush([set(1, "promp")]);
    const pressed = item("send", "prompt");
    view.press(pressed);
    view.edit("later typing");
    view.echo(2, [seal(2, pressed, "later typing")]);
    reconnect(view, server(2, "promp"), "prompt\n\nlater typing");
  });

  it("restores the pressed text, not the older save, when a seal is lost", () => {
    const view = bound(server(1, "old saved"));
    view.edit("new prompt");
    const pressed = item("send", "new prompt");
    view.press(pressed, [seal(1, pressed, "")]);
    reconnect(view, server(1, "old saved"), "new prompt");
  });

  it("restores a lost seal behind a return that landed meanwhile", () => {
    const view = bound(server(4, "prompt"));
    const pressed = item("send", "prompt");
    view.press(pressed, [seal(4, pressed, "")]);
    view.edit("later typing");
    reconnect(
      view,
      server(5, "returned\n\nprompt"),
      "returned\n\nprompt\n\nlater typing",
    );
  });

  it("rejects a snapshot older than the acknowledged draft", () => {
    const view = bound(server(4, "draft"));
    view.dispatch({ type: "disconnect" });
    expect(() =>
      reduceComposer(
        view.model,
        { type: "recover", snapshot: server(3, "draft") },
        "x",
        true,
      ),
    ).toThrow("Draft revision went backwards");
  });
});
