/** "Work per 1% of plan used": daily evidence behind a fitted level. */
import { useLayoutEffect, useRef, useState } from "preact/hooks";
import type {
  AgentUsageMessage,
  UsageHistoryRow,
  UsageOrigin,
} from "../generated/protocol";
import closeIcon from "../icons/close-14.svg?raw";
import { useCurrentTheme } from "../useTheme";
import { useUsageCapacity } from "../useUsageCapacity";
import { drawCapacityMarks } from "../usageCapacityMarks";
import {
  changeLabel,
  formatConfidence,
  formatFactor,
  formatRange,
  kindNames,
  levelRuns,
  modelName,
  periodOf,
  numberFormat,
  possibleChangeLabel,
  scaleTop,
  unusableReasons,
  type CapacityUnit,
  type CapacityView,
  type ShownDay,
} from "../usageCapacityData";
import { KINDS } from "../usageCapacity/fitRow";
import type {
  CapacityChange,
  CapacitySegment,
  CostCell,
  Level,
} from "../usageCapacity/types";
import { comparePlanRows } from "../usageHistoryData";
import {
  plotHeight,
  plotStyle,
  tooltipPosition,
  trackPlot,
  useUPlot,
} from "../usagePlot";

const title = "Work per 1% of plan used";
const unitNames: Record<CapacityUnit, string> = {
  averageMix: "MTok per 1% at your average mix",
  raw: "Raw MTok per 1%",
};
const originNames: Record<UsageOrigin, string> = {
  live: "Live",
  imported: "Imported",
  mixed: "Live and imported",
};
const suspectReason =
  "Left out of the fit: the plan rose with almost no recorded tokens";

const dayFormat = new Intl.DateTimeFormat(undefined, { dateStyle: "medium" });
const shareFormat = new Intl.NumberFormat(undefined, {
  style: "percent",
  maximumSignificantDigits: 2,
});

const formatDay = (time: number) => dayFormat.format(time * 1000);
/** The days of a period, whose end is the start of the day after it. */
const formatPeriod = ({ start, end }: CapacitySegment) =>
  dayFormat.formatRange(start * 1000, (end - 1) * 1000);

function formatLevel({ value, range }: Level) {
  return range
    ? `${numberFormat.format(value)} (${formatRange(range)})`
    : numberFormat.format(value);
}

function formatChange(change: CapacityChange) {
  let label = changeLabel(change);
  if (change.range) {
    const [low, high] = change.range;
    label += ` (80% range ${formatFactor(low)} to ${formatFactor(high)})`;
  }
  return `${label}. Confidence that something changed: ${formatConfidence(change.confidence)}`;
}

/** Shares of the day's tokens by model and by kind, largest model first. */
function tokenShares(day: ShownDay) {
  const sum = (values: number[]) => values.reduce((a, b) => a + b, 0);
  const models = day.tokens.map((tokens) => ({
    name: modelName(tokens.model),
    count: sum(KINDS.map((kind) => tokens[kind])),
  }));
  const total = sum(models.map(({ count }) => count));
  const share = ({ name, count }: { name: string; count: number }) =>
    `${name} ${shareFormat.format(count / total)}`;
  return {
    total,
    byModel: models
      .filter(({ count }) => count > 0)
      .sort((a, b) => b.count - a.count)
      .map(share),
    byKind: KINDS.map((kind) => ({
      name: kindNames[kind],
      count: sum(day.tokens.map((tokens) => tokens[kind])),
    }))
      .filter(({ count }) => count > 0)
      .map(share),
  };
}

/** What is said about one day, in the tooltip and in the data table. */
function dayFacts(view: CapacityView, unit: CapacityUnit, day: ShownDay) {
  const fit = view.outcome === "fit" ? view : undefined;
  const segment = fit && periodOf(fit.segments, day);
  const level = segment?.[unit];
  const changes = (fit?.changes.filter((c) => c.at === day.start) ?? []).map(
    formatChange,
  );
  if (fit?.possible?.at === day.start)
    changes.push(possibleChangeLabel(fit.possible));
  const shown = day[unit];
  return {
    ...tokenShares(day),
    value: shown && numberFormat.format(shown.value),
    range: shown?.range && formatRange(shown.range),
    level: level && formatLevel(level),
    changes,
    suspect: day.suspect ? suspectReason : undefined,
  };
}

/**
 * The item picked by its start. One that a new result lacks is forgotten for
 * good, even if a later result has it again.
 */
