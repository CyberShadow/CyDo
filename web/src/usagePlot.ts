/** What the usage charts share: loading uPlot, the theme and the tooltip. */
import { useEffect, useState } from "preact/hooks";
import type UPlot from "uplot";
import "uplot/dist/uPlot.min.css";

export const plotHeight = 224;

export function useUPlot() {
  const [Plot, setPlot] = useState<typeof UPlot>();
  const [loadError, setLoadError] = useState(false);
  useEffect(() => {
    let active = true;
    void import("uplot").then(
      ({ default: uPlot }) => {
        if (active) setPlot(() => uPlot);
      },
      () => {
        if (active) setLoadError(true);
      },
    );
    return () => {
      active = false;
    };
  }, []);
  return { Plot, loadError };
}

/** Theme colors, font and axis style, read where the plot is mounted. */
export function plotStyle(target: HTMLElement) {
  const css = getComputedStyle(target);
  const color = (token: string) => css.getPropertyValue(token).trim();
  const text = color("--text");
  const grid = color("--border");
  const family = color("--font-sans");
  const font = `12px ${family}`;
  const axis: UPlot.Axis = {
    font,
    stroke: text,
    grid: { stroke: grid, width: 1 },
    ticks: { stroke: grid, width: 1 },
  };
  /** Width of a value axis that fits its labels. */
  const yAxisWidth: UPlot.Axis.Size = ({ ctx }, labels: string[] | null) => {
    ctx.save();
    ctx.font = font;
    const width = Math.max(
      0,
      ...(labels ?? []).map((label) => ctx.measureText(label).width),
    );
    ctx.restore();
    return width + 14;
  };
  return { color, text, family, axis, yAxisWidth };
}

/**
 * Keeps a mounted plot sized to its host, and drops its cursor when the plot
 * moves under the pointer. Returns the cleanup.
 */
export function trackPlot(plot: UPlot, target: HTMLElement): () => void {
  // uPlot rescales or re-evaluates a visible cursor from its old position.
  const clearCursor = () => {
    plot.setCursor({ left: -10, top: -10 });
  };
  const onScroll = (event: Event) => {
    // Conversations behind the modal scroll while they stream.
    if ((event.target as Node).contains(target)) clearCursor();
  };
  const resize = new ResizeObserver(() => {
    // It also reports the size it starts with.
    if (target.clientWidth === plot.width) return;
    clearCursor();
    if (target.clientWidth > 0)
      plot.setSize({ width: target.clientWidth, height: plotHeight });
  });
  resize.observe(target);
  window.addEventListener("resize", clearCursor);
  window.addEventListener("scroll", onScroll, true);
  return () => {
    window.removeEventListener("resize", clearCursor);
    window.removeEventListener("scroll", onScroll, true);
    resize.disconnect();
  };
}

/** Keeps a tooltip of at most 15rem inside the plot. */
export function tooltipPosition(left: number) {
  return { left: `clamp(0px, ${left}px, 100% - min(15rem, 100%))` };
}
