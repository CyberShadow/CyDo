# UI Style Guide

Read this before changing anything visible in the web UI.

## Reuse, don't invent

- Consistency comes first. Before adding or changing an element, find how the
  app already presents the same kind of thing (a status, an action, an error,
  a pending state) and present yours the same way, in the same place. Copying
  a class is not enough if the element sits where nothing like it belongs.
  For example, status text inside a user message reads as text the user
  wrote.
- Build new UI from the existing controls and patterns: `.btn` and
  `.text-input` (`web/src/controls.css`), `.checkbox`, the existing menus,
  banners, badges and close buttons. Find the closest existing element and
  copy its classes.
- Do not add a new visual style or UX pattern. If nothing existing fits,
  change the existing pattern for every place that uses it, so the app
  stays consistent, and ask the owner before doing so.
- Build design options and mock-ups from the same existing patterns. Do not
  propose a new visual pattern unless it solves a significant problem that no
  existing pattern can, and name that problem.
- Follow existing UX patterns: confirmations, inline actions, menus and
  keyboard handling should behave like their counterparts elsewhere.
- Modifiers on a shared class may adjust size and placement only (padding,
  font size, margins, alignment). For example, `.btn.btn-background` makes a
  compact `.btn` without changing its colors, border or hover.

## Overall look

- Draw UI glyphs (button labels, status marks, disclosure markers,
  decorations) as SVG icons from `web/src/icons`, never as Unicode or
  ASCII characters. Typographic characters in text (ellipses, dashes,
  quotes, arrows in prose) stay text.
- Draw icons on a canvas the size of their slot. A 16-unit icon shown in a
  14 px slot gets a hand-drawn `<name>-14.svg` beside the original. Keep both
  the artwork and the slot at their native sizes.
- No rounded corners. Do not set `border-radius`, except `50%` on elements
  that are genuinely circles, such as spinners.
- Take colors from the theme variables in `web/src/theme.css` and
  `web/src/theme-light.css`. Do not hard-code colors.
- Interactive elements show an accent border on hover and are dimmed when
  disabled, as `.btn` does.
- A disabled action shows why it is disabled, for example with an
  in-progress label on the button.
- Every change must look right in both the dark and the light theme.
- Chips are sized for chat prose. A metadata or control line that embeds chips
  uses the standard size and shows hierarchy through colour or weight, not a
  smaller font size.

## Checking visual changes

List every visible state the change adds or alters, including transient,
pending and error states. Capture each in the real app in both themes, as
described in `CONTRIBUTING.md`, holding the mock agent to freeze transient
states, next to the closest existing equivalent elsewhere in the app. A
reviewer who is not the author compares them and looks for any
inconsistency, not only the property that was asked about. Checking
legibility and glyphs alone is not a UI review.
