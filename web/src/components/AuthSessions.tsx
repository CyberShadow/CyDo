import { serverEndpoints } from "../serverEndpoints";
import { Modal } from "../overlay";
import { useEffect, useState } from "preact/hooks";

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
  const [sessions, setSessions] = useState<AuthSession[]>();
  const [error, setError] = useState("");
  const [revoking, setRevoking] = useState<string>();

  useEffect(() => {
    const controller = new AbortController();
    fetch(serverEndpoints.authSessions, { signal: controller.signal })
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

  async function revoke(id: string) {
    setRevoking(id);
    setError("");
    try {
      const response = await fetch(serverEndpoints.authSessionRevoke, {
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

  return (
    <Modal
      class="auth-sessions"
      aria-labelledby="auth-sessions-title"
      onClose={onClose}
    >
      <header>
        <h2 id="auth-sessions-title">Sessions</h2>
        <button class="btn" type="button" autofocus onClick={onClose}>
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
    </Modal>
  );
}
