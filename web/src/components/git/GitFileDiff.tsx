import { serverEndpoints } from "../../serverEndpoints";
import type {
  GitChangedFile,
  GitDiffHunk,
  GitFileDiff as GitFileDiffData,
} from "../../generated/protocol";
import type { FileDiffSource } from "../../lib/fileDiff";
import { hunkFromHeaderCoordinates, type PatchHunk } from "../../lib/patches";
import { useVisibleFetch } from "../../useVisibleFetch";
import { useLocalFileAccess } from "../LocalFileContext";
import { FileDiffPreview } from "../file-preview/FileDiffPreview";

function toPatchHunk(hunk: GitDiffHunk): PatchHunk {
  return hunkFromHeaderCoordinates({
    oldStart: hunk.old_start,
    oldLines: hunk.old_lines,
    newStart: hunk.new_start,
    newLines: hunk.new_lines,
    lines: hunk.lines,
  });
}

export function fileDiffSourceFromGit(
  diff: GitFileDiffData,
): Extract<FileDiffSource, { kind: "texts" | "hunks" }> {
  const hunks = diff.hunks.map(toPatchHunk);
  return diff.texts
    ? {
        kind: "texts",
        oldText: diff.texts.old_text,
        newText: diff.texts.new_text,
        hunks,
      }
    : { kind: "hunks", hunks };
}

async function parseDiff(response: Response): Promise<GitFileDiffData> {
  return (await response.json()) as GitFileDiffData;
}

export function GitFileDiff({
  repository,
  commit,
  file,
}: {
  repository: string;
  commit: string;
  file: GitChangedFile;
}) {
  const { tid } = useLocalFileAccess()!;
  const url =
    `${serverEndpoints.gitCommitFile}?tid=${tid}&repository=${encodeURIComponent(repository)}&commit=${commit}` +
    `&path=${encodeURIComponent(file.path)}&old_mode=${file.old_mode}&new_mode=${file.new_mode}` +
    `&old_oid=${file.old_oid}&new_oid=${file.new_oid}` +
    (file.old_path === undefined
      ? ""
      : `&old_path=${encodeURIComponent(file.old_path)}`);
  const { placeholder, state } = useVisibleFetch(url, parseDiff);
  return (
    <div ref={placeholder}>
      {state.kind === "loading" && <div class="source-loading">Loading…</div>}
      {state.kind === "unavailable" && (
        <div class="source-loading">Unavailable: {state.reason}</div>
      )}
      {state.kind === "ready" && <DiffContent diff={state.value} file={file} />}
    </div>
  );
}

function DiffContent({
  diff,
  file,
}: {
  diff: GitFileDiffData;
  file: GitChangedFile;
}) {
  switch (diff.kind) {
    case "text":
      return (
        <FileDiffPreview
          path={file.path}
          source={fileDiffSourceFromGit(diff)}
        />
      );
    case "binary":
      return <div class="source-loading">Binary file</div>;
    case "too_large":
      return <div class="source-loading">Diff too large</div>;
    case "no_content_change":
      return (
        <div class="source-loading">
          {file.old_mode !== file.new_mode ? (
            <>
              Mode changed <code>{file.old_mode}</code> →{" "}
              <code>{file.new_mode}</code>
            </>
          ) : (
            "No content change"
          )}
        </div>
      );
  }
}
