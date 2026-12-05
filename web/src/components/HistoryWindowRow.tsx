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
  if (expanding) {
    return (
      <div class="history-window-row">
        <div class="session-loading-progress">
          <div
            class="session-loading-bar"
            style={{
              width: `${total ? Math.min(100, ((received ?? 0) / total) * 100) : 0}%`,
            }}
          />
        </div>
      </div>
    );
  }

  return (
    <div class="history-window-row">
      <span>Earlier history not loaded</span>
      <button
        type="button"
        class="btn"
        data-testid="history-load-more"
        onClick={loadMore}
      >
        Load more
      </button>
      <button
        type="button"
        class="btn"
        data-testid="history-load-all"
        onClick={loadAll}
      >
        Load all
      </button>
    </div>
  );
}
