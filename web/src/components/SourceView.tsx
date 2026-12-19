import type { RawHistorySource } from "../generated/protocol";
import { usePaneHold } from "../mountedPanes";
import { serverEndpoints } from "../serverEndpoints";
import { createContext } from "preact";
import {
  useState,
  useMemo,
  useRef,
  useCallback,
  useContext,
} from "preact/hooks";
import type { DisplayMessage } from "../types";
import type { AgnosticEvent } from "../protocol";
import {
  highlightClass,
  useHighlight,
  renderHighlightedSource,
} from "../highlight";
import { CopyButton } from "./CopyButton";
import { MessageBox } from "./MessageBox";
import editIcon from "../icons/edit-14.svg?raw";

export const ReplacementEventsContext = createContext<
  Map<number, AgnosticEvent>
>(new Map());

function jsonReplacer(_key: string, value: unknown) {
  return value instanceof Map
    ? (Object.fromEntries(value) as Record<string, unknown>)
    : value;
}

function HighlightedJson({ text }: { text: string }) {
  const { tokens, pending } = useHighlight(text, "json");
  return (
    <div class="code-pre-wrap">
      <CopyButton text={text} />
      <pre class={highlightClass(pending)}>
        {renderHighlightedSource(text, tokens)}
      </pre>
    </div>
  );
}

/** Extract a short label from an event object for the collapsed header. */
function eventLabel(event: unknown): string {
  if (event == null || typeof event !== "object") return "event";
  const obj = event as Record<string, unknown>;
  // Use "type" field (e.g. "item/started", "turn/stop", "message_start")
  if (typeof obj.type === "string") return obj.type;
  return "event";
}

/** Extract a brief detail string (item_type, tool name, etc.) */
function eventDetail(event: unknown): string | null {
  if (event == null || typeof event !== "object") return null;
  const obj = event as Record<string, unknown>;
  if (obj.type === "agent/context") return `${obj.category} ${obj.kind}`;
  const parts: string[] = [];
  if (typeof obj.item_type === "string") parts.push(obj.item_type);
  if (typeof obj.name === "string") parts.push(obj.name);
  return parts.length > 0 ? parts.join(" ") : null;
}

function EditableRawJson({
  text,
  seq,
  onEditRaw,
}: {
  text: string;
  seq: number;
  onEditRaw?: (seq: number, content: string) => void;
}) {
  const [editing, setEditing] = useState(false);
  usePaneHold(editing);
  const [editText, setEditText] = useState("");
  const [preHeight, setPreHeight] = useState<number | undefined>(undefined);
  const preRef = useRef<HTMLPreElement>(null);
  const save = editing ? onEditRaw : undefined;
  const { tokens, pending } = useHighlight(save ? null : text, "json");

  return (
    <div class="code-pre-wrap">
      {!save && (
        <>
          <CopyButton text={text} />
          {onEditRaw != null && (
            <button
              class="msg-action-btn edit-btn corner-button"
              onClick={() => {
                if (preRef.current) {
                  setPreHeight(preRef.current.offsetHeight);
                }
                setEditText(text);
                setEditing(true);
              }}
              title="Edit raw event"
            >
              <span
                class="action-icon"
                dangerouslySetInnerHTML={{ __html: editIcon }}
              />
            </button>
          )}
          <pre class={highlightClass(pending)} ref={preRef}>
            {renderHighlightedSource(text, tokens)}
          </pre>
        </>
      )}
      {save && (
        <>
          <textarea
            class="text-input edit-textarea raw-edit-textarea"
            style={preHeight != null ? { height: `${preHeight}px` } : undefined}
            value={editText}
            onInput={(e) => {
              setEditText((e.target as HTMLTextAreaElement).value);
            }}
            onKeyDown={(e) => {
              if (e.key === "Escape") setEditing(false);
              else if (e.key === "Enter" && e.ctrlKey) {
                e.preventDefault();
                save(seq, editText);
                setEditing(false);
              }
            }}
            ref={(el) => el?.focus()}
          />
          <div class="edit-actions">
            <button
              class="btn"
              onClick={() => {
                setEditing(false);
              }}
            >
              Cancel
            </button>
            <button
              class="btn"
              onClick={() => {
                save(seq, editText);
                setEditing(false);
              }}
            >
              Save
            </button>
          </div>
        </>
      )}
    </div>
  );
}

