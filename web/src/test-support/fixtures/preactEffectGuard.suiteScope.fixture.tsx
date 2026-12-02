// @vitest-environment jsdom
import { render } from "preact";
import { useEffect, useState } from "preact/hooks";
import { beforeAll, describe, expect, it, vi } from "vitest";

function SuiteEffect() {
  useEffect(() => {}, []);
  return null;
}

function RowEffect() {
  useEffect(() => {}, []);
  return null;
}

describe("pending suite flush", () => {
  beforeAll(() => {
    render(<SuiteEffect />, document.createElement("div"));
  });

  it("fails its own escape behind a pending suite flush", () => {
    render(<RowEffect />, document.createElement("div"));
  });
});

describe("suite follow-on", () => {
  const suiteEffect = vi.fn();
  const childEffect = vi.fn();

  function FollowOnChild() {
    useEffect(() => {
      childEffect();
    }, []);
    return null;
  }

  function SuiteFollowOn() {
    const [ready, setReady] = useState(false);
    useEffect(() => {
      suiteEffect();
      setReady(true);
    }, []);
    return ready ? <FollowOnChild /> : null;
  }

  beforeAll(() => {
    render(<SuiteFollowOn />, document.createElement("div"));
  });

  it("starts with the suite flush delivered", async () => {
    expect(suiteEffect).toHaveBeenCalledOnce();
    expect(childEffect).toHaveBeenCalledOnce();
    await new Promise<void>((resolve) => setTimeout(resolve, 0));
  });
});
