#!/usr/bin/env python3
"""Claude Code PreToolUse hook: refuse commands that delete Docker volumes.

Volumes on a dev box hold databases and uploads, often for stacks other
sessions are still using, and a deleted volume can't be got back. Clean-ups
may prune images and build cache, but never volumes. This blocks:
  docker volume prune / rm / remove
  docker system prune --volumes
  docker compose down -v / --volumes (also docker-compose)
  docker rm -v / --volumes (a container's anonymous volumes)
"""
import json
import re
import sys

try:
    cmd = json.load(sys.stdin).get("tool_input", {}).get("command", "") or ""
except Exception:
    sys.exit(0)

# A quoted heredoc (<<'EOF') is text, not commands, e.g. a commit message
# that mentions these commands. An unquoted one could still be fed to a shell.
cmd = re.sub(r"<<-?\s*(['\"])(\w+)\1.*?^\s*\2\s*$", "", cmd, flags=re.S | re.M)

# One command segment at a time, so a flag in a later command can't count.
segments = re.split(r"&&|\|\||[;|\n]", cmd)
patterns = [
    r"\bdocker\s+volume\s+(prune|rm|remove)\b",
    r"\bdocker\s+system\s+prune\b.*\s--volumes\b",
    r"\bdocker(\s+|-)compose\b.*\sdown\b.*\s(--volumes\b|-[a-zA-Z]*v[a-zA-Z]*\b)",
    r"\bdocker\s+(container\s+)?rm\b.*\s(--volumes\b|-[a-zA-Z]*v[a-zA-Z]*\b)",
]
if any(re.search(p, " " + " ".join(s.split())) for s in segments for p in patterns):
    print(json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": (
                "Blocked: clean-ups on this box never prune or delete Docker volumes. "
                "They hold databases and uploads, sometimes other sessions'. Remove only "
                "your own named containers and networks; images and build cache may be "
                "pruned. If a volume really has to go, ask the box's owner."
            ),
        }
    }))
sys.exit(0)
