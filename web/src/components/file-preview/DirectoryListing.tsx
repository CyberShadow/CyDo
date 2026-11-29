import type { DirectoryListing as DirectoryListingData } from "../../generated/protocol";
import { resolvePosixPath } from "../../lib/localFileLinks";
import type { LocalFileAccess } from "../LocalFileContext";
import { ExpandableRow } from "./ExpandableRow";
import { LiveFilePreview } from "./LiveFilePreview";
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
          <ExpandableRow
            key={entry.name_lossy ? index : entryPath}
            description={entryPath}
            label={
              <span
                class={
                  entry.name.startsWith(".")
                    ? "local-file-link-label directory-entry-hidden"
                    : "local-file-link-label"
                }
              >
                <code class="inline-code">
                  <span
                    class={isDirectory ? "directory-entry-name" : undefined}
                  >
                    {entry.name}
                    {isDirectory && "/"}
                  </span>
                  {entry.symlink_target !== undefined && (
                    <span class="directory-entry-target">
                      {" → "}
                      {entry.symlink_target}
                    </span>
                  )}
                </code>
              </span>
            }
            meta={
              isFile &&
              !entry.name_lossy && (
                <OpenInFileViewerButton path={entryPath} access={access} />
              )
            }
          >
            {!entry.name_lossy &&
              (isDirectory ? (
                <LiveFilePreview path={entryPath} />
              ) : (
                isFile && (
                  <figure class="local-file-expansion">
                    <figcaption class="local-file-expansion-caption">
                      {entry.name}
                    </figcaption>
                    <div class="local-file-expansion-body">
                      <LiveFilePreview path={entryPath} />
                    </div>
                  </figure>
                )
              ))}
          </ExpandableRow>
        );
      })}
      {remaining > 0 && <div>… and {remaining} more</div>}
    </div>
  );
}
