import { serverEndpoints } from "../../serverEndpoints";
import { useState } from "preact/hooks";
import type {
  GitChangedFile,
  GitChangeStatus,
  GitCommitView,
  GitPerson,
} from "../../generated/protocol";
import { splitMessageHashes } from "../../lib/gitMessage";
import { resolvePosixPath } from "../../lib/localFileLinks";
import { useVisibleFetch } from "../../useVisibleFetch";
import { CopyButton } from "../CopyButton";
import { useLocalFileAccess } from "../LocalFileContext";
import { PathDisplay } from "../PathDisplay";
import { ExpandableCard } from "../file-preview/ExpandableCard";
import { GitCommitChip } from "./GitCommitChip";
import { GitFileDiff } from "./GitFileDiff";
import { GitSubjectBatchProvider } from "./GitSubjectBatch";

const changeLetters: Record<
  GitChangeStatus,
  "A" | "C" | "D" | "M" | "R" | "T"
> = {
  added: "A",
  copied: "C",
  deleted: "D",
  modified: "M",
  renamed: "R",
  type_changed: "T",
};

function gitCommitUrl(tid: number, hash: string, repositories: string[]) {
  return (
    `${serverEndpoints.gitCommit}?tid=${tid}&hash=${hash}` +
    repositories
      .map((repository) => `&repository=${encodeURIComponent(repository)}`)
      .join("")
  );
}

async function parseCommit(response: Response): Promise<GitCommitView> {
  return (await response.json()) as GitCommitView;
}

export function GitCommitCard({
  hash,
  repositories,
  showRepository,
}: {
  hash: string;
  repositories: string[];
  showRepository: boolean;
}) {
  const { tid } = useLocalFileAccess()!;
  const { placeholder, state } = useVisibleFetch(
    gitCommitUrl(tid, hash, repositories),
    parseCommit,
  );
  const view = state.kind === "ready" ? state.value : undefined;
  const captionHash = view?.hash ?? hash;
  return (
    <figure class="local-file-expansion git-commit-expansion" data-markdown="">
      <figcaption class="local-file-expansion-caption">
        <span class="git-commit-caption-label">commit</span>{" "}
        <span class="tool-path-wrap">
          <code class="git-commit-hash">{captionHash}</code>
          {view && <CopyButton text={view.hash} />}
        </span>
        {showRepository && (
          <>
            {" "}
            <span class="git-commit-caption-repository">
              · <PathDisplay path={view?.repository ?? repositories[0]!} />
            </span>
          </>
        )}
      </figcaption>
      <div class="local-file-expansion-body" ref={placeholder}>
        {state.kind === "loading" && <div class="source-loading">Loading…</div>}
        {state.kind === "unavailable" && (
          <div class="source-loading">Unavailable: {state.reason}</div>
        )}
        {view && (
          <GitSubjectBatchProvider key={view.hash}>
            <CommitContent view={view} />
          </GitSubjectBatchProvider>
        )}
      </div>
    </figure>
  );
}

function Person({ person }: { person: GitPerson }) {
  return (
    <span title={`${person.name} <${person.email}>`}>
      {person.name} ·{" "}
      <time dateTime={person.date} title={person.date}>
        {person.date.slice(0, 10)}
      </time>
    </span>
  );
}

function DiffstatDeltas({
  added,
  deleted,
}: {
  added: number;
  deleted: number;
}) {
  return (
    <span class="git-diffstat-deltas">
      <span class="git-diffstat-added">+{added}</span>{" "}
      <span class="git-diffstat-deleted">−{deleted}</span>
    </span>
  );
}

function Diffstat({ view }: { view: GitCommitView }) {
  const {
    total_files: files,
    total_added: added,
    total_deleted: deleted,
  } = view;
  return (
    <div class="git-diffstat-header">
      <span>
        {files} {files === 1 ? "file" : "files"} changed
      </span>
      <DiffstatDeltas added={added} deleted={deleted} />
      {added + deleted > 0 && (
        <span class="git-diffstat-bar" aria-hidden="true">
          <span style={{ width: `${(100 * added) / (added + deleted)}%` }} />
        </span>
      )}
    </div>
  );
}

