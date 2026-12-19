/** @vitest-environment jsdom */

import { act } from "preact/test-utils";
import { describe, expect, it, vi } from "vitest";
import { DevModeContext } from "../devMode";
import { ownedRoots } from "../test-support/preactAct";
import { ContextMeter, formatContextUsage } from "./ContextMeter";

const roots = ownedRoots();
const compact = new Intl.NumberFormat(undefined, {
  notation: "compact",
  maximumFractionDigits: 1,
});
const exact = new Intl.NumberFormat();

describe("formatContextUsage", () => {
  it("rounds percentages and compacts displayed counts while preserving exact counts in the tooltip", () => {
    expect(formatContextUsage(85_123, 200_000, 183_999)).toEqual({
      text: `43% · ${compact.format(85_123)} / ${compact.format(200_000)} · auto-compacts at 92%`,
      title: `${exact.format(85_123)} of ${exact.format(200_000)} tokens; auto-compacts at ${exact.format(183_999)}`,
    });
  });

  it("shows <1% for nonzero usage below one percent and omits an unknown threshold", () => {
    expect(formatContextUsage(1_500, 200_000)).toEqual({
      text: `<1% · ${compact.format(1_500)} / ${compact.format(200_000)}`,
      title: `${exact.format(1_500)} of ${exact.format(200_000)} tokens`,
    });
  });
});

describe("ContextMeter", () => {
  it("shows a working source toggle in dev mode", async () => {
    const root = roots.create();
    const onToggle = vi.fn();
    const meter = (
      <ContextMeter
        usedTokens={84_000}
        contextWindow={200_000}
        sourceToggle={{ open: false, onToggle }}
      />
    );

    roots.render(
      <DevModeContext.Provider value={false}>{meter}</DevModeContext.Provider>,
      root,
    );
    expect(root.querySelector("button")).toBeNull();

    roots.render(
      <DevModeContext.Provider value={true}>{meter}</DevModeContext.Provider>,
      root,
    );
    const button = root.querySelector("button");
    expect(button).not.toBeNull();
    await act(() => {
      button!.click();
    });
    expect(onToggle).toHaveBeenCalledOnce();
  });

  it("omits the source button when no toggle is supplied in dev mode", () => {
    const root = roots.create();
    roots.render(
      <DevModeContext.Provider value={true}>
        <ContextMeter usedTokens={84_000} contextWindow={200_000} />
      </DevModeContext.Provider>,
      root,
    );
    expect(root.querySelector("button")).toBeNull();
  });
});
