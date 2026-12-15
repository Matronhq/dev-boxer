#!/usr/bin/env python3
"""Claude Code PreToolUse hook: refuse commands that delete Docker volumes.

Volumes on a dev box hold databases and uploads, often for stacks other
sessions are still using, and a deleted volume can't be got back. Clean-ups
may prune images and build cache, but never volumes. This blocks:
  docker volume prune / rm / remove
  docker system prune --volumes
  docker compose down / rm with -v or --volumes (also docker-compose)
  docker rm / docker container rm with -v or --volumes

It fails closed and does not try to parse shell or Docker options. Quotes,
backslashes, redirections and substitution brackets are dropped, the text
is cut into commands only at ; & | and new lines, and then, if the command
text mentions docker at all:
  - any command with the words `volume prune|rm|remove` is refused;
  - any command with `system prune` and a --volumes flag is refused;
  - any command where `docker`, `docker-compose` or `compose` comes before
    `rm` or `down`, which is followed by a -v / --volumes flag, is refused.
So option values, wrappers, shell keywords, `bash -lc "..."` and `$(...)`
don't hide a delete. The price is that plain text naming such a command (a
commit message, a grep pattern) is refused too; the deny message says how
to pass such text from a file instead.

The one exemption: the body of a quoted heredoc (<<'EOF') read by git or gh,
the usual way to pass a commit message or PR body, when the opening line
has no pipe.

This guards against mistakes, not against someone set on getting round it:
it reads the command text, not scripts the command runs, and can't see
through variables (D=docker; $D ...).
"""
import json
import os
import re
import sys

# Commands that read a heredoc as text (a commit message or PR body), never as commands.
TEXT_READERS = {"git", "gh"}
DOCKER_WORDS = {"docker", "docker-compose"}


def is_volumes_flag(f):
    if f == "--volumes" or (f.startswith("--volumes=") and f.split("=", 1)[1].lower() != "false"):
        return True
    return f.startswith("-") and not f.startswith("--") and "v" in f[1:]


def command_deletes(words):
    names = [os.path.basename(w) for w in words]
    for i in range(len(words) - 1):
        if words[i] == "volume" and words[i + 1] in ("prune", "rm", "remove"):
            return True
        if words[i] == "system" and words[i + 1] == "prune" and any(
                w.startswith("--volumes") and is_volumes_flag(w) for w in words[i + 2:]):
            return True
    docker_seen = False
    for i, name in enumerate(names):
        if name in DOCKER_WORDS or name == "compose":
            docker_seen = True
        elif docker_seen and words[i] in ("rm", "down") and any(is_volumes_flag(w) for w in words[i + 1:]):
            return True
    return False


def drop_text_heredocs(text):
    """Drop the body of a quoted heredoc that git or gh reads as a message."""
    lines = text.split("\n")
    out, i = [], 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        m = re.search(r"<<-?\s*(['\"])(\w+)\1", line)
        # Only a real heredoc operator counts, not "<<'EOF'" quoted as an
        # argument: the quotes before it must be balanced ("$( opens a
        # substitution, where a heredoc is real).
        before = line[:m.start()].replace('"$(', " ") if m else ""
        if m and "|" not in line and before.count('"') % 2 == 0 and before.count("'") % 2 == 0:
            # The command the heredoc belongs to: the part of the line after
            # the last ; or & before the <<.
            segment = re.split(r"[;&]", line[:m.start()])[-1].split()
            reader = os.path.basename(segment[0]) if segment else ""
            end = next((j for j in range(i + 1, len(lines)) if lines[j].strip() == m.group(2)), None)
            if end is not None and reader in TEXT_READERS:
                i = end
        i += 1
    return "\n".join(out)


def unquote(text):
    """Drop quotes and backslashes the way the shell would, and blank out
    separators inside quotes so they don't cut a command in two."""
    out, quote, i = [], None, 0
    while i < len(text):
        c = text[i]
        if c == "\\" and quote != "'":
            if i + 1 < len(text):
                out.append(text[i + 1])
            i += 2
            continue
        if quote and c == quote:
            quote = None
        elif not quote and c in "'\"":
            quote = c
        elif quote and c in ";&|\n":
            out.append(" ")
        else:
            out.append(c)
        i += 1
    return "".join(out)


def text_deletes(text):
    # The shell removes a backslash-newline entirely, joining the two lines.
    text = re.sub(r"\\\n", "", text)
    text = drop_text_heredocs(text)
    text = unquote(text)
    text = re.sub(r"\d*[<>]+&?|\$\(|[()`{}]", " ", text)
    commands = [c.split() for c in re.split(r"[;&|\n]", text)]
    if not any(os.path.basename(w) in DOCKER_WORDS for c in commands for w in c):
        return False
    return any(command_deletes(c) for c in commands)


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
