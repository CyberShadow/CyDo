import type { interruptControl } from "../taskBarSlots";
import { hasNonblankText, trimEndD } from "../composerModel";
import { SuggestionChipContext } from "./SuggestionChip";
import closeIcon from "../icons/close-14.svg?raw";
import { debounce } from "../debounce";
import { RefObject } from "preact";
import {
  useContext,
  useState,
  useRef,
  useEffect,
  useLayoutEffect,
  useMemo,
  useCallback,
} from "preact/hooks";
import type { DraftSaveTrigger } from "../connection";
import { draftImageUrl, type PendingImage } from "../draftImages";
import type { DraftImageUploads } from "../draftImageUploads";
import { useLayoutExternalStore } from "../useLayoutExternalStore";
import { isHeicType, sniffImageType } from "../imageSniff";
import type {
  DraftImage,
  DraftImageList,
  HeicConversionStatus,
} from "../protocol";
import {
  beginControlledRead,
  endControlledRead,
  controlledImageEntry,
  controlledIntakeCount,
  publishControlledImageEntry,
  type ControlledImageStore,
} from "../controlledImageStore";
import { type OrdinaryDraftStore } from "../ordinaryDraftStore";
import { normalizeTextareaValue, trimStartD } from "../composerModel";

import type { ComposerSendBlock } from "../types";

const supportsFieldSizing = CSS.supports("field-sizing", "content");

interface CommonProps {
  imageInputUnavailable?: string;
  heicConversion: HeicConversionStatus;
  getHeicConversion: () => HeicConversionStatus;
  onInterrupt: () => void;
  interrupt: ReturnType<typeof interruptControl>;
  sendRefusal?: string;
  isProcessing: boolean;
  ending?: boolean;
  disabled: boolean;
  submitDisabled?: boolean;
  submitBlock?: ComposerSendBlock | null;
  inputRef?: RefObject<HTMLTextAreaElement>;
  insertTextRef?: RefObject<((text: string) => void) | null>;
  pasteTextRef?: RefObject<((text: string) => void) | null>;
  onEscape?: () => void;
}

interface OrdinaryProps extends CommonProps {
  supportsSteering?: boolean;
  mode?: "ordinary";
  onSend: (text: string, images?: readonly DraftImage[]) => boolean;
  suggestionSendAllowed?: boolean;
  canActivateSuggestion?: (fill: boolean) => boolean;
  serverDraftImages?: DraftImageList;
  draftImageUploads: DraftImageUploads;
  sessionId: string;
  tid?: number;
  hiddenImageIds?: Set<string>;
  serverDraft?: string;
  ordinaryDraftStore: OrdinaryDraftStore;
  onSaveDraft?: (trigger: DraftSaveTrigger) => boolean;
}

interface ControlledProps extends CommonProps {
  mode: "controlled";
  value: string;
  onChange: (value: string) => void;
  onBlur?: () => void;
  onSubmit: (images: readonly DraftImage[]) => void;
  tid?: number;
  serverDraftImages?: DraftImageList;
  draftImageUploads?: DraftImageUploads;
  onRemoveAttachment?: (id: string) => void;
  composerResetToken: number;
  imageStore?: ControlledImageStore;
  imageKey?: string;
}

export type InputBoxProps = OrdinaryProps | ControlledProps;

const submitLabels: Partial<Record<ComposerSendBlock, string>> = {
  loading: "Loading session…",
  saving: "Saving…",
  submitting: "Submitting…",
  returning: "Returning…",
  ending: "Ending…",
  paused: "Paused",
  archiving: "Archiving…",
  unarchiving: "Unarchiving…",
  archived: "Archived",
};

function SendButton({
  label,
  title,
  disabled,
  onClick,
}: {
  label: string | undefined;
  title: string | undefined;
  disabled: boolean;
  onClick: () => void;
}) {
  return (
    <button
      class="btn btn-send"
      title={title}
      onMouseDown={(event) => {
        event.preventDefault();
      }}
      onClick={onClick}
      disabled={disabled}
    >
      {label ?? "Send"}
    </button>
  );
}

const SUPPORTED_IMAGE_TYPES = new Set([
  "image/jpeg",
  "image/png",
  "image/gif",
  "image/webp",
]);

function imageRefusalBlocksSend(
  unavailable: string | undefined,
  imageCount: number,
) {
  return unavailable !== undefined && imageCount > 0;
}

