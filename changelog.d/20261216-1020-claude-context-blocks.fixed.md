Read block-array rendered context in Claude Code 2.1.34x transcripts

Claude Code 2.1.34x can write `rendered[].content` on transcript context attachments as an array of `{type: "text", text}` blocks instead of a plain string, which previously triggered `Claude context parse error` diagnostics. CyDo now decodes both string and text-block array forms into ordered `model_text` entries while continuing to reject malformed blocks.
