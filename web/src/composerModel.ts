import type {
  DraftImage,
  DraftSaveTrigger,
  DraftUpdatedMessage,
  SealDraftRequest,
  SetDraftRequest,
} from "./generated/protocol";

export type ServerComposer = {
  rev: number;
  text: string;
  outboxIds: readonly string[];
  imageIds: readonly string[];
};

type Op = { correlation: string } & (
  | {
      kind: "set";
      trigger: DraftSaveTrigger;
      content: string;
      queued?: PendingSeal;
    }
  | {
      kind: "seal";
      item: PendingSeal;
      composer: string;
      stopRequested?: true;
    }
);

export type PendingSeal = {
  id: string;
  text: string;
  images: readonly DraftImage[];
};

export type ComposerModel = {
  tid?: number;
  base?: ServerComposer;
  local: string;
  op?: Op;
  saveTrigger?: DraftSaveTrigger;
  interrupted?: Interrupted;
};

// The write in flight at disconnect: `result` is the server text it would
// leave behind; `sealed` is the text a seal was submitting.
type Interrupted = { result: string; sealed?: string };

export type ComposerRequest = SetDraftRequest | SealDraftRequest;
export type ComposerEffect =
  | { type: "write"; request: ComposerRequest }
  | { type: "toast"; reason: string };

export type ComposerEvent =
  | { type: "edit"; text: string }
  | { type: "prepend"; text: string }
  | { type: "flush"; trigger: DraftSaveTrigger }
  | { type: "press"; item: PendingSeal }
  | { type: "end" }
  | { type: "frame"; frame: DraftUpdatedMessage }
  | { type: "images"; ids: readonly string[] }
  | { type: "refused"; correlation: string; error: string }
  | { type: "bind"; tid: number }
  | { type: "entry"; entry: ServerComposer }
  | { type: "recover"; snapshot: ServerComposer }
  | { type: "disconnect" };

export function makeComposer(tid?: number): ComposerModel {
  return { tid, local: "" };
}

export function composerIsClean(model: ComposerModel) {
  return clean(model) && !model.interrupted && !model.saveTrigger;
}

export const normalizeTextareaValue = (text: string) =>
  text.replace(/\r\n?/g, "\n");

// Phobos std.uni.isWhite, also used by the server's strip and stripLeft.
const whitespace =
  "\t\n\v\f\r \u0085\u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000";

function skipLeadingWhitespace(text: string) {
  let index = 0;
  while (index < text.length && whitespace.includes(text[index]!)) index++;
  return index;
}

export const hasNonblankText = (text: string) =>
  skipLeadingWhitespace(text) < text.length;

export const trimStartD = (text: string) =>
  text.slice(skipLeadingWhitespace(text));

export function trimEndD(text: string) {
  let end = text.length;
  while (end > 0 && whitespace.includes(text[end - 1]!)) end--;
  return text.slice(0, end);
}

export const trimD = (text: string) => trimEndD(trimStartD(text));

export function prepend(prefix: string, local: string) {
  prefix = normalizeTextareaValue(prefix);
  local = normalizeTextareaValue(local);
  if (prefix === "") return local;
  if (!hasNonblankText(prefix)) return prefix + local;
  const tail = trimStartD(local);
  return tail ? trimEndD(prefix) + "\n\n" + tail : prefix;
}

function clean(model: ComposerModel) {
  return model.op === undefined && model.local === model.base?.text;
}

export function composerAcceptsPress(
  model: ComposerModel | undefined,
  connected: boolean,
) {
  return (
    connected &&
    model?.tid !== undefined &&
    !!model.base &&
    (!model.op || (model.op.kind === "set" && !model.op.queued))
  );
}

export function pendingSeal(
  model: ComposerModel | undefined,
): PendingSeal | undefined {
  const op = model?.op;
  return op?.kind === "seal" ? op.item : op?.queued;
}

