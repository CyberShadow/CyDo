/** Draws the marks of the "Work per 1% of plan used" chart on its canvas. */
import {
  changeLabel,
  levelRuns,
  possibleChangeLabel,
  spread,
  type CapacityUnit,
  type CapacityView,
} from "./usageCapacityData";

export interface PlotGeometry {
  ctx: CanvasRenderingContext2D;
  /** Canvas pixels of a Unix time and of a value. */
  x: (time: number) => number;
  y: (value: number) => number;
  /** The value at the plot's top edge. */
  ceiling: number;
  left: number;
  top: number;
  width: number;
  height: number;
  /** Canvas pixels per CSS pixel. */
  ratio: number;
}

export interface MarkColors {
  text: string;
  dim: string;
  surface: string;
  /** Six-digit hex: the day gradients append an alpha to it. */
  day: string;
  font: string;
}

const DAY = 86_400;
const GRADIENT_STOPS = 24;
/** A day's gradient reaches this many log standard deviations from its value. */
const GRADIENT_REACH = 2.6;
const CHANGE_DASH = [4, 4];
/** A possible change's line is this much lighter than a change's. */
const POSSIBLE_ALPHA = 0.5;
const LABEL_LINE = 16;

function withAlpha(hex: string, alpha: number) {
  return (
    hex +
    Math.round(alpha * 255)
      .toString(16)
      .padStart(2, "0")
  );
}

export function drawCapacityMarks(
  plot: PlotGeometry,
  view: CapacityView,
  unit: CapacityUnit,
  colors: MarkColors,
) {
  const { ctx, x, y, ratio } = plot;
  const bottom = plot.top + plot.height;
  const dashed = (pattern: number[]) => {
    ctx.setLineDash(pattern.map((length) => length * ratio));
  };
  const line = (x0: number, y0: number, x1: number, y1: number) => {
    ctx.beginPath();
    ctx.moveTo(x0, y0);
    ctx.lineTo(x1, y1);
    ctx.stroke();
  };
  ctx.save();
  ctx.beginPath();
  ctx.rect(plot.left, plot.top, plot.width, plot.height);
  ctx.clip();

  for (const day of view.days) {
    const shown = day[unit];
    const center = x((day.start + day.end) / 2);
    const sigma = shown?.range
      ? spread({ value: shown.value, range: shown.range })
      : 0;
    const low = shown ? shown.value * Math.exp(-GRADIENT_REACH * sigma) : 0;
    const barWidth = Math.min(
      (x(day.start + DAY) - x(day.start)) * 0.7,
      22 * ratio,
    );
    if (day.suspect) {
      const size = 3.5 * ratio;
      // A day without a value, or off the scale, is marked at the edge.
      const at = shown ? y(shown.value) : bottom;
      const middle = Math.min(
        Math.max(at, plot.top + 2 * size),
        bottom - size - ratio,
      );
      ctx.strokeStyle = colors.dim;
      ctx.lineWidth = 1.5 * ratio;
      line(center - size, middle - size, center + size, middle + size);
      line(center + size, middle - size, center - size, middle + size);
    } else if (shown?.range && low < plot.ceiling) {
      // A certain day is strong and short, an uncertain one faint and long.
      const peak = Math.max(0.2, Math.min(1, Math.sqrt(0.08 / sigma))) * 0.8;
      // The scale is linear, so stops even in value are even on screen.
      const high = Math.min(
        shown.value * Math.exp(GRADIENT_REACH * sigma),
        2 * plot.ceiling,
      );
      const gradient = ctx.createLinearGradient(0, y(high), 0, y(low));
      for (let i = 0; i <= GRADIENT_STOPS; i++) {
        const share = i / GRADIENT_STOPS;
        const value = high + (low - high) * share;
        const z = Math.log(value / shown.value) / sigma;
        gradient.addColorStop(
          share,
          withAlpha(colors.day, peak * Math.exp((-z * z) / 2)),
        );
      }
      ctx.fillStyle = gradient;
      ctx.fillRect(center - barWidth / 2, y(high), barWidth, y(low) - y(high));
    } else if (shown) {
      const size = 5 * ratio;
      ctx.fillStyle = colors.day;
      ctx.fillRect(
        center - size / 2,
        Math.max(y(shown.value) - size / 2, plot.top),
        size,
        size,
      );
    }
  }

  const runs = levelRuns(view, unit);
  for (const run of runs) {
    if (!run.range) continue;
    const [low, high] = run.range;
    ctx.globalAlpha = 0.22;
    ctx.fillStyle = colors.text;
    ctx.fillRect(
      x(run.start),
      y(high),
      x(run.end) - x(run.start),
      y(low) - y(high),
    );
    ctx.globalAlpha = 0.45;
    ctx.strokeStyle = colors.text;
    ctx.lineWidth = ratio;
    dashed([]);
    line(x(run.start), y(high), x(run.end), y(high));
    line(x(run.start), y(low), x(run.end), y(low));
    ctx.globalAlpha = 1;
  }
  ctx.strokeStyle = colors.text;
  ctx.lineWidth = 2 * ratio;
  dashed([]);
  runs.forEach((run, i) => {
    line(x(run.start), y(run.value), x(run.end), y(run.value));
    if (!run.joinsNext) return;
    line(x(run.end), y(run.value), x(run.end), y(runs[i + 1]!.value));
  });

  if (view.outcome === "fit") {
    const marks = view.changes.map((change) => ({
      at: change.at,
      label: changeLabel(change),
      possible: false,
    }));
    if (view.possible)
      marks.push({
        at: view.possible.at,
        label: possibleChangeLabel(view.possible),
        possible: true,
      });
    marks.sort((a, b) => a.at - b.at);

    ctx.strokeStyle = colors.dim;
    ctx.lineWidth = ratio;
    dashed(CHANGE_DASH);
    for (const { at, possible } of marks) {
      ctx.globalAlpha = possible ? POSSIBLE_ALPHA : 1;
      line(x(at), plot.top, x(at), bottom);
    }
    ctx.globalAlpha = 1;
    dashed([]);

    // Labels go after all lines, so that no line crosses one.
    ctx.font = `${12 * ratio}px ${colors.font}`;
    ctx.textBaseline = "top";
    ctx.textAlign = "left";
    const gap = 8 * ratio;
    /** The horizontal extents of the labels placed on each row. */
    const rows: [number, number][][] = [];
    for (const mark of marks) {
      const at = x(mark.at);
      const { label } = mark;
      // A label wider than the plot is condensed, to keep its factor visible.
      const width = Math.min(ctx.measureText(label).width, plot.width);
      // Right of its line, else left of it, but not past the plot's left edge.
      const left =
        at + 5 * ratio + width > plot.left + plot.width
          ? Math.max(at - 5 * ratio - width, plot.left)
          : at + 5 * ratio;
      const free = rows.findIndex((taken) =>
        taken.every(
          ([from, to]) => left + width + gap <= from || left >= to + gap,
        ),
      );
      const row = free < 0 ? rows.length : free;
      (rows[row] ??= []).push([left, left + width]);
      const top = plot.top + (3 + row * LABEL_LINE) * ratio;
      ctx.fillStyle = colors.surface;
      ctx.fillRect(
        left - 2 * ratio,
        top - ratio,
        width + 4 * ratio,
        15 * ratio,
      );
      ctx.fillStyle = mark.possible ? colors.dim : colors.text;
      ctx.fillText(label, left, top, width);
    }
  }
  ctx.restore();
}
