// @vitest-environment jsdom
import { render } from "preact";
import { useEffect, useState } from "preact/hooks";
import { describe, expect, it, vi } from "vitest";
import { actPoll, actStep, ownedRoots } from "../preactAct";

const roots = ownedRoots();

function LateEffect({ onEffect }: { onEffect: () => void }) {
  useEffect(onEffect, [onEffect]);
  return <span>Late effect mounted</span>;
}

function WaitForCompletion({
  completion,
  onEffect,
}: {
  completion: Promise<void>;
  onEffect: () => void;
}) {
  const [ready, setReady] = useState(false);
  useEffect(() => {
    void completion.then(() => {
      setReady(true);
    });
  }, [completion]);
  return ready ? <LateEffect onEffect={onEffect} /> : null;
}

function renderDeferredEffect() {
  let release!: () => void;
  const completion = new Promise<void>((resolve) => {
    release = resolve;
  });
  const root = roots.create();
  const onEffect = vi.fn();
  roots.render(
    <WaitForCompletion completion={completion} onEffect={onEffect} />,
    root,
  );
  expect(root.textContent).toBe("");
  return { release, root, onEffect };
}

async function releaseOutsideAct() {
  const { release, root } = renderDeferredEffect();
  release();
  // Let the completion update state and Preact commit the child.
  await Promise.resolve();
  await Promise.resolve();
  expect(root.textContent).toBe("Late effect mounted");
}

async function releaseInsideAct() {
  const { release, onEffect } = renderDeferredEffect();
  const step = actStep(release);
  if (vi.isFakeTimers()) await vi.advanceTimersByTimeAsync(0);
  await step;
  await actPoll({
    description: "the late passive effect",
    ready: () => onEffect.mock.calls.length > 0,
    steps: 0,
  });
  expect(onEffect).toHaveBeenCalledTimes(1);
}

describe("Preact effect guard", () => {
  it("escapes act", releaseOutsideAct);
  it("act-owned", releaseInsideAct);

  it("escapes act under fake timers", async () => {
    vi.useFakeTimers();
    try {
      await releaseOutsideAct();
    } finally {
      vi.useRealTimers();
    }
  });

  it("act-owned under fake timers", async () => {
    vi.useFakeTimers();
    try {
      await releaseInsideAct();
    } finally {
      vi.useRealTimers();
    }
  });

  it("escapes act in onTestFinished", ({ onTestFinished }) => {
    const root = document.createElement("div");
    onTestFinished(() => {
      render(<LateEffect onEffect={() => {}} />, root);
    });
  });

  it.fails("records an escape in an expected failure", () => {
    render(<LateEffect onEffect={() => {}} />, document.createElement("div"));
    expect.fail("expected body failure");
  });

  let attempts = 0;
  it("records an escape from the first attempt", { retry: 1 }, () => {
    if (++attempts === 1) {
      render(<LateEffect onEffect={() => {}} />, document.createElement("div"));
    }
  });

  it("records an escape before a dynamic skip", ({ skip }) => {
    render(<LateEffect onEffect={() => {}} />, document.createElement("div"));
    skip();
  });

  it("keeps an escape when a failure callback skips", ({
    onTestFailed,
    skip,
  }) => {
    onTestFailed(() => {
      skip();
    });
    render(<LateEffect onEffect={() => {}} />, document.createElement("div"));
  });

  let deliveredAcrossRows = 0;
  it.each(["at teardown", "on a real timer"])(
    "recovers from a delivery failure %s",
    async (delivery) => {
      expect(deliveredAcrossRows).toBe(delivery === "at teardown" ? 0 : 1);
      render(
        <LateEffect
          onEffect={() => {
            throw new Error("first effect threw");
          }}
        />,
        document.createElement("div"),
      );
      render(
        <LateEffect
          onEffect={() => {
            ++deliveredAcrossRows;
          }}
        />,
        document.createElement("div"),
      );

      if (delivery === "on a real timer") {
        await new Promise<void>((resolve) => setTimeout(resolve, 0));
        expect(deliveredAcrossRows).toBe(2);
      }
    },
  );

  it("clean row after an escape", () => {
    expect(vi.isFakeTimers()).toBe(false);
    expect(attempts).toBe(2);
    expect(deliveredAcrossRows).toBe(2);
    const onEffect = vi.fn();
    roots.render(<LateEffect onEffect={onEffect} />, roots.create());
    expect(onEffect).toHaveBeenCalledTimes(1);
    expect(deliveredAcrossRows).toBe(2);
  });
});