// The prefix the server's own writes (returns and recalls) prepended to
// `from` to produce `to`, or undefined if they cannot have produced it.
function prependedTo(from: string, to: string) {
  if (to === from) return "";
  if (to.endsWith(from)) {
    const prefix = to.slice(0, to.length - from.length);
    if (!hasNonblankText(prefix) && prepend(prefix, from) === to) return prefix;
  }
  if (!hasNonblankText(from)) return prepend(to, from) === to ? to : undefined;
  const suffix = "\n\n" + trimStartD(from);
  if (!to.endsWith(suffix)) return undefined;
  const prefix = to.slice(0, -suffix.length);
  return prepend(prefix, from) === to ? prefix : undefined;
}

function recover(
  model: ComposerModel,
  snapshot: ServerComposer,
): ComposerModel {
  const { base, interrupted } = model;
  let local = model.local;
  if (!base) {
    local = local === "" ? snapshot.text : prepend(snapshot.text, local);
  } else {
    const writes = snapshot.rev - base.rev;
    if (writes < 0) throw new Error("Draft revision went backwards");
    if (clean(model) && !interrupted)
      return {
        ...model,
        base: snapshot,
        local: snapshot.text,
        saveTrigger: undefined,
      };

    // Our write carried base.rev, so if it landed it was the first write.
    let landedPrefix: string | undefined;
    if (interrupted) {
      if (writes === 1 && snapshot.text === interrupted.result)
        landedPrefix = "";
      else if (writes > 1)
        landedPrefix = prependedTo(interrupted.result, snapshot.text);
    }
    if (landedPrefix !== undefined) {
      local = prepend(landedPrefix, local);
    } else {
      if (interrupted?.sealed !== undefined)
        local = prepend(interrupted.sealed, local);
      local = prepend(
        prependedTo(base.text, snapshot.text) ?? snapshot.text,
        local,
      );
    }
  }
  return {
    ...model,
    local,
    base: snapshot,
    op: undefined,
    interrupted: undefined,
    saveTrigger: "recovery",
  };
}

