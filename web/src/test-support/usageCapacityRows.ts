/** Seeded synthetic capacity evidence for the tests of the capacity fit. */
import type {
  UsageCapacityDay,
  UsageCapacityResponse,
  UsageCapacityRow,
  UsageCapacityTokens,
} from "../generated/protocol";

export const DAY = 86_400;
export const FIRST = 20_000 * DAY;

type Kinds = Omit<UsageCapacityTokens, "model">;

/** Percent of the limit per MTok. */
const COSTS: Kinds = {
  input: 0.4,
  cacheRead: 0.02,
  cacheWrite: 0.5,
  output: 2,
};
/** MTok of a typical day. */
const VOLUME: Kinds = {
  input: 0.5,
  cacheRead: 300,
  cacheWrite: 10,
  output: 2,
};

export interface Design {
  seed: number;
  days: number;
  id?: string;
  volume?: Kinds;
  /** Log scatter of each kind between blocks: how much the mix varies. */
  spread?: number;
  /** Log scatter of a day's plan readings against its tokens. */
  noise?: number;
  /** From `at` on, the allowance or the costs of kinds are multiplied. */
  changes?: { at: number; allowance?: number; costs?: Partial<Kinds> }[];
}

function uniform(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x9e3779b9) >>> 0;
    let t = state;
    t = Math.imul(t ^ (t >>> 16), 0x21f0aaad);
    t = Math.imul(t ^ (t >>> 15), 0x735a2d97);
    return ((t ^ (t >>> 15)) >>> 0) / 4294967296;
  };
}

export function syntheticRow({
  seed,
  days,
  id = "five_hour",
  volume = VOLUME,
  spread = 0.6,
  noise = 0.06,
  changes = [],
}: Design): UsageCapacityRow {
  const random = uniform(seed);
  const normal = () =>
    Math.sqrt(-2 * Math.log(1 - random())) * Math.cos(2 * Math.PI * random());
  let reading = random();
  const out: UsageCapacityDay[] = [];
  for (let day = 0; day < days; day++) {
    const costs = { ...COSTS };
    let allowance = 1;
    for (const change of changes) {
      if (day < change.at) continue;
      allowance *= change.allowance ?? 1;
      for (const [kind, factor] of Object.entries(change.costs ?? {}))
        costs[kind as keyof Kinds] *= factor;
    }
    const size = Math.exp(0.3 * normal());
    const scatter = Math.exp(noise * normal());
    const blocks = Array.from({ length: 2 + Math.floor(3 * random()) }, () => {
      const tokens: UsageCapacityTokens = {
        model: "opus",
        input: 0,
        cacheRead: 0,
        cacheWrite: 0,
        output: 0,
      };
      let percent = 0;
      for (const kind of Object.keys(COSTS) as (keyof Kinds)[]) {
        tokens[kind] = Math.floor(
          (volume[kind] * 1e6 * size * Math.exp(spread * normal())) / 3,
        );
        percent += (tokens[kind] / 1e6) * costs[kind];
      }
      const previous = Math.floor(reading);
      reading += (percent * scatter) / allowance;
      return { rise: Math.floor(reading) - previous, tokens: [tokens] };
    });
    out.push({
      start: FIRST + day * DAY,
      end: FIRST + (day + 1) * DAY,
      pieces: 1,
      suspect: false,
      origin: "live",
      blocks,
    });
  }
  return { account: "synthetic", id, label: id, days: out };
}

export function response(
  row: UsageCapacityRow,
  siblings: UsageCapacityRow[] = [],
): UsageCapacityResponse {
  const to = row.days.at(-1)?.end ?? FIRST;
  return { to, next: to + 3 * 3600, row, siblings };
}