function usePicked<T extends { start: number }>(items: readonly T[]) {
  const [start, setStart] = useState<number>();
  const item = items.find((item) => item.start === start);
  if (start !== undefined && !item) setStart(undefined);
  return [item, setStart] as const;
}

function CapacityPlot({
  view,
  unit,
  hovered,
  onHover,
}: {
  view: CapacityView;
  unit: CapacityUnit;
  hovered: ShownDay | undefined;
  onHover: (start: number | undefined) => void;
}) {
  const theme = useCurrentTheme();
  const host = useRef<HTMLDivElement>(null);
  const { Plot, loadError } = useUPlot();
  const [left, setLeft] = useState(0);

  useLayoutEffect(() => {
    if (!Plot) return;
    const uPlot = Plot;
    const target = host.current!;
    const { color, family, axis, yAxisWidth } = plotStyle(target);
    const colors = {
      text: color("--text"),
      dim: color("--text-dim"),
      surface: color("--bg-secondary"),
      day: color("--chart-1"),
      font: family,
    };
    const days: ShownDay[] = view.days;
    const positions = days.map((day) => (day.start + day.end) / 2);
    const top = scaleTop(view, unit);
    const plot = new uPlot(
      {
        width: Math.max(target.clientWidth, 1),
        height: plotHeight,
        legend: { show: false },
        cursor: {
          y: false,
          drag: { x: false, y: false },
          points: { show: false },
          move: (self, left, y) =>
            left < 0
              ? [left, y]
              : [self.valToPos(positions[self.posToIdx(left)]!, "x"), y],
        },
        scales: {
          x: {
            time: true,
            range: [days[0]!.start - 43_200, days.at(-1)!.end + 43_200],
          },
          y: { range: [0, top] },
        },
        axes: [
          { ...axis, space: 105 },
          {
            ...axis,
            gap: 6,
            ticks: { ...axis.ticks, size: 6 },
            size: yAxisWidth,
            values: (_self, ticks) =>
              ticks.map((value) => `${numberFormat.format(value)} MTok`),
          },
        ],
        // The marks are drawn by the hook; the series only carries the days.
        series: [{}, { paths: () => null, points: { show: false } }],
        hooks: {
          draw: [
            (self) => {
              const { bbox } = self;
              drawCapacityMarks(
                {
                  ctx: self.ctx,
                  x: (time) => self.valToPos(time, "x", true),
                  y: (value) => self.valToPos(value, "y", true),
                  ceiling: top,
                  left: bbox.left,
                  top: bbox.top,
                  width: bbox.width,
                  height: bbox.height,
                  ratio: uPlot.pxRatio,
                },
                view,
                unit,
                colors,
              );
            },
          ],
          ready: [
            (self) => {
              // A new plot reports no cursor before it is ready.
              if (hovered)
                self.setCursor({
                  left: self.valToPos(positions[days.indexOf(hovered)]!, "x"),
                  top: 0,
                });
            },
          ],
          setCursor: [
            (self) => {
              const { idx, left } = self.cursor;
              if (idx == null || left == null || left < 0) onHover(undefined);
              else {
                setLeft(left + self.bbox.left / uPlot.pxRatio);
                onHover(days[idx]!.start);
              }
            },
          ],
        },
      },
      [positions, days.map((day) => day[unit]?.value ?? null)],
      target,
    );
    const release = trackPlot(plot, target);
    return () => {
      release();
      plot.destroy();
    };
  }, [Plot, theme, view, unit]);

  const facts = hovered && dayFacts(view, unit, hovered);
  return (
    <div class="usage-chart-graphic" role="img" aria-label={title}>
      <div ref={host} />
      {loadError && <p role="alert">Could not load the chart.</p>}
      {hovered && facts && (
        <div class="usage-chart-tooltip" style={tooltipPosition(left)}>
          <time dateTime={new Date(hovered.start * 1000).toISOString()}>
            {formatDay(hovered.start)}
          </time>
          {facts.suspect && <div>{facts.suspect}</div>}
          <div>
            {facts.value ? (
              <>
                <strong>{facts.value}</strong> {unitNames[unit]}
              </>
            ) : (
              "No value for this day"
            )}
          </div>
          {facts.range && <div>80% range {facts.range}</div>}
          <div>
            {numberFormat.format(facts.total / 1e6)} MTok,{" "}
            {numberFormat.format(hovered.rise)}{" "}
            {hovered.rise === 1 ? "point" : "points"}
          </div>
          {facts.level && <div>Level {facts.level}</div>}
          {facts.changes.map((change) => (
            <div key={change}>{change}</div>
          ))}
          <div>{originNames[hovered.origin]}</div>
          {facts.byModel.length > 0 && (
            <>
              <div>By model: {facts.byModel.join(", ")}</div>
              <div>By kind: {facts.byKind.join(", ")}</div>
            </>
          )}
        </div>
      )}
    </div>
  );
}

