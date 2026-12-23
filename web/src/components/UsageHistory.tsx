import { useEffect, useMemo, useRef, useState } from "preact/hooks";
import type {
  AgentUsageMessage,
  UsageHistoryResponse,
} from "../generated/protocol";
import { Modal } from "../overlay";
import { serverEndpoints } from "../serverEndpoints";
import {
  assignModelSlots,
  assignUsageSlots,
  comparePlanRows,
  foldTokenModels,
  recordedUtilization,
  stackTokenKinds,
  tokenSeries,
  utilizationPoints,
} from "../usageHistoryData";
import { UsageCapacityChart } from "./UsageCapacityChart";
import { UsageChart, type UsageChartSeries } from "./UsageChart";
import "./UsageHistory.css";

const presets = [1, 7, 30, 90];

type Selection = { account: string; days: number };
type Loaded = {
  selection: Selection;
  response: UsageHistoryResponse;
  rowSlots: ReadonlyMap<string, number>;
  plan: {
    id: string;
    label: string;
    utilization: UsageChartSeries["points"];
    recorded: UsageChartSeries["points"];
    pace: UsageChartSeries["points"];
  }[];
  models: ReturnType<typeof tokenSeries>;
  modelSlots: ReadonlyMap<string, number>;
};

export function UsageHistory({
  initialAccount,
  live,
  onClose,
}: {
  initialAccount: string;
  live: Record<string, AgentUsageMessage>;
  onClose: () => void;
}) {
  const [selection, setSelection] = useState<Selection>({
    account: initialAccount,
    days: 7,
  });
  const [loaded, setLoaded] = useState<Loaded>();
  const [failed, setFailed] = useState<Selection>();
  const [grouping, setGrouping] = useState<"kind" | "model">("model");
  const { account, days } = selection;

  const observed = useRef<{ selection: Selection; live: typeof live }>();
  const request = useRef<AbortController>();

  useEffect(
    () => () => {
      request.current?.abort();
    },
    [],
  );
  useEffect(() => {
    const previous = observed.current;
    observed.current = { selection, live };
    if (
      previous?.selection === selection &&
      !Object.values(live).some(
        (message) =>
          message.provider_account_label === account &&
          message !== previous.live[message.agent],
      )
    )
      return;

    request.current?.abort();
    const controller = new AbortController();
    request.current = controller;
    const to = Math.floor(Date.now() / 1000) + 1;
    const params = new URLSearchParams({
      account,
      from: String(to - days * 86_400),
      to: String(to),
    });

    fetch(`${serverEndpoints.usageHistory}?${params}`, {
      signal: controller.signal,
    })
      .then((response) => {
        if (!response.ok) throw new Error();
        return response.json() as Promise<UsageHistoryResponse>;
      })
      .then((response) => {
        if (controller.signal.aborted) return;
        const plan = response.rows
          .map(({ id, label, runs, pace }) => ({
            id,
            label,
            utilization: utilizationPoints(runs, response.from, response.to),
            recorded: recordedUtilization(runs, response.from, response.to),
            pace: pace.map(({ t, value }): [number, number | null] => [
              t,
              value ?? null,
            ]),
          }))
          .filter(
            ({ utilization, pace }) =>
              utilization.some(([, value]) => value != null) ||
              pace.some(([, value]) => value != null),
          )
          .sort(comparePlanRows);
        const models = tokenSeries(response, "model");
        setFailed(undefined);
        setLoaded((previous) => {
          const sameAccount = previous?.selection.account === account;
          return {
            selection,
            response,
            plan,
            models,
            rowSlots: assignUsageSlots(
              sameAccount ? previous.rowSlots : new Map(),
              plan.map(({ id }) => id),
            ),
            modelSlots: assignModelSlots(
              sameAccount ? previous.modelSlots : new Map(),
              models,
            ),
          };
        });
      })
      .catch(() => {
        if (!controller.signal.aborted) setFailed(selection);
      });
  }, [selection, account, days, live]);

  const accounts = [
    ...new Set([account, ...(loaded?.response.accounts ?? [])]),
  ].sort();
  const visible = loaded?.selection === selection ? loaded : undefined;
  const planCharts = useMemo(() => {
    if (!visible) return;
    const { plan, rowSlots } = visible;
    const utilization: UsageChartSeries[] = plan.map(
      ({ id, label, utilization }) => ({
        label,
        slot: rowSlots.get(id)!,
        points: utilization,
      }),
    );
    const pace: UsageChartSeries[] = plan.map(({ id, label, pace }) => ({
      label,
      slot: rowSlots.get(id)!,
      points: pace,
    }));
    const recorded: UsageChartSeries[] = plan.map(
      ({ id, label, recorded }) => ({
        label,
        slot: rowSlots.get(id)!,
        points: recorded,
      }),
    );
    return { utilization, recorded, pace };
  }, [visible]);

  const tokenCharts = useMemo(() => {
    if (!visible) return;
    const { response, models, modelSlots } = visible;
    const tokens =
      grouping === "model" ? models : tokenSeries(response, grouping);
    const toPoints = (values: number[]): UsageChartSeries["points"] =>
      values.map((value, i) => [response.from + i * response.step, value]);
    const tokenTable = tokens.map(({ label, values }) => ({
      label,
      slot: 0,
      points: toPoints(values),
    }));
    const tokenPlot = (
      grouping === "model"
        ? foldTokenModels(tokens, modelSlots)
        : stackTokenKinds(tokens)
    ).map(({ label, slot, values }) => ({
      label,
      slot,
      points: toPoints(values),
    }));

    return { plot: tokenPlot, table: tokenTable };
  }, [visible, grouping]);

  const isPending = loaded?.selection !== selection && failed !== selection;
  return (
    <Modal
      class="usage-history"
      aria-labelledby="usage-history-title"
      onClose={onClose}
    >
      <header>
        <h2 id="usage-history-title">Usage history</h2>
        <button class="btn" type="button" autofocus onClick={onClose}>
          Close
        </button>
      </header>
      <div class="usage-history-filters">
        <div class="tabs" role="group" aria-label="Time range">
          {presets.map((preset) => (
            <button
              type="button"
              key={preset}
              class={days === preset ? "active" : ""}
              aria-pressed={days === preset}
              onClick={() => {
                if (days !== preset) setSelection({ account, days: preset });
              }}
            >
              {preset} d
            </button>
          ))}
        </div>
        <label>
          Account
          <select
            class="text-input"
            value={account}
            onChange={(event) => {
              setSelection({ account: event.currentTarget.value, days });
            }}
          >
            {accounts.map((label) => (
              <option value={label} key={label}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <label>
          Group tokens by
          <select
            class="text-input"
            value={grouping}
            onChange={(event) => {
              setGrouping(
                event.currentTarget.value === "model" ? "model" : "kind",
              );
            }}
          >
            <option value="model">Model</option>
            <option value="kind">Kind</option>
          </select>
        </label>
      </div>
      {failed === selection && (
        <p role="alert">Could not load usage history.</p>
      )}
      {isPending && <p role="status">Loading usage history…</p>}
      {visible && planCharts && tokenCharts && (
        <div>
          <UsageChart
            title="Plan utilization"
            mark="step"
            unit="%"
            from={visible.response.from}
            to={visible.response.to}
            series={planCharts.utilization}
            tableSeries={planCharts.recorded}
          />
          <UsageChart
            title="Projected usage at reset"
            mark="line"
            unit="%"
            from={visible.response.from}
            to={visible.response.to}
            series={planCharts.pace}
            reference={100}
          />
          <UsageChart
            title="Token usage"
            mark="bar"
            unit="MTok"
            from={visible.response.from}
            to={visible.response.to}
            series={tokenCharts.plot}
            tableSeries={tokenCharts.table}
            bucketWidth={visible.response.step}
          />
        </div>
      )}
      <UsageCapacityChart
        account={account}
        rows={
          loaded?.selection.account === account
            ? loaded.response.rows
            : undefined
        }
        live={live}
      />
    </Modal>
  );
}
