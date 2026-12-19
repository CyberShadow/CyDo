import { parseNativeUpdateChunks } from "./codexApplyPatch";
import type { FileDiffSource } from "./fileDiff";
import { InputFields, object, oneOf, string, text } from "./inputFields";
import type { BashEditDiff, FileChangePayload, FileEditOp } from "../types";
import {
  hunkFromHeaderCoordinates,
  looksLikePatchText,
  parseApplyPatchSections,
  type ApplyPatchSection,
  parseUnifiedHunks,
  type PatchChunk,
  type PatchHunk,
} from "./patches";

export type NormalizedFileOperation =
  | "add"
  | "update"
  | "delete"
  | "edit"
  | "write"
  | "other";

export interface NormalizedFileChange {
  path: string | null;
  op: NormalizedFileOperation;
  label: string;
  oldText?: string;
  newText?: string;
  content?: string;
  patchText?: string;
  patchHasBody?: boolean;
  patchHunks?: PatchHunk[];
  patchChunks?: PatchChunk[];
  raw: unknown;
}

export function getBashEditDiff(toolResult: unknown): BashEditDiff | null {
  if (
    !toolResult ||
    typeof toolResult !== "object" ||
    Array.isArray(toolResult) ||
    !("bashEditDiff" in toolResult)
  ) {
    return null;
  }
  const value = (toolResult as { bashEditDiff: unknown }).bashEditDiff;
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new Error("Invalid Bash bashEditDiff result");
  }
  const sidecar = value as Record<string, unknown>;
  if (!Array.isArray(sidecar.files) || typeof sidecar.moreFiles !== "number") {
    throw new Error("Invalid Bash bashEditDiff result");
  }
  for (const file of sidecar.files) {
    if (!file || typeof file !== "object" || Array.isArray(file)) {
      throw new Error("Invalid Bash bashEditDiff file");
    }
    const record = file as Record<string, unknown>;
    if (typeof record.filePath !== "string" || !Array.isArray(record.hunks)) {
      throw new Error("Invalid Bash bashEditDiff file");
    }
  }
  return value as BashEditDiff;
}

export function getBashEditDiffFileChanges(
  bashEditDiff: BashEditDiff,
): NormalizedFileChange[] {
  return bashEditDiff.files.map((file) => {
    const op = file.created ? "add" : file.deleted ? "delete" : "update";
    return {
      path: file.filePath,
      op,
      label: op === "add" ? "Add" : op === "delete" ? "Delete" : "Patch",
      patchHunks: file.hunks.map(hunkFromHeaderCoordinates),
      raw: file,
    };
  });
}

const decodeCodexPatchKind = object((fields) => {
  const op = fields.take("type", oneOf("add", "delete", "update"));
  // Codex app-server v2 FileUpdateChange.kind uses PatchChangeKind.
  // The update variant's optional move_path has no destination when null.
  if (op === "update") fields.take("move_path", oneOf(null));
  return op === undefined ? undefined : { op };
});

export function decodeCodexFileChange(raw: unknown):
  | {
      change: NormalizedFileChange;
      diff: string;
      rest: Record<string, unknown>;
      kindRest: Record<string, unknown>;
    }
  | undefined {
  const decoded = decodeCodexChange(raw);
  if (decoded === undefined) return undefined;
  const { path, kind, diff, rest } = decoded;
  const { op } = kind;
  const change: NormalizedFileChange = {
    path,
    op,
    label: { add: "Add", delete: "Delete", update: "Patch" }[op],
    raw,
  };
  if (op === "add") {
    change.oldText = "";
    change.newText = change.content = diff;
  } else if (op === "delete") {
    change.oldText = change.content = diff;
    change.newText = "";
  } else if (looksLikePatchText(diff)) {
    change.patchText = diff;
    change.patchHunks = parseUnifiedHunks(diff) ?? undefined;
  } else {
    change.content = diff;
  }
  return { change, diff, rest, kindRest: kind.rest };
}

const decodeCodexChange = object((fields) => {
  const path = fields.take("path", text);
  const kind = fields.take("kind", decodeCodexPatchKind);
  const diff = fields.take("diff", string);
  if (path === undefined || kind === undefined || diff === undefined)
    return undefined;
  return { path, kind, diff };
});

export function parseCodexFileChanges(input: Record<string, unknown>): {
  changes: NormalizedFileChange[];
  unparsed: unknown[];
} {
  const changes: NormalizedFileChange[] = [];
  const unparsed: unknown[] = [];
  if (Array.isArray(input.changes)) {
    for (const raw of input.changes) {
      const decoded = decodeCodexFileChange(raw);
      if (decoded === undefined) unparsed.push(raw);
      else changes.push(decoded.change);
    }
  }
  return { changes, unparsed };
}

