import type { DirectoryListing as DirectoryListingData } from "../../generated/protocol";
import { formatBytes } from "../../lib/formatBytes";
import { resolvePosixPath } from "../../lib/localFileLinks";
import type { LocalFileAccess } from "../LocalFileContext";
import { ExpandableCard } from "./ExpandableCard";
import { fileTabUrl, LiveFilePreview } from "./LiveFilePreview";
import { OpenInFileViewerButton } from "./OpenInFileViewerButton";

export function DirectoryListing({
  path,
  listing,
  access,
}: {
  path: string;
  listing: DirectoryListingData;
  access: LocalFileAccess;
}) {
  const remaining = listing.total - listing.entries.length;
  return (
    <div class="directory-listing">
      {listing.entries.map((entry, index) => {
        const entryPath = resolvePosixPath(path, entry.name);
        const isDirectory = entry.kind === "directory";
        const isFile = entry.kind === "file";
        return (
          <ExpandableCard
            summary={entry.size == null ? undefined : formatBytes(entry.size)}
            key={entry.name_lossy ? index : entryPath}
            description={entryPath}
            copyPath={entry.name_lossy ? undefined : entryPath}
            labelHref={
              isFile && !entry.name_lossy
                ? fileTabUrl(access.tid, entryPath)
                : undefined
            }
            label={
              <span
                class={[
                  isDirectory && "directory-entry-name",
                  entry.name.startsWith(".") && "directory-entry-hidden",
                ]
                  .filter(Boolean)
                  .join(" ")}
              >
                {entry.name}
                {isDirectory && "/"}
              </span>
            }
            annotation={
              entry.symlink_target !== undefined && (
                <span class="directory-entry-target">
                  {" → "}
                  {entry.symlink_target}
                </span>
              )
            }
            controls={
              isFile &&
              !entry.name_lossy && (
                <OpenInFileViewerButton path={entryPath} access={access} />
              )
            }
          >
            {!entry.name_lossy && (isDirectory || isFile) && (
              <LiveFilePreview path={entryPath} linkImage />
            )}
          </ExpandableCard>
        );
      })}
      {remaining > 0 && <div>… and {remaining} more</div>}
    </div>
  );
}
