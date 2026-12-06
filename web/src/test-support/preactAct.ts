import { render, type ComponentChild } from "preact";
import { act } from "preact/test-utils";
import { afterEach, expect, vi, type TestContext } from "vitest";
import { hangTimeout } from "./hangTimeout";

// Own each jsdom root here or unmount it through act in a try/finally.
// preactEffectGuard.ts requires passive effects to be scheduled inside act.
// An opt-in real-frame scheduler is deferred until a test needs real frames.
// An async continuation can commit in the gap between act scopes, even if
// the preceding scope flushed the effect that started it.
// Hold external completions and release them inside act, or poll for the
// final state (or await the actual operation inside act) before continuing.
// Assert before effects in the same synchronous act callback as the trigger.
// For invisible highlighting, warm and seal grammars with warmHighlighting,
// then use stepAfterReady to join cached tokenization in one extra act step.
// A render and a wait for work started by its effect cannot share an async
// act scope because act flushes those effects after the callback settles.
// joinedRows waits for the test body to settle before cleanup. Keep global
// cleanup out of the body and use row.poll or row.signal for abortable waits.

export function ownedRoots(): {
  create(): HTMLDivElement;
  render(vnode: ComponentChild, root: HTMLDivElement): void;
} {
  if (expect.getState().currentTestName !== undefined) {
    throw new Error("ownedRoots must be called during test collection");
  }

  const roots = new Set<HTMLDivElement>();

  afterEach(async () => {
    await act(() => {
      for (const root of roots) render(null, root);
    });
    for (const root of roots) root.remove();
    roots.clear();
  });

  return {
    create() {
      const root = document.createElement("div");
      document.body.appendChild(root);
      roots.add(root);
      return root;
    },
    render(vnode, root) {
      void act(() => {
        render(vnode, root);
      });
    },
  };
}

// Return act's promise directly so effects can flush without introducing
// another promise continuation before the next poll step.
export function actStep(update?: () => void): Promise<void> {
  return act(async () => {
    update?.();
    await new Promise<void>((resolve) => setTimeout(resolve, 0));
  });
}

export interface PollStage {
  description: string;
  ready(): boolean;
  steps?: number;
}

// Join effects started by the commit that made the stage ready.
export function stepAfterReady(stage: PollStage): PollStage {
  let committed = false;
  return {
    ...stage,
    ready() {
      if (committed) return stage.ready();
      committed = stage.ready();
      return false;
    },
  };
}

export function actPoll(...stages: [PollStage, ...PollStage[]]): Promise<void> {
  return pollStages(undefined, ...stages);
}

export async function actWaitFor(description: string, assertion: () => void) {
  let failure: unknown;
  try {
    await actPoll({
      description,
      ready: () => {
        try {
          assertion();
          return true;
        } catch (error) {
          if (!(error instanceof Error) || error.name !== "AssertionError")
            throw error;
          failure = error;
          return false;
        }
      },
    });
  } catch (error) {
    throw failure ?? error;
  }
}

async function pollStages(
  signal: AbortSignal | undefined,
  ...stages: [PollStage, ...PollStage[]]
): Promise<void> {
  for (const stage of stages) {
    const deadline = performance.now() + hangTimeout;
    let used = 0;
    for (;;) {
      signal?.throwIfAborted();
      const ready = stage.ready();
      signal?.throwIfAborted();
      if (ready) break;
      if (used === stage.steps || performance.now() >= deadline) {
        throw new Error(`timed out waiting for ${stage.description}`);
      }
      used++;
      await actStep();
    }
  }
}

export interface JoinedRow {
  root: HTMLDivElement;
  signal: AbortSignal;
  poll: (...stages: [PollStage, ...PollStage[]]) => Promise<void>;
}

export function joinedRows() {
  let active: { root: HTMLDivElement; settled: Promise<void> } | undefined;

  afterEach(async () => {
    if (!active) throw new Error("joinedRows: test did not call run");
    const { root, settled } = active;
    // Vitest can report a timeout while the test callback is still unwinding.
    await settled.catch(() => undefined);
    active = undefined;
    await act(() => {
      render(null, root);
    });
    root.remove();
    vi.restoreAllMocks();
  });

  return (context: TestContext, body: (row: JoinedRow) => Promise<void>) => {
    const { signal } = context;
    const root = document.createElement("div");
    document.body.appendChild(root);
    const settled = body({
      root,
      signal,
      poll: (...stages) => pollStages(signal, ...stages),
    });
    active = { root, settled };
    return settled;
  };
}