export function decodeApplyPatchInput(
  fields: InputFields,
): { patchText: string; changes: NormalizedFileChange[] } | undefined {
  const patchText =
    fields.take("input", text) ??
    fields.take("patchText", text) ??
    fields.take("patch", text) ??
    fields.take("diff", text);
  return patchText === undefined
    ? undefined
    : { patchText, changes: applyPatchChanges(patchText) };
}

export function applyPatchChanges(patchText: string): NormalizedFileChange[] {
  return normalizeApplyPatchSections(parseApplyPatchSections(patchText));
}

export function getApplyPatchFileChanges(
  input: Record<string, unknown>,
): NormalizedFileChange[] {
  return decodeApplyPatchInput(new InputFields(input))?.changes ?? [];
}

function normalizeApplyPatchSections(
  sections: ApplyPatchSection[],
): NormalizedFileChange[] {
  return sections.map((section) => ({
    path: section.path,
    op: section.op,
    label:
      section.op === "add"
        ? "Add"
        : section.op === "delete"
          ? "Delete"
          : "Patch",
    content:
      section.op === "add"
        ? (section.addedContent ?? "")
        : section.op === "delete"
          ? ""
          : undefined,
    patchText: section.patchText,
    patchHasBody: section.hasBody,
    patchHunks:
      section.format === "unified" && section.op !== "add"
        ? (parseUnifiedHunks(section.patchText) ?? undefined)
        : undefined,
    patchChunks:
      section.format === "native" && section.op === "update"
        ? (parseNativeUpdateChunks(section.patchText) ?? undefined)
        : undefined,
    raw: section,
  }));
}

export function getNormalizedFilePaths(
  changes: NormalizedFileChange[],
): string[] {
  const paths: string[] = [];
  const seen = new Set<string>();
  for (const change of changes) {
    const path = change.path;
    if (!path || seen.has(path)) continue;
    seen.add(path);
    paths.push(path);
  }
  return paths;
}

export function fileEditPayloadFromNormalizedChange(
  change: NormalizedFileChange,
): FileChangePayload {
  if (change.op === "update") {
    if (typeof change.patchText === "string") {
      return { mode: "patch_text", patchText: change.patchText };
    }
    if (typeof change.content === "string") {
      return { mode: "full_content", content: change.content };
    }
    return { mode: "none" };
  }

  if (change.op === "add") {
    if (typeof change.newText === "string") {
      return { mode: "full_content", content: change.newText };
    }
    if (typeof change.content === "string") {
      return { mode: "full_content", content: change.content };
    }
    return { mode: "none" };
  }

  if (change.op === "delete") {
    if (typeof change.oldText === "string") {
      return { mode: "full_content", content: change.oldText };
    }
    if (typeof change.content === "string") {
      return { mode: "full_content", content: change.content };
    }
    return { mode: "none" };
  }

  if (typeof change.patchText === "string") {
    return { mode: "patch_text", patchText: change.patchText };
  }
  if (typeof change.content === "string") {
    return { mode: "full_content", content: change.content };
  }
  return { mode: "none" };
}

export function toFileEditOperation(
  op: NormalizedFileOperation,
): FileEditOp | null {
  if (
    op === "add" ||
    op === "update" ||
    op === "delete" ||
    op === "edit" ||
    op === "write"
  ) {
    return op;
  }
  return null;
}

export function fileDiffSourceFromChange(
  change: NormalizedFileChange,
  preservePatchSource: boolean,
): FileDiffSource | null {
  const { op, content, oldText, newText, patchText, patchHunks, patchChunks } =
    change;
  const lineHunks = patchHunks ?? patchChunks;
  if (
    op === "add" &&
    typeof content === "string" &&
    (content !== "" || !change.patchHasBody)
  )
    return { kind: "content", content };
  if (op === "delete" && patchText !== undefined) {
    return change.patchHasBody
      ? { kind: "patch", patchText, hunks: lineHunks ?? null }
      : null;
  }
  const hasTexts = typeof oldText === "string" && typeof newText === "string";
  if (
    !lineHunks?.length &&
    ((op === "delete" && !hasTexts) || (oldText === "" && newText === ""))
  )
    return null;
  if (hasTexts) return { kind: "texts", oldText, newText };
  if (
    typeof patchText === "string" &&
    (preservePatchSource || !lineHunks?.length)
  )
    return { kind: "patch", patchText, hunks: lineHunks ?? null };
  if (lineHunks?.length) return { kind: "hunks", hunks: lineHunks };
  if (typeof content === "string") return { kind: "content", content };
  return null;
}
