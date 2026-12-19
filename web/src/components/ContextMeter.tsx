import { useDevMode } from "../devMode";
import viewSourceIcon from "../icons/view-source-14.svg?raw";

const compactCount = new Intl.NumberFormat(undefined, {
  notation: "compact",
  maximumFractionDigits: 1,
});
const exactCount = new Intl.NumberFormat();

export function formatContextUsage(
  usedTokens: number,
  contextWindow: number,
  autoCompactTokens?: number,
) {
  const percentage = (tokens: number) => {
    const percent = (tokens / contextWindow) * 100;
    return percent > 0 && percent < 1 ? "<1%" : `${Math.round(percent)}%`;
  };
  let text = `${percentage(usedTokens)} · ${compactCount.format(usedTokens)} / ${compactCount.format(contextWindow)}`;
  let title = `${exactCount.format(usedTokens)} of ${exactCount.format(contextWindow)} tokens`;
  if (autoCompactTokens !== undefined) {
    text += ` · auto-compacts at ${percentage(autoCompactTokens)}`;
    title += `; auto-compacts at ${exactCount.format(autoCompactTokens)}`;
  }
  return { text, title };
}

export function ContextMeter({
  usedTokens,
  contextWindow,
  autoCompactTokens,
  sourceToggle,
}: {
  usedTokens: number;
  contextWindow: number;
  autoCompactTokens?: number;
  sourceToggle?: { open: boolean; onToggle: () => void };
}) {
  const devMode = useDevMode();
  const { text, title } = formatContextUsage(
    usedTokens,
    contextWindow,
    autoCompactTokens,
  );
  return (
    <>
      <span class="task-panel-context" title={title}>
        {text}
      </span>
      {devMode && sourceToggle && (
        <button
          type="button"
          class="msg-action-btn view-source-btn"
          title="View source"
          aria-expanded={sourceToggle.open}
          onClick={sourceToggle.onToggle}
        >
          <span
            class="action-icon"
            dangerouslySetInnerHTML={{ __html: viewSourceIcon }}
          />
        </button>
      )}
    </>
  );
}