function useImageAttachments(
  enabled: boolean,
  unavailable: string | undefined,
  getHeicConversion: () => HeicConversionStatus,
  resetToken?: number,
  imageStore?: ControlledImageStore,
  imageKey?: string,
  onAccepted?: (images: PendingImage[]) => void,
  onBatchStart?: () => void,
) {
  const unavailableRefusal =
    unavailable === undefined
      ? undefined
      : `Images can't be attached: ${unavailable}`;
  const imageEntry =
    imageStore && imageKey !== undefined && resetToken !== undefined
      ? enabled || imageStore.entries.has(imageKey)
        ? controlledImageEntry(imageStore, imageKey, resetToken)
        : null
      : null;
  const [localImages, setLocalImages] = useState<PendingImage[]>([]);
  const [localImagesGeneration, setLocalImagesGeneration] = useState(0);
  const [localRefusals, setLocalRefusals] = useState<readonly string[]>([]);
  const [, setEntryVersion] = useState(0);
  const [isDragging, setIsDragging] = useState(false);
  const enabledRef = useRef(enabled);
  const ownerIdentity = useRef({ resetToken, imageKey });
  const localGeneration = useRef(0);
  const localReads = useRef(new Set<symbol>());
  const refreshIntake = () => {
    setEntryVersion((version) => version + 1);
  };
  const localImagesRef = useRef(localImages);
  const invalidatedRef = useRef(false);

  const reset =
    !imageEntry &&
    (ownerIdentity.current.resetToken !== resetToken ||
      (!imageStore && ownerIdentity.current.imageKey !== imageKey));
  if (reset || enabledRef.current !== enabled) {
    if (imageEntry) {
      imageEntry.generation++;
    } else {
      localGeneration.current++;
      localReads.current = new Set();
      if (reset) localImagesRef.current = [];
    }
    invalidatedRef.current = true;
  }
  enabledRef.current = enabled;
  ownerIdentity.current = { resetToken, imageKey };

  const entryImages = imageEntry?.images;
  const entryRefusals = imageEntry?.refusals;
  const entryReading = imageEntry?.reading.size;
  useLayoutEffect(() => {
    if (!imageEntry) return;
    imageEntry.listeners.add(refreshIntake);
    if (
      entryImages !== imageEntry.images ||
      entryRefusals !== imageEntry.refusals ||
      entryReading !== imageEntry.reading.size
    )
      refreshIntake();
    return () => {
      imageEntry.listeners.delete(refreshIntake);
    };
  }, [imageEntry]);

  useLayoutEffect(() => {
    if (!invalidatedRef.current) return;
    invalidatedRef.current = false;
    if (imageEntry) {
      publishControlledImageEntry(imageEntry, imageEntry.images, []);
    } else {
      setLocalImages(localImagesRef.current);
      setLocalRefusals([]);
      setLocalImagesGeneration(localGeneration.current);
    }
    setIsDragging(false);
  }, [enabled, imageEntry, resetToken, imageKey]);

  useLayoutEffect(
    () => () => {
      localGeneration.current++;
    },
    [],
  );

  const clearRefusals = () => {
    if (imageEntry) {
      if (imageStore!.entries.get(imageKey!) !== imageEntry) return;
      publishControlledImageEntry(imageEntry, imageEntry.images, []);
      return;
    }
    setLocalRefusals([]);
  };

  const readFile = (file: File) =>
    new Promise<string | null>((resolve) => {
      const reader = new FileReader();
      reader.onload = (event) => {
        resolve(event.target!.result as string);
      };
      reader.onerror = reader.onabort = () => {
        resolve(null);
      };
      reader.readAsDataURL(file);
    });

  const attachFiles = async (files: FileList | File[]) => {
    if (!enabledRef.current || unavailable !== undefined || files.length === 0)
      return;
    const entry = imageEntry;
    const generation = entry?.generation ?? localGeneration.current;
    const isCurrent = () =>
      entry
        ? imageStore!.entries.get(imageKey!) === entry &&
          entry.generation === generation
        : generation === localGeneration.current;

    const reads = localReads.current;
    const readToken = entry ? beginControlledRead(entry) : Symbol();
    if (!entry) {
      reads.add(readToken);
      refreshIntake();
    }
    try {
      clearRefusals();
      onBatchStart?.();
      const batch = await Promise.all(
        Array.from(files, async (file) => ({
          file,
          type:
            !file.type ||
            file.type === "application/octet-stream" ||
            isHeicType(file.type)
              ? await sniffImageType(file)
              : file.type,
        })),
      );
      if (!isCurrent()) return;

      const results = await Promise.all(
        batch.map(async ({ file, type }) => {
          const validType =
            type === "image/heic" ||
            (type && !isHeicType(file.type) && SUPPORTED_IMAGE_TYPES.has(type));
          return {
            file,
            type,
            dataURL: validType ? await readFile(file) : undefined,
          };
        }),
      );
      if (!isCurrent()) return;

      const conversion = getHeicConversion();
      const unsupported: string[] = [];
      const refused: string[] = [];
      const attachments: PendingImage[] = [];
      for (const { file, type, dataURL } of results) {
        if (type === undefined || dataURL === null) {
          refused.push(`Could not read ${file.name}.`);
        } else if (isHeicType(file.type) && type !== "image/heic") {
          refused.push(
            `${file.name} cannot be attached: not a HEIC/HEIF still image.`,
          );
        } else if (type === "image/heic" && !conversion.available) {
          refused.push(
            `${file.name} (HEIC) cannot be attached: HEIC conversion is unavailable on this server: ${conversion.reason}`,
          );
        } else if (type !== null && dataURL !== undefined) {
          const base64 = dataURL.split(",")[1]!;
          attachments.push({
            id: crypto.randomUUID(),
            name: file.name,
            dataURL: `data:${type};base64,${base64}`,
            file,
            mediaType: type,
          });
        } else {
          unsupported.push(
            file.type ? `${file.name} (${file.type})` : file.name,
          );
        }
      }
      if (unsupported.length) {
        const formats = conversion.available
          ? "JPEG, PNG, GIF, WebP, or HEIC"
          : "JPEG, PNG, GIF, or WebP";
        refused.push(
          `Cannot attach ${unsupported.join(", ")}. Use ${formats}.`,
        );
      }
      if (onAccepted) {
        setLocalRefusals((previous) => [...previous, ...refused]);
        onAccepted(attachments);
        return;
      }
      if (entry) {
        publishControlledImageEntry(
          entry,
          [...entry.images, ...attachments],
          [...entry.refusals, ...refused],
          true,
          readToken,
        );
        return;
      }
      localImagesRef.current = [...localImagesRef.current, ...attachments];
      setLocalImages(localImagesRef.current);
      setLocalImagesGeneration(generation);
      setLocalRefusals((previous) => [...previous, ...refused]);
    } finally {
      if (entry) endControlledRead(entry, readToken);
      else if (reads.delete(readToken) && isCurrent()) refreshIntake();
    }
  };

  const addFiles = (files: FileList | File[]) => {
    void attachFiles(files).catch((error: unknown) => {
      queueMicrotask(() => {
        throw new Error("Attachment intake failed", { cause: error });
      });
    });
  };

  const refuseUnavailable = () => {
    if (unavailableRefusal === undefined) return false;
    if (imageEntry) {
      if (!imageEntry.refusals.includes(unavailableRefusal))
        publishControlledImageEntry(imageEntry, imageEntry.images, [
          ...imageEntry.refusals,
          unavailableRefusal,
        ]);
    } else {
      setLocalRefusals((previous) =>
        previous.includes(unavailableRefusal)
          ? previous
          : [...previous, unavailableRefusal],
      );
    }
    return true;
  };

  const onPaste = (event: ClipboardEvent) => {
    const items = event.clipboardData?.items;
    if (!items) return;
    const files: File[] = [];
    for (const item of Array.from(items)) {
      if (item.kind !== "file") continue;
      event.preventDefault();
      if (refuseUnavailable()) return;
      const file = item.getAsFile();
      if (file) files.push(file);
    }
    addFiles(files);
  };

  const onDragOver = (event: DragEvent) => {
    if (!event.dataTransfer?.types.includes("Files")) return;
    event.preventDefault();
    if (!enabledRef.current || unavailable !== undefined) {
      event.dataTransfer.dropEffect = "none";
      return;
    }
    event.dataTransfer.dropEffect = "copy";
    setIsDragging(true);
  };

  const onDragLeave = (event: DragEvent) => {
    if (event.currentTarget === event.target) setIsDragging(false);
  };

  const onDrop = (event: DragEvent) => {
    setIsDragging(false);
    const files = event.dataTransfer?.files;
    if (!files || files.length === 0) return;
    event.preventDefault();
    if (!refuseUnavailable()) addFiles(files);
  };

  const images =
    entryImages ??
    (localImagesGeneration === localGeneration.current
      ? localImages
      : localImagesRef.current);

  return {
    images,
    attachmentsBusy: (pending: readonly PendingImage[]) =>
      pending.length > 0 ||
      (imageEntry
        ? controlledIntakeCount(imageEntry) > 0
        : localReads.current.size + localImagesRef.current.length > 0),
    isDragging: enabled && unavailable === undefined && isDragging,
    addFiles,
    refusals: (draftImageCount: number) => {
      const refusals = entryRefusals ?? localRefusals;
      return unavailableRefusal !== undefined &&
        imageRefusalBlocksSend(unavailable, draftImageCount + images.length) &&
        !refusals.includes(unavailableRefusal)
        ? [...refusals, unavailableRefusal]
        : refusals;
    },
    clearRefusals,
    onPaste,
    onDragOver,
    onDragLeave,
    onDrop,
  };
}

