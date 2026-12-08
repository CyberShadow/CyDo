import { serverEndpoints } from "../serverEndpoints";
import { useOverlay } from "../overlay";
import {
  useCallback,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from "preact/hooks";
import { AuthSessions } from "./AuthSessions";

export function AccountMenu() {
  const [open, setOpen] = useState(false);
  const [showSessions, setShowSessions] = useState(false);
  const menu = useRef<HTMLDivElement>(null);
  const trigger = useRef<HTMLButtonElement>(null);
  const panelId = useId();

  useLayoutEffect(() => {
    if (!open) return;

    function onClick(event: MouseEvent) {
      if (menu.current!.contains(event.target as Node)) return;
      const focused = document.activeElement;
      if (
        !focused ||
        focused === document.body ||
        menu.current!.contains(focused)
      )
        trigger.current!.focus({ preventScroll: true });
      setOpen(false);
    }

    function onKeyDown(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      event.preventDefault();
      event.stopPropagation();
      setOpen(false);
      trigger.current!.focus();
    }

    document.addEventListener("click", onClick);
    document.addEventListener("keydown", onKeyDown, true);
    return () => {
      document.removeEventListener("click", onClick);
      document.removeEventListener("keydown", onKeyDown, true);
    };
  }, [open]);

  const closeSessions = useCallback(() => {
    setShowSessions(false);
  }, []);

  return (
    <div class="account-menu" ref={menu}>
      <button
        type="button"
        class="btn account-menu-trigger"
        aria-label="Signed in"
        title="Signed in"
        aria-expanded={open}
        aria-controls={open ? panelId : undefined}
        ref={trigger}
        onClick={() => {
          setOpen(!open);
        }}
      >
        <svg
          class="action-icon"
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          stroke-linecap="round"
          aria-hidden="true"
        >
          <circle cx="12" cy="7" r="4" />
          <path d="M4 21v-2a4 4 0 0 1 4-4h8a4 4 0 0 1 4 4v2" />
        </svg>
      </button>
      {open && (
        <AccountMenuPanel
          id={panelId}
          onShowSessions={() => {
            trigger.current!.focus();
            setOpen(false);
            setShowSessions(true);
          }}
        />
      )}
      {showSessions && <AuthSessions onClose={closeSessions} />}
    </div>
  );
}

function AccountMenuPanel({
  id,
  onShowSessions,
}: {
  id: string;
  onShowSessions: () => void;
}) {
  const overlayRef = useOverlay();
  return (
    <div class="account-menu-panel" id={id} ref={overlayRef}>
      <form method="post" action={serverEndpoints.authLogout}>
        <button class="btn account-menu-item" type="submit">
          Log out
        </button>
      </form>
      <form method="post" action={serverEndpoints.authLogoutAll}>
        <button class="btn account-menu-item" type="submit">
          Log out everywhere
        </button>
      </form>
      <button
        class="btn account-menu-item"
        type="button"
        onClick={onShowSessions}
      >
        Sessions…
      </button>
    </div>
  );
}