function CommitContent({ view }: { view: GitCommitView }) {
  const [expanded, setExpanded] = useState<ReadonlySet<string>>(
    () => new Set(),
  );
  const repositories = [view.repository];
  const messageReferences = new Map(
    view.message_references.map(({ text, hash }) => [text, hash]),
  );
  const messageCards: { key: string; hash: string }[] = [];
  let messageIndex = 0;
  function renderChip(key: string, hash: string, text: string) {
    return (
      <span key={key} class="markdown-task-reference git-commit-reference">
        <GitCommitChip
          reference={{ hash, repositories }}
          written={{ text }}
          expanded={expanded.has(key)}
          toggle={() => {
            setExpanded((previous) => {
              const next = new Set(previous);
              if (!next.delete(key)) next.add(key);
              return next;
            });
          }}
        />
      </span>
    );
  }
  function renderMessage(text: string) {
    return splitMessageHashes(text).map((part, index) => {
      const hash = index % 2 ? messageReferences.get(part) : undefined;
      if (!hash) return part;
      const key = `message:${messageIndex++}`;
      if (expanded.has(key)) messageCards.push({ key, hash });
      return renderChip(key, hash, part);
    });
  }

  const { author, committer, parents } = view;
  const remaining = view.total_files - view.files.length;
  return (
    <div class="git-commit-card" data-markdown-commit={view.hash.slice(0, 7)}>
      <strong class="git-commit-subject">{renderMessage(view.subject)}</strong>
      <div class="git-commit-metadata">
        <Person person={author} />
        {(author.name !== committer.name ||
          author.email !== committer.email ||
          author.date !== committer.date) && (
          <span>
            · Committer: <Person person={committer} />
          </span>
        )}
        {parents.length === 0 ? (
          <span>· Root commit</span>
        ) : (
          <span>
            · {parents.length === 1 ? "Parent: " : "Parents: "}
            {parents.map((hash, index) => (
              <span key={hash}>
                {index > 0 && " "}
                {renderChip(`parent:${index}`, hash, hash.slice(0, 7))}
              </span>
            ))}
          </span>
        )}
      </div>
      {parents.map(
        (hash, index) =>
          expanded.has(`parent:${index}`) && (
            <GitCommitCard
              key={hash}
              hash={hash}
              repositories={repositories}
              showRepository={false}
            />
          ),
      )}
      {view.body && (
        <div class="git-commit-message">{renderMessage(view.body)}</div>
      )}
      {messageCards.map(({ key, hash }) => (
        <GitCommitCard
          key={key}
          hash={hash}
          repositories={repositories}
          showRepository={false}
        />
      ))}
      {parents.length > 1 && (
        <div class="git-commit-first-parent">
          Changes against the first parent{" "}
          <code class="git-commit-hash">{parents[0]!.slice(0, 7)}</code>
        </div>
      )}
      {view.total_files > 0 && (
        <div class="git-commit-files">
          <Diffstat view={view} />
          {view.files.map((file) => (
            <ChangedFile key={file.path} file={file} view={view} />
          ))}
          {remaining > 0 && (
            <div class="source-loading">… and {remaining} more</div>
          )}
        </div>
      )}
    </div>
  );
}

function ChangedFile({
  file,
  view,
}: {
  file: GitChangedFile;
  view: GitCommitView;
}) {
  return (
    <ExpandableCard
      description={file.path}
      copyPath={
        file.path_lossy
          ? undefined
          : resolvePosixPath(view.repository, file.path)
      }
      summary={
        file.binary ? (
          "binary"
        ) : (
          <DiffstatDeltas added={file.added} deleted={file.deleted} />
        )
      }
      label={
        <>
          <span class="tool-subtitle-tag">{changeLetters[file.status]}</span>
          <code>{file.path}</code>
        </>
      }
      annotation={
        file.old_path !== undefined && <code>{` ← ${file.old_path}`}</code>
      }
    >
      {!file.path_lossy && (
        <GitFileDiff
          repository={view.repository}
          commit={view.hash}
          file={file}
        />
      )}
    </ExpandableCard>
  );
}
