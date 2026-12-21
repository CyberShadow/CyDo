import { DisclosureIcon } from "./DisclosureIcon";
import { useState } from "preact/hooks";
import type { AgentContextEvent } from "../protocol";

const encoder = new TextEncoder();

export function ContextDisclosure({
  records,
  variant,
}: {
  records: readonly AgentContextEvent[];
  variant: "setup" | "line" | "footer";
}) {
  const [open, setOpen] = useState(false);
  const names = [...new Set(records.map((record) => record.category))].join(
    ", ",
  );

  let size: string | undefined;
  if (variant === "setup") {
    let bytes = 0;
    for (const record of records) {
      for (const text of record.model_text!)
        bytes += encoder.encode(text).length;
    }
    size = bytes < 1000 ? `${bytes} B` : `${Math.round(bytes / 1000)} KB`;
  }

  return (
    <details
      class={`context-disclosure context-disclosure-${variant}`}
      onToggle={(event) => {
        setOpen(event.currentTarget.open);
      }}
    >
      <summary title={names}>
        {variant === "setup" ? (
          <>
            <DisclosureIcon open={open} />
            <span class="context-disclosure-names">
              Session context: {names}
            </span>
            <span class="context-disclosure-size">{` (${records.length} · ${size})`}</span>
          </>
        ) : (
          `${variant === "line" ? "Context: " : "+ "}${names}`
        )}
      </summary>
      {open && (
        <div class="context-disclosure-body">
          {records.map((record) => (
            <section key={record.uuid}>
              <strong>{record.category}</strong>
              {record.model_text!.map((text, index) => (
                <pre key={index}>{text}</pre>
              ))}
            </section>
          ))}
        </div>
      )}
    </details>
  );
}
