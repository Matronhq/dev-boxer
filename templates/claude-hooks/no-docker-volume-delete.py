#!/usr/bin/env python3
"""Claude Code PreToolUse hook: refuse commands that delete Docker volumes.

Volumes on a dev box hold databases and uploads, often for stacks other
sessions are still using, and a deleted volume can't be got back. Clean-ups
may prune images and build cache, but never volumes. This blocks:
  docker volume prune / rm / remove
  docker system prune --volumes
  docker compose down / rm with -v or --volumes (also docker-compose)
  docker rm / docker container rm with -v or --volumes

The command is split into words the way a shell would (quotes, backslash
line continuations, ; && || |), so text that is only an argument, such as
a commit message, does not count, while Docker's global options, quoted
words and `bash -c` / `sh -c` strings are still looked through.
"""
import json
import os
import re
import shlex
import sys

# Docker and Compose global options that take a value as the next word.
DOCKER_VALUE_OPTS = {"-c", "--context", "-H", "--host", "--config", "-l", "--log-level",
                     "--tlscacert", "--tlscert", "--tlskey"}
COMPOSE_VALUE_OPTS = {"-f", "--file", "-p", "--project-name", "--env-file", "--profile",
                      "--project-directory", "--ansi", "--progress", "--parallel"}
# Words that run the rest of the line as a command.
WRAPPERS = {"sudo", "env", "nohup", "time", "nice", "ionice", "timeout", "exec", "command", "xargs"}
SHELLS = {"bash", "sh", "zsh", "dash"}
# A quoted heredoc fed to one of these is text (a message or a file), not commands.
TEXT_CONSUMERS = {"git", "gh", "cat", "tee"}


def removes_volumes(flags):
    return any(f == "--volumes" or f == "--volumes=true"
               or (f.startswith("-") and not f.startswith("--") and "v" in f[1:])
               for f in flags)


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
        return bool(rest) and rest[0] == "prune" and "--volumes" in rest
    if sub == "container" and rest and rest[0] == "rm":
        return removes_volumes(rest[1:])
    if sub == "rm":
        return removes_volumes(rest)
    if sub == "compose":
        return compose_deletes(rest)
    return False


def command_deletes(words, depth=0):
    while words and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0]):
        words = words[1:]
    while words and os.path.basename(words[0]) in WRAPPERS:
        words = words[1:]
        while words and (words[0].startswith("-") or re.match(r"^[A-Za-z_]\w*=", words[0])
                         or re.match(r"^\d+[smhd]?$", words[0])):
            words = words[1:]
    if not words:
        return False
    name = os.path.basename(words[0])
    if name in SHELLS and "-c" in words and depth < 3:
        i = words.index("-c")
        return i + 1 < len(words) and text_deletes(words[i + 1], depth + 1)
    if name == "docker":
        return docker_deletes(words[1:])
    if name == "docker-compose":
        return compose_deletes(words[1:])
    return False


def split_commands(text):
    lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|()")
    lexer.whitespace_split = True
    lexer.commenters = ""
    commands, current = [], []
    for tok in lexer:
        if tok and set(tok) <= set(";&|()"):
            commands.append(current)
            current = []
        else:
            current.append(tok)
    commands.append(current)
    return commands


def drop_text_heredocs(text):
    """Remove the bodies of quoted heredocs that feed text to git, gh, cat or tee.

    Only the body lines go; the line that opens the heredoc is kept, so a
    command chained after it is still checked.
    """
    lines = text.split("\n")
    out, i = [], 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        m = re.search(r"<<-?\s*(['\"])(\w+)\1", line)
        if m:
            first = line.split()[0] if line.split() else ""
            end = next((j for j in range(i + 1, len(lines)) if lines[j].strip() == m.group(2)), None)
            if end is not None and os.path.basename(first) in TEXT_CONSUMERS:
                i = end
        i += 1
    return "\n".join(out)


def text_deletes(text, depth=0):
    text = re.sub(r"\\\n", " ", text)
    text = drop_text_heredocs(text)
    for line in text.split("\n"):
        try:
            commands = split_commands(line)
        except ValueError:
            commands = [c.split() for c in re.split(r"&&|\|\||[;|]", line)]
        if any(command_deletes(c, depth) for c in commands):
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
                    "pruned. If a volume really has to go, ask the box's owner."
                ),
            }
        }))


main()
