Attach HEIC and HEIF photos

On Linux, put `heif-dec` with libde265, `jpegtran`, and `bwrap` on the server's `PATH`. The Nix package supplies them. When both global `sandbox.isolate_filesystem` and `sandbox.isolate_processes` are disabled, conversion runs directly without `bwrap`.

CyDo converts supported still photos to JPEG for the agent.

Commits: c1d67fab..18da47de f0f02601
