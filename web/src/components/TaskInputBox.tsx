import type { RefObject } from "preact";
import { useCallback, useMemo } from "preact/hooks";
import type { DraftSaveTrigger } from "../connection";
import type { DraftImageUploads } from "../draftImageUploads";
import type { OrdinaryDraftStore } from "../ordinaryDraftStore";
import type { DraftImage, HeicConversionStatus } from "../protocol";
import { interruptControl } from "../taskBarSlots";
import { composer } from "../taskProjections";
import { requestNotificationPermissionFromGesture } from "../useNotifications";
import { useTaskProjection } from "../useTaskStore";
import { InputBox } from "./InputBox";

interface Props {
  uuid: string;
  tid: number;
  disabled?: boolean;
  supportsSteering?: boolean;
  showSessionLoading?: boolean;
  heicConversion: HeicConversionStatus;
  getHeicConversion: () => HeicConversionStatus;
  ordinaryDraftStore: OrdinaryDraftStore;
  draftImageUploads: DraftImageUploads;
  onSend: (
    uuid: string,
    text: string,
    images?: readonly DraftImage[],
  ) => boolean;
  onSaveDraft?: (tid: number, trigger: DraftSaveTrigger) => boolean;
  inputRef?: RefObject<HTMLTextAreaElement>;
  insertTextRef?: RefObject<((text: string) => void) | null>;
  pasteTextRef?: RefObject<((text: string) => void) | null>;
  suggestionsActive?: boolean;
  canActivateSuggestion?: (uuid: string, fill: boolean) => boolean;
  onInterrupt?: (uuid: string) => void;
}

export function TaskInputBox({
  uuid,
  tid,
  disabled = false,
  supportsSteering,
  showSessionLoading,
  heicConversion,
  getHeicConversion,
  ordinaryDraftStore,
  draftImageUploads,
  onSend,
  onSaveDraft,
  inputRef,
  insertTextRef,
  pasteTextRef,
  suggestionsActive = false,
  canActivateSuggestion,
  onInterrupt,
}: Props) {
  const task = useTaskProjection(uuid, composer)!;
  const hiddenImageIds = useMemo(
    () =>
      new Set(
        task.pendingSeals.flatMap((seal) => seal.images.map(({ id }) => id)),
      ),
    [task.pendingSeals],
  );
  const handleSend = useCallback(
    (text: string, images?: readonly DraftImage[]) => {
      requestNotificationPermissionFromGesture();
      return onSend(task.uuid, text, images);
    },
    [onSend, task.uuid],
  );

  const handleSaveDraft = useCallback(
    (trigger: DraftSaveTrigger) => onSaveDraft?.(tid, trigger) ?? false,
    [onSaveDraft, tid],
  );

  if (!task.canCompose) return null;
  return (
    <InputBox
      heicConversion={heicConversion}
      getHeicConversion={getHeicConversion}
      onSend={handleSend}
      submitDisabled={!!task.composerSendBlock}
      submitBlock={
        showSessionLoading && task.composerSendBlock === "loading"
          ? "unavailable"
          : task.composerSendBlock
      }
      suggestionSendAllowed={suggestionsActive && task.suggestionSendAllowed}
      canActivateSuggestion={
        canActivateSuggestion
          ? (fill) => canActivateSuggestion(uuid, fill)
          : undefined
      }
      sendRefusal={task.sendRefusal}
      interrupt={onInterrupt ? interruptControl(task) : { shown: false }}
      onInterrupt={() => onInterrupt?.(task.uuid)}
      isProcessing={task.isProcessing}
      supportsSteering={supportsSteering}
      ending={task.ending}
      disabled={disabled}
      imageInputUnavailable={task.imageInputUnavailable}
      sessionId={task.uuid}
      tid={tid}
      serverDraft={task.serverDraft}
      serverDraftImages={task.serverDraftImages}
      hiddenImageIds={hiddenImageIds}
      draftImageUploads={draftImageUploads}
      ordinaryDraftStore={ordinaryDraftStore}
      onSaveDraft={onSaveDraft ? handleSaveDraft : undefined}
      inputRef={inputRef}
      insertTextRef={insertTextRef}
      pasteTextRef={pasteTextRef}
    />
  );
}
