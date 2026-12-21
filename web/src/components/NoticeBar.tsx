import type { Notice, NoticePart } from "../protocol";
import { CodePre } from "./CopyButton";

function renderPart(part: NoticePart) {
  switch (part.kind) {
    case "text":
      return part.text;
    case "code":
      return <code class="inline-code">{part.text}</code>;
    case "code_block":
      return (
        <div class="markdown">
          <CodePre copyText={part.text}>
            <code>{part.text}</code>
          </CodePre>
        </div>
      );
    case "line_break":
      return <br />;
  }
}

// Notices made of one sentence stay inline after their description.
function ActionParts({ parts }: { parts: NoticePart[] }) {
  const multiline = parts.some(
    (part) => part.kind === "code_block" || part.kind === "line_break",
  );
  return multiline ? (
    <div class="notice-action">{parts.map(renderPart)}</div>
  ) : (
    <span class="notice-action"> {parts.map(renderPart)}</span>
  );
}

interface Props {
  notices: Record<string, Notice>;
  role?: "alert";
}

export function NoticeBar({ notices, role }: Props) {
  const entries = Object.entries(notices);
  if (entries.length === 0) return null;
  return (
    <div class="notice-bar" role={role}>
      {entries.map(([id, n]) => (
        <div key={id} class={`notice-item notice-${n.level}`}>
          <strong>{n.description}</strong>
          {n.impact && <span class="notice-impact"> {n.impact}</span>}
          {n.action_parts && <ActionParts parts={n.action_parts} />}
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
