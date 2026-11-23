import json
import os
import re
from pathlib import Path
import sys
import time

def component(exe, args, comm):
    name = Path(exe).name
    if name in ("chrome", ".chrome-wrapped", "chromium", "chrome-headless-shell", "headless_shell", "chrome_crashpad_handler"):
        role = re.search(r"--type[= ]([a-z-]+)", " ".join(args))
        return "chromium/" + (role[1] if role else "browser")
    if name in ("cydo", "codex", "claude", "copilot"):
        return name
    if comm in ("claude", "copilot"):
        return comm
    if any(a.endswith("/mock-api/server.mjs") for a in args[:4]):
        return "mock"
    if any(a.endswith("/copilot-proxy.mjs") for a in args[:4]):
        return "proxy"
    if "claude-code" in exe or any("claude-code" in a for a in args[:4]):
        return "claude"
    if any("copilot" in a for a in args[:4]):
        return "copilot"
    if name == "node" and len(args) > 1 and re.search(r"/(?:harness|backend)/.*\.mjs$", args[1]):
        return "harness/runner"
    if "playwright" in " ".join(args[:4]):
        if any(a.endswith("/process.js") for a in args[:4]):
            return "playwright/worker"
        if "test" in args:
            return "playwright/runner"
    return "other"

seen = set()
with open(sys.argv[1], "w", buffering=1) as output:
    start = time.monotonic()
    deadline = start
    while True:
        groups = {}
        denied = []
        processes = {}
        for pid in Path("/proc").iterdir():
            if not pid.name.isdecimal() or int(pid.name) == os.getpid():
                continue
            try:
                args = (pid / "cmdline").read_bytes().decode(errors="replace").rstrip("\0").split("\0")
                if args == [""]:
                    continue
                exe = os.readlink(pid / "exe")
                status = dict(line.split(":", 1) for line in (pid / "status").read_text().splitlines())
                rollup = (pid / "smaps_rollup").read_text()
            except (FileNotFoundError, ProcessLookupError):
                continue
            except PermissionError:
                denied.append([pid.name])
                continue
            except OSError as error:
                if error.errno == 22:
                    continue
                raise
            kind = component(exe, args, status["Name"].strip())
            key = (kind, exe, status["Name"].strip())
            if kind in ("playwright/runner", "playwright/worker"):
                key += (tuple(arg for arg in args if arg.startswith("--max-semi-space-size=")),)
            if kind == "cydo":
                try:
                    environ = (pid / "environ").read_bytes().split(b"\0")
                    key += (any(entry.startswith(b"NODE_OPTIONS=") for entry in environ),)
                except (FileNotFoundError, ProcessLookupError):
                    continue
            if key not in seen:
                print(json.dumps({"process": key}), file=output)
                seen.add(key)
            pss = next(int(line.split()[1]) for line in rollup.splitlines() if line.startswith("Pss:"))
            swap = int(status.get("VmSwap", "0").split()[0])
            processes[pid.name] = [kind, pss, swap]
            group = groups.setdefault(kind, [0, 0, 0])
            group[0] += pss
            group[1] += swap
            group[2] += 1
        fs = os.statvfs("/tmp")
        print(json.dumps({"t": round(time.monotonic() - start, 3), "groups": groups,
                          "tmpfs": (fs.f_blocks - fs.f_bfree) * fs.f_frsize // 1024,
                          "denied": denied, "processes": processes}), file=output)
        deadline = max(deadline + 0.25, time.monotonic())
        time.sleep(max(0, deadline - time.monotonic()))
