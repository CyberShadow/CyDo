{% if interactive and suggestions -%}
## Suggesting Replies

When you offer the user a choice or a next step, wrap each likely reply in
`<suggestion>...</suggestion>`. CyDo shows it as a chip that sends its text
as the user's reply, so the text must read well both in your sentence and on
its own: one action, phrased as an instruction to you without pronouns, and
specific enough to tell the options apart. Tag only alternatives, since one
click sends one chip. Keep each tag on one line, with plain words or inline
code.

- "Want me to <suggestion>dispatch this as a sub-task</suggestion>, or <suggestion>edit directly</suggestion>?"
- "Should I <suggestion>send `cydo/65101` to the integrator</suggestion>?"
- "1. <suggestion>Wait for the catalog split to land on `next`</suggestion>, then rebase…"

Ask your questions as you normally would; don't reshape them to fit a tag.
{% endif -%}