function Legend({ view, unit }: { view: CapacityView; unit: CapacityUnit }) {
  const runs = levelRuns(view, unit);
  const changes = view.outcome === "fit" && view.changes.length > 0;
  const possible = view.outcome === "fit" && view.possible !== null;
  return (
    <ul class="usage-chart-legend">
      {runs.length > 0 && (
        <li>
          <span class="usage-capacity-level" />
          Level
        </li>
      )}
      {runs.some((run) => run.range) && (
        <li>
          <span class="usage-capacity-band" />
          80% range of the level
        </li>
      )}
      <li>
        {view.days.some((day) => day[unit]?.range) ? (
          <>
            <span class="usage-capacity-day" />
            Day, with its 80% range
          </>
        ) : (
          <>
            <span class="usage-capacity-point" />
            Day
          </>
        )}
      </li>
      {changes && (
        <li>
          <span class="usage-capacity-change" />
          Change
        </li>
      )}
      {possible && (
        <li>
          <span class="usage-capacity-change usage-capacity-possible" />
          Possible change
        </li>
      )}
      {view.days.some((day) => day.suspect) && (
        <li>
          <span
            class="usage-capacity-suspect"
            dangerouslySetInnerHTML={{ __html: closeIcon }}
          />
          Left out of the fit
        </li>
      )}
    </ul>
  );
}

function CostTableCell({ cell }: { cell: CostCell }) {
  if ("unusable" in cell) {
    const reason = unusableReasons[cell.unusable];
    return (
      <td title={reason}>
        <span class="usage-capacity-hidden">{reason}</span>
      </td>
    );
  }
  return <td>{formatLevel(cell)}</td>;
}

function CostTable({
  segment,
  current,
}: {
  segment: CapacitySegment;
  current: boolean;
}) {
  return (
    <table aria-label="Cost by model and token kind">
      <caption>
        MTok per 1% of the limit (80% range),{" "}
        {current ? "current period" : "period"} from {formatDay(segment.start)}
      </caption>
      <thead>
        <tr>
          <th scope="col">Model</th>
          {KINDS.map((kind) => (
            <th scope="col" key={kind}>
              {kindNames[kind]}
            </th>
          ))}
        </tr>
      </thead>
      <tbody>
        {segment.costs.map(({ model, cells }) => (
          <tr key={model}>
            <th scope="row">{modelName(model)}</th>
            {KINDS.map((kind) => (
              <CostTableCell key={kind} cell={cells[kind]} />
            ))}
          </tr>
        ))}
      </tbody>
    </table>
  );
}

function DayTable({ view, unit }: { view: CapacityView; unit: CapacityUnit }) {
  return (
    <table aria-label={title}>
      <thead>
        <tr>
          <th scope="col">Day</th>
          <th scope="col">{unitNames[unit]}</th>
          <th scope="col">80% range</th>
          <th scope="col">MTok</th>
          <th scope="col">Points</th>
          <th scope="col">Level</th>
          <th scope="col">By model</th>
          <th scope="col">By kind</th>
          <th scope="col">Source</th>
          <th scope="col">Notes</th>
        </tr>
      </thead>
      <tbody>
        {view.days.map((day) => {
          const facts = dayFacts(view, unit, day);
          return (
            <tr key={day.start}>
              <td>{formatDay(day.start)}</td>
              <td>{facts.value}</td>
              <td>{facts.range}</td>
              <td>{numberFormat.format(facts.total / 1e6)}</td>
              <td>{numberFormat.format(day.rise)}</td>
              <td>{facts.level}</td>
              <td>{facts.byModel.join(", ")}</td>
              <td>{facts.byKind.join(", ")}</td>
              <td>{originNames[day.origin]}</td>
              <td>
                {[...facts.changes, facts.suspect].filter(Boolean).join(". ")}
              </td>
            </tr>
          );
        })}
      </tbody>
    </table>
  );
}

