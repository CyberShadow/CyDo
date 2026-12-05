import type { Notice } from "../protocol";

interface Props {
  notices: Record<string, Notice>;
}

export function NoticeBar({ notices }: Props) {
  const entries = Object.entries(notices);
  if (entries.length === 0) return null;
  return (
    <div class="notice-bar">
      {entries.map(([id, n]) => (
        <div key={id} class={`notice-item notice-${n.level}`}>
          <strong>{n.description}</strong>
          {n.impact && <span class="notice-impact"> {n.impact}</span>}
          {n.action_parts && (
            <span class="notice-action">
              {" "}
              {n.action_parts.map((part) =>
                part.kind === "code" ? (
                  <code class="inline-code">{part.text}</code>
                ) : (
                  part.text
                ),
              )}
            </span>
          )}
          {n.action &&
            (n.action_kind === "reload" ? (
              <>
                {" "}
                <button
                  class="notice-action notice-action-button"
                  onClick={() => {
                    location.reload();
                  }}
                >
                  {n.action}
                </button>
              </>
            ) : (
              <span class="notice-action"> {n.action}</span>
            ))}
        </div>
      ))}
    </div>
  );
}
