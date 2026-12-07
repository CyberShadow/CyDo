import { options } from "preact";
import "preact/hooks";
import { act } from "preact/test-utils";
import {
  afterAll,
  expect,
  TestRunner,
  type RunnerTaskResult,
  type RunnerTestCase,
} from "vitest";

type Flush = () => void;
// Vitest uses these fields internally for context.skip().
type SkipResult = RunnerTaskResult & { pending?: boolean; note?: string };
type Escape = {
  testName: string | undefined;
  testPath: string | undefined;
  component: string;
  stack: string | undefined;
};
type Records = [Escape, ...Escape[]];
type Entry = { flush: Flush; cancel: () => void };
type Work = {
  escapes?: Records;
  pending: Set<Entry>;
  deliveryErrors: string[];
};

const realSetTimeout = globalThis.setTimeout.bind(globalThis);
const realClearTimeout = globalThis.clearTimeout.bind(globalThis);
const workByTest = new Map<RunnerTestCase | undefined, Work>();
type Verdict = {
  errors: string[];
  reported?: Pick<Error, "name" | "message" | "stack">;
  skip: RunnerTestCase["context"]["skip"];
};
const verdicts = new WeakMap<RunnerTestCase, Verdict>();
let installed = false;
let closed = false;
let component: string | undefined;

function schedule(flush: Flush) {
  if (closed) {
    // No row follows closure. File isolation discards Preact's queue, so
    // throwing here avoids reentering Preact while its diff is in progress.
    throw new Error(
      "Preact passive effect scheduled after the test file closed",
    );
  }

  // A continuation that commits after its originating scope ends is attributed
  // to the row current at commit time, whether it came from an ended row or
  // from file-scope work drained at row start. The run still fails and names
  // both components. Recovering the original scope would need timing heuristics.
  const test = TestRunner.getCurrentTest();
  const work = workByTest.get(test) ?? {
    pending: new Set<Entry>(),
    deliveryErrors: [],
  };
  workByTest.set(test, work);
  const { pending } = work;
  const { currentTestName, testPath } = expect.getState();
  const record = {
    testName: test && currentTestName,
    testPath,
    component: component || "<anonymous>",
    stack: new Error().stack,
  };
  if (work.escapes) work.escapes.push(record);
  else work.escapes = [record];

  const handle = realSetTimeout(() => {
    deliver(work, entry);
  }, 0);
  const entry = {
    flush,
    cancel: () => {
      realClearTimeout(handle);
    },
  };
  pending.add(entry);
}

function recordDeliveryError(work: Work, error: unknown) {
  work.deliveryErrors.push(
    `Preact passive effect delivery failed: ${error instanceof Error ? (error.stack ?? error.message) : String(error)}`,
  );
}

function cancelPending(work: Work) {
  for (const entry of work.pending) entry.cancel();
}

function drain(work: Work) {
  while (work.pending.size) {
    try {
      void act(() => {
        for (const entry of work.pending) {
          // Preact shifts the throwing component off its shared queue before
          // throwing. Reinvoking the flush consumes the remaining components.
          for (;;) {
            try {
              entry.flush();
              break;
            } catch (error) {
              recordDeliveryError(work, error);
            }
          }
        }
      });
      // Keep the callbacks until act has also finished its rerenders.
      work.pending.clear();
    } catch (error) {
      recordDeliveryError(work, error);
    }
  }
}

function deliver(work: Work, entry: Entry) {
  try {
    entry.flush();
    work.pending.delete(entry);
  } catch (error) {
    recordDeliveryError(work, error);
    cancelPending(work);
    drain(work);
  }
}

function describeEscapes(records: Records) {
  const byComponent = new Map<string, Records>();
  for (const record of records) {
    const group = byComponent.get(record.component);
    if (group) group.push(record);
    else byComponent.set(record.component, [record]);
  }
  return Array.from(byComponent, ([name, group]) => {
    const { testName, testPath } = group[0];
    const stacks = new Map<string | undefined, number>();
    for (const { stack } of group) {
      stacks.set(stack, (stacks.get(stack) ?? 0) + 1);
    }
    const details = Array.from(
      stacks,
      ([stack, count]) => `(${count}×) ${stack}`,
    ).join("\n\n");
    return `Preact passive effect scheduled outside act in "${testName ?? "file scope"}" (${testPath}) by ${name}: ${group.length} call(s)\n${details}`;
  }).join("\n\n");
}

