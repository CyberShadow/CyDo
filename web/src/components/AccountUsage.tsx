import type {
  AgentUsageMeasureMessage,
  AgentUsageRowMessage,
  AgentUsageMessage,
  UiConfig,
} from "../protocol";

/** How far ahead to warn that the login expires (as the Claude CLI does). */
const loginExpiryWarningDays = 10;

/** A warning that the account login is about to expire, if it is. */
export function loginExpiryWarning(
  expiresAt: string | undefined,
  nowMs: number,
): string | null {
  if (expiresAt === undefined) return null;
  const msLeft = Date.parse(expiresAt) - nowMs;
  const dayMs = 24 * 60 * 60 * 1000;
  if (msLeft > loginExpiryWarningDays * dayMs) return null;
  if (msLeft <= 0) return "Login expired";
  const days = Math.ceil(msLeft / dayMs);
  return `Login expires in ${days} ${days === 1 ? "day" : "days"}`;
}

function clamp01(value: number): number {
  if (!Number.isFinite(value)) return 0;
  if (value < 0) return 0;
  if (value > 1) return 1;
  return value;
}

export function usagePercent(measure: AgentUsageMeasureMessage): number | null {
  switch (measure.kind) {
    // Keep the switch exhaustive when the protocol adds another measure kind.
    // eslint-disable-next-line @typescript-eslint/no-unnecessary-condition
    case "percent":
      return measure.utilization ?? null;
    default: {
      const kind: never = measure.kind;
      throw new Error(`Unknown usage measure kind: ${kind}`);
    }
  }
}

function displayedPercent(row: AgentUsageRowMessage, remaining: boolean) {
  const percent = usagePercent(row.measure);
  return percent !== null && remaining ? 100 - percent : percent;
}

function usageValueText(percent: number | null): string {
  return percent === null ? "--" : `${percent.toFixed(0)}%`;
}

export function computeUsagePaceRatio(
  utilizationPercent: number,
  resetsAtSeconds: number | undefined,
  windowSeconds: number | undefined,
  nowSeconds: number,
): number {
  const usageFraction = clamp01(utilizationPercent / 100);
  if (!Number.isFinite(resetsAtSeconds) || !windowSeconds) {
    return usageFraction / 0.05;
  }
  const remaining = (resetsAtSeconds as number) - nowSeconds;
  const timeProgress = clamp01((windowSeconds - remaining) / windowSeconds);
  return usageFraction / Math.max(timeProgress, 0.05);
}

export function usageFillColor(
  utilizationPercent: number,
  resetsAtSeconds: number | undefined,
  windowSeconds: number | undefined,
  nowSeconds: number,
): string {
  const usageFraction = clamp01(utilizationPercent / 100);
  if (usageFraction <= 0.01) return "rgb(76, 175, 80)";
  const ratio = computeUsagePaceRatio(
    utilizationPercent,
    resetsAtSeconds,
    windowSeconds,
    nowSeconds,
  );
  if (ratio >= 1.5) return "rgb(220, 67, 67)";
  if (ratio >= 1.0) return "rgb(242, 153, 74)";
  return "rgb(173, 186, 73)";
}

export function percentUsageFillColor(utilizationPercent: number): string {
  const pct = clamp01(utilizationPercent / 100) * 100;
  const red = Math.round(255 * Math.min(1, pct / 50));
  const green = Math.round(255 * Math.min(1, (100 - pct) / 50));
  return `rgb(${red}, ${green}, 0)`;
}

function usageTitle(
  window: AgentUsageRowMessage,
  pct: number | null,
  remaining: boolean,
): string {
  const status = window.status ? `, status: ${window.status}` : "";
  const resetTs = window.resets_at;
  const reset =
    Number.isFinite(resetTs) && resetTs
      ? `, resets: ${new Date(resetTs * 1000).toLocaleString()}`
      : "";
  if (pct === null) return `${window.label}: unknown${status}${reset}`;
  const suffix = remaining ? " remaining" : "";
  return `${window.label}: ${pct.toFixed(1)}%${suffix}${status}${reset}`;
}

export function AccountUsage({
  accountUsage,
  usageModel,
  ui,
  onOpenHistory,
}: {
  accountUsage?: AgentUsageMessage;
  usageModel: string;
  ui?: UiConfig;
  onOpenHistory?: (account: string) => void;
}) {
  const remaining = ui?.usage?.remaining ?? false;
  const nowSeconds = Date.now() / 1000;
  const visibleRows: AgentUsageRowMessage[] = [];
  const hiddenRows: AgentUsageRowMessage[] = [];
  for (const row of accountUsage?.rows ?? []) {
    const visible =
      row.models == null ||
      (usageModel !== "" && row.models.includes(usageModel));
    (visible ? visibleRows : hiddenRows).push(row);
  }
  const otherLimits = hiddenRows.length
    ? `\nOther limits: ${hiddenRows
        .map(
          (row) =>
            `${row.label} ${usageValueText(displayedPercent(row, remaining))}`,
        )
        .join(", ")}`
    : "";
  const loginWarning = loginExpiryWarning(
    accountUsage?.credential_expires_at,
    Date.now(),
  );
  const showAccountUsage = visibleRows.length > 0;
  const error = accountUsage?.error;
  if (!showAccountUsage && !loginWarning && !error) return null;
  return (
    <div class="sidebar-account">
      {loginWarning && (
        <span
          class="account-login-expiry"
          title={`The Claude login expires ${accountUsage!.credential_expires_at!}. Run /login in Claude Code to renew it.`}
        >
          {loginWarning}
        </span>
      )}
      {error && (
        <span class="account-usage-error" title={error}>
          usage unavailable: {error}
        </span>
      )}
      {showAccountUsage && (
        <button
          type="button"
          class="btn account-usage"
          aria-label="Open usage history"
          title={`Account usage${otherLimits}`}
          onClick={(event) => {
            event.currentTarget.focus();
            onOpenHistory?.(accountUsage!.provider_account_label);
          }}
        >
          {visibleRows.map((row) => {
            const pct = usagePercent(row.measure);
            const color =
              pct === null
                ? "var(--border)"
                : ui?.usage?.coloring === "percent"
                  ? percentUsageFillColor(pct)
                  : usageFillColor(
                      pct,
                      row.resets_at ?? undefined,
                      row.period_seconds ?? undefined,
                      nowSeconds,
                    );
            const shownPct = displayedPercent(row, remaining);
            return (
              <span
                key={row.id}
                class="account-usage-row"
                title={usageTitle(row, shownPct, remaining) + otherLimits}
              >
                <span class="account-usage-label">{row.label}</span>
                <span class="account-usage-bar">
                  <span
                    class="account-usage-fill"
                    style={{
                      width: `${shownPct ?? 0}%`,
                      backgroundColor: color,
                    }}
                  />
                </span>
                <span class="account-usage-value">
                  {usageValueText(shownPct)}
                </span>
              </span>
            );
          })}
        </button>
      )}
    </div>
  );
}