function CapacityDetails({
  view,
  unit,
  hovered,
}: {
  view: CapacityView;
  unit: CapacityUnit;
  hovered: ShownDay | undefined;
}) {
  const fit = view.outcome === "fit" ? view : undefined;
  const segments = fit?.segments ?? [];
  const current = segments.at(-1);
  // An earlier period; undefined follows the current one.
  const [picked, setPicked] = usePicked(segments);
  const selected = picked ?? current;
  const segment = hovered && fit ? periodOf(segments, hovered) : selected;
  const others =
    !!fit &&
    fit.days.some((day) =>
      day.tokens.some((tokens) => !fit.models.includes(tokens.model)),
    );
  return (
    <details>
      <summary>View {title.toLowerCase()} data</summary>
      {fit && selected && segment && (
        <>
          {fit.segments.length > 1 && (
            <div class="usage-history-filters">
              <label>
                Period
                <select
                  class="text-input"
                  value={selected.start}
                  onChange={(event) => {
                    const start = Number(event.currentTarget.value);
                    setPicked(start === current!.start ? undefined : start);
                  }}
                >
                  {fit.segments.map((period) => (
                    <option key={period.start} value={period.start}>
                      {formatPeriod(period)}
                    </option>
                  ))}
                </select>
              </label>
            </div>
          )}
          <div class="usage-chart-table">
            <CostTable segment={segment} current={segment === current} />
          </div>
          {fit.borrowedFrom && (
            <p>
              Token kind ratios are borrowed from {fit.borrowedFrom.label} of{" "}
              {fit.borrowedFrom.account}.
            </p>
          )}
          {others && <p>Other models count as {modelName(fit.models[0]!)}.</p>}
        </>
      )}
      <div class="usage-chart-table">
        <DayTable view={view} unit={unit} />
      </div>
    </details>
  );
}

function CapacityBody({
  view,
  unit,
}: {
  view: CapacityView;
  unit: CapacityUnit;
}) {
  const [hovered, setHovered] = usePicked<ShownDay>(view.days);
  return (
    <>
      {view.outcome === "notEnoughData" && (
        <p>Not enough data for a level yet</p>
      )}
      {view.days.length > 0 && (
        <>
          <p>{unitNames[unit]}</p>
          <Legend view={view} unit={unit} />
          <CapacityPlot
            view={view}
            unit={unit}
            hovered={hovered}
            onHover={setHovered}
          />
          {view.outcome !== "failed" && view.uncalibrated && (
            <p>
              Too few comparable days to calibrate the day ranges: they show
              rounding only.
            </p>
          )}
          <CapacityDetails view={view} unit={unit} hovered={hovered} />
        </>
      )}
    </>
  );
}

export function UsageCapacityChart({
  account,
  rows,
  live,
}: {
  account: string;
  /** The account's plan limits; undefined while they load. */
  rows: UsageHistoryRow[] | undefined;
  live: Record<string, AgentUsageMessage>;
}) {
  const [picked, setPicked] = useState<{ account: string; id: string }>();
  const [unit, setUnit] = useState<CapacityUnit>("averageMix");
  const sorted = rows && [...rows].sort(comparePlanRows);
  const row =
    sorted?.find(({ id }) => picked?.account === account && id === picked.id) ??
    sorted?.find(({ models }) => !models) ??
    sorted?.[0];
  const { view, requestFailed } = useUsageCapacity(account, row?.id, live);
  if (!row) return null;
  // Without a level there is only the raw unit.
  const hasLevel = !view || view.outcome === "fit";
  const shownUnit = hasLevel ? unit : "raw";
  return (
    <section class="usage-chart usage-capacity">
      <h3>{title}</h3>
      <div class="usage-history-filters">
        <label>
          Plan limit
          <select
            class="text-input"
            value={row.id}
            onChange={(event) => {
              setPicked({ account, id: event.currentTarget.value });
            }}
          >
            {sorted!.map(({ id, label }) => (
              <option key={id} value={id}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <label>
          Unit
          <select
            class="text-input"
            value={shownUnit}
            disabled={!hasLevel}
            onChange={(event) => {
              setUnit(
                event.currentTarget.value === "raw" ? "raw" : "averageMix",
              );
            }}
          >
            <option value="averageMix">Average mix</option>
            <option value="raw">Raw tokens</option>
          </select>
        </label>
      </div>
      {requestFailed && (
        <p role="alert">Could not load work per 1% of plan data.</p>
      )}
      {view?.outcome === "failed" && (
        <p role="alert">Could not compute the level.</p>
      )}
      {!view && !requestFailed && <p role="status">Calculating…</p>}
      {view && (
        <CapacityBody
          key={JSON.stringify([account, row.id])}
          view={view}
          unit={shownUnit}
        />
      )}
    </section>
  );
}
