import { serverEndpoints } from "../serverEndpoints";
import type {
  GitCommitReference,
  GitCommitSubjects,
} from "../generated/protocol";

export type GitSubjectState =
  | { kind: "pending" }
  | { kind: "loading" }
  | { kind: "resolved"; hash: string; repository: string; subject: string }
  | { kind: "unresolved"; reason: string };

const pending = { kind: "pending" } as const;

export function gitSubjectKey({ hash, repositories }: GitCommitReference) {
  return JSON.stringify([hash, repositories]);
}

export function chunkReferences(
  references: GitCommitReference[],
): GitCommitReference[][] {
  const chunks: GitCommitReference[][] = [];
  const encoder = new TextEncoder();
  const envelopeBytes = '{"references":[]}'.length;
  let current: GitCommitReference[] = [];
  let repositories = new Set<string>();
  let bytes = envelopeBytes;
  for (const reference of references) {
    const size = encoder.encode(JSON.stringify(reference)).length;
    const combined = new Set([...repositories, ...reference.repositories]);
    if (
      current.length === 64 ||
      combined.size > 16 ||
      bytes + Number(current.length > 0) + size > 256 * 1024
    ) {
      chunks.push(current);
      current = [];
      repositories = new Set(reference.repositories);
      bytes = envelopeBytes;
    } else {
      repositories = combined;
    }
    bytes += Number(current.length > 0) + size;
    current.push(reference);
  }
  if (current.length > 0) chunks.push(current);
  return chunks;
}

interface Entry {
  reference: GitCommitReference;
  state: GitSubjectState;
  elements: Set<Element>;
  listeners: Set<() => void>;
}

export class GitSubjectBatch {
  private entries = new Map<string, Entry>();
  private controller: AbortController | null | undefined;
  private observer?: IntersectionObserver;
  private scheduled = false;
  private pendingTargets = new Map<Element, number>();

  constructor(private tid: number) {}

  state(reference: GitCommitReference): GitSubjectState {
    return this.entries.get(gitSubjectKey(reference))?.state ?? pending;
  }

  subscribe(
    reference: GitCommitReference,
    element: Element | null,
    listener: () => void,
  ): () => void {
    if (this.controller === null) return () => {};
    const key = gitSubjectKey(reference);
    let entry = this.entries.get(key);
    if (!entry) {
      entry = {
        reference,
        state: pending,
        elements: new Set(),
        listeners: new Set(),
      };
      this.entries.set(key, entry);
    }
    const subscription = entry;
    subscription.listeners.add(listener);
    if (element) {
      subscription.elements.add(element);
      if (subscription.state.kind === "pending") {
        const controller = (this.controller ??= new AbortController());
        this.observer ??= new IntersectionObserver((records) => {
          if (
            this.scheduled ||
            !records.some(({ isIntersecting, target, time }) => {
              const started = this.pendingTargets.get(target);
              return isIntersecting && started !== undefined && time >= started;
            })
          )
            return;
          this.scheduled = true;
          queueMicrotask(() => {
            this.scheduled = false;
            if (!controller.signal.aborted) this.flush(controller.signal);
          });
        });
        this.pendingTargets.set(element, performance.now());
        this.observer.observe(element);
      }
    }
    return () => {
      subscription.listeners.delete(listener);
      if (element) {
        subscription.elements.delete(element);
        if (this.pendingTargets.delete(element))
          this.observer!.unobserve(element);
      }
    };
  }

  dispose(): void {
    const controller = this.controller;
    this.controller = null;
    if (!controller) return;
    this.observer!.disconnect();
    this.pendingTargets.clear();
    controller.abort();
  }

  private flush(signal: AbortSignal): void {
    const references = [];
    for (const entry of this.entries.values()) {
      if (entry.state.kind !== "pending" || entry.elements.size === 0) continue;
      for (const element of entry.elements) {
        this.pendingTargets.delete(element);
        this.observer!.unobserve(element);
      }
      this.update(entry, { kind: "loading" });
      references.push(entry.reference);
    }
    for (const chunk of chunkReferences(references))
      void this.fetchChunk(chunk, signal);
  }

  private update(entry: Entry, state: GitSubjectState) {
    entry.state = state;
    for (const listener of entry.listeners) listener();
  }

  private async fetchChunk(
    references: GitCommitReference[],
    signal: AbortSignal,
  ) {
    const entries = references.map(
      (reference) => this.entries.get(gitSubjectKey(reference))!,
    );
    let states: GitSubjectState[];
    try {
      const response = await fetch(
        `${serverEndpoints.gitCommitSubjects}?tid=${this.tid}`,
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ references }),
          cache: "no-store",
          signal,
        },
      );
      if (!response.ok) throw new Error(await response.text());
      const { results } = (await response.json()) as GitCommitSubjects;
      if (results.length !== references.length)
        throw new Error("malformed subjects response");
      states = results.map((result) =>
        result.status === "resolved"
          ? {
              kind: "resolved",
              hash: result.hash!,
              repository: result.repository!,
              subject: result.subject ?? "",
            }
          : { kind: "unresolved", reason: result.reason! },
      );
    } catch (error) {
      states = entries.map(() => ({
        kind: "unresolved",
        reason: error instanceof Error ? error.message : String(error),
      }));
    }
    if (signal.aborted) return;
    entries.forEach((entry, index) => {
      this.update(entry, states[index]!);
    });
  }
}
