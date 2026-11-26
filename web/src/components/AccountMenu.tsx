import { useState } from "preact/hooks";
import { AuthSessions } from "./AuthSessions";

export function AccountMenu() {
  const [showSessions, setShowSessions] = useState(false);
  return (
    <section class="account-sign-in" aria-label="Signed in">
      <span class="account-sign-in-label">Signed in</span>
      <div class="account-sign-in-actions">
        <form method="post" action="/auth/logout">
          <button type="submit">Log out</button>
        </form>
        <form method="post" action="/auth/logout-all">
          <button type="submit">Log out everywhere</button>
        </form>
        <button
          type="button"
          onClick={() => {
            setShowSessions(true);
          }}
        >
          Sessions
        </button>
      </div>
      {showSessions && (
        <AuthSessions
          onClose={() => {
            setShowSessions(false);
          }}
        />
      )}
    </section>
  );
}
