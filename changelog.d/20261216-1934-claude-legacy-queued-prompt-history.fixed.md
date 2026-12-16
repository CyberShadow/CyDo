Claude sessions recorded by older CLI versions load again when a prompt was queued mid-reply

Claude Code CLIs before about 2.1.255 could write a queued or steered prompt between the parts of one reply. CyDo rejected these sessions with "Claude API message records must be contiguous among boundaries" and stopped tracking them on resume. These sessions now load and resume. In older sessions, a queued prompt appears above the reply that was open when it was recorded.
