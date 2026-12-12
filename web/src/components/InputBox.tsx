import { SuggestionChipContext } from "./SuggestionChip";
import closeIcon from "../icons/close.svg?raw";
import type { RecoveredDraft } from "../types";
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
import type { DraftSaveTrigger, SuggestionOutcomeAction } from "../connection";
import { useDevMode } from "../devMode";
import { draftImageUrl, type PendingImage } from "../draftImages";
import type { DraftImageUploads } from "../draftImageUploads";
import { outbox } from "../outbox";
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
import {
  normalizeTextareaValue,
  type DraftSuggestionOrigin,
  type OrdinaryDraftStore,
} from "../ordinaryDraftStore";

const supportsFieldSizing = CSS.supports("field-sizing", "content");

interface CommonProps {
  heicConversion: HeicConversionStatus;
  getHeicConversion: () => HeicConversionStatus;
  onInterrupt?: () => void;
  isProcessing: boolean;
  ending?: boolean;
  disabled: boolean;
  inputRef?: RefObject<HTMLTextAreaElement>;
  insertTextRef?: RefObject<((text: string) => void) | null>;
  pasteTextRef?: RefObject<((text: string) => void) | null>;
  onEscape?: () => void;
}

interface OrdinaryProps extends CommonProps {
  mode?: "ordinary";
  sendBlocked?: { reason: string; label: string };
  onSend: (text: string, images?: readonly DraftImage[]) => boolean;
  suggestionSendAllowed?: boolean;
  canActivateSuggestion?: (fill: boolean) => boolean;
  serverDraftImages?: DraftImageList;
  draftImageUploads: DraftImageUploads;
  sessionId: string;
  tid?: number;
  recoveredDrafts: readonly RecoveredDraft[];
  onRecoveredDraftsConsumed?: (throughSeq: number) => void;
  serverDraft?: string;
  ordinaryDraftStore: OrdinaryDraftStore;
  onSaveDraft?: (text: string, trigger: DraftSaveTrigger) => boolean;
  suggestions?: string[];
  suggestionsTraceId?: string;
  onSuggestionOutcome?: (
    traceId: string,
    chipIndex: number,
    action: SuggestionOutcomeAction,
    sentText: string,
  ) => void;
  onSuggestionFeedback?: (traceId: string, note: string) => void;
}

interface ControlledProps extends CommonProps {
  mode: "controlled";
  value: string;
  onChange: (value: string) => void;
  onSubmit: (text: string, images: readonly DraftImage[]) => void;
  tid?: number;
  serverDraftImages?: DraftImageList;
  draftImageUploads?: DraftImageUploads;
  onRemoveAttachment?: (id: string) => void;
  submitDisabled?: boolean;
  submitLabel?: string;
  composerResetToken: number;
  imageStore?: ControlledImageStore;
  imageKey?: string;
}

export type InputBoxProps = OrdinaryProps | ControlledProps;

const SUPPORTED_IMAGE_TYPES = new Set([
  "image/jpeg",
  "image/png",
  "image/gif",
  "image/webp",
]);

function useImageAttachments(
  enabled: boolean,
  getHeicConversion: () => HeicConversionStatus,
  resetToken?: number,
  imageStore?: ControlledImageStore,
  imageKey?: string,
  onAccepted?: (images: PendingImage[]) => void,
  onBatchStart?: () => void,
) {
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
    if (!enabledRef.current || files.length === 0) return;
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

  const onPaste = (event: ClipboardEvent) => {
    const items = event.clipboardData?.items;
    if (!items) return;
    const files: File[] = [];
    for (const item of Array.from(items)) {
      if (item.kind !== "file") continue;
      event.preventDefault();
      const file = item.getAsFile();
      if (file) files.push(file);
    }
    addFiles(files);
  };

  const onDragOver = (event: DragEvent) => {
    if (!event.dataTransfer?.types.includes("Files")) return;
    event.preventDefault();
    if (!enabledRef.current) return;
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
    addFiles(files);
  };

  return {
    images:
      entryImages ??
      (localImagesGeneration === localGeneration.current
        ? localImages
        : localImagesRef.current),
    attachmentsBusy: (pending: readonly PendingImage[]) =>
      pending.length > 0 ||
      (imageEntry
        ? controlledIntakeCount(imageEntry) > 0
        : localReads.current.size + localImagesRef.current.length > 0),
    isDragging: enabled && isDragging,
    addFiles,
    refusals: entryRefusals ?? localRefusals,
    clearRefusals,
    onPaste,
    onDragOver,
    onDragLeave,
    onDrop,
  };
}