export function reduceComposer(
  model: ComposerModel,
  event: ComposerEvent,
  correlation: string,
  connected: boolean,
): {
  model: ComposerModel;
  effects: readonly ComposerEffect[];
  prepended: boolean;
} {
  const effects: ComposerEffect[] = [];
  let prepended = false;
  const seal = (item: PendingSeal, composer: string) => {
    const baseRev = model.base!.rev;
    effects.push({
      type: "write",
      request: {
        type: "seal_draft",
        tid: model.tid!,
        base_rev: baseRev,
        correlation_id: correlation,
        item_id: item.id,
        text: item.text,
        image_ids: item.images.map(({ id }) => id),
        composer,
      },
    });
    model = {
      ...model,
      saveTrigger: undefined,
      op: { kind: "seal", correlation, item, composer },
    };
  };
  switch (event.type) {
    case "edit":
      model = { ...model, local: normalizeTextareaValue(event.text) };
      break;
    case "prepend":
      model = {
        ...model,
        local: prepend(event.text, model.local),
        saveTrigger: "recovery",
      };
      prepended = true;
      break;
    case "flush":
      model = { ...model, saveTrigger: event.trigger };
      break;
    case "press":
      if (!composerAcceptsPress(model, connected))
        throw new Error("Cannot accept Send before the composer is ready");
      model = { ...model, local: "" };
      if (model.op?.kind === "set") {
        model = { ...model, op: { ...model.op, queued: event.item } };
      } else {
        seal(event.item, model.local);
      }
      break;
    case "end": {
      const { op } = model;
      if (op?.kind === "seal") {
        if (!op.stopRequested)
          model = { ...model, op: { ...op, stopRequested: true } };
        break;
      }
      if (!op?.queued) break;
      model = {
        ...model,
        local: prepend(op.queued.text, model.local),
        op: { ...op, queued: undefined },
        saveTrigger: "edit",
      };
      prepended = true;
      break;
    }
    case "frame": {
      const { frame } = event;
      const base = model.base;
      if (!base) throw new Error("Composer frame before task entry");
      const next = {
        ...base,
        outboxIds: frame.outbox?.map(({ id }) => id) ?? base.outboxIds,
        imageIds:
          frame.draft_images?.images.map(({ id }) => id) ?? base.imageIds,
      };
      if (frame.op === "sent" || frame.op === "drain") {
        model = { ...model, base: next };
        break;
      }
      if (frame.rev <= base.rev) break;
      next.rev = frame.rev;
      next.text = normalizeTextareaValue(frame.text);
      const op = model.op;
      if (op && frame.correlation_id === op.correlation) {
        model = {
          ...model,
          op: undefined,
          base: next,
        };
        if (op.kind === "set" && op.queued) {
          if (connected) seal(op.queued, model.local);
          else {
            model = { ...model, local: prepend(op.queued.text, model.local) };
            prepended = true;
          }
        }
      } else {
        prepended = frame.op === "recall" || frame.op === "return";
        const pristine = clean(model);
        model = {
          ...model,
          base: next,
          local: pristine
            ? next.text
            : prepended
              ? prepend(frame.prefix ?? "", model.local)
              : model.local,
          saveTrigger: prepended && !pristine ? "edit" : model.saveTrigger,
        };
      }
      break;
    }
    case "images":
      if (model.base)
        model = { ...model, base: { ...model.base, imageIds: event.ids } };
      break;
    case "refused": {
      const op = model.op;
      // A conflict is retried. Without a connection the write stays in flight,
      // for the disconnect that follows to mark as interrupted.
      if (
        op?.correlation !== event.correlation ||
        (!connected && event.error === "draft_conflict")
      )
        break;
      model = { ...model, op: undefined };
      if (
        event.error === "draft_conflict" &&
        !(op.kind === "seal" && op.stopRequested)
      ) {
        if (op.kind === "seal") {
          const images = op.item.images.filter(({ id }) =>
            model.base!.imageIds.includes(id),
          );
          if (images.length < op.item.images.length)
            effects.push({
              type: "toast",
              reason: "A pending image could not be attached",
            });
          if (op.item.text || images.length)
            seal({ ...op.item, images }, model.local);
        } else if (op.queued) {
          seal(op.queued, model.local);
        } else {
          model = { ...model, saveTrigger: op.trigger };
        }
      } else {
        effects.push({ type: "toast", reason: event.error });
        const item = op.kind === "seal" ? op.item : op.queued;
        if (item) {
          model = {
            ...model,
            local: prepend(item.text, model.local),
            saveTrigger: "edit",
          };
          prepended = true;
        } else {
          model = { ...model, saveTrigger: undefined };
        }
      }
      break;
    }
    case "bind":
      model = { ...model, tid: event.tid, saveTrigger: "controlled_edit" };
      break;
    case "entry":
      model = model.base
        ? {
            ...model,
            base: {
              ...model.base,
              outboxIds: event.entry.outboxIds,
              imageIds: event.entry.imageIds,
            },
          }
        : { ...model, base: event.entry };
      break;
    case "recover":
      model = recover(model, event.snapshot);
      break;
    case "disconnect": {
      const { op } = model;
      if (!op) break;
      const queued = op.kind === "set" ? op.queued : undefined;
      model = {
        ...model,
        interrupted:
          op.kind === "set"
            ? { result: op.content }
            : { result: op.composer, sealed: op.item.text },
        local: queued ? prepend(queued.text, model.local) : model.local,
        op: undefined,
      };
      break;
    }
  }

  const { base, tid, local, saveTrigger, op } = model;
  if (!connected || tid === undefined || !base || op)
    return { model, effects, prepended };
  const identity = { tid, base_rev: base.rev, correlation_id: correlation };
  if (saveTrigger && local !== base.text) {
    effects.push({
      type: "write",
      request: {
        ...identity,
        type: "set_draft",
        content: local,
        trigger: saveTrigger,
      },
    });
    model = {
      ...model,
      saveTrigger: undefined,
      op: {
        kind: "set",
        content: local,
        correlation,
        trigger: saveTrigger,
      },
    };
  } else if (saveTrigger) {
    model = { ...model, saveTrigger: undefined };
  }
  return { model, effects, prepended };
}
