import { draftImageUrl } from "../draftImages";
import { useDevMode } from "../devMode";
import { renderedUserContentTypes } from "../toolResultFields";
import { ExtraFields } from "./ExtraFields";
import type { DisplayMessage } from "../types";
import { isHeicType } from "../imageSniff";
import { MessageBox } from "./MessageBox";
import { Markdown } from "./Markdown";

interface Props {
  message: DisplayMessage;
  tid?: number;
  onRecall?: (tid: number, id: string) => void;
}

export function UserImage({
  data,
  media_type,
}: {
  data: string;
  media_type: string;
}) {
  return isHeicType(media_type) ? (
    <span class="user-image-label">HEIC</span>
  ) : (
    <img
      src={`data:${media_type};base64,${data}`}
      alt="User attached image"
      class="user-image"
    />
  );
}

export function UserMessage({ message, tid, onRecall }: Props) {
  const devMode = useDevMode();
  const textParts: string[] = [];
  const imageBlocks: Array<{ data: string; media_type: string }> = [];

  for (const block of message.content) {
    if (block.type === "text" && typeof block.text === "string") {
      textParts.push(block.text);
    } else if (
      block.type === "image" &&
      typeof (block as Record<string, unknown>).data === "string"
    ) {
      imageBlocks.push(
        block as unknown as { data: string; media_type: string },
      );
    }
  }

  const isMultipart = textParts.length > 1;
  const usesMarkdown =
    message.isSynthetic || message.parentToolUseId || message.isCompactSummary;

  const ackClass =
    message.ackState !== undefined ? ` ack-${message.ackState}` : "";
  const pendingClass =
    (message.ackState !== undefined && message.ackState >= 2) ||
    (!message.ackState && message.pending)
      ? " pending"
      : "";

  return (
    <MessageBox
      class={`user-message${ackClass}${pendingClass}${
        isMultipart ? " multipart-user-message" : ""
      }${
        message.isMeta ? " meta-message" : ""
      }${message.isSteering ? " steering-message" : ""}${
        message.isCompactSummary ? " compact-summary-message" : ""
      }${message.isSynthetic ? " synthetic-message" : ""}${
        message.removed ? " removed-message" : ""
      }`}
    >
      {message.outboxRow && (
        <>
          <div class="message-badges">
            <span>{message.outboxRow.label}</span>
            {onRecall && message.outboxRow.recallable && (
              <button
                type="button"
                class="btn"
                onClick={() => {
                  onRecall(tid!, message.nonce!);
                }}
              >
                Return to composer
              </button>
            )}
          </div>
          {tid !== undefined && message.outboxRow.images.length > 0 && (
            <div class="user-images">
              {message.outboxRow.images.map((image) => (
                <img
                  key={image.id}
                  class="user-image"
                  src={draftImageUrl(tid, image.id)}
                  alt={image.name}
                />
              ))}
            </div>
          )}
        </>
      )}
      {imageBlocks.length > 0 && (
        <div class="user-images">
          {imageBlocks.map((img, i) => (
            <UserImage key={i} {...img} />
          ))}
        </div>
      )}
      {isMultipart ? (
        <div class="user-content-items">
          {textParts.map((text, i) => (
            <div class="user-content-item" key={i}>
              {usesMarkdown ? (
                <Markdown text={text} />
              ) : (
                <div class="user-text">{text}</div>
              )}
            </div>
          ))}
        </div>
      ) : (
        textParts[0] &&
        (usesMarkdown ? (
          <Markdown text={textParts[0]} />
        ) : (
          <div class="user-text">{textParts[0]}</div>
        ))
      )}
      {devMode &&
        message.content.map((block, index) =>
          renderedUserContentTypes.has(block.type) ? null : (
            <div class="unknown-block" key={index}>
              <div class="unknown-block-label">
                Unknown block type: {block.type}
              </div>
              <pre>{JSON.stringify(block, null, 2)}</pre>
            </div>
          ),
        )}
      <ExtraFields extras={message.extraFields} />
    </MessageBox>
  );
}