function AttachButton({
  disabled,
  heicAvailable,
  onFiles,
}: {
  disabled: boolean;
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
        title="Attach images"
        aria-label="Attach images"
        disabled={disabled}
        onClick={() => {
          inputRef.current!.click();
        }}
      >
        <svg
          viewBox="5 0 14 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          stroke-linecap="round"
          stroke-linejoin="round"
          aria-hidden="true"
        >
          <path d="M17 5.75v10.85a5 5 0 0 1-10 0V5.75a3.35 3.35 0 0 1 6.7 0v10.85a1.65 1.65 0 0 1-3.3 0V6.6" />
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
  ending,
  disabled,
  isProcessing,
  sendBlocked,
}: Pick<CommonProps, "ending" | "disabled" | "isProcessing"> &
  Pick<OrdinaryProps, "sendBlocked">) {
  if (sendBlocked) return sendBlocked.reason;
  return ending
    ? "Session ending..."
    : disabled
      ? "Connecting..."
      : isProcessing
        ? "Type a steering message..."
        : "Type a message...";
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

function useComposerImages(
  tid: number | undefined,
  list: DraftImageList,
  uploads: DraftImageUploads | undefined,
) {
  function readImages(hidden: ReadonlySet<string>) {
    if (tid === undefined) return { persisted: [], pending: [] };
    return (
      uploads?.view(tid, list, hidden) ?? {
        persisted: list.images.filter(({ id }) => !hidden.has(id)),
        pending: [],
      }
    );
  }
  const imageView = () =>
    readImages(tid === undefined ? new Set() : outbox.hiddenDraftImageIds(tid));
  const subscribe = useCallback(
    (listener: () => void) => {
      if (tid === undefined) return () => {};
      const unsubscribeUploads = uploads?.subscribe(listener);
      const unsubscribeOutbox = outbox.subscribe(listener);
      return () => {
        unsubscribeUploads?.();
        unsubscribeOutbox();
      };
    },
    [tid, uploads],
  );
  const cache = useRef<{
    view: ReturnType<typeof readImages>;
    refusals: readonly string[];
    entries: ReturnType<typeof outbox.byTidSnapshot> | undefined;
    hidden: ReadonlySet<string>;
  }>();
  const { view, refusals } = useLayoutExternalStore(subscribe, () => {
    const hidden =
      tid === undefined ? new Set<string>() : outbox.hiddenDraftImageIds(tid);
    const entries = tid === undefined ? undefined : outbox.byTidSnapshot(tid);
    const view = readImages(hidden);
    const refusals = tid === undefined ? [] : (uploads?.refusals(tid) ?? []);
    const previous = cache.current;
    if (
      previous &&
      previous.entries === entries &&
      previous.hidden.size === hidden.size &&
      [...hidden].every((id) => previous.hidden.has(id)) &&
      sameItems(previous.view.persisted, view.persisted) &&
      sameItems(previous.view.pending, view.pending) &&
      sameItems(previous.refusals, refusals)
    )
      return previous;
    return (cache.current = { view, refusals, entries, hidden });
  });
  return { ...view, refusals, imageView };
}

function OrdinaryInputBox({
  onSend,
  sendBlocked,
  suggestionSendAllowed = false,
  canActivateSuggestion,
  onInterrupt,
  isProcessing,
  ending,
  disabled,
  heicConversion,
  getHeicConversion,
  sessionId,
  tid,
  recoveredDrafts,
  onRecoveredDraftsConsumed,
  serverDraft,
  serverDraftImages = emptyDraftImageList,
  draftImageUploads,
  ordinaryDraftStore,
  onSaveDraft,
  inputRef,
  insertTextRef,
  pasteTextRef,
  onEscape,
  suggestions,
  suggestionsTraceId,
  onSuggestionFeedback,
  onSuggestionOutcome,
}: OrdinaryProps) {
  const devMode = useDevMode();
  const [flaggedTraceId, setFlaggedTraceId] = useState<string | null>(null);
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
  const showingSuggestions =
    !isProcessing && !text.trim() && !!suggestions?.length;
  const visibleTraceId = useRef<string>();
  visibleTraceId.current =
    devMode && showingSuggestions ? suggestionsTraceId : undefined;
  const pendingChipDrag = useRef<DraftSuggestionOrigin>();
  const draftActive = useRef(false);

  const saveDraftDebounced = useMemo(
    () =>
      debounce((trigger: DraftSaveTrigger) => {
        if (draftActive.current && onSaveDraft)
          ordinaryDraftStore.save(sessionId, (draft) =>
            onSaveDraft(draft, trigger),
          );
      }, 500),
    [onSaveDraft, ordinaryDraftStore, sessionId],
  );
  const saveRecovery = useCallback(() => {
    if (onSaveDraft)
      ordinaryDraftStore.saveRecovery(sessionId, (draft) =>
        onSaveDraft(draft, "recovery"),
      );
  }, [onSaveDraft, ordinaryDraftStore, sessionId]);
  const applyText = useCallback(
    (next: string) => {
      if (next !== textRef.current) saveDraftDebounced.cancel();
      textRef.current = next;
      setText(next);
    },
    [saveDraftDebounced],
  );

  const {
    persisted: images,
    pending,
    imageView,
    refusals: uploadRefusals,
  } = useComposerImages(tid, serverDraftImages, draftImageUploads);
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
  const refusals = [...intakeRefusals, ...uploadRefusals];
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
    ordinaryDraftStore.ensure(sessionId, serverDraft ?? "");
    const unregister = ordinaryDraftStore.register(
      sessionId,
      applyText,
      invalidate,
    );
    draftActive.current = true;
    saveRecovery();
    window.addEventListener("pagehide", flushDraft);

    return () => {
      saveDraftDebounced.flush("unmount");
      invalidate();
      unregister();
    };
    // The snapshot seeds a new owner. Remote updates reach the registered listener.
  }, [
    applyText,
    ordinaryDraftStore,
    saveDraftDebounced,
    saveRecovery,
    sessionId,
  ]);

  useEffect(() => {
    const clearPendingChipDrag = () => {
      pendingChipDrag.current = undefined;
    };
    // The browser can retarget dragend after inserting text removes the chip.
    window.addEventListener("dragend", clearPendingChipDrag, true);
    window.addEventListener("dragstart", clearPendingChipDrag, true);
    return () => {
      window.removeEventListener("dragend", clearPendingChipDrag, true);
      window.removeEventListener("dragstart", clearPendingChipDrag, true);
    };
  }, []);

  const handleChange = (next: string, origin?: DraftSuggestionOrigin) => {
    if (!draftActive.current || next === textRef.current) return;
    let nextOrigin =
      origin ?? ordinaryDraftStore.readSuggestionOrigin(sessionId);
    if (!origin && !textRef.current.trim()) {
      const traceId = visibleTraceId.current;
      nextOrigin = traceId
        ? { traceId, index: -1, action: "typed" }
        : undefined;
    }
    ordinaryDraftStore.write(
      sessionId,
      next,
      next.trim() ? nextOrigin : undefined,
    );
    saveDraftDebounced("edit");
  };

  useEffect(() => {
    if (!insertTextRef) return;
    insertTextRef.current = (quoted: string) => {
      const previous = textRef.current;
      handleChange(previous ? `${previous.trimEnd()}\n\n${quoted}` : quoted);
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
      handleChange(previous.slice(0, start) + pasted + previous.slice(end));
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

  useEffect(() => {
    const lastRecovery = recoveredDrafts.at(-1);
    if (!lastRecovery || !draftActive.current) return;
    // Textarea selection offsets count CRLF as a single newline.
    const current = normalizeTextareaValue(textRef.current);
    const textarea = textareaRef.current;
    const selection = textarea &&
      textarea === document.activeElement && {
        start: textarea.selectionStart,
        end: textarea.selectionEnd,
        direction: textarea.selectionDirection,
      };
    const trimmedStart = current.trimStart();
    const changed = ordinaryDraftStore.recover(sessionId, recoveredDrafts);
    if (changed) saveRecovery();
    if (changed && selection && trimmedStart) {
      const removedLead = current.length - trimmedStart.length;
      const prefixLen = textRef.current.length - trimmedStart.length;
      recoverySelection.current = {
        start: Math.max(selection.start - removedLead, 0) + prefixLen,
        end: Math.max(selection.end - removedLead, 0) + prefixLen,
        direction: selection.direction,
      };
    }
    onRecoveredDraftsConsumed?.(lastRecovery.seq);
  }, [
    recoveredDrafts,
    onRecoveredDraftsConsumed,
    ordinaryDraftStore,
    saveRecovery,
    sessionId,
    textareaRef,
  ]);

  const composerBlocked = (pending: readonly PendingImage[]) =>
    disabled || !!ending || attachmentsBusy(pending);
  const cannotSend = (pending: readonly PendingImage[]) =>
    composerBlocked(pending) || sendBlocked !== undefined;

  const sendMessage: OrdinaryProps["onSend"] = (...args) => {
    clearRefusals();
    return onSend(...args);
  };

  const inlineSuggestions = useContext(SuggestionChipContext);
  const emptyAvailableDraft = (
    draft: string,
    pending: readonly PendingImage[],
  ) => !draft.trim() && !attachmentsBusy(pending);
  const inlineEnabled =
    suggestionSendAllowed && !disabled && emptyAvailableDraft(text, pending);
  const activateInlineSuggestion = (suggestion: string, fill: boolean) => {
    if (
      !canActivateSuggestion?.(fill) ||
      !emptyAvailableDraft(textRef.current, imageView().pending)
    )
      return;
    if (fill) {
      handleChange(suggestion);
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
    if (!draftActive.current || cannotSend(pending)) return;
    const trimmed = text.trim();
    if (!trimmed && images.length === 0) return;
    const origin = ordinaryDraftStore.readSuggestionOrigin(sessionId);
    if (textRef.current) {
      ordinaryDraftStore.discard(sessionId);
      saveDraftDebounced.cancel();
      onSaveDraft?.("", "submit_clear");
    } else {
      saveDraftDebounced.flush("submit_clear");
    }
    const accepted = sendMessage(
      trimmed,
      images.length > 0 ? images : undefined,
    );
    if (!accepted && origin)
      ordinaryDraftStore.write(sessionId, textRef.current, origin);
    if (accepted && devMode && origin)
      onSuggestionOutcome?.(
        origin.traceId,
        origin.index,
        origin.action,
        trimmed,
      );
    textareaRef.current?.focus();
  };

  const handleKeyDown = (event: KeyboardEvent) => {
    if (event.key === "Enter" && !event.shiftKey) {
      if (disabled || ending) return;
      event.preventDefault();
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
      {showingSuggestions && (
        <div key="suggestions" class="suggestions">
          {suggestions.map((suggestion, index) => (
            <button
              key={suggestion}
              class="btn btn-suggestion"
              disabled={composerBlocked(pending)}
              draggable
              onDragStart={(event) => {
                event.dataTransfer!.setData("text/plain", suggestion);
                event.dataTransfer!.effectAllowed = "copy";
                if (devMode && suggestionsTraceId)
                  pendingChipDrag.current = {
                    traceId: suggestionsTraceId,
                    index,
                    action: "drag",
                  };
              }}
              onClick={(event) => {
                if (event.shiftKey) {
                  handleChange(
                    suggestion,
                    devMode && suggestionsTraceId
                      ? { traceId: suggestionsTraceId, index, action: "fill" }
                      : undefined,
                  );
                  textareaRef.current?.focus();
                } else if (!cannotSend(imageView().pending)) {
                  const accepted = sendMessage(suggestion);
                  if (accepted && devMode && suggestionsTraceId)
                    onSuggestionOutcome?.(
                      suggestionsTraceId,
                      index,
                      "click",
                      suggestion,
                    );
                }
              }}
              title={
                sendBlocked === undefined
                  ? "Click to send, drag and drop to edit"
                  : "Shift-click or drag and drop to edit"
              }
            >
              {suggestion}
            </button>
          ))}
          {devMode && suggestionsTraceId && onSuggestionFeedback && (
            <button
              class="btn btn-suggestion-flag"
              disabled={flaggedTraceId === suggestionsTraceId}
              title={
                flaggedTraceId === suggestionsTraceId
                  ? "Flagged"
                  : "Flag these suggestions as bad (dev mode)"
              }
              onClick={() => {
                const note = window.prompt(
                  "What was wrong with these suggestions? (optional)",
                );
                if (note === null) return;
                onSuggestionFeedback(suggestionsTraceId, note);
                setFlaggedTraceId(suggestionsTraceId);
              }}
            >
              👎
            </button>
          )}
        </div>
      )}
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
        class={`text-input input-textarea${sendBlocked ? " input-textarea-blocked" : ""}`}
        value={text}
        aria-busy={recoveredDrafts.length > 0}
        onInput={(event) => {
          const origin =
            event.inputType === "insertFromDrop"
              ? pendingChipDrag.current
              : undefined;
          handleChange(event.currentTarget.value, origin);
        }}
        onBlur={() => {
          saveDraftDebounced.flush("blur");
        }}
        onKeyDown={handleKeyDown}
        onPaste={onPaste}
        placeholder={inputPlaceholder({
          ending,
          disabled,
          isProcessing,
          sendBlocked,
        })}
        disabled={disabled}
        rows={1}
      />
      <AttachButton
        key="attach"
        disabled={disabled || !!ending || tid === undefined}
        heicAvailable={heicConversion.available}
        onFiles={addFiles}
      />
      {isProcessing && onInterrupt && (
        <button key="stop" class="btn btn-stop" onClick={onInterrupt}>
          Interrupt
        </button>
      )}
      <button
        key="send"
        class="btn btn-send"
        onClick={send}
        title={sendBlocked?.reason}
        disabled={cannotSend(pending) || (!text.trim() && images.length === 0)}
      >
        {sendBlocked?.label ?? "Send"}
      </button>
    </div>
  );
}

function ControlledInputBox({
  onInterrupt,
  isProcessing,
  ending,
  disabled,
  heicConversion,
  getHeicConversion,
  value,
  onChange,
  onSubmit,
  submitDisabled = false,
  submitLabel = "Send",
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
  const sendBlocked = (pending: readonly PendingImage[]) =>
    disabled || submitDisabled || !!ending || attachmentsBusy(pending);
  const allRefusals = [...refusals, ...uploadRefusals];
  const clearRefusals = () => {
    clearIntakeRefusals();
    if (tid !== undefined) draftImageUploads?.clearRefusals(tid);
  };
  const internalRef = useRef<HTMLTextAreaElement>(null);
  const textareaRef = inputRef ?? internalRef;
  const valueRef = useRef(value);

  useLayoutEffect(() => {
    valueRef.current = value;
  }, [value]);

  const change = (next: string) => {
    valueRef.current = next;
    onChange(next);
  };

  useEffect(() => {
    if (!insertTextRef) return;
    insertTextRef.current = (quoted: string) => {
      const previous = valueRef.current;
      change(previous ? `${previous.trimEnd()}\n\n${quoted}` : quoted);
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
    const text = valueRef.current.trim();
    if (sendBlocked(pending) || (!text && !persisted.length)) return;
    onSubmit(text, persisted);
    clearRefusals();
    textareaRef.current?.focus();
  };

  const handleKeyDown = (event: KeyboardEvent) => {
    if (event.key === "Enter" && !event.shiftKey) {
      if (disabled || submitDisabled || ending) return;
      event.preventDefault();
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
        onKeyDown={handleKeyDown}
        onPaste={onPaste}
        placeholder={inputPlaceholder({ ending, disabled, isProcessing })}
        disabled={disabled}
        rows={1}
      />
      <AttachButton
        key="attach"
        disabled={disabled || !!ending}
        heicAvailable={heicConversion.available}
        onFiles={addFiles}
      />
      {isProcessing && onInterrupt && (
        <button key="stop" class="btn btn-stop" onClick={onInterrupt}>
          Interrupt
        </button>
      )}
      <button
        key="send"
        class="btn btn-send"
        onClick={submit}
        disabled={
          sendBlocked(pending) || (!value.trim() && images.length === 0)
        }
      >
        {submitLabel}
      </button>
    </div>
  );
}
