import { useDevMode } from "../devMode";
import { extraFieldEntries } from "../toolResultFields";

export function ExtraFields({ extras }: { extras?: Record<string, unknown> }) {
  const devMode = useDevMode();
  const fields = extraFieldEntries(extras);
  if (!devMode || fields.length === 0) return null;
  return (
    <div class="unknown-extra-fields">
      {fields.map(([key, value]) => (
        <div key={key} class="tool-input-field">
          <span class="field-label">{key}:</span>
          <span class="field-value">
            {" "}
            {typeof value === "string" ? value : JSON.stringify(value)}
          </span>
        </div>
      ))}
    </div>
  );
}
