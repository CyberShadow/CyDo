interface Props {
  expanding: boolean;
  received?: number;
  total?: number;
  loadMore: () => void;
  loadAll: () => void;
}

export function HistoryWindowRow({
  expanding,
  received,
  total,
  loadMore,
  loadAll,
}: Props) {
  return (
    <div class="history-window-row">
      <span>
        {expanding ? "Loading earlier history…" : "Earlier history not loaded"}
      </span>
      <button
        type="button"
        data-testid="history-load-more"
        disabled={expanding}
        onClick={loadMore}
      >
        Load more
      </button>
      <button
        type="button"
        data-testid="history-load-all"
        disabled={expanding}
        onClick={loadAll}
      >
        Load all
      </button>
      {expanding && (
        <div class="session-loading-progress">
          <div
            class="session-loading-bar"
            style={{
              width: `${total ? Math.min(100, ((received ?? 0) / total) * 100) : 0}%`,
            }}
          />
        </div>
      )}
    </div>
  );
}
