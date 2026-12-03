"""Antigravity Desktop sidecar bridge for Doom Emacs forge-cp.

Watches ~/.cache/forge-cp/agy-queue/*.req.json, calls the running Antigravity
language server's Connect HTTP+JSON endpoint:
    POST http://$ANTIGRAVITY_LS_ADDRESS/product.v1.ConversationService/CreateConversation
and writes matching *.result.json responses plus conversationId -> worktreePath
mappings for forge-cp-agy-hook.py.
"""

import json
import os
import re
import signal
import sys
import tempfile
import time
import urllib.error
import urllib.request

CACHE_ROOT = os.path.join(os.path.expanduser("~"), ".cache", "forge-cp")
QUEUE_DIR = os.path.join(CACHE_ROOT, "agy-queue")
STATE_DIR = os.path.join(CACHE_ROOT, "agy")
WORKTREE_MAP_PATH = os.path.join(CACHE_ROOT, "agy-worktrees.json")
HEARTBEAT_PATH = os.path.join(QUEUE_DIR, "_bridge_status.json")

POLL_INTERVAL_SECONDS = 0.25
HEARTBEAT_INTERVAL_SECONDS = 15.0
WORKTREE_MAP_TTL_SECONDS = 14 * 86400
RESULT_CLEANUP_TTL_SECONDS = 300.0

_running = True


def _handle_signal(_signum, _frame):
    global _running
    _running = False


def normalize_to_wsl_path(raw: str) -> str:
    if not raw or not isinstance(raw, str):
        return ""
    p = raw.strip()
    m = re.match(
        r"^(?:\\\\|//)(?:wsl\.localhost|wsl\$)[\\/][^\\/]+([\\/].*)?$",
        p,
        re.IGNORECASE,
    )
    if m:
        rest = (m.group(1) or "/").replace("\\", "/")
        return rest.rstrip("/") or "/"
    m = re.match(r"^([A-Za-z]):[\\/](.*)$", p)
    if m:
        drive = m.group(1).lower()
        rest = m.group(2).replace("\\", "/").rstrip("/")
        return f"/mnt/{drive}/{rest}" if rest else f"/mnt/{drive}"
    return p.replace("\\", "/").rstrip("/") or "/"


def atomic_write_json(path: str, data: dict) -> None:
    parent = os.path.dirname(path)
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".tmp-", suffix=".json", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            json.dump(data, f, ensure_ascii=False)
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def record_worktree_mapping(conv_id: str, worktree_path: str, req: dict) -> None:
    norm_wt = normalize_to_wsl_path(worktree_path)
    if not conv_id or not norm_wt:
        return
    now = time.time()
    mapping = {}
    try:
        if os.path.exists(WORKTREE_MAP_PATH):
            with open(WORKTREE_MAP_PATH, "r", encoding="utf-8") as f:
                loaded = json.load(f)
                if isinstance(loaded, dict):
                    mapping = loaded
    except Exception:
        mapping = {}

    # Prune expired entries so the file stays compact.
    pruned = {}
    for cid, entry in mapping.items():
        if isinstance(entry, dict):
            ts = entry.get("createdAt", 0)
            if isinstance(ts, (int, float)) and (now - ts) <= WORKTREE_MAP_TTL_SECONDS:
                pruned[cid] = entry
    pruned[conv_id] = {
        "worktreePath": norm_wt,
        "repo": req.get("repo") or "",
        "issueId": req.get("issueId") or "",
        "createdAt": now,
    }
    atomic_write_json(WORKTREE_MAP_PATH, pruned)

    # Seed an initial running status file so forge-cp shows [agy:run] right away.
    safe_id = re.sub(r"[^A-Za-z0-9_.-]+", "_", str(conv_id))[:80] or "unknown"
    status_path = os.path.join(STATE_DIR, f"{safe_id}.json")
    atomic_write_json(
        status_path,
        {
            "conversationId": conv_id,
            "workspaces": [norm_wt],
            "status": "running",
            "terminationReason": "",
            "updatedAt": now,
        },
    )


