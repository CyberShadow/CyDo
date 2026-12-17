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
  | { kind: "set"; trigger: DraftSaveTrigger; content: string }
  | { kind: "seal"; item: PendingSeal; composer: string }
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
  connected: boolean;
  interruptedComposer?: string;
};

export type ComposerRequest = SetDraftRequest | SealDraftRequest;
export type ComposerEffect =
  | { type: "write"; request: ComposerRequest }
  | { type: "toast"; reason: string };

export type ComposerEvent =
  | { type: "edit"; text: string }
  | { type: "prepend"; text: string }
  | { type: "flush"; trigger: DraftSaveTrigger }
  | { type: "press"; item: PendingSeal }
  | { type: "frame"; frame: DraftUpdatedMessage }
  | { type: "images"; ids: readonly string[] }
  | { type: "refused"; correlation: string; error: string }
  | { type: "bind"; tid: number }
  | { type: "entry"; entry: ServerComposer }
  | { type: "recover"; snapshot: ServerComposer }
  | { type: "disconnect" };

export function makeComposer(connected: boolean, tid?: number): ComposerModel {
  return { tid, local: "", connected };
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

export const hasDraftText = (text: string) =>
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
  if (!trimD(prefix)) return local;
  const tail = trimStartD(local);
  return tail ? trimEndD(prefix) + "\n\n" + tail : prefix;
}

function clean(model: ComposerModel) {
  return model.op === undefined && model.local === model.base?.text;
}

export function composerReady(model: ComposerModel | undefined) {
  return (
    !!model?.connected && model.tid !== undefined && !!model.base && !model.op
  );
}

function recover(
  model: ComposerModel,
  snapshot: ServerComposer,
): ComposerModel {
  let prefix = snapshot.text;
  for (const candidate of [model.interruptedComposer, model.base?.text]) {
    if (candidate === undefined) continue;
    if (snapshot.text === candidate) {
      prefix = "";
      break;
    }
    const tail = trimStartD(candidate);
    const suffix = "\n\n" + tail;
    if (!tail) break;
    if (!snapshot.text.endsWith(suffix)) continue;
    const match = snapshot.text.slice(0, -suffix.length);
    if (prepend(match, candidate) !== snapshot.text) continue;
    prefix = match;
    break;
  }
  return {
    ...model,
    local: prepend(prefix, model.local),
    base: snapshot,
    op: undefined,
    connected: true,
    interruptedComposer: undefined,
    saveTrigger: "recovery",
  };
}

export function reduceComposer(
  model: ComposerModel,
  event: ComposerEvent,
  correlation: string,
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
      if (!composerReady(model))
        throw new Error("Cannot seal before the composer is ready");
      model = { ...model, local: "" };
      seal(event.item, "");
      break;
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
      if (model.op && frame.correlation_id === model.op.correlation) {
        model = {
          ...model,
          op: undefined,
          base: next,
        };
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
      if (op?.correlation !== event.correlation) break;
      model = { ...model, op: undefined };
      if (event.error === "draft_conflict") {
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
        } else {
          model = { ...model, saveTrigger: op.trigger };
        }
      } else {
        effects.push({ type: "toast", reason: event.error });
        if (op.kind === "seal") {
          model = {
            ...model,
            local: prepend(op.item.text, model.local),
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
    case "disconnect":
      if (!model.connected) break;
      model = {
        ...model,
        interruptedComposer:
          model.op?.kind === "set" ? model.op.content : model.op?.composer,
        connected: false,
        op: undefined,
      };
      break;
  }

  const { base, tid, local, saveTrigger, op } = model;
  if (!model.connected || tid === undefined || !base || op)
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
