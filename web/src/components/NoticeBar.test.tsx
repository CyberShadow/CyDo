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

test("renders a multiline notice with line breaks and a copyable code block", () => {
  const html = renderToString(
    <NoticeBar
      notices={{
        legacy_task_dirs: {
          level: "warning",
          description: "Task directories need moving.",
          impact: "",
          action_parts: [
            { kind: "text", text: "Stop CyDo first." },
            { kind: "line_break", text: "" },
            { kind: "text", text: "Workspace local:" },
            { kind: "code_block", text: "mkdir -p tasks &&\n  mv old new" },
          ],
        },
      }}
    />,
  );

  expect(html).toContain(
    '<div class="notice-action">Stop CyDo first.<br/>Workspace local:<div class="markdown"><div class="code-pre-wrap"><button type="button" title="Copy to clipboard" class="btn-copy corner-button">',
  );
  expect(html).toContain(
    "</button><pre><code>mkdir -p tasks &amp;&amp;\n  mv old new</code></pre></div></div></div>",
  );
});
