import type { ComponentChildren, RefObject } from "preact";
import {
  useCallback,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from "preact/hooks";
import type { KillScope } from "../generated/protocol";
import { killSubtreePreview } from "../killPreview";
import { useTaskIndex } from "../useTaskStore";
import { useActionMenu } from "./useActionMenu";

interface KillControlProps {
  tid: number;
  mobile: boolean;
  active: boolean;
  canKill: boolean;
  killScope?: string;
  onKill: (scope: KillScope) => void;
  icon: ComponentChildren;
  fallback: ComponentChildren;
  fallbackFocusRef: RefObject<HTMLButtonElement>;
}

export function KillControl(props: KillControlProps) {
  const snapshot = useTaskIndex("kill");
  const preview = killSubtreePreview(props.tid, snapshot);
  if (!props.canKill && !preview.total) return <>{props.fallback}</>;

  return (
    <KillTrigger
      key={`${props.tid}:${props.active}`}
      {...props}
      preview={preview}
    />
  );
}

function KillTrigger({
  active,
  mobile,
  canKill,
  killScope,
  onKill,
  icon,
  fallbackFocusRef,
  preview,
}: KillControlProps & { preview: ReturnType<typeof killSubtreePreview> }) {
  const [openFor, setOpenFor] = useState<boolean | null>(null);
  const open = openFor === canKill;
  const buttonRef = useRef<HTMLButtonElement>(null);
  const dismiss = useCallback(() => {
    setOpenFor(null);
  }, []);
  useLayoutEffect(() => {
    const control = buttonRef.current!.parentElement!;
    return () => {
      if (control.contains(document.activeElement))
        fallbackFocusRef.current?.focus({ preventScroll: true });
    };
  }, [fallbackFocusRef]);

  useLayoutEffect(() => {
    if (openFor === null) return;
    if (openFor !== canKill) {
      dismiss();
      return;
    }

    const media = matchMedia("(max-width: 768px)");
    const closeIfHidden = () => {
      if (media.matches !== mobile) dismiss();
    };
    closeIfHidden();
    media.addEventListener("change", closeIfHidden);
    return () => {
      media.removeEventListener("change", closeIfHidden);
    };
  }, [openFor, canKill, mobile, dismiss]);

  return (
    <div class="kill-control">
      <button
        type="button"
        ref={buttonRef}
        class="btn-banner-stop"
        onClick={() => {
          setOpenFor(open ? null : canKill);
        }}
        aria-label="Kill"
        aria-haspopup="menu"
        aria-expanded={open}
        title={killScope ?? "Kill"}
      >
        {icon}
      </button>
      {active && open && (
        <KillMenu
          buttonRef={buttonRef}
          canKill={canKill}
          killScope={killScope}
          preview={preview}
          onDismiss={dismiss}
          onKill={onKill}
        />
      )}
    </div>
  );
}

function KillMenu({
  buttonRef,
  canKill,
  killScope,
  preview,
  onDismiss,
  onKill,
}: {
  buttonRef: RefObject<HTMLButtonElement>;
  canKill: boolean;
  killScope?: string;
  preview: ReturnType<typeof killSubtreePreview>;
  onDismiss: () => void;
  onKill: (scope: KillScope) => void;
}) {
  const menuRef = useRef<HTMLDivElement>(null);
  const overlayRef = useActionMenu({ buttonRef, menuRef, onDismiss });
  const subtreeItemRef = useCallback((item: HTMLButtonElement | null) => {
    if (!item) return;
    return () => {
      if (document.activeElement === item)
        menuRef.current!.focus({ preventScroll: true });
    };
  }, []);
  useLayoutEffect(() => {
    const menu = menuRef.current!;
    const button = buttonRef.current!;
    const panel = button.closest(".task-panel");
    const place = () => {
      const anchor = button.getBoundingClientRect();
      const bounds = panel?.getBoundingClientRect();
      const top = Math.max(0, bounds?.top ?? 0);
      const bottom = Math.min(
        window.innerHeight,
        bounds?.bottom ?? window.innerHeight,
      );
      const up = anchor.top - top;
      const down = bottom - anchor.bottom;
      menu.style.setProperty(
        "--undo-menu-width",
        `${anchor.right - (bounds?.left ?? 0)}px`,
      );
      const needed = menu.scrollHeight + menu.offsetHeight - menu.clientHeight;
      const opensDown = needed <= down || down >= up;
      menu.classList.toggle("undo-menu-up", !opensDown);
      menu.style.maxHeight = `${opensDown ? down : up}px`;
    };
    place();
    window.addEventListener("resize", place);
    return () => {
      window.removeEventListener("resize", place);
    };
  }, [buttonRef, preview]);

  const { running, paused, notStarted, total } = preview;
  const buckets = [
    running && `${running} running`,
    paused && `${paused} paused`,
    notStarted && `${notStarted} not started`,
  ].filter(Boolean);
  const taskDetailId = useId();
  const subtreeDetailId = useId();
  const taskLabel = "Kill task";
  const subtreeLabel = canKill ? "Kill task and children" : "Kill children";
  const select = (scope: KillScope) => {
    onDismiss();
    onKill(scope);
  };
  return (
    <div
      class="undo-menu kill-menu"
      role="menu"
      aria-label="Kill"
      tabIndex={-1}
      ref={menuRef}
    >
      <div class="undo-menu-content" ref={overlayRef}>
        {canKill && (
          <button
            type="button"
            class="btn undo-menu-item"
            role="menuitem"
            aria-label={taskLabel}
            aria-describedby={taskDetailId}
            onClick={() => {
              select("task");
            }}
          >
            <span>{taskLabel}</span>
            <span id={taskDetailId} class="undo-menu-item-detail">
              {killScope ?? "Ends the task"}
            </span>
          </button>
        )}
        {total > 0 && (
          <button
            type="button"
            class="btn undo-menu-item"
            role="menuitem"
            ref={subtreeItemRef}
            aria-label={subtreeLabel}
            aria-describedby={subtreeDetailId}
            onClick={() => {
              select("subtree");
            }}
          >
            <span>{subtreeLabel}</span>
            <span id={subtreeDetailId} class="undo-menu-item-detail">
              {canKill ? "Also kills" : "Kills"} {total} descendant task
              {total === 1 ? "" : "s"} ({buckets.join(", ")})
            </span>
          </button>
        )}
      </div>
    </div>
  );
}
