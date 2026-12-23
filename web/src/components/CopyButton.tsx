import { useState, useCallback } from "preact/hooks";
import type { ComponentChildren } from "preact";
import copyIcon from "../icons/copy-14.svg?raw";
import checkIcon from "../icons/check-14.svg?raw";

export function useCopyFeedback(text: string) {
  const [copied, setCopied] = useState(false);
  const [copyFailed, setCopyFailed] = useState(false);

  const setCopiedBriefly = useCallback(() => {
    setCopyFailed(false);
    setCopied(true);
    setTimeout(() => {
      setCopied(false);
    }, 1500);
  }, []);

  const setCopyFailedBriefly = useCallback(() => {
    setCopied(false);
    setCopyFailed(true);
    setTimeout(() => {
      setCopyFailed(false);
    }, 1500);
  }, []);

  const onClick = useCallback(() => {
    void navigator.clipboard
      .writeText(text)
      .then(() => {
        setCopiedBriefly();
      })
      .catch(() => {
        // Clipboard access is browser/environment dependent; show local feedback.
        setCopyFailedBriefly();
      });
  }, [setCopiedBriefly, setCopyFailedBriefly, text]);

  return { copied, copyFailed, onClick };
}

export function CopyButton({ text }: { text: string }) {
  const { copied, copyFailed, onClick } = useCopyFeedback(text);
  return (
    <button
      type="button"
      class={`btn-copy corner-button${copied ? " copied" : ""}${copyFailed ? " failed" : ""}`}
      onClick={onClick}
      title={
        copyFailed ? "Copy failed" : copied ? "Copied!" : "Copy to clipboard"
      }
    >
      <span
        class="action-icon"
        dangerouslySetInnerHTML={{ __html: copied ? checkIcon : copyIcon }}
      />
    </button>
  );
}

export function CodePre({
  class: className,
  copyText,
  "data-markdown": markdown,
  "data-markdown-path": markdownPath,
  testId,
  children,
}: {
  class?: string;
  copyText: string;
  "data-markdown"?: string;
  "data-markdown-path"?: string;
  testId?: string;
  children: ComponentChildren;
}) {
  return (
    <div class="code-pre-wrap" data-markdown={markdown}>
      <CopyButton text={copyText} />
      <pre
        class={className}
        data-testid={testId}
        data-markdown-path={markdownPath}
      >
        {children}
      </pre>
    </div>
  );
}
