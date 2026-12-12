export type LocatorFilter = {
  hasText?: string | RegExp;
  has?: LocatorStep[];
};

export type LocatorStep =
  | ["locator", string, LocatorFilter?]
  | ["getByText", string | RegExp, { exact?: boolean }?]
  | ["filter", LocatorFilter]
  | ["first" | "last" | "rescope"]
  | ["nth", number];

export type LocatorMatcher =
  | "toBeVisible"
  | "toHaveCount"
  | "toHaveText"
  | "toContainText"
  | "toHaveAttribute"
  | "toBeEnabled"
  | "toBeDisabled";

export type LocatorOutcome = {
  op:
    | LocatorMatcher
    | "ids"
    | "count"
    | "textContent"
    | "allTextContents"
    | "getAttribute"
    | "property"
    | "isVisible"
    | "waitFor";
  args?: (string | RegExp | number)[];
  value?: string[] | number | string | boolean | null;
  pass?: boolean;
  not?: boolean;
  error?:
    | "strict"
    | "VisibleAmbiguity"
    | "VisibleHidden"
    | "UnsupportedProbeOperation";
};

export type LocatorCase = {
  name: string;
  html: string;
  css?: "app";
  pane?: string;
  scope?: string;
  chain: LocatorStep[];
  node: LocatorOutcome;
  browser?: LocatorOutcome | "n/a";
};

function ids(
  name: string,
  html: string,
  chain: LocatorStep[],
  ...value: string[]
): LocatorCase {
  return { name, html, chain, node: { op: "ids", value } };
}

const nestedText = '<div id="scope"><b id="inner">Hello   World</b></div>';
const rows =
  '<div id="a" class="row">First</div><div id="b" class="row">Second</div>';
const selectOptions =
  '<select><option id="a">First</option><option id="b" selected>Second</option></select>';

function unsupportedIds(
  name: string,
  html: string,
  selector: string,
  ...value: string[]
): LocatorCase {
  return {
    name,
    html,
    chain: [["locator", selector]],
    node: { op: "ids", error: "UnsupportedProbeOperation" },
    browser: { op: "ids", value },
  };
}

const strictOperations: LocatorOutcome[] = [
  { op: "textContent" },
  { op: "getAttribute", args: ["id"] },
  { op: "isVisible" },
  { op: "toBeVisible" },
  { op: "toHaveText", args: ["First"] },
  { op: "toContainText", args: ["First"] },
  { op: "toHaveAttribute", args: ["id", "a"] },
  { op: "toBeEnabled" },
  { op: "toBeDisabled" },
];

function hidden(
  name: string,
  html: string,
  chain: LocatorStep[] = [["locator", "#target:visible"]],
  css?: "app",
): LocatorCase {
  return {
    name,
    html,
    chain,
    css,
    node: { op: "toBeVisible", error: "VisibleHidden" },
    browser: { op: "toBeVisible", pass: false },
  };
}

