Streaming shell commands keep their structured view

While Claude writes a Bash command, the structured view can stay visible through unfinished quotes, substitutions, trailing pipes, and heredocs. A heredoc body previews as its file type while it streams. The finished command displays as before. Scripts passed to interpreters such as `python -c`, `python3 - <<EOF` or `bash -c` show their nested file contents while they are still being written.
