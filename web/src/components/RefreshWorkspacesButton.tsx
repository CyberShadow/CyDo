import { iconHtml } from "../icons/iconHtml";
import refreshIcon from "../icons/refresh.svg?raw";

interface Props {
  onClick: () => void;
  scanState: "idle" | "requested" | "scanning";
  label: string;
}

export function RefreshWorkspacesButton({ onClick, scanState, label }: Props) {
  return (
    <button
      class="sidebar-new-btn refresh-workspaces-btn"
      onClick={onClick}
      title={label}
      aria-label={label}
      disabled={scanState !== "idle"}
    >
      {scanState === "scanning" ? (
        <span class="refresh-spinner" />
      ) : (
        <span
          class={
            scanState === "requested"
              ? "action-icon refresh-requested"
              : "action-icon"
          }
          aria-hidden="true"
          dangerouslySetInnerHTML={iconHtml(refreshIcon)}
        />
      )}
    </button>
  );
}