function AttachButton({
  disabled,
  title = "Attach images",
  heicAvailable,
  onFiles,
}: {
  disabled: boolean;
  title?: string;
  heicAvailable: boolean;
  onFiles: (files: FileList) => void;
}) {
  const inputRef = useRef<HTMLInputElement>(null);
  return (
    <>
      <input
        ref={inputRef}
        class="input-file"
        type="file"
        accept={heicAvailable ? "image/*,.heic,.heif" : "image/*"}
        multiple
        disabled={disabled}
        tabIndex={-1}
        aria-hidden="true"
        onChange={(event) => {
          const input = event.currentTarget;
          onFiles(input.files!);
          input.value = "";
        }}
      />
      <button
        type="button"
        class="btn btn-attach"
        title={title}
        aria-label="Attach images"
        disabled={disabled}
        onClick={() => {
          inputRef.current!.click();
        }}
      >
        <svg
          viewBox="0 0 21 36"
          fill="none"
          stroke="currentColor"
          stroke-width="3"
          stroke-linecap="round"
          stroke-linejoin="round"
          aria-hidden="true"
        >
          <path d="M18.5 9v16a7.5 7.5 0 0 1-15 0V9a5 5 0 0 1 10 0v16a2.5 2.5 0 0 1-5 0V10" />
        </svg>
      </button>
    </>
  );
}