function EventItem({
  event,
  seq,
  tid,
  rawSource,
  onEditRaw,
}: {
  event: unknown;
  seq: number;
  tid: number;
  rawSource: unknown;
  onEditRaw?: (seq: number, content: string) => void;
}) {
  const [expanded, setExpanded] = useState(false);
  const [tab, setTab] = useState<"abstract" | "raw">("abstract");
  // undefined = not yet fetched, null = fetched but no raw source, other = data
  const [rawData, setRawData] = useState<unknown>(
    rawSource === null ? undefined : rawSource,
  );
  const [rawError, setRawError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);

  const label = eventLabel(event);
  const detail = eventDetail(event);

  const abstractText = useMemo(
    () => JSON.stringify(event, jsonReplacer, 2),
    [event],
  );

  const fetchRaw = useCallback(() => {
    if (rawData !== undefined) return;
    setLoading(true);
    setRawError(null);
    fetch(`${serverEndpoints.rawSource}?tid=${tid}&seq=${seq}`)
      .then((r) => {
        if (!r.ok) {
          throw new Error(`HTTP ${r.status}`);
        }
        return r.json();
      })
      .then((data) => {
        setRawData(data ?? null);
        setLoading(false);
      })
      .catch(() => {
        setRawError("Failed to load raw source");
        setLoading(false);
      });
  }, [tid, seq, rawData]);

  const handleToggle = useCallback(() => {
    if (!expanded) {
      fetchRaw();
    }
    setExpanded(!expanded);
  }, [expanded, fetchRaw]);

  const hasRaw = rawData !== undefined && rawData !== null;

  const source =
    rawData != null && typeof rawData === "object" && "cydo_attached" in rawData
      ? (rawData as RawHistorySource &
          Required<Pick<RawHistorySource, "cydo_attached">>)
      : null;
  const primary = source ? source.cydo_primary : rawData;
  const rawText =
    primary == null ? null : JSON.stringify(primary, jsonReplacer, 2);

  return (
    <div class="source-event">
      <div class="source-event-header" onClick={handleToggle}>
        <span class="source-event-chevron">
          {expanded ? "\u25BE" : "\u25B8"}
        </span>
        <span class="source-event-seq">{seq}</span>
        <span class="source-event-type">{label}</span>
        {detail && <span class="source-event-detail">{detail}</span>}
      </div>
      {expanded && (
        <div class="source-event-body">
          <div class="tabs">
            <button
              class={tab === "abstract" ? "active" : ""}
              onClick={() => {
                setTab("abstract");
              }}
            >
              Abstract
            </button>
            <button
              class={tab === "raw" ? "active" : ""}
              onClick={() => {
                setTab("raw");
                fetchRaw();
              }}
            >
              Raw
            </button>
          </div>
          {tab === "abstract" && <HighlightedJson text={abstractText} />}
          {tab === "raw" && loading && (
            <div class="source-loading">Loading...</div>
          )}
          {tab === "raw" && !loading && rawError && (
            <div class="source-loading">{rawError}</div>
          )}
          {tab === "raw" && !loading && !rawError && !hasRaw && (
            <div class="source-loading">No raw source available</div>
          )}
          {tab === "raw" && rawText && (
            <EditableRawJson text={rawText} seq={seq} onEditRaw={onEditRaw} />
          )}
          {tab === "raw" &&
            source?.cydo_attached.map((row, i) => (
              <HighlightedJson
                key={i}
                text={JSON.stringify(row, jsonReplacer, 2)}
              />
            ))}
        </div>
      )}
    </div>
  );
}

export function SourceView({
  msg,
  tid,
  onEditRaw,
}: {
  msg: DisplayMessage;
  tid: number;
  onEditRaw?: (seq: number, content: string) => void;
}) {
  const replacementEvents = useContext(ReplacementEventsContext);
  const seqs = useMemo(
    () => (msg.seq == null ? [] : Array.isArray(msg.seq) ? msg.seq : [msg.seq]),
    [msg.seq],
  );

  // Build per-event list from rawSource
  const events: unknown[] = useMemo(() => {
    const raw = msg.rawSource;
    if (raw == null) return [];
    if (Array.isArray(raw)) return raw as unknown[];
    return [raw];
  }, [msg.rawSource]);

  // If there are no seq numbers (no raw source available), show a single
  // abstract view of the whole message.
  if (seqs.length === 0) {
    const text = JSON.stringify(msg.rawSource ?? msg, jsonReplacer, 2);
    return (
      <MessageBox class="source-view">
        <HighlightedJson text={text} />
      </MessageBox>
    );
  }

  return (
    <MessageBox class="source-view">
      {events.map((event, i) => (
        <EventItem
          key={seqs[i] ?? i}
          event={replacementEvents.get(seqs[i]!) ?? event}
          seq={seqs[i]!}
          tid={tid}
          rawSource={null}
          onEditRaw={
            event &&
            typeof event === "object" &&
            "unconfirmedUserEvent" in event
              ? undefined
              : onEditRaw
          }
        />
      ))}
    </MessageBox>
  );
}
