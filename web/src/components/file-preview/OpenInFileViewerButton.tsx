import fileViewerIcon from "../../icons/file-viewer.svg?raw";

import type { LocalFileAccess } from "../LocalFileContext";

export function OpenInFileViewerButton({
  path,
  access,
}: {
  path: string;
  access: LocalFileAccess;
}) {
  if (!access.openInFileViewer) return null;
  return (
    <button
      type="button"
      class="msg-action-btn"
      aria-label={`Open ${path} in the file viewer`}
      title="Open in file viewer"
      onClick={() => {
        access.openInFileViewer?.(path);
      }}
    >
      <span
        class="action-icon"
        dangerouslySetInnerHTML={{ __html: fileViewerIcon }}
      />
    </button>
  );
}