function ImagePreviews({
  images,
  onRemove,
  disabled = false,
}: {
  images: readonly (Pick<
    PendingImage,
    "id" | "name" | "dataURL" | "mediaType"
  > & { uploading?: boolean })[];
  onRemove: (id: string) => void;
  disabled?: boolean;
}) {
  if (images.length === 0) return null;
  return (
    <div key="image-previews" class="image-previews">
      {images.map((image) => (
        <div key={image.id} class="image-preview">
          {isHeicType(image.mediaType) ? (
            <span class="image-preview-label">HEIC {image.name}</span>
          ) : (
            <img src={image.dataURL} alt="Attached" />
          )}
          {image.uploading && (
            <span class="image-preview-label">Uploading…</span>
          )}
          <button
            class="close-btn image-preview-remove"
            onClick={() => {
              if (disabled) return;
              onRemove(image.id);
            }}
            aria-label="Remove image"
            disabled={disabled}
          >
            <span
              class="action-icon"
              aria-hidden="true"
              dangerouslySetInnerHTML={{ __html: closeIcon }}
            />
          </button>
        </div>
      ))}
    </div>
  );
}

function inputPlaceholder({
  submitLabel,
  disabled,
  steering = false,
}: Pick<CommonProps, "disabled"> & {
  submitLabel?: string;
  steering?: boolean;
}) {
  if (submitLabel) return "Type a message...";
  if (disabled) return "Connecting...";
  return steering ? "Type a steering message..." : "Type a message...";
}

export function InputBox(props: InputBoxProps) {
  return props.mode === "controlled" ? (
    <ControlledInputBox {...props} />
  ) : (
    <OrdinaryInputBox key={props.sessionId} {...props} />
  );
}

const emptyDraftImageList: DraftImageList = { images: [], seq: 0 };
function sameItems<T>(left: readonly T[], right: readonly T[]) {
  return (
    left.length === right.length &&
    left.every((item, index) => item === right[index])
  );
}

const visibleComposerImages = new Set<string>();

function useComposerImages(
  tid: number | undefined,
  list: DraftImageList,
  uploads: DraftImageUploads | undefined,
  hidden = visibleComposerImages,
) {
  const imageView = () => {
    if (tid === undefined) return { persisted: [], pending: [] };
    return (
      uploads?.view(tid, list, hidden) ?? {
        persisted: list.images.filter(({ id }) => !hidden.has(id)),
        pending: [],
      }
    );
  };
  const subscribe = useCallback(
    (listener: () => void) => uploads?.subscribe(listener) ?? (() => {}),
    [uploads],
  );
  const cache = useRef<{
    view: ReturnType<typeof imageView>;
    refusals: readonly string[];
  }>();
  const { view, refusals } = useLayoutExternalStore(subscribe, () => {
    const view = imageView();
    const refusals = tid === undefined ? [] : (uploads?.refusals(tid) ?? []);
    const previous = cache.current;
    if (
      previous &&
      sameItems(previous.view.persisted, view.persisted) &&
      sameItems(previous.view.pending, view.pending) &&
      sameItems(previous.refusals, refusals)
    )
      return previous;
    return (cache.current = { view, refusals });
  });
  return { ...view, refusals, imageView };
}

