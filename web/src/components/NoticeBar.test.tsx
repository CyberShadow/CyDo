import { expect, test } from "vitest";
import renderToString from "preact-render-to-string";
import { NoticeBar } from "./NoticeBar";

test("renders auth-disabled instructions with inline code and preserved spacing", () => {
  const html = renderToString(
    <NoticeBar
      notices={{
        auth_disabled: {
          level: "warning",
          description: "Authentication is disabled.",
          impact:
            "Any local user or process that can reach the server can view and control all sessions.",
          action_parts: [
            { kind: "text", text: "Unset " },
            { kind: "code", text: "CYDO_AUTH" },
            { kind: "text", text: " and run " },
            { kind: "code", text: "cydo passwd" },
            { kind: "text", text: " to enable authentication." },
          ],
        },
      }}
    />,
  );

  expect(html).toContain(
    '<span class="notice-action"> Unset <code class="inline-code">CYDO_AUTH</code> and run <code class="inline-code">cydo passwd</code> to enable authentication.</span>',
  );
});