export const locatorCases: LocatorCase[] = [
  ids(
    "text includes the scope root",
    '<b id="scope">Hello</b>',
    [
      ["locator", "#scope"],
      ["getByText", "Hello"],
    ],
    "scope",
  ),
  ids(
    "lax text folds case and whitespace and selects the deepest match",
    nestedText,
    [["getByText", "HELLO WORLD"]],
    "inner",
  ),
  ids(
    "exact text normalizes whitespace",
    nestedText,
    [["getByText", "Hello World", { exact: true }]],
    "inner",
  ),
  ids("exact text keeps case", nestedText, [
    ["getByText", "hello world", { exact: true }],
  ]),
  ids(
    "a regex runs on raw text",
    nestedText,
    [["getByText", /^Hello {3}World$/]],
    "inner",
  ),
  ids("CSS excludes the scope root", nestedText, [
    ["locator", "#scope"],
    ["locator", "div"],
  ]),
  ids(
    "a compound cannot use an ancestor outside the scope",
    '<div id="outside"><div id="scope"><b id="a" class="row">Text</b></div></div>',
    [
      ["locator", "#scope"],
      ["locator", "#outside .row"],
    ],
  ),
  ids(
    "hasText filters the candidate's own subtree",
    rows,
    [["locator", ".row", { hasText: "second" }]],
    "b",
  ),
  ids(
    "has locates descendants relative to each candidate",
    '<div id="a" class="row"><b>Needle</b></div><div id="b" class="row"><i>Needle</i></div>',
    [
      ["locator", ".row"],
      [
        "filter",
        {
          has: [
            ["locator", "b"],
            ["getByText", "Needle"],
          ],
        },
      ],
    ],
    "a",
  ),
  ids(
    "first selects the first match",
    rows,
    [["locator", ".row"], ["first"]],
    "a",
  ),
  ids(
    "last selects the last match",
    rows,
    [["locator", ".row"], ["last"]],
    "b",
  ),
  ids(
    "negative nth counts backward",
    rows,
    [
      ["locator", ".row"],
      ["nth", -1],
    ],
    "b",
  ),
  ids("out-of-range nth matches nothing", rows, [
    ["locator", ".row"],
    ["nth", 2],
  ]),
  ...strictOperations.map(
    (op): LocatorCase => ({
      name: `${op.op} rejects multiple matches`,
      html: rows,
      chain: [["locator", ".row"]],
      node: { ...op, error: "strict" },
    }),
  ),
  {
    name: "toHaveCount accepts multiple matches",
    html: rows,
    chain: [["locator", ".row"]],
    node: { op: "toHaveCount", args: [2] },
  },
  {
    name: "toHaveText normalizes whitespace",
    html: nestedText,
    chain: [["locator", "#inner"]],
    node: { op: "toHaveText", args: ["Hello World"] },
  },
  {
    name: "toContainText matches a normalized substring",
    html: nestedText,
    chain: [["locator", "#inner"]],
    node: { op: "toContainText", args: ["lo Wo"] },
  },
  {
    name: "a text matcher preserves regex flags",
    html: nestedText,
    chain: [["locator", "#inner"]],
    node: { op: "toHaveText", args: [/^hello {3}world$/i] },
  },
  {
    name: "attribute values preserve whitespace",
    html: '<b title="a  b">Text</b>',
    chain: [["locator", "b"]],
    node: { op: "toHaveAttribute", args: ["title", "a b"], pass: false },
  },
  {
    name: "attribute reads return the raw value",
    html: '<b title="a  b">Text</b>',
    chain: [["locator", "b"]],
    node: { op: "getAttribute", args: ["title"], value: "a  b" },
  },
  {
    name: "text reads return the raw value",
    html: nestedText,
    chain: [["locator", "#inner"]],
    node: { op: "textContent", value: "Hello   World" },
  },
  {
    name: "missing attributes return null",
    html: nestedText,
    chain: [["locator", "#inner"]],
    node: { op: "getAttribute", args: ["title"], value: null },
  },
  ...(
    [
      ["native disabled", "<button disabled>Button</button>", "toBeDisabled"],
      [
        "fieldset child",
        "<fieldset disabled><button>Button</button></fieldset>",
        "toBeDisabled",
      ],
      [
        "first legend exception",
        "<fieldset disabled><legend><button>Button</button></legend></fieldset>",
        "toBeEnabled",
      ],
      [
        "aria-disabled button",
        '<button aria-disabled="true">Button</button>',
        "toBeDisabled",
      ],
      [
        "aria-disabled ancestor",
        '<div aria-disabled="true"><button>Button</button></div>',
        "toBeDisabled",
      ],
    ] satisfies [string, string, LocatorMatcher][]
  ).map(
    ([name, html, op]): LocatorCase => ({
      name,
      html,
      chain: [["locator", "button"]],
      node: { op },
    }),
  ),
  ids(
    "text queries skip scripts and styles",
    '<script type="text/plain">Needle</script><style>/* Needle */</style>',
    [["getByText", "Needle"]],
  ),
  ids(
    "only submit inputs expose their value to text queries",
    '<input id="submit" type="submit" value="Needle"><input id="text" type="text" value="Needle"><input id="reset" type="reset" value="Needle">',
    [["getByText", "Needle"]],
    "submit",
  ),
  {
    ...ids(
      "style attribute selectors are unsupported",
      '<div id="a" style="display: contents">Text</div>',
      [["locator", '[style*="display: contents"]']],
      "a",
    ),
    node: { op: "ids", error: "UnsupportedProbeOperation" },
    browser: { op: "ids", value: ["a"] },
  },
  unsupportedIds(
    "escaped style attribute selectors are unsupported",
    '<div id="a" style="color: red">Text</div>',
    String.raw`[\73 tyle]`,
    "a",
  ),
  ids(
    "implicit tbody",
    '<table><tr id="a"><td>Text</td></tr></table>',
    [["locator", "table > tbody > tr"]],
    "a",
  ),
  ids(
    "default input and button types do not add type attributes",
    '<input id="a"><button id="b">Text</button>',
    [["locator", "input:not([type]), button:not([type])"]],
    "a",
    "b",
  ),
  ids(
    "first-child selects the first sibling",
    `<section>${rows}</section>`,
    [["locator", "section > :first-child"]],
    "a",
  ),
  ids(
    "only-child selects a child without siblings",
    `<section>${rows}</section><section><b id="single">Only</b></section>`,
    [["locator", "section > :only-child"]],
    "single",
  ),
  ...(
    [
      ["default input type", "<input>", "input", "type", "text"],
      [
        "default button type",
        "<button>Text</button>",
        "button",
        "type",
        "submit",
      ],
      ["select value", selectOptions, "select", "value", "Second"],
      ["selected option state", selectOptions, "#b", "selected", true],
      ["unselected option state", selectOptions, "#a", "selected", false],
    ] satisfies [string, string, string, string, string | boolean][]
  ).map(
    ([name, html, selector, property, value]): LocatorCase => ({
      name,
      html,
      chain: [["locator", selector]],
      node: { op: "property", args: [property], value },
    }),
  ),
  unsupportedIds(
    "CSS :checked is unsupported",
    selectOptions,
    "option:checked",
    "b",
  ),
  ...(
    [
      ["enabled", '<button id="target">Button</button>', "target"],
      ["disabled", '<button id="target" disabled>Button</button>', "target"],
      ["read-write", '<input id="target">', "target"],
      ["read-only", '<input id="target" readonly>', "target"],
      ["default", '<form><button id="target">Submit</button></form>', "target"],
      ["indeterminate", '<progress id="target"></progress>', "target"],
      ["placeholder-shown", '<input id="target" placeholder="Text">', "target"],
      ["required", '<input id="target" required>', "target"],
      ["optional", '<input id="target">', "target"],
      [
        "open",
        '<details id="target" open><summary>Title</summary></details>',
        "target",
      ],
      ["focus", '<input id="target">'],
      ["focus-visible", '<input id="target">'],
      ["focus-within", '<input id="target">'],
      ["hover", '<button id="target">Button</button>'],
      ["active", '<button id="target">Button</button>'],
    ] satisfies [string, string, ...string[]][]
  ).map(([state, html, ...value]) =>
    unsupportedIds(
      `CSS :${state} is unsupported`,
      html,
      `#target:${state}`,
      ...value,
    ),
  ),
  unsupportedIds(
    "escaped CSS state pseudos are unsupported",
    '<button id="target">Button</button>',
    String.raw`#target:\65 nabled`,
    "target",
  ),
  unsupportedIds(
    "escaped CSS :open is unsupported",
    '<details id="target" open><summary>Title</summary></details>',
    String.raw`#target:\6f pen`,
    "target",
  ),
  {
    name: "textarea content decodes entities",
    html: "<textarea>one &amp; two</textarea>",
    chain: [["locator", "textarea"]],
    node: { op: "textContent", value: "one & two" },
  },
  {
    name: "boolean attributes are empty strings",
    html: "<button disabled>Text</button>",
    chain: [["locator", "button"]],
    node: { op: "getAttribute", args: ["disabled"], value: "" },
  },
  ids(
    "entities are decoded in text selectors",
    '<b id="a">&lt; &amp; &gt;</b>',
    [["getByText", "< & >", { exact: true }]],
    "a",
  ),
  {
    ...ids(
      "SSR compact style does not match the spaced selector",
      '<div id="a" style="display:contents">Text</div>',
      [["locator", '[style*="display: contents"]']],
    ),
    node: { op: "ids", error: "UnsupportedProbeOperation" },
    browser: { op: "ids", value: [] },
  },
  ids(
    "SVG class selectors",
    '<svg><circle id="a" class="dot" r="4"/></svg>',
    [["locator", "svg .dot"]],
    "a",
  ),
  ...(["p", "a"] as const).map((tag) => {
    const inner = tag === "p" ? "div" : tag;
    return ids(
      `parser closes ${tag} before ${inner}`,
      `<${tag} id="outer">Before<${inner} id="inner">Inside</${inner}></${tag}>`,
      [["locator", "#outer + #inner"]],
      "inner",
    );
  }),
  unsupportedIds(
    "Chromium repairs nested buttons into siblings",
    '<button id="outer">Before<button id="inner">Inside</button></button>',
    "#outer + #inner",
    "inner",
  ),
  ids(
    "open details body is visible",
    '<details open><summary>Title</summary><b id="a">Body</b></details>',
    [["locator", "#a:visible"]],
    "a",
  ),
  ids(
    "CSS scope limits the search to a direct child of each locator root",
    '<section><p id="outer"></p><div><p id="inner"></p></div></section>',
    [
      ["locator", "section"],
      ["locator", ":scope > p"],
    ],
    "outer",
  ),
  {
    name: "transcript text keeps visible MessageList rows in DOM order",
    css: "app",
    html: `<div class="message-list">
      <div class="message user-message">First  raw</div>
      <div class="message user-message" hidden>Markup hidden</div>
      <div class="hamburger-btn"><div class="message user-message">Stylesheet hidden</div></div>
      <details><summary>Collapsed</summary><div class="message user-message">Collapsed row</div></details>
      <div class="message user-message pending">Pending</div>
      <div class="message user-message"><b>Second</b> row</div>
    </div>`,
    chain: [
      [
        "locator",
        ".message.user-message:visible:not(.pending):not(.meta-message)",
      ],
    ],
    node: { op: "allTextContents", value: ["First  raw", "Second row"] },
  },
  {
    name: "a scoped transcript retains the stylesheet-hidden structural context",
    css: "app",
    html: `<div class="history-window-row expanding">
      <span><div class="message-list"><div class="message user-message">Hidden list</div></div></span>
      <div>Sibling</div>
    </div><div class="message user-message">Outside list</div>`,
    scope: ".message-list",
    chain: [
      [
        "locator",
        ".message.user-message:visible:not(.pending):not(.meta-message)",
      ],
    ],
    node: { op: "allTextContents", value: [] },
  },
  {
    name: "a scoped transcript still rejects stylesheets outside its root",
    html: `<style>.message-list {display:none}</style>
      <div class="message-list"><div data-testid="assistant-text">Text</div></div>`,
    scope: ".message-list",
    chain: [["locator", '[data-testid="assistant-text"]:visible']],
    node: { op: "allTextContents", error: "UnsupportedProbeOperation" },
    browser: { op: "allTextContents", value: [] },
  },
  ...[
    "overflow-anchor:none;",
    "stroke:var(--success);",
    "stroke:var(--processing);",
    "text-align:left;",
    "text-align:center;",
    "text-align:right;",
  ].map((style) =>
    ids(
      `visible under emitted inline style ${style}`,
      `<div style="${style}"><b id="row">Text</b></div>`,
      [["locator", "#row:visible"]],
      "row",
    ),
  ),
  ids(
    "visible beneath the emitted pane style",
    '<div data-tid="1" style="display:contents;"><b id="row">Text</b></div>',
    [["locator", "#row:visible"]],
    "row",
  ),
  {
    ...ids(
      "hidden under the emitted inactive pane style",
      '<div data-tid="1" style="display:none;"><b id="row">Text</b></div>',
      [["locator", "#row:visible"]],
    ),
    node: { op: "ids", error: "VisibleHidden" },
    browser: { op: "ids", value: [] },
  },
  {
    name: "single match rejects unresolved visibility",
    html: '<div style="visibility:hidden;--row-visibility:visible"><div id="row" style="visibility:var(--row-visibility)">live-three</div></div>',
    chain: [["locator", "#row:visible"]],
    node: { op: "ids", error: "UnsupportedProbeOperation" },
    browser: { op: "ids", value: ["row"] },
  },
  ...[
    ["fixture display none", null, "display:none"],
    ["fixture visibility hidden", null, "visibility:hidden"],
    ["fixture visibility visible", null, "visibility:visible"],
    ["all initial", null, "all:initial"],
    ["all inherit", null, "visibility:visible;all:inherit"],
    ["stylesheet rule unset", null, "visibility:unset"],
    ["stylesheet rule inherit", null, "visibility:inherit"],
    ["visibility initial", null, "visibility:initial"],
    ["visibility collapse", null, "visibility:collapse"],
    ["content visibility", null, "content-visibility:hidden"],
    ["uppercase visibility", null, "VISIBILITY:hidden"],
    ["uppercase display", null, "DISPLAY:none"],
    [
      "comment-hidden declaration",
      null,
      "color:red/*;visibility:hidden; color:blue*/",
    ],
  ].flatMap(([name, parent, style]): LocatorCase[] => {
    const html = `<div class="message-list"><div class="task-bar-id"${parent === null ? "" : ` style="${parent}"`}>
      <div id="row" class="message user-message" style="${style}">Text</div><div>Sibling</div>
    </div></div>`;
    return [
      {
        name: `single match rejects ${name}`,
        html,
        chain: [["locator", "#row:visible"]],
        node: { op: "ids", error: "UnsupportedProbeOperation" },
        browser: "n/a",
      },
      {
        name: `transcript text rejects ${name}`,
        html,
        chain: [
          [
            "locator",
            ".message.user-message:visible:not(.pending):not(.meta-message)",
          ],
        ],
        node: { op: "allTextContents", error: "UnsupportedProbeOperation" },
        browser: "n/a",
      },
    ];
  }),
  {
    name: "transcript text rejects visibility depending on an unresolved CSS property",
    html: '<div class="message-list" style="--row-display:none"><div class="message user-message" style="display:var(--row-display)">Unknown</div></div>',
    chain: [
      [
        "locator",
        ".message.user-message:visible:not(.pending):not(.meta-message)",
      ],
    ],
    node: { op: "allTextContents", error: "UnsupportedProbeOperation" },
    browser: { op: "allTextContents", value: [] },
  },
  ids("one visible match", rows, [["locator", "#a:visible"]], "a"),
  {
    name: "escaped visible still checks markup hiddenness",
    html: '<b id="target" hidden>Text</b>',
    chain: [["locator", String.raw`#target:\76 isible`]],
    node: { op: "ids", error: "VisibleHidden" },
    browser: { op: "ids", value: [] },
  },
  ids(
    "visible ancestor in a compound selector",
    '<div class="a"><b id="target" class="b">Text</b></div>',
    [["locator", ".a:visible .b"]],
    "target",
  ),
  {
    name: "two visible ancestor candidates for one descendant are ambiguous",
    html: '<div class="a"><div class="a"><b id="target">Text</b></div></div>',
    chain: [["locator", ".a:visible #target"]],
    node: { op: "ids", error: "VisibleAmbiguity" },
    browser: { op: "ids", value: ["target"] },
  },
  ...["+", "~"].map((combinator) =>
    unsupportedIds(
      `visible on the predecessor of a ${combinator} selector is unsupported`,
      '<b id="previous" hidden>Before</b><b id="target">After</b>',
      `#previous:visible ${combinator} #target`,
    ),
  ),
  unsupportedIds(
    "escaped visible on a sibling predecessor is unsupported",
    '<b id="previous" hidden>Before</b><b id="target">After</b>',
    String.raw`#previous:\76 isible + #target`,
  ),
  ids(
    "closed details summary is visible",
    '<details><summary><b id="target">Title</b></summary><div>Body</div></details>',
    [["locator", "#target:visible"]],
    "target",
  ),
  ...(
    [
      [
        "first cannot mask visible ambiguity",
        rows,
        [["locator", ".row:visible"], ["first"]],
        { op: "ids", value: ["a"] },
      ],
      [
        "last cannot mask a hidden candidate",
        rows.replace('id="b"', 'id="b" hidden'),
        [["locator", ".row:visible"], ["last"]],
        { op: "ids", value: ["a"] },
      ],
      [
        "count cannot mask visible ambiguity",
        rows,
        [["locator", ".row:visible"]],
        { op: "count", value: 2 },
      ],
    ] satisfies [string, string, LocatorStep[], LocatorOutcome][]
  ).map(
    ([name, html, chain, browser]): LocatorCase => ({
      name,
      html,
      chain,
      node: { op: browser.op, error: "VisibleAmbiguity" },
      browser,
    }),
  ),
  hidden("hidden attribute", '<b id="target" hidden>Text</b>'),
  hidden(
    "closed details body",
    '<details><summary>Title</summary><b id="target">Body</b></details>',
  ),
  hidden(
    "hidden ancestor in a visible compound",
    '<div class="a" hidden><b id="target" class="b">Text</b></div>',
    [["locator", ".a:visible .b"]],
  ),
  ...[
    "tool-view-file",
    "hamburger-btn",
    "sidebar-backdrop",
    "task-panel-mobile-action",
  ].map((name) =>
    hidden(
      `app stylesheet hides .${name}`,
      `<b id="target" class="${name}">Text</b>`,
      undefined,
      "app",
    ),
  ),
  {
    name: "the transparent first task bar ID child remains locator-visible",
    css: "app",
    html: '<div class="task-bar-id"><b id="target">First</b><b>Second</b></div>',
    chain: [["locator", "#target:visible"]],
    node: { op: "toBeVisible" },
  },
  hidden(
    "app stylesheet hides empty permission prompt details",
    '<div class="permission-prompt-form"><div id="target" class="permission-prompt-tool-details"></div></div>',
    undefined,
    "app",
  ),
  hidden(
    "app stylesheet hides the empty permission prompt argument panel",
    '<div class="permission-prompt-input"><div id="target" class="tool-input-formatted"></div></div>',
    undefined,
    "app",
  ),
  hidden(
    "app stylesheet hides an inactive status band pattern",
    '<div class="status-band" data-status="working"><div id="target" class="sb-layer sb-layer-compacting">Text</div></div>',
    undefined,
    "app",
  ),
  {
    name: "negative visibility rejects a markup-hidden match",
    html: '<b id="target" hidden>Text</b>',
    chain: [["locator", "#target"]],
    node: { op: "toBeVisible", not: true, error: "VisibleHidden" },
    browser: { op: "toBeVisible", not: true },
  },
  {
    name: "negative visibility passes on absence",
    html: "",
    chain: [["locator", "#missing"]],
    node: { op: "toBeVisible", not: true },
  },
  ...(
    [
      [
        "rescope allows multiple visible elements inside the pane",
        rows,
        "#pane",
        { op: "ids", value: ["a", "b"] },
      ],
      [
        "rescope still rejects hidden elements",
        rows.replace('id="b"', 'id="b" hidden'),
        "#pane",
        { op: "ids", error: "VisibleHidden" },
      ],
      [
        "rescope requires an active-pane anchor",
        rows,
        ".outside",
        { op: "ids", error: "UnsupportedProbeOperation" },
      ],
    ] satisfies [string, string, string, LocatorOutcome][]
  ).map(
    ([name, content, anchor, node]): LocatorCase => ({
      name,
      html: `<div id="pane" class="outside">${content}</div>`,
      pane: "#pane",
      chain: [["locator", anchor], ["locator", ".row:visible"], ["rescope"]],
      node,
      browser: "n/a",
    }),
  ),
  {
    name: "an empty span has snapshot presence",
    html: "<span></span>",
    chain: [["locator", "span"]],
    node: { op: "toBeVisible" },
    browser: { op: "toBeVisible", pass: false },
  },
];