function OrdinaryInputBox({
  onSend,
  submitDisabled = false,
  submitBlock,
  suggestionSendAllowed = false,
  canActivateSuggestion,
  onInterrupt,
  interrupt,
  sendRefusal,
  isProcessing,
  supportsSteering = false,
  ending,
  disabled,
  imageInputUnavailable,
  heicConversion,
  getHeicConversion,
  sessionId,
  tid,
  serverDraft,
  serverDraftImages = emptyDraftImageList,
  hiddenImageIds,
  draftImageUploads,
  ordinaryDraftStore,
  onSaveDraft,
  inputRef,
  insertTextRef,
  pasteTextRef,
  onEscape,
}: OrdinaryProps) {
  const block = ending ? "ending" : submitBlock;
  const submitLabel = block ? submitLabels[block] : undefined;
  const [text, setText] = useState(
    () => ordinaryDraftStore.read(sessionId) ?? serverDraft ?? "",
  );
  const internalRef = useRef<HTMLTextAreaElement>(null);
  const textareaRef = inputRef ?? internalRef;
  const textRef = useRef(text);
  const recoverySelection = useRef<{
    start: number;
    end: number;
    direction: HTMLTextAreaElement["selectionDirection"];
  } | null>(null);
  const draftActive = useRef(false);

  const saveDraftDebounced = useMemo(
    () =>
      debounce((trigger: DraftSaveTrigger) => {
        if (draftActive.current && onSaveDraft) onSaveDraft(trigger);
      }, 500),
    [onSaveDraft],
  );
  const applyText = useCallback(
    (next: string, prepended?: boolean) => {
      const previous = normalizeTextareaValue(textRef.current);
      const textarea = textareaRef.current;
      if (
        prepended &&
        next !== previous &&
        textarea === document.activeElement &&
        textarea
      ) {
        const suffix =
          next.endsWith(previous) &&
          !hasNonblankText(next.slice(0, next.length - previous.length))
            ? previous
            : trimStartD(previous);
        const removedLead = previous.length - suffix.length;
        const prefix = next.length - suffix.length;
        recoverySelection.current = {
          start: prefix + Math.max(0, textarea.selectionStart - removedLead),
          end: prefix + Math.max(0, textarea.selectionEnd - removedLead),
          direction: textarea.selectionDirection,
        };
      }
      if (next !== textRef.current) saveDraftDebounced.cancel();
      textRef.current = next;
      if (textarea && textarea.value !== next) textarea.value = next;
      setText(next);
    },
    [saveDraftDebounced, textareaRef],
  );

  const {
    persisted: images,
    pending,
    imageView,
    refusals: uploadRefusals,
  } = useComposerImages(
    tid,
    serverDraftImages,
    draftImageUploads,
    hiddenImageIds,
  );
  const {
    attachmentsBusy,
    isDragging,
    addFiles,
    refusals: intakeRefusals,
    clearRefusals: clearIntakeRefusals,
    onPaste,
    onDragOver,
    onDragLeave,
    onDrop,
  } = useImageAttachments(
    !disabled && !ending && tid !== undefined,
    imageInputUnavailable,
    getHeicConversion,
    undefined,
    undefined,
    sessionId,
    (accepted) => {
      if (tid === undefined) throw new Error("Cannot upload without a task");
      draftImageUploads.start(tid, accepted);
    },
    () => {
      if (tid !== undefined) draftImageUploads.clearRefusals(tid);
    },
  );
  const refusals = [
    ...intakeRefusals(images.length + pending.length),
    ...uploadRefusals,
  ];
  const clearRefusals = () => {
    clearIntakeRefusals();
    if (tid !== undefined) draftImageUploads.clearRefusals(tid);
  };

  useLayoutEffect(() => {
    const flushDraft = () => {
      saveDraftDebounced.flush("pagehide");
    };
    const invalidate = () => {
      draftActive.current = false;
      saveDraftDebounced.cancel();
      window.removeEventListener("pagehide", flushDraft);
    };
    const unregister = ordinaryDraftStore.register(
      sessionId,
      applyText,
      invalidate,
    );
    draftActive.current = true;
    window.addEventListener("pagehide", flushDraft);

    return () => {
      saveDraftDebounced.flush("unmount");
      invalidate();
      unregister();
    };
    // The snapshot seeds a new owner. Remote updates reach the registered listener.
  }, [applyText, ordinaryDraftStore, saveDraftDebounced, sessionId]);

  const handleChange = (next: string) => {
    if (!draftActive.current || next === textRef.current) return;
    ordinaryDraftStore.edit(sessionId, next);
    saveDraftDebounced("edit");
  };
  const changeDraft = useRef(handleChange);
  changeDraft.current = handleChange;

  useEffect(() => {
    if (!insertTextRef) return;
    insertTextRef.current = (quoted: string) => {
      const previous = textRef.current;
      changeDraft.current(
        hasNonblankText(previous)
          ? `${trimEndD(previous)}\n\n${quoted}`
          : quoted,
      );
      textareaRef.current?.focus();
      requestAnimationFrame(() => {
        if (textareaRef.current)
          textareaRef.current.scrollTop = textareaRef.current.scrollHeight;
      });
    };
    return () => {
      insertTextRef.current = null;
    };
  }, [insertTextRef]);

  useLayoutEffect(() => {
    if (!pasteTextRef) return;
    pasteTextRef.current = (pasted: string) => {
      const textarea = textareaRef.current;
      const start = textarea?.selectionStart ?? 0;
      const end = textarea?.selectionEnd ?? 0;
      const previous = textRef.current;
      changeDraft.current(
        previous.slice(0, start) + pasted + previous.slice(end),
      );
      requestAnimationFrame(() => {
        if (textarea) {
          const position = start + pasted.length;
          textarea.selectionStart = position;
          textarea.selectionEnd = position;
        }
      });
      textarea?.focus();
    };
    return () => {
      pasteTextRef.current = null;
    };
  }, [pasteTextRef]);

  useEffect(() => {
    if (supportsFieldSizing) return;
    const textarea = textareaRef.current;
    if (!textarea) return;
    const handle = requestAnimationFrame(() => {
      textarea.style.height = "0";
      textarea.style.height = `${textarea.scrollHeight}px`;
    });
    return () => {
      cancelAnimationFrame(handle);
    };
  }, [text]);

  useLayoutEffect(() => {
    const selection = recoverySelection.current;
    recoverySelection.current = null;
    const textarea = textareaRef.current;
    if (selection && textarea && textarea === document.activeElement) {
      textarea.setSelectionRange(
        selection.start,
        selection.end,
        selection.direction,
      );
    }
  }, [text, textareaRef]);

  const composerBlocked = (
    imageCount: number,
    pending: readonly PendingImage[],
  ) =>
    disabled ||
    submitDisabled ||
    !!ending ||
    tid === undefined ||
    attachmentsBusy(pending) ||
    imageRefusalBlocksSend(imageInputUnavailable, imageCount + pending.length);

  const sendMessage: OrdinaryProps["onSend"] = (...args) => {
    clearRefusals();
    return onSend(...args);
  };

  const inlineSuggestions = useContext(SuggestionChipContext);
  const emptyAvailableDraft = (
    draft: string,
    pending: readonly PendingImage[],
  ) => draft === "" && !attachmentsBusy(pending);
  const inlineEnabled =
    suggestionSendAllowed &&
    !disabled &&
    !submitDisabled &&
    emptyAvailableDraft(text, pending);
  const activateInlineSuggestion = (suggestion: string, fill: boolean) => {
    if (
      !canActivateSuggestion?.(fill) ||
      !emptyAvailableDraft(textRef.current, imageView().pending)
    )
      return;
    if (fill) {
      changeDraft.current(suggestion);
      textareaRef.current?.focus();
    } else {
      sendMessage(suggestion);
    }
  };
  const inlineAction = useRef(activateInlineSuggestion);
  inlineAction.current = activateInlineSuggestion;
  useLayoutEffect(() => {
    inlineSuggestions?.setActions({
      enabled: inlineEnabled,
      activate: (suggestion, fill) => {
        inlineAction.current(suggestion, fill);
      },
    });
  }, [inlineEnabled, inlineSuggestions]);
  useLayoutEffect(
    () => () => inlineSuggestions?.setActions(),
    [inlineSuggestions],
  );

  const send = () => {
    const { persisted: images, pending } = imageView();
    if (!draftActive.current || composerBlocked(images.length, pending)) return;
    const text = textRef.current;
    if (text === "" && images.length === 0) return;
    const accepted = sendMessage(text, images);
    if (accepted) saveDraftDebounced.cancel();
    textareaRef.current?.focus();
  };

  const handleKeyDown = (event: KeyboardEvent) => {
    if (event.key === "Enter" && !event.shiftKey) {
      event.preventDefault();
      if (disabled || ending) return;
      send();
    } else if (event.key === "Escape" && onEscape) {
      event.preventDefault();
      onEscape();
    }
  };

  return (
    <div
      class={`input-box${isDragging ? " input-box-dragging" : ""}`}
      onDragOver={onDragOver}
      onDragLeave={onDragLeave}
      onDrop={onDrop}
    >
      <ImagePreviews
        images={[
          ...images.map(({ id, name, media_type }) => ({
            id,
            name,
            mediaType: media_type,
            dataURL: draftImageUrl(tid!, id),
          })),
          ...pending.map((image) => ({ ...image, uploading: true })),
        ]}
        disabled={disabled}
        onRemove={(id) => {
          draftImageUploads.remove(tid!, id, serverDraftImages);
        }}
      />
      {refusals.length > 0 && (
        <div key="attach-error" class="attach-error" role="status">
          {refusals.join(" ")}
        </div>
      )}
      <textarea
        key="textarea"
        ref={textareaRef}
        class="text-input input-textarea"
        value={text}
        onInput={(event) => {
          handleChange(event.currentTarget.value);
        }}
        onBlur={() => {
          saveDraftDebounced.flush("blur");
        }}
        onKeyDown={handleKeyDown}
        onPaste={onPaste}
        placeholder={inputPlaceholder({
          submitLabel,
          disabled,
          steering: isProcessing && supportsSteering,
        })}
        disabled={disabled}
        rows={1}
      />
      <AttachButton
        key="attach"
        disabled={
          disabled ||
          !!ending ||
          tid === undefined ||
          imageInputUnavailable !== undefined
        }
        title={imageInputUnavailable}
        heicAvailable={heicConversion.available}
        onFiles={addFiles}
      />
      {interrupt.shown && (
        <button
          key="stop"
          class="btn btn-stop"
          onClick={onInterrupt}
          disabled={disabled || !interrupt.enabled}
          title={interrupt.reason}
        >
          Interrupt
        </button>
      )}
      <SendButton
        key="send"
        label={submitLabel}
        title={sendRefusal}
        onClick={send}
        disabled={
          composerBlocked(images.length, pending) ||
          (text === "" && images.length === 0)
        }
      />
    </div>
  );
}

