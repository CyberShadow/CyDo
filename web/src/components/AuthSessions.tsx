import { useOverlay } from "../overlay";
import { createPortal } from "preact/compat";
import { useEffect, useLayoutEffect, useRef, useState } from "preact/hooks";

interface AuthSession {
  id: string;
  user_agent: string | null;
  peer_address: string | null;
  created_at: number;
  last_seen_at: number;
  auth_method: "password" | "login_link";
  persistent: number;
  current: number;
}

function deviceName(agent: string | null): string {
  if (!agent) return "Unknown device";
  const browsers: [RegExp, string][] = [
    [/Edg(?:e|A|iOS)?\//, "Edge"],
    [/OPR\//, "Opera"],
    [/(?:Firefox|FxiOS)\//, "Firefox"],
    [/(?:Chrome|CriOS)\//, "Chrome"],
    [/Safari\//, "Safari"],
  ];
  const systems: [RegExp, string][] = [
    [/iPhone|iPad|iPod/, "iOS"],
    [/Android/, "Android"],
    [/Windows/, "Windows"],
    [/CrOS/, "ChromeOS"],
    [/Macintosh|Mac OS X/, "macOS"],
    [/Linux/, "Linux"],
  ];
  const browser = browsers.find(([pattern]) => pattern.test(agent))?.[1];
  const system = systems.find(([pattern]) => pattern.test(agent))?.[1];
  if (browser && system) return `${browser} on ${system}`;
  return browser ?? system ?? "Unknown device";
}

const dateFormat = new Intl.DateTimeFormat(undefined, {
  year: "numeric",
  month: "short",
  day: "numeric",
  hour: "numeric",
  minute: "numeric",
});

export function AuthSessions({ onClose }: { onClose: () => void }) {
  const overlayRef = useOverlay();
  const dialog = useRef<HTMLDivElement>(null);
  const [sessions, setSessions] = useState<AuthSession[]>();
  const [error, setError] = useState("");
  const [revoking, setRevoking] = useState<string>();

  useEffect(() => {
    const controller = new AbortController();
    fetch("/auth/sessions", { signal: controller.signal })
      .then((response) => {
        if (!response.ok) throw new Error();
        return response.json() as Promise<AuthSession[]>;
      })
      .then(setSessions)
      .catch(() => {
        if (!controller.signal.aborted) setError("Could not load sessions.");
      });
    return () => {
      controller.abort();
    };
  }, []);

  useLayoutEffect(() => {
    const panel = dialog.current!;
    const previousFocus = document.activeElement;
    panel.querySelector("button")!.focus();

    function handleKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") {
        event.preventDefault();
        event.stopPropagation();
        onClose();
      } else if (event.key === "Tab") {
        const buttons = panel.querySelectorAll<HTMLButtonElement>(
          "button:not(:disabled)",
        );
        const first = buttons[0]!;
        const last = buttons[buttons.length - 1]!;
        const edge = event.shiftKey ? first : last;
        if (
          document.activeElement === edge ||
          !panel.contains(document.activeElement)
        ) {
          event.preventDefault();
          (event.shiftKey ? last : first).focus();
        }
      }
    }

    document.addEventListener("keydown", handleKeyDown, true);
    return () => {
      document.removeEventListener("keydown", handleKeyDown, true);
      if (previousFocus instanceof HTMLElement) previousFocus.focus();
    };
  }, [onClose]);

  async function revoke(id: string) {
    setRevoking(id);
    setError("");
    try {
      const response = await fetch("/auth/sessions/revoke", {
        method: "POST",
        body: new URLSearchParams({ id }),
      });
      if (!response.ok && response.status !== 404) throw new Error();
      setSessions((items) => items?.filter((item) => item.id !== id));
    } catch {
      setError("Could not revoke the session.");
    } finally {
      setRevoking(undefined);
    }
  }

  return createPortal(
    <div
      class="modal-overlay auth-sessions-overlay"
      onClick={onClose}
      ref={overlayRef}
    >
      <div
        ref={dialog}
        class="auth-sessions"
        role="dialog"
        aria-modal="true"
        aria-labelledby="auth-sessions-title"
        onClick={(event) => {
          event.stopPropagation();
        }}
      >
        <header>
          <h2 id="auth-sessions-title">Sessions</h2>
          <button class="btn" type="button" onClick={onClose}>
            Close
          </button>
        </header>
        {error && <p role="alert">{error}</p>}
        {!sessions && !error && <p role="status">Loading sessions…</p>}
        {sessions && (
          <ul>
            {sessions.map((session) => (
              <li key={session.id}>
                <div class="auth-session-device">
                  <strong>{deviceName(session.user_agent)}</strong>
                  {session.current !== 0 && <span>This device</span>}
                </div>
                <div class="auth-session-details">
                  <span>
                    {session.auth_method === "password"
                      ? "Password"
                      : "Login link"}
                    {" · "}
                    {session.persistent ? "Persistent" : "Browser session"}
                    {session.peer_address && ` · ${session.peer_address}`}
                  </span>
                  <span>
                    Signed in {dateFormat.format(session.created_at * 1000)}
                  </span>
                  <span>
                    Last active {dateFormat.format(session.last_seen_at * 1000)}
                  </span>
                </div>
                {session.current === 0 && (
                  <button
                    type="button"
                    class="btn auth-session-revoke"
                    disabled={revoking !== undefined}
                    onClick={() => void revoke(session.id)}
                  >
                    {revoking === session.id ? "Revoking…" : "Revoke"}
                  </button>
                )}
              </li>
            ))}
          </ul>
        )}
      </div>
    </div>,
    document.body,
  );
}
