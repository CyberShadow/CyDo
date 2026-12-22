import {
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "preact/hooks";
import type UPlot from "uplot";
import "uplot/dist/uPlot.min.css";
import { useCurrentTheme } from "../useTheme";
import {
  alignUsageSeries,
  shortUsageSegments,
  usageSampleIndexAt,
  type UsagePoint,
} from "../usageHistoryData";

export type UsageChartSeries = {
  label: string;
  slot: number;
  points: UsagePoint[];
};

const loadUPlot = () => import("uplot").then(({ default: uPlot }) => uPlot);

const dateFormat = new Intl.DateTimeFormat(undefined, {
  dateStyle: "medium",
  timeStyle: "short",
});
const numberFormat = new Intl.NumberFormat(undefined, {
  maximumSignificantDigits: 4,
});

function formatValue(value: number, unit: string) {
  return `${numberFormat.format(value)} ${unit}`;
}

function colorToken(slot: number) {
  return slot === 0 ? "--text-dim" : `--chart-${((slot - 1) % 8) + 1}`;
}

function slotDash(slot: number): [number, number] | undefined {
  const group = Math.floor((slot - 1) / 8);
  return group > 0 ? [4 + 2 * group, 3] : undefined;
}

function legendStroke(slot: number) {
  const color = `var(${colorToken(slot)})`;
  const dash = slotDash(slot);
  return dash
    ? `repeating-linear-gradient(to right, ${color} 0 ${dash[0]}px, transparent ${dash[0]}px ${dash[0] + dash[1]}px)`
    : color;
}

type HoverValue = { index: number; label: string; value: number };

type ChartProps = {
  title: string;
  series: UsageChartSeries[];
  tableSeries?: UsageChartSeries[];
  from: number;
  to: number;
  unit: "%" | "MTok";
  mark: "line" | "step" | "bar";
  bucketWidth?: number;
  reference?: number;
};

function ChartCanvas({
  title,
  series,
  from,
  to,
  unit,
  mark,
  bucketWidth = 0,
  reference,
}: ChartProps) {
  const theme = useCurrentTheme();
  const host = useRef<HTMLDivElement>(null);
  const [Plot, setPlot] = useState<typeof UPlot>();
  const [loadError, setLoadError] = useState(false);
  const [hover, setHover] = useState<{
    left: number;
    total?: number;
    groups: [time: number, values: HoverValue[]][];
  }>();

  useEffect(() => {
    let active = true;
    void loadUPlot().then(
      (uPlot) => {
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

  useLayoutEffect(() => {
    if (!Plot) return;
    const uPlot = Plot;
    const target = host.current!;
    const bar = mark === "bar";
    const css = getComputedStyle(target);
    const color = (token: string) => css.getPropertyValue(token).trim();
    const colors = series.map(({ slot }) => color(colorToken(slot)));
    const text = color("--text");
    const grid = color("--border");
    const font = `12px ${color("--font-sans")}`;
    const { times, values } = alignUsageSeries(
      series.map(({ points }) => points),
      mark === "step" ? "hold" : "interpolate",
    );
    const positions = bar
      ? times.map((time) => (time + Math.min(time + bucketWidth, to)) / 2)
      : times;
    const stack = [times.map(() => 0)];
    if (bar) {
      for (const segment of values) {
        const previous = stack.at(-1)!;
        stack.push(segment.map((value, i) => previous[i]! + (value ?? 0)));
      }
    }
    const data: UPlot.AlignedData = [
      positions,
      ...(bar ? stack.slice(1) : values),
    ];

    function barGeometry(self: UPlot, index: number) {
      const time = times[index]!;
      const span =
        self.valToPos(Math.min(time + bucketWidth, to), "x") -
        self.valToPos(time, "x");
      const width = Math.min(span * 0.8, 22);
      return {
        left: self.valToPos(positions[index]!, "x") - width / 2,
        width,
      };
    }

    function bars(seriesIndex: number): UPlot.Series.PathBuilder {
      return (self, _seriesIndex, first, last) => {
        const fill = new Path2D();
        const scale = uPlot.pxRatio;
        const segment = values[seriesIndex]!;
        const bottom = stack[seriesIndex]!;
        const top = stack[seriesIndex + 1]!;
        for (let i = first; i <= last; i++) {
          if (!segment[i]) continue;
          const { left, width } = barGeometry(self, i);
          const y = self.valToPos(top[i]!, "y", true);
          const height = self.valToPos(bottom[i]!, "y", true) - y;
          const gap =
            bottom[i]! > 0 && width >= 4 && height > 4 * scale ? 2 * scale : 0;
          fill.rect(
            self.bbox.left + left * scale,
            y,
            width * scale,
            height - gap,
          );
        }
        return { fill };
      };
    }

    const axis: UPlot.Axis = {
      font,
      stroke: text,
      grid: { stroke: grid, width: 1 },
      ticks: { stroke: grid, width: 1 },
    };
    let lineHover: HoverValue[] = [];
    const plot = new uPlot(
      {
        width: Math.max(target.clientWidth, 1),
        height: 224,
        legend: { show: false },
        cursor: {
          x: !bar,
          y: false,
          drag: { x: false, y: false },
          points: { show: false },
          move: (self, left, top) => {
            if (bar || left < 0) return [left, top];
            const index = self.posToIdx(left);
            const position = (i: number) => self.valToPos(positions[i]!, "x");
            lineHover = series.flatMap(({ label }, i) => {
              const samples = values[i]!;
              const sample = usageSampleIndexAt(samples, index, position, left);
              return sample === null
                ? []
                : [{ index: sample, label, value: samples[sample]! }];
            });
            let snap: number | undefined;
            let nearest = Infinity;
            for (const { index: sample } of lineHover) {
              if (sample === index) {
                snap = index;
                break;
              }
              const distance = Math.abs(position(sample) - left);
              if (distance < nearest) {
                snap = sample;
                nearest = distance;
              }
            }
            return [snap === undefined ? left : position(snap), top];
          },
        },
        scales: {
          x: { time: true, range: [from, to] },
          y: {
            range: (_self, _min, max) => [
              0,
              Math.max(
                reference ?? 0,
                Number.isFinite(max) ? max * 1.08 : 0,
                unit === "%" ? 100 : 0.001,
              ),
            ],
          },
        },
        axes: [
          { ...axis, space: 105 },
          {
            ...axis,
            gap: 6,
            ticks: { ...axis.ticks, size: 6 },
            size: ({ ctx }, labels: string[] | null) => {
              ctx.save();
              ctx.font = font;
              const width = Math.max(
                0,
                ...(labels ?? []).map((label) => ctx.measureText(label).width),
              );
              ctx.restore();
              return width + 14;
            },
            values: (_self, ticks) =>
              ticks.map((value) => formatValue(value, unit)),
          },
        ],
        series: [
          {},
          ...series.map(
            (_, i): UPlot.Series => ({
              stroke: colors[i],
              fill: bar ? colors[i] : undefined,
              width: bar ? 0 : 2,
              dash: slotDash(series[i]!.slot),
              paths: bar
                ? bars(i)
                : mark === "step"
                  ? uPlot.paths.stepped!({ align: 1 })
                  : undefined,
              points: {
                show: !bar,
                size: 4,
                width: 0,
                filter: (self) =>
                  shortUsageSegments(values[i]!, (index) =>
                    Math.round(self.valToPos(positions[index]!, "x", true)),
                  ),
              },
            }),
          ),
        ],
        hooks: {
          drawAxes:
            reference == null
              ? []
              : [
                  (self) => {
                    const { ctx, bbox } = self;
                    const y = self.valToPos(reference, "y", true);
                    ctx.save();
                    ctx.strokeStyle = color("--text-dim");
                    ctx.lineWidth = uPlot.pxRatio;
                    ctx.beginPath();
                    ctx.moveTo(bbox.left, y);
                    ctx.lineTo(bbox.left + bbox.width, y);
                    ctx.stroke();
                    ctx.restore();
                  },
                ],
          setCursor: [
            (self) => {
              const { idx, left, top } = self.cursor;
              if (
                idx == null ||
                left == null ||
                left < 0 ||
                top == null ||
                top < 0
              ) {
                setHover(undefined);
                return;
              }
              const hovered = bar
                ? series.flatMap(({ label }, index) => {
                    const value = values[index]![idx];
                    const mark = barGeometry(self, idx);
                    if (
                      value == null ||
                      value === 0 ||
                      left < mark.left ||
                      left >= mark.left + mark.width ||
                      top < self.valToPos(stack[index + 1]![idx]!, "y") ||
                      top > self.valToPos(stack[index]![idx]!, "y")
                    )
                      return [];
                    return [{ index: idx, label, value }];
                  })
                : lineHover;
              const groups = new Map<number, HoverValue[]>();
              for (const sample of hovered) {
                const time = times[sample.index]!;
                const group = groups.get(time);
                if (group) group.push(sample);
                else groups.set(time, [sample]);
              }
              setHover(
                groups.size
                  ? {
                      left: left + self.bbox.left / uPlot.pxRatio,
                      total: bar ? stack.at(-1)![idx] : undefined,
                      groups: [...groups].sort(([a], [b]) => a - b),
                    }
                  : undefined,
              );
            },
          ],
        },
      },
      data,
      target,
    );
    // uPlot rescales or re-evaluates a visible cursor from its old position.
    const clearCursor = () => {
      plot.setCursor({ left: -10, top: -10 });
    };
    const onScroll = (event: Event) => {
      // Conversations behind the modal scroll while they stream.
      if ((event.target as Node).contains(target)) clearCursor();
    };
    const resize = new ResizeObserver(() => {
      clearCursor();
      if (target.clientWidth > 0)
        plot.setSize({ width: target.clientWidth, height: 224 });
    });
    resize.observe(target);
    window.addEventListener("resize", clearCursor);
    window.addEventListener("scroll", onScroll, true);
    return () => {
      window.removeEventListener("resize", clearCursor);
      window.removeEventListener("scroll", onScroll, true);
      resize.disconnect();
      plot.destroy();
      setHover(undefined);
    };
  }, [Plot, theme, series, from, to, unit, mark, bucketWidth, reference]);

  return (
    <div class="usage-chart-graphic" role="img" aria-label={title}>
      <div ref={host} />
      {loadError && <p role="alert">Could not load the chart.</p>}
      {hover && (
        <div
          class="usage-chart-tooltip"
          style={{
            left: `clamp(0px, ${hover.left}px, 100% - min(15rem, 100%))`,
          }}
        >
          {hover.groups.map(([time, values]) => (
            <div key={time}>
              <time dateTime={new Date(time * 1000).toISOString()}>
                {dateFormat.format(time * 1000)}
              </time>
              {hover.total !== undefined && (
                <div>Total {formatValue(hover.total, unit)}</div>
              )}
              {values.map(({ label, value }, i) => (
                <div key={i}>
                  <strong>{formatValue(value, unit)}</strong> {label}
                </div>
              ))}
            </div>
          ))}
        </div>
      )}
    </div>
  );
}

export function UsageChart(props: ChartProps) {
  const { title, series, tableSeries = series, mark, unit } = props;
  const plotted = useMemo(
    () =>
      series.filter(({ points }) => points.some(([, value]) => value != null)),
    [series],
  );
  return (
    <section class="usage-chart">
      <h3>{title}</h3>
      {plotted.length ? (
        <>
          <ul class="usage-chart-legend">
            {plotted.map(({ label, slot }) => (
              <li key={slot}>
                <span
                  class={mark === "bar" ? "usage-chart-bar-key" : ""}
                  style={{ background: legendStroke(slot) }}
                />
                {label}
              </li>
            ))}
            {props.reference != null && (
              <li>
                <span />
                {props.reference}% reference
              </li>
            )}
          </ul>
          <ChartCanvas {...props} series={plotted} />
        </>
      ) : (
        <p>No data in this range.</p>
      )}
      {tableSeries.some(({ points }) =>
        points.some(([, value]) => value != null),
      ) && (
        <details>
          <summary>View {title.toLowerCase()} data</summary>
          <div class="usage-chart-table">
            <table aria-label={title}>
              <thead>
                <tr>
                  <th scope="col">Time</th>
                  <th scope="col">Series</th>
                  <th scope="col">Value</th>
                </tr>
              </thead>
              <tbody>
                {tableSeries.flatMap(({ label, points }, index) =>
                  points.map(([time, value]) =>
                    value == null ? null : (
                      <tr key={`${index}:${time}`}>
                        <td>{dateFormat.format(time * 1000)}</td>
                        <td>{label}</td>
                        <td>{formatValue(value, unit)}</td>
                      </tr>
                    ),
                  ),
                )}
              </tbody>
            </table>
          </div>
        </details>
      )}
    </section>
  );
}
