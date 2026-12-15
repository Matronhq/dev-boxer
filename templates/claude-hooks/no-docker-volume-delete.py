#!/usr/bin/env python3
"""Claude Code PreToolUse hook: refuse commands that delete Docker volumes.

Volumes on a dev box hold databases and uploads, often for stacks other
sessions are still using, and a deleted volume can't be got back. Clean-ups
may prune images and build cache, but never volumes. This blocks:
  docker volume prune / rm / remove
  docker system prune --volumes
  docker compose down / rm with -v or --volumes (also docker-compose)
  docker rm / docker container rm with -v or --volumes

It fails closed. Quotes and backslashes are dropped and the text is split
only at command separators (; & | ( ) ` $( and new lines), then every
`docker` or `docker-compose` word is checked, wherever it sits in a command.
So wrappers (sudo -u x, timeout -s KILL 5), shell keywords, redirections,
`bash -lc "..."` and `$(...)` don't hide a delete. The price is that plain
text naming such a command (a commit message, a grep pattern) is refused
too; the deny message says how to pass such text from a file instead.

The one exemption: the body of a quoted heredoc (<<'EOF') read by git or gh,
the usual way to pass a commit message or PR body, when nothing else on the
opening line takes input from a pipe.

This guards against mistakes, not against someone set on getting round it:
it reads the command text, not scripts the command runs, and can't see
through variables (D=docker; $D ...).
"""
import json
import os
import re
import sys

DOCKER_VALUE_OPTS = {"-c", "--context", "-H", "--host", "--config", "-l", "--log-level",
                     "--tlscacert", "--tlscert", "--tlskey"}
COMPOSE_VALUE_OPTS = {"-f", "--file", "-p", "--project-name", "--env-file", "--profile",
                      "--project-directory", "--ansi", "--progress", "--parallel"}
# Commands that read a heredoc as text (a commit message or PR body), never as commands.
TEXT_READERS = {"git", "gh"}


def removes_volumes(flags):
    for f in flags:
        if f == "--volumes" or (f.startswith("--volumes=") and f.split("=", 1)[1].lower() != "false"):
            return True
        if f.startswith("-") and not f.startswith("--") and "v" in f[1:]:
            return True
    return False


def skip_options(words, value_opts):
    i = 0
    while i < len(words) and words[i].startswith("-"):
        i += 2 if words[i] in value_opts else 1
    return words[i:]


def compose_deletes(words):
    words = skip_options(words, COMPOSE_VALUE_OPTS)
    return bool(words) and words[0] in ("down", "rm") and removes_volumes(words[1:])


def docker_deletes(words):
    words = skip_options(words, DOCKER_VALUE_OPTS)
    if not words:
        return False
    sub, rest = words[0], words[1:]
    if sub == "volume":
        return bool(rest) and rest[0] in ("prune", "rm", "remove")
    if sub == "system":
        return bool(rest) and rest[0] == "prune" and removes_volumes(
            [f for f in rest[1:] if f.startswith("--")])
    if sub == "container" and rest and rest[0] == "rm":
        return removes_volumes(rest[1:])
    if sub == "rm":
        return removes_volumes(rest)
    if sub == "compose":
        return compose_deletes(rest)
    return False


def drop_text_heredocs(text):
    """Drop the body of a quoted heredoc that git or gh reads as a message."""
    lines = text.split("\n")
    out, i = [], 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        m = re.search(r"<<-?\s*(['\"])(\w+)\1", line)
        if m and "|" not in line:
            # The command the heredoc belongs to: the part of the line after
            # the last ; or & before the <<.
            segment = re.split(r"[;&]", line[:m.start()])[-1].split()
            reader = os.path.basename(segment[0]) if segment else ""
            end = next((j for j in range(i + 1, len(lines)) if lines[j].strip() == m.group(2)), None)
            if end is not None and reader in TEXT_READERS:
                i = end
        i += 1
    return "\n".join(out)


def text_deletes(text):
    text = re.sub(r"\\\n", " ", text)
    text = drop_text_heredocs(text)
    text = re.sub(r"[\"'\\]", "", text)
    text = re.sub(r"\d*[<>]+&?", " ", text)
    for segment in re.split(r"\$\(|[;&|()`\n{}]", text):
        words = segment.split()
        for i, w in enumerate(words):
            name = os.path.basename(w)
            if name == "docker" and docker_deletes(words[i + 1:]):
                return True
            if name == "docker-compose" and compose_deletes(words[i + 1:]):
                return True
    return False


def main():
    try:
        cmd = json.load(sys.stdin).get("tool_input", {}).get("command", "") or ""
    except Exception:
        return
    if text_deletes(cmd):
        print(json.dumps({
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": (
                    "Blocked: clean-ups on this box never prune or delete Docker volumes. "
                    "They hold databases and uploads, sometimes other sessions'. Remove only "
                    "your own named containers and networks; images and build cache may be "
                    "pruned. If a volume really has to go, ask the box's owner. If the command "
                    "only mentions this as text (a commit message, a search), write the text "
                    "to a file with the Write tool and pass the file instead."
                ),
            }
        }))


main()