def create_conversation(req: dict) -> dict:
    ls_addr = os.environ.get("ANTIGRAVITY_LS_ADDRESS", "").strip()
    csrf_token = os.environ.get("ANTIGRAVITY_CSRF_TOKEN", "").strip()
    if not ls_addr or not csrf_token:
        raise RuntimeError(
            "ANTIGRAVITY_LS_ADDRESS or ANTIGRAVITY_CSRF_TOKEN not set in sidecar env"
        )

    prompt_text = req.get("prompt")
    if not isinstance(prompt_text, str) or not prompt_text.strip():
        raise ValueError("Missing or empty 'prompt' in request")

    body: dict = {
        "prompt": [{"text": prompt_text}],
    }
    project_id = req.get("projectId")
    if isinstance(project_id, str) and project_id.strip():
        body["projectId"] = project_id.strip()
    title = req.get("title")
    if isinstance(title, str) and title.strip():
        body["title"] = title.strip()
    model = req.get("model")
    if isinstance(model, str) and model.strip():
        body["model"] = model.strip()
    tags = req.get("tags")
    if isinstance(tags, list):
        clean_tags = [str(t) for t in tags if isinstance(t, str) and t.strip()]
        if clean_tags:
            body["tags"] = clean_tags

    url = f"http://{ls_addr}/product.v1.ConversationService/CreateConversation"
    payload = json.dumps(body, ensure_ascii=False).encode("utf-8")
    http_req = urllib.request.Request(
        url,
        data=payload,
        headers={
            "Content-Type": "application/json",
            "Connect-Protocol-Version": "1",
            "x-antigravity-csrf-token": csrf_token,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(http_req, timeout=30) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return json.loads(raw) if raw.strip() else {}
    except urllib.error.HTTPError as e:
        err_body = ""
        try:
            err_body = e.read().decode("utf-8", errors="replace").strip()
        except Exception:
            pass
        raise RuntimeError(f"HTTP {e.code} from CreateConversation: {err_body or e.reason}")


def process_request_file(req_path: str) -> None:
    base = os.path.basename(req_path)
    req_id = base[:-len(".req.json")]
    proc_path = os.path.join(QUEUE_DIR, f"{req_id}.processing.json")
    result_path = os.path.join(QUEUE_DIR, f"{req_id}.result.json")

    try:
        os.replace(req_path, proc_path)
    except OSError:
        return

    try:
        with open(proc_path, "r", encoding="utf-8") as f:
            req = json.load(f)
        if not isinstance(req, dict):
            raise ValueError("Request payload must be a JSON object")

        resp = create_conversation(req)
        conv = resp.get("conversation") if isinstance(resp, dict) else None
        conv_id = conv.get("id") if isinstance(conv, dict) else ""

        wt_path = req.get("worktreePath")
        if conv_id and isinstance(wt_path, str) and wt_path.strip():
            try:
                record_worktree_mapping(conv_id, wt_path, req)
            except Exception as map_err:
                sys.stderr.write(
                    f"[forge-cp-bridge] warning: failed to record worktree map: {map_err}\n"
                )
                sys.stderr.flush()

        atomic_write_json(
            result_path,
            {
                "ok": True,
                "requestId": req_id,
                "conversationId": conv_id,
                "projectId": req.get("projectId") or "",
                "model": req.get("model") or "",
                "title": req.get("title") or "",
                "completedAt": time.time(),
            },
        )
        sys.stdout.write(
            f"[forge-cp-bridge] created conversation {conv_id} for {req.get('issueId') or req_id}\n"
        )
        sys.stdout.flush()
    except Exception as err:
        sys.stderr.write(f"[forge-cp-bridge] error handling {req_id}: {err}\n")
        sys.stderr.flush()
        try:
            atomic_write_json(
                result_path,
                {
                    "ok": False,
                    "requestId": req_id,
                    "error": str(err),
                    "completedAt": time.time(),
                },
            )
        except Exception:
            pass
    finally:
        try:
            os.unlink(proc_path)
        except OSError:
            pass


def write_heartbeat() -> None:
    try:
        atomic_write_json(
            HEARTBEAT_PATH,
            {
                "pid": os.getpid(),
                "lsAddressConfigured": bool(os.environ.get("ANTIGRAVITY_LS_ADDRESS")),
                "updatedAt": time.time(),
            },
        )
    except Exception:
        pass


def cleanup_old_results() -> None:
    now = time.time()
    try:
        for name in os.listdir(QUEUE_DIR):
            if not name.endswith(".result.json"):
                continue
            full = os.path.join(QUEUE_DIR, name)
            try:
                if (now - os.path.getmtime(full)) > RESULT_CLEANUP_TTL_SECONDS:
                    os.unlink(full)
            except OSError:
                pass
    except OSError:
        pass


def main() -> None:
    signal.signal(signal.SIGINT, _handle_signal)
    signal.signal(signal.SIGTERM, _handle_signal)

    os.makedirs(QUEUE_DIR, exist_ok=True)
    os.makedirs(STATE_DIR, exist_ok=True)

    sys.stdout.write(
        f"[forge-cp-bridge] started (pid={os.getpid()}, queue={QUEUE_DIR})\n"
    )
    sys.stdout.flush()

    last_heartbeat = 0.0
    last_cleanup = 0.0

    while _running:
        now = time.time()
        if (now - last_heartbeat) >= HEARTBEAT_INTERVAL_SECONDS:
            write_heartbeat()
            last_heartbeat = now
        if (now - last_cleanup) >= 60.0:
            cleanup_old_results()
            last_cleanup = now

        try:
            entries = sorted(
                name for name in os.listdir(QUEUE_DIR) if name.endswith(".req.json")
            )
        except OSError:
            entries = []

        for name in entries:
            if not _running:
                break
            process_request_file(os.path.join(QUEUE_DIR, name))

        time.sleep(POLL_INTERVAL_SECONDS)

    sys.stdout.write("[forge-cp-bridge] shutting down\n")
    sys.stdout.flush()


if __name__ == "__main__":
    main()