function ControlledInputBox({
  onInterrupt,
  interrupt,
  sendRefusal,
  ending,
  disabled,
  imageInputUnavailable,
  heicConversion,
  getHeicConversion,
  value,
  onChange,
  onBlur,
  onSubmit,
  submitDisabled = false,
  submitBlock,
  composerResetToken,
  imageStore,
  imageKey,
  tid,
  serverDraftImages,
  draftImageUploads,
  onRemoveAttachment,
  inputRef,
  insertTextRef,
  pasteTextRef,
  onEscape,
}: ControlledProps) {
  const block = ending ? "ending" : submitBlock;
  const submitLabel = block ? submitLabels[block] : undefined;
  const {
    images: staged,
    attachmentsBusy,
    isDragging,
    addFiles,
    refusals,
    clearRefusals: clearIntakeRefusals,
    onPaste,
    onDragOver,
    onDragLeave,
    onDrop,
  } = useImageAttachments(
    !disabled && !ending,
    imageInputUnavailable,
    getHeicConversion,
    composerResetToken,
    imageStore,
    imageKey,
  );

  const {
    persisted: images,
    pending,
    imageView,
    refusals: uploadRefusals,
  } = useComposerImages(
    tid,
    serverDraftImages ?? emptyDraftImageList,
    draftImageUploads,
  );
  const sendBlocked = (imageCount: number, pending: readonly PendingImage[]) =>
    disabled ||
    submitDisabled ||
    tid === undefined ||
    !!ending ||
    attachmentsBusy(pending) ||
    imageRefusalBlocksSend(imageInputUnavailable, imageCount + pending.length);
  const allRefusals = [
    ...refusals(images.length + pending.length),
    ...uploadRefusals,
  ];
  const clearRefusals = () => {
    clearIntakeRefusals();
    if (tid !== undefined) draftImageUploads?.clearRefusals(tid);
  };
  const internalRef = useRef<HTMLTextAreaElement>(null);
  const textareaRef = inputRef ?? internalRef;
  const valueRef = useRef(value);

  useLayoutEffect(() => {
    valueRef.current = value;
    const textarea = textareaRef.current;
    if (textarea && textarea.value !== value) textarea.value = value;
  });

  const change = (next: string) => {
    valueRef.current = next;
    onChange(next);
  };

  useEffect(() => {
    if (!insertTextRef) return;
    insertTextRef.current = (quoted: string) => {
      const previous = valueRef.current;
      change(
        hasNonblankText(previous)
          ? `${trimEndD(previous)}\n\n${quoted}`
          : quoted,
      );
      textareaRef.current?.focus();
      requestAnimationFrame(() => {
        if (textareaRef.current)
          textareaRef.current.scrollTop = textareaRef.current.scrollHeight;
      });
    };
    return () => {
      insertTextRef.current = null;
    };
  }, [insertTextRef, onChange]);

  useLayoutEffect(() => {
    if (!pasteTextRef) return;
    pasteTextRef.current = (pasted: string) => {
      const textarea = textareaRef.current;
      const start = textarea?.selectionStart ?? 0;
      const end = textarea?.selectionEnd ?? 0;
      const previous = valueRef.current;
      change(previous.slice(0, start) + pasted + previous.slice(end));
      requestAnimationFrame(() => {
        if (textarea) {
          const position = start + pasted.length;
          textarea.selectionStart = position;
          textarea.selectionEnd = position;
        }
      });
      textarea?.focus();
    };
    return () => {
      pasteTextRef.current = null;
    };
  }, [pasteTextRef, onChange]);

  useEffect(() => {
    if (supportsFieldSizing) return;
    const textarea = textareaRef.current;
    if (!textarea) return;
    const handle = requestAnimationFrame(() => {
      textarea.style.height = "0";
      textarea.style.height = `${textarea.scrollHeight}px`;
    });
    return () => {
      cancelAnimationFrame(handle);
    };
  }, [value]);

  const submit = () => {
    const { persisted, pending } = imageView();
    if (
      sendBlocked(persisted.length + staged.length, pending) ||
      (valueRef.current === "" && !persisted.length && !staged.length)
    )
      return;
    onSubmit(persisted);
    clearRefusals();
    textareaRef.current?.focus();
  };

  const handleKeyDown = (event: KeyboardEvent) => {
    if (event.key === "Enter" && !event.shiftKey) {
      event.preventDefault();
      if (disabled || submitDisabled || ending) return;
      submit();
    } else if (event.key === "Escape" && onEscape) {
      event.preventDefault();
      onEscape();
    }
  };

  return (
    <div
      class={`input-box${isDragging ? " input-box-dragging" : ""}`}
      onDragOver={onDragOver}
      onDragLeave={onDragLeave}
      onDrop={onDrop}
    >
      <ImagePreviews
        images={[
          ...images.map(({ id, name, media_type }) => ({
            id,
            name,
            mediaType: media_type,
            dataURL: draftImageUrl(tid!, id),
          })),
          ...staged.map((image) => ({ ...image, uploading: true })),
          ...pending.map((image) => ({ ...image, uploading: true })),
        ]}
        disabled={disabled}
        onRemove={(id) => onRemoveAttachment?.(id)}
      />
      {allRefusals.length > 0 && (
        <div key="attach-error" class="attach-error">
          <span role="status">{allRefusals.join(" ")}</span>
          {uploadRefusals.length > 0 && (
            <>
              {" "}
              <button
                type="button"
                class="btn"
                aria-label="Dismiss attachment errors"
                onClick={clearRefusals}
                disabled={disabled}
              >
                Dismiss
              </button>
            </>
          )}
        </div>
      )}
      <textarea
        key="textarea"
        ref={textareaRef}
        class="text-input input-textarea"
        value={value}
        onInput={(event) => {
          change((event.target as HTMLTextAreaElement).value);
        }}
        onBlur={onBlur}
        onKeyDown={handleKeyDown}
        onPaste={onPaste}
        placeholder={inputPlaceholder({ submitLabel, disabled })}
        disabled={disabled}
        rows={1}
      />
      <AttachButton
        key="attach"
        disabled={disabled || !!ending || imageInputUnavailable !== undefined}
        title={imageInputUnavailable}
        heicAvailable={heicConversion.available}
        onFiles={addFiles}
      />
      {interrupt.shown && (
        <button
          key="stop"
          class="btn btn-stop"
          onClick={onInterrupt}
          disabled={disabled || !interrupt.enabled}
          title={interrupt.reason}
        >
          Interrupt
        </button>
      )}
      <SendButton
        key="send"
        label={submitLabel}
        title={sendRefusal}
        onClick={submit}
        disabled={
          sendBlocked(images.length + staged.length, pending) ||
          (value === "" && images.length === 0 && staged.length === 0)
        }
      />
    </div>
  );
}
