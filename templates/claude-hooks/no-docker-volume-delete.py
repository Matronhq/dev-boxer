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
backslashes (inside single quotes too, since a quoted script may run in an
inner shell), redirections and substitution brackets are dropped. The text
is cut into commands at ; & | and new lines in two ways, and a delete found
by either is refused: once with every separator counting (as a quoted
`bash -c` script would run), once with quoted or escaped separators kept
inside their word (a file named ';'). Then, if the text mentions docker:
  - any command with the words `volume prune|rm|remove` is refused;
  - any command with `system prune` and a --volumes flag is refused;
  - any command where `docker`, `docker-compose` or `compose` comes before
    `rm` or `down`, which is followed by a -v / --volumes flag, is refused.
So option values, wrappers, shell keywords, `bash -lc "..."` and `$(...)`
don't hide a delete. The price is that plain text naming such a command (a
commit message, a grep pattern) is refused too; the deny message says how
to pass such text from a file instead.

There are no exemptions, heredoc bodies included: telling a heredoc that
is only text from one that runs needs the shell's full grammar, and every
partial version left a gap. Commit messages and PR bodies that name such a
command go in a file (git commit -F file, gh pr create --body-file file).

This guards against mistakes, not against someone set on getting round it:
it reads the command text, not scripts the command runs, and can't see
through variables (D=docker; $D ...).
"""
import json
import os
import re
import sys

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


SIMPLE_ESCAPES = {"a": "\a", "b": "\b", "e": "\x1b", "E": "\x1b", "f": "\f", "n": "\n",
                  "r": "\r", "t": "\t", "v": "\v", "\\": "\\", "'": "'", '"': '"', "?": "?"}


def decode_ansi_c(body):
    r"""Decode the inside of a $'...' word with Bash's rules: \nnn is one to
    three octal digits, \xHH one or two hex digits, \uHHHH one to four,
    \UHHHHHHHH one to eight, \cX a control character, and the word ends at
    the first NUL. Unknown escapes stay as they are."""
    out, i = [], 0
    while i < len(body):
        c = body[i]
        if c != "\\" or i + 1 >= len(body):
            out.append(c)
            i += 1
            continue
        n = body[i + 1]
        if n in SIMPLE_ESCAPES:
            out.append(SIMPLE_ESCAPES[n])
            i += 2
        elif n in "01234567":
            digits = re.match(r"[0-7]{1,3}", body[i + 1:]).group()
            out.append(chr(int(digits, 8) & 0xFF))
            i += 1 + len(digits)
        elif n in "xuU":
            most = {"x": 2, "u": 4, "U": 8}[n]
            m = re.match(r"[0-9A-Fa-f]{1,%d}" % most, body[i + 2:])
            if m:
                out.append(chr(min(int(m.group(), 16), 0x10FFFF)))
                i += 2 + len(m.group())
            else:
                out.append("\\" + n)
                i += 2
        elif n == "c" and i + 2 < len(body):
            x = body[i + 2]
            out.append("\x7f" if x == "?" else chr(ord(x) & 0x1F))
            i += 3
        else:
            out.append("\\" + n)
            i += 2
    return "".join(out).split("\0", 1)[0]


def expand_ansi_c(text):
    r"""Read $'...' words as Bash does ($'vol\x75me' is volume) and drop the
    $ before a $"..." word. Inside double quotes $' is literal, so callers
    check the text both with and without this expansion."""
    def decode(m):
        return "'" + decode_ansi_c(m.group(1)).replace("'", "") + "'"
    text = re.sub(r"\$'((?:[^'\\]|\\.)*)'", decode, text)
    return re.sub(r"\$(?=\")", "", text)


def split_everywhere(text):
    """Reading 1: every separator counts, quoted or not, as it would once a
    quoted `bash -c` script runs. Quotes and backslashes are dropped."""
    return re.sub(r"[\"'\\]", "", text)


def join_quoted(text):
    """Reading 2: separators inside quotes or after a backslash are part of a
    word (a file named ';'), so they don't cut the command in two. Quotes and
    backslashes are dropped everywhere, single quotes included, because a
    quoted script may be read again by an inner shell."""
    out, quote, i = [], None, 0
    while i < len(text):
        c = text[i]
        if c == "\\" and quote == "'":
            # Literal inside single quotes for this shell: drop it, but it
            # escapes nothing, so the next quote still closes the word.
            i += 1
            continue
        if c == "\\":
            nxt = text[i + 1] if i + 1 < len(text) else ""
            out.append(" " if nxt in ";&|\n" else nxt)
            i += 2
            continue
        if quote and c == quote:
            quote = None
        elif not quote and c in "'\"":
            quote = c
        elif c in "'\"":
            pass
        elif quote and c in ";&|\n":
            out.append(" ")
        else:
            out.append(c)
        i += 1
    return "".join(out)


def reading_deletes(text):
    text = re.sub(r"\d*[<>]+&?|\$\(|[()`{}]", " ", text)
    commands = [c.split() for c in re.split(r"[;&|\n]", text)]
    if not any(os.path.basename(w) in DOCKER_WORDS for c in commands for w in c):
        return False
    return any(command_deletes(c) for c in commands)


def text_deletes(text):
    # The shell removes a backslash-newline entirely, joining the two lines.
    text = re.sub(r"\\\n", "", text)
    # $'...' is expanded only outside double quotes, so check both versions.
    return readings_delete(text) or readings_delete(expand_ansi_c(text))


def readings_delete(text):
    # Refuse if any reading finds a delete: failing closed is the point.
    # The quote-aware reading runs over the whole text and again line by
    # line, so a stray quote (an apostrophe in a heredoc message) can't flip
    # the quote state of the lines after it.
    return (reading_deletes(split_everywhere(text))
            or reading_deletes(join_quoted(text))
            or any(reading_deletes(join_quoted(line)) for line in text.split("\n")))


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
                    "to a file with the Write tool and pass the file instead (git commit -F, "
                    "gh --body-file); heredocs are checked like any other text."
                ),
            }
        }))


main()
