import type {
  UsageHistoryResponse,
  UsageHistoryRun,
  UsageTokenKind,
} from "./generated/protocol";

export type UsagePoint = [time: number, value: number | null];

export function alignUsageSeries(
  series: UsagePoint[][],
  between: "hold" | "interpolate",
) {
  const times = [
    ...new Set(series.flatMap((points) => points.map(([time]) => time))),
  ].sort((a, b) => a - b);
  const values = series.map((points) => {
    let next = 0;
    return times.map((time) => {
      while (next < points.length && points[next]![0] <= time) next++;
      if (next === 0) return null;
      const [start, from] = points[next - 1]!;
      if (start === time) return from;
      if (next === points.length || from === null) return null;
      const [end, to] = points[next]!;
      if (to === null) return null;
      return between === "hold"
        ? from
        : from + ((to - from) * (time - start)) / (end - start);
    });
  });
  return { times, values };
}

export function shortUsageSegments(
  samples: (number | null)[],
  x: (index: number) => number,
): number[] {
  const markers: number[] = [];
  let first = 0;
  for (let end = 0; end <= samples.length; end++) {
    if (end < samples.length && samples[end] !== null) continue;
    if (first < end && x(first) === x(end - 1))
      for (let i = first; i < end; i++) markers.push(i);
    first = end + 1;
  }
  return markers;
}

export function usageSampleIndexAt(
  samples: (number | null)[],
  index: number,
  position: (index: number) => number,
  pointer: number,
): number | null {
  const samplePosition = position(index);
  const neighbor = index + (pointer < samplePosition ? -1 : 1);
  const value = samples[index];
  if (
    value != null &&
    (Math.abs(samplePosition - pointer) <= 2 || samples[neighbor] != null)
  )
    return index;
  let nearest: number | null = null;
  let reach = 2;
  for (const step of [-1, 1]) {
    for (let i = index + step; i >= 0 && i < samples.length; i += step) {
      const offset = Math.abs(position(i) - pointer);
      if (offset > reach) break;
      const sample = samples[i];
      if (sample === null) continue;
      if (nearest === null || offset < reach) {
        nearest = i;
        reach = offset;
      }
      break;
    }
  }
  return nearest;
}

export function utilizationPoints(
  runs: UsageHistoryRun[],
  from: number,
  to: number,
): UsagePoint[] {
  const points = new Map<number, number | null>();
  for (const [i, run] of runs.entries()) {
    const next = runs[i + 1];
    const end = next?.connectedToPrevious ? next.first : run.last;
    if (end < from || (end === from && run.last < from) || run.first >= to)
      continue;
    const value = run.utilization ?? null;
    const start = Math.max(from, run.first);
    // Keep the held point at the reset boundary. The gap marker follows it
    // before any further observation, since wire timestamps are whole seconds.
    points.set(
      value === null && points.has(start) ? start + 0.5 : start,
      value,
    );
    if (run.last > start) points.set(Math.min(to, run.last), value);
    if (next?.connectedToPrevious) {
      if (next.first >= to || (value !== null && next.utilization == null))
        points.set(Math.min(to, next.first), value);
    } else if (next && run.last + 1 < next.first && run.last + 1 < to) {
      points.set(run.last + 1, null);
    }
  }
  return [...points];
}

export function recordedUtilization(
  runs: UsageHistoryRun[],
  from: number,
  to: number,
): UsagePoint[] {
  return runs.flatMap(({ first, last, utilization }) =>
    utilization == null
      ? []
      : [...new Set([first, last])]
          .filter((time) => time > from && time < to)
          .map((time): UsagePoint => [time, utilization]),
  );
}

const kindLabels: Record<UsageTokenKind, string> = {
  input: "Input",
  cacheRead: "Cache read",
  cacheWrite: "Cache write",
  output: "Output",
  reasoning: "Reasoning (of output)",
};

export type TokenSeries = { id: string; label: string; values: number[] };

function addValues(target: number[], values: number[], scale = 1) {
  values.forEach((value, i) => {
    target[i] = target[i]! + value / scale;
  });
}

export function tokenSeries(
  history: UsageHistoryResponse,
  grouping: "model" | "kind",
): TokenSeries[] {
  const groups = new Map<string, TokenSeries>();
  for (const { model, kind, values } of history.tokens) {
    if (grouping === "model" && kind === "reasoning") continue;
    const id = grouping === "model" ? model : kind;
    let group = groups.get(id);
    if (!group) {
      group = {
        id,
        label:
          grouping === "model" ? model || "Unknown model" : kindLabels[kind],
        values: Array<number>(values.length).fill(0),
      };
      groups.set(id, group);
    }
    addValues(group.values, values, 1_000_000);
  }
  const ids =
    grouping === "kind" ? Object.keys(kindLabels) : [...groups.keys()].sort();
  return ids
    .flatMap((id) => groups.get(id) ?? [])
    .filter(
      ({ values }) =>
        grouping === "kind" || values.some((value) => value !== 0),
    );
}

export function stackTokenKinds(kinds: TokenSeries[]) {
  const reasoning = kinds.find(({ id }) => id === "reasoning");
  return kinds.map((series) => {
    const slot = Object.keys(kindLabels).indexOf(series.id) + 1;
    return series.id === "output" && reasoning
      ? {
          ...series,
          slot,
          label: "Output excluding reasoning",
          values: series.values.map((value, i) => value - reasoning.values[i]!),
        }
      : { ...series, slot };
  });
}

const planLabelOrder = new Intl.Collator(undefined, { numeric: true });

export function comparePlanRows(a: { label: string }, b: { label: string }) {
  return planLabelOrder.compare(a.label, b.label);
}

export function assignUsageSlots(
  previous: ReadonlyMap<string, number>,
  ids: string[],
  limit = Infinity,
): ReadonlyMap<string, number> {
  const active = new Set(ids);
  const slots = new Map([...previous].filter(([id]) => active.has(id)));
  const occupied = new Set(slots.values());
  let slot = 1;
  for (const id of ids) {
    if (slots.has(id)) continue;
    while (occupied.has(slot)) slot++;
    if (slot > limit) break;
    slots.set(id, slot++);
  }
  return slots;
}

export function assignModelSlots(
  previous: ReadonlyMap<string, number>,
  models: TokenSeries[],
): ReadonlyMap<string, number> {
  const ranked = models
    .map(({ id, values }) => ({
      id,
      total: values.reduce((sum, value) => sum + value, 0),
    }))
    .filter(({ total }) => total > 0);
  ranked.sort(
    (a, b) => b.total - a.total || (a.id < b.id ? -1 : Number(a.id > b.id)),
  );
  return assignUsageSlots(
    previous,
    ranked.map(({ id }) => id),
    8,
  );
}

export function foldTokenModels(
  models: TokenSeries[],
  slots: ReadonlyMap<string, number>,
) {
  const active = models.filter(({ values }) =>
    values.some((value) => value !== 0),
  );
  const plotted = active
    .flatMap((model) => {
      const slot = slots.get(model.id);
      return slot === undefined ? [] : [{ ...model, slot }];
    })
    .sort((a, b) => a.slot - b.slot);
  const folded = active.filter(({ id }) => !slots.has(id));
  if (folded.length) {
    const values = Array<number>(folded[0]!.values.length).fill(0);
    for (const model of folded) addValues(values, model.values);
    plotted.push({ id: "", label: "Other", values, slot: 0 });
  }
  return plotted;
}