function finishWork(test: RunnerTestCase | undefined, work: Work): string[] {
  const { escapes } = work;
  drain(work);
  workByTest.delete(test);

  const errors = [...work.deliveryErrors];
  if (escapes) {
    errors.push(
      `${describeEscapes(escapes)}\nDrive renders and async completions through act; see src/test-support/preactAct.ts.`,
    );
  }
  return errors;
}

function rowVerdict(test: RunnerTestCase) {
  const prior = verdicts.get(test);
  if (prior) return prior;

  const { skip } = test.context;
  const verdict: Verdict = { errors: [], skip };
  verdicts.set(test, verdict);
  // Failure callbacks run after our cleanup. They must not be able to
  // bypass onAfterRunTask by dynamically skipping an already-invalid row.
  Object.assign(test.context, {
    skip(condition?: boolean | string, note?: string) {
      try {
        if (typeof condition === "boolean") {
          skip(condition, note);
        } else {
          skip(condition);
        }
      } catch (error) {
        const result: SkipResult | undefined = test.result;
        if (!verdict.errors.length || !result?.pending) throw error;
        delete result.pending;
        throw new Error(
          "Cannot skip a row with a recorded Preact effect violation",
          { cause: error },
        );
      }
    },
  });
  return verdict;
}

export function registerEffectCleanup(test: RunnerTestCase) {
  if (!installed) return;
  // Start each attempt with Preact's queue empty. Keep earlier records for
  // the afterAll sweep so their effects cannot be blamed on this row.
  for (const work of workByTest.values()) {
    cancelPending(work);
    drain(work);
  }
  const verdict = rowVerdict(test);
  // Vitest runs onTestFinished in reverse registration order after
  // afterEach and fixture cleanup. The runner registers us before user hooks.
  // onTestFailed runs later, and afterAll reports any work it leaves behind.
  test.context.onTestFinished(() => {
    const work = workByTest.get(test);
    if (work) cancelPending(work);
    const errors = work ? finishWork(test, work) : [];
    verdict.errors.push(...errors);
    const result: SkipResult | undefined = test.result;
    if (!result || !verdict.errors.length) return;
    if (!errors.length && !result.pending && result.state !== "skip") return;
    // A dynamic skip would bypass onAfterRunTask. Keep the row on the normal
    // completion path once any attempt has a guard violation.
    delete result.pending;
    delete result.note;
    result.state = "fail";
  });
}

export function reportEffectViolations(test: RunnerTestCase) {
  const verdict = verdicts.get(test);
  if (!verdict?.errors.length) return;
  const { name, message, stack } = new Error(verdict.errors.join("\n\n"));
  const reported = (verdict.reported ??= { name, message, stack });
  Object.assign(reported, { name, message, stack });
  test.result ??= { state: "fail" };
  test.result.state = "fail";
  const errors = (test.result.errors ??= []);
  if (!errors.includes(reported)) errors.push(reported);
}

export function applyEffectVerdict(test: RunnerTestCase) {
  const verdict = verdicts.get(test);
  if (!verdict) return;
  // A clean retry or it.fails can turn an earlier violation into a pass.
  reportEffectViolations(test);
  Object.assign(test.context, { skip: verdict.skip });
  verdicts.delete(test);
}

function installScheduler() {
  // Preact's afterPaint compares the scheduler to its previous identity.
  // A fresh identity makes every out-of-act enqueue reach the guard.
  options.requestAnimationFrame = (flush) => {
    installScheduler();
    schedule(flush);
  };
}

export function installPreactEffectGuard() {
  if (typeof options.requestAnimationFrame !== "undefined") {
    throw new Error(
      "Preact effect guard requires an isolated Preact scheduler",
    );
  }

  const diffed = options.diffed?.bind(options);
  options.diffed = (vnode) => {
    const previous = component;
    component = typeof vnode.type === "function" ? vnode.type.name : vnode.type;
    try {
      diffed?.(vnode);
    } finally {
      component = previous;
    }
  };
  installScheduler();
  installed = true;

  afterAll(() => {
    try {
      for (const work of workByTest.values()) cancelPending(work);
      const errors = Array.from(workByTest, ([test, work]) =>
        finishWork(test, work),
      ).flat();
      if (errors.length) throw new Error(errors.join("\n\n"));
    } finally {
      closed = true;
    }
  });
}
