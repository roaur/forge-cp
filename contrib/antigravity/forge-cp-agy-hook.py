"""Antigravity Desktop lifecycle hook for Doom Emacs forge-cp.

Reads PreInvocation / Stop JSON payloads from stdin, writes per-conversation
status JSON under ~/.cache/forge-cp/agy/<conversationId>.json, and returns
immediately so agent turns are never slowed down or blocked.
"""

import json
import os
import re
import sys
import tempfile
import time


def normalize_to_wsl_path(raw: str) -> str:
    if not raw or not isinstance(raw, str):
        return ""
    p = raw.strip()
    # WSL UNC path: \\wsl.localhost\<distro>\... or \\wsl$\<distro>\...
    m = re.match(r"^(?:\\\\|//)(?:wsl\.localhost|wsl\$)[\\/][^\\/]+([\\/].*)?$", p, re.IGNORECASE)
    if m:
        rest = (m.group(1) or "/").replace("\\", "/")
        return rest.rstrip("/") or "/"
    # Windows drive path: C:\Users\... or C:/Users/...
    m = re.match(r"^([A-Za-z]):[\\/](.*)$", p)
    if m:
        drive = m.group(1).lower()
        rest = m.group(2).replace("\\", "/").rstrip("/")
        return f"/mnt/{drive}/{rest}" if rest else f"/mnt/{drive}"
    return p.replace("\\", "/").rstrip("/") or "/"


def main() -> None:
    event = ""
    try:
        raw_in = sys.stdin.read()
        payload = json.loads(raw_in) if raw_in.strip() else {}
        event = payload.get("hookEventName") or ""
        conv_id = payload.get("conversationId") or "unknown"
        safe_id = re.sub(r"[^A-Za-z0-9_.-]+", "_", str(conv_id))[:80] or "unknown"

        raw_paths = []
        ws_paths = payload.get("workspacePaths")
        if isinstance(ws_paths, list):
            raw_paths.extend(ws_paths)
        cwd = payload.get("cwd")
        if isinstance(cwd, str) and cwd:
            raw_paths.append(cwd)

        # Merge any worktree path recorded by forge-cp-bridge for this conversation.
        cache_root = os.path.join(os.path.expanduser("~"), ".cache", "forge-cp")
        wt_map_path = os.path.join(cache_root, "agy-worktrees.json")
        try:
            if conv_id and os.path.exists(wt_map_path):
                with open(wt_map_path, "r", encoding="utf-8") as mf:
                    wt_map = json.load(mf)
                if isinstance(wt_map, dict):
                    entry = wt_map.get(conv_id)
                    if isinstance(entry, dict):
                        mapped_wt = entry.get("worktreePath")
                        if isinstance(mapped_wt, str) and mapped_wt:
                            raw_paths.insert(0, mapped_wt)
        except Exception:
            pass

        workspaces = []
        seen = set()
        for rp in raw_paths:
            norm = normalize_to_wsl_path(rp)
            if norm and norm.lower() not in seen:
                seen.add(norm.lower())
                workspaces.append(norm)

        term_reason = payload.get("terminationReason") or ""
        if event == "Stop":
            status = "error" if term_reason == "ERROR" else "waiting"
        else:
            status = "running"

        if workspaces:
            state_dir = os.path.join(os.path.expanduser("~"), ".cache", "forge-cp", "agy")
            os.makedirs(state_dir, exist_ok=True)
            target = os.path.join(state_dir, f"{safe_id}.json")
            record = {
                "conversationId": conv_id,
                "workspaces": workspaces,
                "status": status,
                "terminationReason": term_reason,
                "updatedAt": time.time(),
            }
            fd, tmp_path = tempfile.mkstemp(prefix=".agy-", suffix=".tmp", dir=state_dir)
            try:
                with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
                    json.dump(record, f)
                os.replace(tmp_path, target)
            except Exception:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
    except Exception:
        # Never fail or block an Antigravity turn.
        pass

    if event == "Stop":
        sys.stdout.write('{"decision": "stop"}\n')
    else:
        sys.stdout.write("{}\n")


if __name__ == "__main__":
    main()
