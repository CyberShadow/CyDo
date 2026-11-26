import type { Notice } from "../protocol";
import { isPlainLeftClick } from "../utils";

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
            ) : n.action_kind === "login" ? (
              <>
                {" "}
                <a
                  class="notice-action notice-action-button"
                  href={`/auth/login?next=${encodeURIComponent(location.pathname + location.search)}`}
                  onClick={(event) => {
                    if (!isPlainLeftClick(event)) return;
                    // The login page is served outside the SPA router.
                    event.preventDefault();
                    event.stopPropagation();
                    location.assign(event.currentTarget.href);
                  }}
                >
                  {n.action}
                </a>
              </>
            ) : (
              <span class="notice-action"> {n.action}</span>
            ))}
        </div>
      ))}
    </div>
  );
}
