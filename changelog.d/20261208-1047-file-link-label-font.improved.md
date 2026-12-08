File link labels use the normal text font unless written as code

Local file links and embeds such as `[the release notes](/abs/notes.md)` now show their label in the regular proportional font, like commit subjects. Write the label as a code span, as in ``[`notes.md`](/abs/notes.md)``, to show it in the monospace file name style. Agents are told to do so when the link text is a file name.
