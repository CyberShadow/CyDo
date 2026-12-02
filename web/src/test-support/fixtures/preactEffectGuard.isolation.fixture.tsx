// @vitest-environment jsdom
import { useEffect } from "preact/hooks";
import { expect, it, vi } from "vitest";
import { ownedRoots } from "../preactAct";

const roots = ownedRoots();

function CleanEffect({ onEffect }: { onEffect: () => void }) {
  useEffect(onEffect, [onEffect]);
  return null;
}

it("runs a clean act-owned row in a later file", () => {
  expect(vi.isFakeTimers()).toBe(false);
  const onEffect = vi.fn();
  roots.render(<CleanEffect onEffect={onEffect} />, roots.create());
  expect(onEffect).toHaveBeenCalledTimes(1);
});
