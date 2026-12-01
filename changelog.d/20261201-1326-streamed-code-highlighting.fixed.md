Keep syntax colors as tool input streams

When a tool appends to highlighted input, unchanged leading lines and the already highlighted part of a growing line keep their colors while CyDo highlights the latest text. Bash command colors carry over when the structured preview appears. Embedded code in a Bash command keeps its colors as the command grows, including a completed heredoc when more shell commands follow it. Plain code is dimmed while highlighting is pending and returns to its normal color if highlighting produces no colors.
