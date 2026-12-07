import type { JSX } from "preact";
import {
  highlightClass,
  useHighlight,
  renderHighlightedSource,
  langFromPath,
} from "../../highlight";
import { detectRenderableFormat } from "../../lib/fileFormats";
import { CodePre } from "../CopyButton";
import { LocalFileDocument } from "../LocalFileContext";
import { Markdown } from "../Markdown";
import { SourceRenderedToggle } from "./SourceRenderedToggle";

/** Inline SVG rendered from raw SVG content string. */
export function SvgPreview({
  content,
  link,
}: {
  content: string;
  link?: string;
}) {
  const dataUri = `data:image/svg+xml,${encodeURIComponent(content.trim())}`;
  const image = (
    <img src={dataUri} alt="SVG preview" class="tool-result-image" />
  );
  return (
    <div class="tool-result-images">
      {link ? (
        <a
          class="live-file-image-link"
          href={link}
          target="_blank"
          rel="noopener noreferrer"
        >
          {image}
        </a>
      ) : (
        image
      )}
    </div>
  );
}

export function FileContentPreview({
  filePath,
  agentReported,
  content,
  sourceContent,
  renderedView,
  svgLink,
  defaultSource = false,
}: {
  filePath?: string;
  agentReported?: boolean;
  content: string;
  sourceContent?: string;
  renderedView?: JSX.Element;
  svgLink?: string;
  defaultSource?: boolean;
}) {
  const format = detectRenderableFormat(filePath, content);
  const lang = filePath ? langFromPath(filePath) : null;
  const sourceText = sourceContent ?? content;
  const sourceLang = format === "markdown" ? "markdown" : lang;
  const { tokens: codeTokens, pending } = useHighlight(sourceText, sourceLang);

  const sourceView = (
    <CodePre
      class={highlightClass(pending, "write-content")}
      copyText={sourceText}
    >
      {renderHighlightedSource(sourceText, codeTokens)}
    </CodePre>
  );

  if (renderedView) {
    return (
      <SourceRenderedToggle
        defaultSource={defaultSource}
        sourceView={sourceView}
        renderedView={renderedView}
      />
    );
  }

  if (format === "markdown") {
    const markdown = (
      <Markdown
        text={content}
        class="write-content-markdown"
        documentMode
        enableSourceToggle={false}
      />
    );
    return (
      <SourceRenderedToggle
        defaultSource={defaultSource}
        sourceView={sourceView}
        renderedView={
          filePath ? (
            <LocalFileDocument
              filePath={filePath}
              agentReported={agentReported}
            >
              {markdown}
            </LocalFileDocument>
          ) : (
            markdown
          )
        }
      />
    );
  }

  if (format === "svg") {
    return (
      <SourceRenderedToggle
        defaultSource={defaultSource}
        sourceView={sourceView}
        renderedView={<SvgPreview content={content} link={svgLink} />}
      />
    );
  }

  return sourceView;
}
