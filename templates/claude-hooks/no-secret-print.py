#!/usr/bin/env python3
"""PreToolUse hook (Bash): refuse commands that would print a secret into the transcript.

Anything a command prints lands in the session transcript, so a quick look at a settings file can publish a
credential. The classic slip is a prefix pattern: grep -E "^(COMPOSE|...)" .env also matches
COMPOSER_GITHUB_TOKEN.

Blocks, unless the output provably goes somewhere other than the transcript:
  * reading a secret-bearing file (.env*, auth.json, .netrc, *.pem, id_rsa*, credentials, .secrets/...,
    secrets.json, secret.txt, or Android's local.properties, *signing*.properties, *keystore*.properties, *.jks
    and *.keystore) with a printing tool (cat, grep, sed, awk, head, tail, ...), wildcard names (.env*) included;
  * dumping the environment (bare `env` / `printenv` / `export -p` / `set`, or printenv of a secret-like name);
  * `docker compose config` and `docker inspect` without a narrowing flag (both print resolved env values), and a
    `docker inspect --format` that prints the environment or the whole object.

Allowed forms:
  * exact-key reads: grep -E '^(KEY_ONE|KEY_TWO)=' file, where every key is spelled out (a dot in it escaped, as in
    sdk\\.dir) and followed by "=", and no key looks secret (TOKEN, SECRET, PASSWORD, KEY, DSN, AUTH, CREDENTIAL,
    PRIVATE);
  * counts and names only: grep -c/-l/-q, `| cut -d= -f1`, `| wc`, `| sha256sum`/`md5sum`;
  * sourcing (`. file`, `source file`, `--env-file file`), copying, chmod, and editing in place (sed -i);
  * any reader whose stdout is redirected to a file (not to a terminal device, stderr or a file descriptor).
A command inside a subshell `( ... )` or a group `{ ...; }` is read like any other, and where the group's own
output goes (a file, a safe sink) counts for the commands inside it. Command substitutions `$( ... )` are not read.
Fails open (allows) if it cannot parse the command, so it never blocks unrelated work.
"""
import json
import posixpath
import re
import shlex
import sys

# Names may be spelled with a wildcard (`cat .env*`, `cat *.pem`), which the shell fills in only after this has looked.
SECRET_FILE = re.compile(
    r"(?:^|[\s/'\"=:])("
    r"\.env(?:\.[\w.*?-]+|[*?]+)?|[\w.*?+-]+\.env|auth\.json|\.netrc|\.pgpass|[\w.-]*credentials(?:\.json)?|"
    r"id_(?:rsa|dsa|ecdsa|ed25519)\w*|[\w.*?+-]+\.(?:pem|key|p12|pfx)|\.secrets/[\w./-]*|"
    r"[\w.-]*secrets?(?:\.(?:json|txt|ya?ml|key|env|ini|conf))?|"
    # Android: Gradle builds read signing passwords from these properties files; .jks and .keystore hold the keys.
    r"local\.properties|[\w.*?+-]*(?:signing|keystore)[\w.*?+-]*\.properties|[\w.*?+-]+\.(?:jks|keystore)"
    r")(?=$|[\s'\";|)&>])",
    re.I,
)
# Takes in local.properties, but is also an everyday search filter (`rg -g '*.properties'`), so it counts only as a file
# that is read.
ALL_PROPERTIES = re.compile(r"(?:.*/)?\*\.properties")
SAFE_FILE = re.compile(r"\.env\.(?:example|dist|sample|template)$|\.env\.test$", re.I)
READERS = {
    "cat", "tac", "less", "more", "head", "tail", "grep", "egrep", "fgrep", "rg", "ag", "sed", "awk", "gawk",
    "strings", "xxd", "od", "hexdump", "nl", "bat", "diff", "sort", "uniq", "column", "tr", "jq", "yq", "paste",
}
SECRETISH = re.compile(r"TOKEN|SECRET|PASS|KEY|DSN|AUTH|CREDENTIAL|PRIVATE|COOKIE|SESSION", re.I)
# A pipeline stage that turns what it reads into something safe to print.
SAFE_SINK_STAGE = re.compile(
    r"^(?:cut\s+(?:-d\s*['\"]?=['\"]?\s+-f\s*1|-f\s*1\s+-d\s*['\"]?=['\"]?)|wc|sha\d*sum|md5sum|b2sum)(?:\s+-[a-z]+)*\s*$"
)
NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
# An assignment before a command, as the shell takes one: `x=1`, `x+=1`, `a[0]=1`.
ASSIGNS = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?\+?=")
# Wrappers that run another command, with the options of each that take a separate argument (short and long;
# a long option written --name=value takes none).
WRAPPERS = {
    "sudo": {"-u", "-g", "-C", "-h", "-p", "-r", "-t", "-U", "-D", "-R", "-T", "--user", "--group", "--host",
             "--prompt", "--role", "--type", "--other-user", "--chdir", "--chroot", "--close-from", "--command-timeout"},
    "env": {"-u", "-C", "-S", "--unset", "--chdir", "--split-string"},
    "nice": {"-n", "--adjustment"},
    "time": {"-f", "-o", "--format", "--output"},
    "timeout": {"-s", "-k", "--signal", "--kill-after"},
    "stdbuf": {"-i", "-o", "-e", "--input", "--output", "--error"},
    # xargs -i, -e, -l and --replace, --eof, --max-lines take their argument only when it is attached (-i{}).
    "xargs": {"-a", "-d", "-E", "-I", "-L", "-n", "-P", "-s", "--arg-file", "--delimiter", "--max-args",
              "--max-procs", "--max-chars", "--process-slot-var"},
    "nohup": set(), "command": set(), "builtin": set(), "exec": set(),
}
# Options that make grep or rg print more than the matching lines. The long ones are cut to the shortest spelling
# GNU grep accepts.
GREP_UNSAFE_FLAGS = set("vzABC0123456789")  # -z makes the file one line; a bare number is that much context
RG_UNSAFE_FLAGS = set("vABC")  # its -z searches compressed files
# Short options that take a value, whose letters are not flags: `rg -gsrc` has no -c in it. -e is read on its own.
GREP_VALUE_FLAGS = set("ABCDXdfm")
RG_VALUE_FLAGS = set("ABCEGMTdfgjmrt")
# Long options whose value may be the next word, beside those the unsafe list refuses (GNU grep 3.12, ripgrep 16).
GREP_VALUE_LONG = {
    "--binary-files", "--devices", "--directories", "--exclude", "--exclude-dir", "--exclude-from", "--file",
    "--group-separator", "--include", "--label", "--max-count",
}
RG_VALUE_LONG = {
    "--color", "--colors", "--dfa-size-limit", "--encoding", "--engine", "--field-context-separator",
    "--field-match-separator", "--file", "--generate", "--glob", "--glob-not", "--hostname-bin", "--hyperlink-format",
    "--iglob", "--ignore-file", "--in", "--in0", "--max-bytes", "--max-columns", "--max-count", "--max-depth",
    "--max-filesize", "--maxdepth", "--path-separator", "--pre", "--pre-glob", "--regex-size-limit", "--replace",
    "--sort", "--sortr", "--threads", "--type", "--type-add", "--type-clear", "--type-not",
}
GREP_UNSAFE_LONG = re.compile(r"--(?:inv|a|be|con|pass|null-d|multiline-d|json)")
GREP_REGEXP_LONG = re.compile(r"--reg(?:e(?:xp?)?)?")
GREP_EXACT_KEYS = re.compile(r"\^\(?((?:[A-Za-z0-9_]|\\\.)+(?:\|(?:[A-Za-z0-9_]|\\\.)+)*)\)?=(?:\.\*)?")
DENY_FILE = (
    "Blocked: this would print the contents of {f}, which may hold secrets. "
    "Read only exact, non-secret keys, each spelled out and followed by '=' "
    "(grep -E '^(APP_ENV|COMPOSE_PROJECT_NAME)=' file), or list names with `cut -d= -f1`, "
    "or compare values by hash/length, or redirect the output to a file. "
    "A prefix pattern like ^(COMPOSE) also matches COMPOSER_GITHUB_TOKEN."
)


def deny(reason: str) -> None:
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse", "permissionDecision": "deny",
        "permissionDecisionReason": reason,
    }}))
    sys.exit(0)


def split_unquoted(text: str, seps, inside_brackets: bool = False):
    """Split text on any of seps (longest first) outside single or double quotes; an escaped character is
    never a quote or a separator. A lone & is the background operator only where a command can end: not as
    part of >&, <&, &> or |&, and not inside the brackets of a substitution, an expansion or arithmetic. The
    bracket count is only a guess at the shell's own, so the caller also reads the text with inside_brackets
    set, where an & inside brackets does end a command."""
    out, buf, q, i = [], "", None, 0
    seps = sorted(seps, key=len, reverse=True)
    prev = ""  # the last character read, if it was unquoted and unescaped
    depth = 0  # open ( and ${ brackets
    while i < len(text):
        c = text[i]
        before, prev = prev, ""
        if c == "\\" and q != "'":
            buf += text[i:i + 2]
            i += 2
            continue
        if q:
            buf += c
            if c == q:
                q = None
        elif c in "'\"":
            q = c
            buf += c
        else:
            prev = c
            sep = next((x for x in seps if text.startswith(x, i)), None)
            if sep == "|" and before == ">":
                sep = None  # >| is a redirect, not a pipe
            if sep == "&" and ((depth and not inside_brackets) or before in ("<", ">", "|")
                               or text[i + 1:i + 2] == ">"):
                sep = None
            if sep:
                out.append(buf)
                buf = ""
                i += len(sep)
                continue
            if c == "(" or (c == "{" and before == "$"):
                depth += 1
            elif c in ")}" and depth:
                depth -= 1
            buf += c
        i += 1
    out.append(buf)
    return [p.strip() for p in out]


def segments(cmd: str, inside_brackets: bool = False):
    """Commands joined by ; && || & or newlines; each keeps its pipeline."""
    return [s for s in split_unquoted(cmd, [";", "\n", "&&", "||", "&"], inside_brackets) if s]


def stages(pipeline: str):
    # `|&` pipes stderr too; the & belongs to the pipe, not to the next stage.
    return [re.sub(r"^&\s*", "", st) for st in split_unquoted(pipeline, ["|"])]


def unquoted(stage: str) -> str:
    """The stage with every quoted span blanked, so quoted text never reads as shell syntax."""
    return re.sub(r"\\.|'[^']*'|\"(?:\\.|[^\"\\])*\"", lambda m: m.group(0) if m.group(0)[0] == "\\" else "''",
                  stage, flags=re.S)


def masked(stage: str) -> str:
    """The stage with every quoted or escaped character replaced by a letter, so that what is left of the shell's
    own syntax (spaces, redirect operators) is exactly what was written unquoted. Splits into the same words as
    the stage itself."""
    out, q, i = [], None, 0
    while i < len(stage):
        c = stage[i]
        if c == "\\" and q != "'":
            out.append("QQ")
            i += 2
            continue
        if q:
            q = None if c == q else q
            out.append("Q")
        elif c in "'\"":
            q = c
            out.append("Q")
        else:
            out.append(c)
        i += 1
    return "".join(out)


def stdin_files(stage: str):
    """The files a stage opens with `<` or `<>`, with their quotes removed."""
    # masked() keeps every character's place, so a target found in it is cut from the stage at the same place.
    spans = [m.span(1) for m in re.finditer(r"<>?\s*([^\s<>|&;()]+)", masked(stage))]
    try:
        return ["".join(shlex.split(stage[start:end])) for start, end in spans]
    except ValueError:
        return []


KEYWORDS = {"if", "then", "else", "elif", "while", "until", "do", "!", "{", "coproc"}
# A loop runs its body again, and a function can be called again, after an exec in it has re-pointed stdout.
REPEATS = re.compile(r"\b(?:while|until|for|select|function)\b|\(\s*\)")


def expands(text: str, at: int) -> bool:
    """The `{` at this place opens a `${ }` expansion: a `$` stands before it that is not the second of `$$`,
    the shell's own process number, after which a brace is plain text."""
    dollars = len(text[:at]) - len(text[:at].rstrip("$"))
    lead = text[:at - dollars]
    if (len(lead) - len(lead.rstrip("\\"))) % 2:
        dollars -= 1  # the first of them is escaped, a plain character
    return dollars % 2 == 1


def pattern_end(spelt: str) -> int:
    """Where the `)` that ends a case pattern stands in this word, by its masked spelling, or -1. The `)` of a
    substitution or of any bracket opened in the same word, `x=$(date)`, is not one, nor is one inside `${ }`."""
    depth, braces, ticks, at = 0, 0, False, -1
    for i, c in enumerate(spelt):
        if c == "(" and i == 0:
            continue  # the optional bracket that opens a pattern, `(a) command`
        if c == "`":
            ticks = not ticks
        elif ticks:
            continue  # inside backticks, where a bracket belongs to the substitution
        elif c == "{" and expands(spelt, i):
            braces += 1
        elif c == "}" and braces:
            braces -= 1
        elif braces:
            continue  # inside ${ }, where a bracket is text
        elif c == "(":
            depth += 1
        elif c == ")":
            if depth:
                depth -= 1
            else:
                at = i
    return at


def opens(text: str, i: int) -> bool:
    """The `$` at text[i] opens a `$( )` or a `${ }`. After `$$`, the process number, a brace is plain text."""
    return text[i] == "$" and (text[i + 1:i + 2] == "(" or (text[i + 1:i + 2] == "{" and expands(text, i + 1)))


def skip_substitution(text: str, i: int, quoted: bool, depth: int = 0) -> int:
    """The index just past the substitution whose opening `(`, `{` or backtick is at text[i]; the end of the text
    if nothing closes it. Each `$( )` inside starts quoting afresh, as in the shell, and a `${ }` keeps the
    quoting it was written in: inside double quotes a single quote in it is a plain character."""
    if depth > MAX_DEPTH:
        deny("This command nests substitutions too deeply to be checked for printed secrets. Flatten it.")
    opener, n = text[i], len(text)
    if opener == "`":
        i += 1
        while i < n and text[i] != "`":
            i += 2 if text[i] == "\\" else 1
        return min(i + 1, n)
    closer, level, plain = {"(": ")", "{": "}"}[opener], 1, quoted and opener == "{"
    i += 1
    while i < n:
        c = text[i]
        if c == "\\":
            i += 2
            continue
        if c == "'" and not plain:
            end = text.find("'", i + 1)
            i = n if end < 0 else end + 1
            continue
        if c == '"':
            # A double-quoted string: it ends at the next quote that is not inside a substitution of its own.
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\":
                    i += 2
                elif text[i] == "`" or opens(text, i):
                    i = skip_substitution(text, i if text[i] == "`" else i + 1, True, depth + 1)
                else:
                    i += 1
            i += 1
            continue
        if c == "`" or opens(text, i):
            i = skip_substitution(text, i if c == "`" else i + 1, plain, depth + 1)
            continue
        if c == "(" and opener == "(":
            level += 1
        elif c == closer:
            level -= 1
            if not level:
                return i + 1
        i += 1
    return n


def part_redirects(stage: str) -> str:
    """The stage with a space put before each redirect written straight after a word, `cat<file`, so that the
    word and the redirect are read apart as the shell reads them. Only operators written unquoted count. Digits
    that are a whole word are the redirect's descriptor and stay with it, as does a `{name}`; a here-document
    or here-string (`<<`, `<<<`) is left as written, since what follows it is text, not a file."""
    shape, out, last = masked(stage), [], 0
    for m in re.finditer(r"&?[<>]+", shape):
        at = m.start()
        if m.group().lstrip("&").startswith("<<") or at == 0 or shape[at - 1] in " \t\r\n":
            continue
        word = re.search(r"[^ \t\r\n]*$", shape[:at]).group()
        if word.isdigit() or re.fullmatch(r"\{[A-Za-z_][A-Za-z0-9_]*\}", word):
            continue
        out.append(stage[last:at] + " ")
        last = at
    out.append(stage[last:])
    return "".join(out)


def fold_substitutions(stage: str) -> str:
    """The stage with each `$( )`, `${ }` and backtick substitution replaced by one plain word, `$__sub__`.

    What is written inside one belongs to it: its spaces, quotes and brackets say nothing about where the words
    of this stage begin and end, and read as if they did they hide the command that follows
    (`x="$(echo "(")" env`). A substitution is one inside double quotes too."""
    out, i, n, q = [], 0, len(stage), None
    while i < n:
        c = stage[i]
        if c == "\\" and q != "'":
            out.append(stage[i:i + 2])
            i += 2
            continue
        if q == "'":
            q = None if c == "'" else q
        elif c == "`" or opens(stage, i):
            i = skip_substitution(stage, i if c == "`" else i + 1, q == '"')
            out.append("$__sub__")
            continue
        elif q:
            q = None if c == q else q
        elif c in "'\"":
            q = c
        out.append(c)
        i += 1
    return "".join(out)


def words(stage: str):
    """The command words after any wrappers (sudo, env, nice ...) and VAR=value assignments."""
    stage = fold_substitutions(stage)
    # Backslashes left at the end of a stage (the end of a comment, say) escape nothing, and would stop it being read.
    stage = re.sub(r"\\+\s*$", "", stage)
    try:
        w = shlex.split(stage, comments=False)
    except ValueError:
        return None
    # Redirections are not arguments: neither the operator nor, when it stands alone (`> file`), its target. An
    # operator is one only where it was written unquoted, so each word is judged by its masked spelling.
    shape = [m for m in re.split(r"[ \t\r\n]+", masked(stage)) if m]  # the characters shlex splits on
    lined_up = len(shape) == len(w)
    # Each word as it was written, quotes and all; the masked spelling has one character for each of the stage's.
    written = [stage[m.start():m.end()] for m in re.finditer(r"[^ \t\r\n]+", masked(stage))] if lined_up else w
    if not lined_up:
        shape = ["Q"] * len(w)  # cannot line the words up: take none of them for a redirect, so none is dropped
    kept, spelt, raw, skip = [], [], [], False
    for a, m, r in zip(w, shape, written):
        if skip:
            skip = False
        elif re.fullmatch(r"(?:\d*|&|\{[A-Za-z_][A-Za-z0-9_]*\})(?:>>?|<<?<?|<>)[&|]?", m):
            skip = True
        elif not re.match(r"^(?:\d*|&|\{[A-Za-z_][A-Za-z0-9_]*\})[<>]", m):
            kept.append(a)
            spelt.append(m if lined_up else a)
            raw.append(r)
    w = kept
    # A keyword that opens or continues a compound command is followed by a command: `do env`, `then env`,
    # `! env`. So is a case pattern, `a) env` or `a)env`. Only a `)` written unquoted ends a pattern, which the
    # masked spelling tells; where the words could not be lined up with it, every `)` counts.
    while w:
        if w[0] in KEYWORDS and spelt[0] == w[0]:  # written unquoted: `'do' env` runs a command called do
            w, spelt, raw = w[1:], spelt[1:], raw[1:]
        elif pattern_end(spelt[0]) >= 0:
            cut = pattern_end(spelt[0]) + 1
            tail = spelt[0][cut:]
            if not tail:
                w, spelt, raw = w[1:], spelt[1:], raw[1:]
            else:
                # The command written straight after the pattern, read from where the pattern ends as written.
                try:
                    text = "".join(shlex.split(raw[0][cut:])) if lined_up else tail
                except ValueError:
                    text = tail
                w, spelt, raw = [text] + w[1:], [tail if lined_up else "Q"] + spelt[1:], [raw[0][cut:]] + raw[1:]
                if not lined_up:
                    break
        elif spelt[1:2] == [")"]:
            # A pattern whose own brackets are balanced, `@(a|b) )`, or the last of several, `a | b )`.
            w, spelt, raw = w[2:], spelt[2:], raw[2:]
        elif GROUP.fullmatch(w[0]) and w[1:2] and w[1] in KEYWORDS:
            # A group as the condition, `if (true) then env`: the command is what follows the keyword.
            w, spelt, raw = w[1:], spelt[1:], raw[1:]
        elif w[0] == "case" and "in" in w[1:]:
            at = w.index("in") + 1
            w, spelt, raw = w[at:], spelt[at:], raw[at:]
            while w and pattern_end(spelt[0]) < 0:
                w, spelt, raw = w[1:], spelt[1:], raw[1:]
        else:
            break
    while w:
        head = w[0].rsplit("/", 1)[-1]
        if ASSIGNS.match(w[0]):
            # The value may run on over spaces inside brackets, `x=$(( 1 + 2 ))`: it ends where they balance.
            # Only brackets written unquoted count, which the masked spelling tells.
            # Inside `${ }` a bracket is text, and the value runs on until the brace closes.
            marks = spelt[len(spelt) - len(w):]
            open_ = braces = 0
            ticks = False  # inside backticks, where a bracket belongs to the substitution
            while w:
                for k, c in enumerate(marks[0]):
                    if c == "`":
                        ticks = not ticks
                    elif ticks:
                        continue
                    elif c == "{" and expands(marks[0], k):
                        braces += 1
                    elif c == "}" and braces:
                        braces -= 1
                    elif not braces:
                        open_ += (c == "(") - (c == ")")
                w, marks = w[1:], marks[1:]
                if open_ <= 0 and not braces and not ticks:
                    break
            continue
        if head not in WRAPPERS:
            break
        takes_arg = WRAPPERS[head]
        rest, i = w[1:], 0
        while i < len(rest) and (rest[i].startswith("-") or (head == "env" and NAME.match(rest[i]))):
            i += 2 if rest[i] in takes_arg else 1
        if head == "nice" and i < len(rest) and re.fullmatch(r"-?\d+", rest[i]):
            i += 1
        if head == "timeout" and i < len(rest):
            i += 1  # the duration
        if i >= len(rest):
            # A wrapper with no command after it: `env` and `sudo -n env` print the environment.
            return ["env"] if head == "env" else []
        w = rest[i:]
    return w


def is_terminal(path: str) -> bool:
    """The path names a device or a file descriptor, not a file that keeps output out of the transcript. Anything
    under /dev except /dev/null and /dev/shm, and any /proc/.../fd/N, however the path is spelled."""
    path = posixpath.normpath(path) if path.startswith("/") else path
    return bool(re.match(r"^/+dev/(?!null$|shm/)|^/+proc/.*/fd(?:/|$)", path))


def skip_balanced(text: str, i: int) -> int:
    """The index just past the bracket that closes the one at text[i] (or past the next backtick), reading quotes
    and escapes; the end of the text if nothing closes it."""
    opener, depth, q, n = text[i], 0, None, len(text)
    closer = {"(": ")", "{": "}", "`": "`"}[opener]
    while i < n:
        c = text[i]
        if c == "\\" and q != "'":  # inside single quotes a backslash is itself
            i += 1
        elif q:
            q = None if c == q else q
        elif c in "'\"":
            q = c
        elif c == closer and (opener == "`" and depth or opener != "`" and depth == 1):
            return i + 1
        elif c == opener:
            depth += 1
        elif c == closer:
            depth -= 1
        i += 1
    return n


def stdout_redirect(stage: str):
    """Where this stage sends its stdout: "file", "terminal" (a terminal device, stderr, a file descriptor or a
    process substitution, none of which keeps the output out of the transcript) or None (not redirected).

    The target is read after quote removal, so `> "/dev/stdout"` is a terminal like `> /dev/stdout`. The last
    redirect wins, as in the shell.
    """
    found, i, n, q = None, 0, len(stage), None
    while i < n:
        c = stage[i]
        if q:
            if c == "\\" and q == '"':
                i += 1
            elif c == q:
                q = None
        elif c == "\\":
            i += 1
        elif c in "'\"":
            q = c
        elif c == "`" or c == "(" or (c == "{" and expands(stage, i)):
            # What is written inside a substitution, an expansion or an array belongs to it, not to this stage.
            i = skip_balanced(stage, i)
            continue
        elif c == ">":
            # `<>` opens for reading and writing; without a number it is stdin, with 1 it is stdout.
            # An escaped `\<` is a plain character, and the `>` after it is an ordinary redirect.
            slashes = len(stage[:max(i - 1, 0)]) - len(stage[:max(i - 1, 0)].rstrip("\\"))
            both = i > 0 and stage[i - 1] == "<" and slashes % 2 == 0
            j = end = i - 1 if both else i
            while j > 0 and stage[j - 1] in "0123456789":
                j -= 1
            fd = stage[j:end] if j == 0 or stage[j - 1] in " \t" else ""
            i += 1
            if stage[i:i + 1] in (">", "|"):
                i += 1
            # `{fd}>file` opens a new descriptor, not stdout: only as a word of its own that is a variable name.
            # The space before it must be one written unquoted, which the masked spelling tells.
            # The name itself must be written plainly: `{fd""}` and `{f\d}` are ordinary words.
            token = re.search(r"(?:^|[ \t])(\{[A-Za-z_][A-Za-z0-9_]*\})$", masked(stage)[:end])
            named_fd = bool(token) and stage[token.start(1):end] == token.group(1)
            if not named_fd and (fd.lstrip("0") == "1" if (fd or both) else True):  # 01> is 1>, however many zeros
                rest = stage[i:].lstrip()
                if rest.startswith("&"):
                    target = re.match(r"&\s*([^\s&|;<>]*)", rest).group(1)
                    if target.lstrip("0") != "1" or not target:
                        found = "file" if target == "-" else "terminal"
                elif rest.startswith("("):
                    found = "terminal"
                    i = skip_balanced(stage, stage.index("(", i))
                else:
                    try:
                        target = (shlex.split(rest) or [""])[0]
                    except ValueError:
                        target = "/dev/stdout"
                    found = "terminal" if is_terminal(target) or not target else "file"
            continue
        i += 1
    return found


def output_fate(pipe, idx: int, sink=None) -> str:
    """Where the output of stage idx ends up: "safe" (a file or a safe sink), "leak" (something on the way copies
    it out, or may), or "through" (it leaves the pipeline as the pipeline's own output)."""
    for n, st in enumerate(pipe[idx:]):
        w = words(st) or []
        # tee copies what it reads to every file it names; a terminal device or file descriptor puts that copy in
        # the transcript whatever happens to tee's own stdout.
        if w and w[0].rsplit("/", 1)[-1] == "tee":
            if any(is_terminal(a) for a in w[1:] if not a.startswith("-")):
                return "leak"
        # A process substitution hands the output to another command, which may print it; so may a subshell or a
        # group later in the pipeline, whose commands are not followed here.
        if ">(" in unquoted(st) or (n and GROUP.search(st)):
            return "leak"
        to = stdout_redirect(st)
        if to:
            return "safe" if to == "file" else "leak"
    last = re.sub(r"\s#[^\n]*$", "", pipe[-1].strip())  # a note after the sink changes nothing
    return "safe" if len(pipe) - 1 > idx and (sink or SAFE_SINK_STAGE).match(last) else "through"


# Sinks that print only a hash or a count of what they read. `cut -d= -f1` is not one for docker inspect: it passes
# any line without an '=' (a bare value, or the second line of a multi-line value) through unchanged.
HASH_SINK_STAGE = re.compile(r"^(?:wc|sha\d*sum|md5sum|b2sum)(?:\s+-[a-z]+)*\s*$")


def inspect_format_leaks(f: str) -> bool:
    """A docker inspect format that can print environment values.

    Go templates reach the environment in many spellings (pipelines, index, printf, trim markers, variables), so
    this errs towards refusing: .Env anywhere, the whole .Config, the whole object (a bare `.`), any `$` or
    backtick (a template variable, or a shell variable or command substitution whose value the hook cannot
    see), and `json`, docker's alias for
    `{{json .}}`. Quoted text is not skipped, because outside an action quotes are literal text. A `with` or `if`
    on .Config only sets the context; whatever it then prints is checked by the same rules.
    """
    if f == "" or f.strip() == "json" or "$" in f or "`" in f:  # an empty format prints the whole object
        return True
    if re.search(r"\.Env\b", f):
        return True
    for m in re.finditer(r"\.Config(?![.\w])", f):
        if not re.search(r"(?:with|if)\s+$", f[:m.start()]):
            return True
    return bool(re.search(r"(?<![\w\])])\.(?![\w])", f))


def inspect_formats(w):
    """The --format / -f templates given to docker inspect, in any of their spellings."""
    out, args, i = [], w[1:], 0
    while i < len(args):
        a = args[i]
        if a == "--":
            break  # docker reads everything after this as a name, not an option
        if a in ("-f", "--format") and i + 1 < len(args):
            out.append(args[i + 1])
            i += 1  # its value, whatever it looks like: `--format --` takes -- as the format
        elif a.startswith("--format="):
            out.append(a[len("--format="):])
        elif a.startswith("-f") and len(a) > 2 and not a.startswith("--"):
            out.append(a[3:] if a[2] == "=" else a[2:])
        i += 1
    return out


def is_rg(w) -> bool:
    return posixpath.basename(w[0]) == "rg"


def grep_args(w):
    """A grep's or rg's short flags, long options, patterns and files, as the program itself tells them apart."""
    takes_value, long_takes_value = (
        (RG_VALUE_FLAGS, RG_VALUE_LONG) if is_rg(w) else (GREP_VALUE_FLAGS, GREP_VALUE_LONG)
    )
    flags, longs, patterns, words = set(), set(), [], []
    args = iter(w[1:])
    for a in args:
        if a == "--":
            words.extend(args)
        elif a.startswith("--"):
            name, given, value = a.partition("=")
            if GREP_REGEXP_LONG.fullmatch(name):
                patterns.append(value if given else next(args, ""))
                continue
            longs.add(name)
            if name in long_takes_value and not given:
                next(args, "")
        elif a.startswith("-"):
            for i, flag in enumerate(a[1:], start=2):
                if flag == "e":
                    patterns.append(a[i:] or next(args, ""))
                    break
                flags.add(flag)
                if flag in takes_value:
                    if not a[i:]:
                        next(args, "")  # its value is the next word
                    break
        else:
            words.append(a)
    if not patterns and "f" not in flags and "--file" not in longs:
        patterns, words = words[:1], words[1:]  # without -e or -f the first word is the pattern
    return flags, longs, patterns, words


def exact_key_grep(w) -> bool:
    """grep that prints only keys named in full, each followed by '=' and none secret-looking."""
    flags, longs, patterns, _ = grep_args(w)
    if flags & (RG_UNSAFE_FLAGS if is_rg(w) else GREP_UNSAFE_FLAGS) or any(GREP_UNSAFE_LONG.match(o) for o in longs):
        return False
    # Counts and file names only. rg's -L follows symlinks instead.
    if flags & set("clq" if is_rg(w) else "clqL") or longs & {
        "--count", "--quiet", "--silent", "--files-with-matches",
    }:
        return True
    if "f" in flags or "--file" in longs:
        return False  # patterns this cannot see
    # Any one pattern can print the whole file, so each must be exact.
    matches = [GREP_EXACT_KEYS.fullmatch(p) for p in patterns]
    return bool(matches) and all(m and not SECRETISH.search(m.group(1)) for m in matches)


BACKSLASH = chr(92)
ANSI_C = {"a": "\a", "b": "\b", "e": "\x1b", "E": "\x1b", "f": "\f", "n": "\n", "r": "\r", "t": "\t", "v": "\v",
          BACKSLASH: BACKSLASH, "'": "'", '"': '"', "?": "?"}


def ansi_c_escape(cmd: str, i: int):
    """The character a backslash escape at cmd[i] stands for inside $'...', and how many characters it takes."""
    rest = cmd[i + 1:]
    for pattern, base in ((r"x([0-9a-fA-F]{1,2})", 16), (r"u([0-9a-fA-F]{1,4})", 16), (r"U([0-9a-fA-F]{1,8})", 16),
                          (r"([0-7]{1,3})", 8)):
        m = re.match(pattern, rest)
        if m:
            try:
                # An octal escape keeps only its low eight bits, so \400 is a NUL too.
                value = int(m.group(1), base)
                return chr(value & 0xff if base == 8 else value), 1 + m.end()
            except (ValueError, OverflowError):
                # Past the last code point the shell drops the escape or writes bytes that are not text; taking
                # it out leaves the letters around it joined, which hides nothing.
                return "", 1 + m.end()
    if rest[:1] == "c":
        # A control character, made from what follows. Where the string ends is decided before that, pair by
        # pair, so only these two characters are taken here and what follows is read in its own right.
        # Those that make a NUL are taken whole, since a NUL ends the string's value: the shell builds the
        # control character from the first byte, and it is a NUL when that byte's low five bits are all zero.
        first = rest[1:2].encode("utf-8", "surrogatepass")[:1]
        return (chr(0), 3) if first and first[0] & 0x1f == 0 else ("", 2)
    if rest[:1] in ANSI_C:
        return ANSI_C[rest[0]], 2
    return cmd[i:i + 2], 2  # not an escape: the shell keeps both characters


def join_continuations(cmd: str, comments: str = "drop") -> str:
    """The command with its line continuations joined, as the shell joins them before it reads the words.

    A # that follows a space or an operator may start a comment. After a space, a newline or a `;`, `|` or `&` it
    almost always does. Straight after a bracket or a redirect it may be part of a word instead (after the
    bracket that closes a substitution, say), and telling the cases apart takes more of the shell's grammar than
    is read here. So the caller checks the command four ways:
      "drop"   every such comment is taken out;
      "keep"   a # straight after a bracket or a redirect is read as part of a word, and the text after it as
               ordinary shell; the other comments are taken out;
      "none"   no # starts a comment (inside `${ }` it never does), so a line continued after one is joined;
      "split"  no comment is taken out: each # becomes a line break, so its text is read as commands of its own,
               with its quote characters and backslashes removed so nothing in it can swallow what follows.
    If any reading would print a secret the command is refused. The price is that a comment which itself holds a
    secret-printing command is refused.

    An ANSI-C string `$'...'` is decoded and rewritten as an ordinary single-quoted string, so every later step
    reads its quotes the same way.

    A backslash followed by a newline disappears, except inside single quotes and inside a comment, where the
    shell keeps both characters. So `.Config.E\\<newline>nv` becomes `.Config.Env`, while a redirect on the line
    after a comment that ends in a backslash stays a command of its own.
    """
    out, i, n = [], 0, len(cmd)
    single = double = comment = ansi = False  # ansi: inside $'...', where a backslash escapes a quote
    word_ended = True  # the last character read ends a word, so a # here starts a comment
    dollar = False  # the last character kept was an unescaped $
    cut = False  # inside $'...', past a NUL
    while i < n:
        c = cmd[i]
        if comment:
            comment = c != "\n"
            if comment and c in "'\"`" + BACKSLASH:
                i += 1  # in a comment these mean nothing; left in, they could swallow what follows
                continue
            if c == "#" and comments == "split":
                c = "\n"  # a # inside the comment's text may be the real start of a comment
        elif single and not ansi:
            single = c != "'"
        elif c == BACKSLASH:
            if ansi:
                # Decoded as the shell decodes it, into an ordinary single-quoted string, where a quote closes the
                # string, stands escaped, and reopens it.
                text, used = ansi_c_escape(cmd, i)
                cut = cut or text == chr(0)  # the shell ends the string's value at a NUL
                if not cut:
                    out.append(text.replace("'", "'" + BACKSLASH + "''"))
                i += used
                continue
            elif cmd[i + 1:i + 2] != "\n":
                out.append(cmd[i:i + 2])
                word_ended = dollar = False  # an escaped character is part of a word, whatever it is
            i += 2
            continue
        elif single:
            single = ansi = c != "'"
            if cut and single:
                i += 1  # past the NUL nothing counts, up to the closing quote
                continue
            cut = False
        elif double:
            double = c != '"'
        elif c == "'":
            single, ansi = True, dollar
            if ansi:
                out.pop()  # the $ of $'...': from here on the string reads as an ordinary quoted one
        elif c == '"':
            double = True
        elif c == "#" and word_ended and comments != "none" and (
                comments != "keep" or i == 0 or cmd[i - 1] in " \t\n;|&"):
            comment = True
            if comments == "split":
                c = "\n"
        word_ended = not (single or double) and c in " \t\n;|&()<>"
        dollar = c == "$" and not single
        if comments == "split" or not comment:
            out.append(c)
        i += 1
    return "".join(out)


# What stands in the outer command for a subshell or group that ungroup() took out.
GROUP = re.compile(r"__group_(\d{1,6})__")
# Words after which the shell reads a new command.
COMMAND_WORDS = {"if", "then", "else", "elif", "while", "until", "do", "!", "time"}


def ungroup(cmd: str):
    """The command with each outermost subshell `( ... )` and group `{ ...; }` taken out, and what they held.

    The shell runs what is inside the brackets as commands of their own, so the brackets must go before a stage is
    read: left in place they hide the program name, cling to a redirect target, or trail after a safe sink. A
    group that holds one simple command with no redirect of its own, and begins its stage, is put back bare, so `(env) > file`
    reads as `env > file` and `env | (wc -l)` as `env | wc -l`. Any other group becomes a `__group_N__` word,
    and its commands are returned, each with its opening bracket, to be checked on their own, knowing where the
    group's output goes.

    Brackets only open a group where the shell reads a command; `$( )`, `<( )`, `>( )`, `name=( )` and quoted or
    escaped brackets are left as written. A bracket with no partner is left as written too. Comments are already
    gone by the time this runs.
    """
    spans, stack = [], []  # stack entries: [kind, start, begins_stage]
    single = double = False
    at_cmd = stage_blank = True  # the next word starts a command / nothing but brackets so far in this stage
    word, word_start, word_at_cmd = "", 0, True
    target = False  # the next word is the target of a redirect, which changes nothing about what follows it
    before = ""  # the word before the one being read
    lead = ""  # the word before, when it was a keyword, `function` or `coproc` written as the command
    shut = False  # a `}` has just closed a group
    ended = False  # the word before ended a compound command: `fi`, `done`, `esac`, or the `]]` of a test
    test = False  # inside `[[ ]]`
    held = []  # the state above and below as it stood when each open substitution began
    last_at_cmd = False  # the last word read was written as the command
    sub_end, glued = -2, False  # where the last substitution closed / the word being read began right there
    cased = was_cased = 0  # how far into `case WORD in` the words read so far are: 1 case, 2 the word, 3 in
    dollar = -2  # where the last unescaped $ stood
    i, n = 0, len(cmd)

    def close(kind, start, begins_stage, end):
        if not stack:
            spans.append((start, end, cmd[start + 1:end - 1], begins_stage))

    def end_word(pos):
        nonlocal word, at_cmd, stage_blank, target, before, lead, shut, ended, test, last_at_cmd, cased, was_cased
        if not word:
            return
        if target:
            target, word = False, ""
            return
        if word == "{" and word_at_cmd:
            stack.append(["{", word_start, stage_blank])
            at_cmd = True
        elif word == "}" and word_at_cmd and stack and stack[-1][0] == "{":
            close(*stack.pop(), pos)
            at_cmd = stage_blank = False
            shut = True
        else:
            # A command follows a keyword, `time -p`, the name in `function name`, and `coproc` with or without
            # a name. Only where these are themselves written as the command, or straight after a group that
            # was a condition (`if { true; } then`): as arguments they are plain words, `cat if { .env; }`.
            # ... or after a condition that has just ended: `if [[ x ]] then`, `if if a; then b; fi then`.
            keyword = word in COMMAND_WORDS and (word_at_cmd or shut or ended)
            # An empty case, `case x in esac`, ends on an esac that follows its `in` directly.
            # The word may be read in several pieces, where it holds a substitution or a space inside one.
            # Text written straight after a substitution is more of the same word, not an `in` of its own.
            cased = {0: 1 if word == "case" and word_at_cmd else 0, 1: 2,
                     2: 3 if word == "in" and not glued else 2, 3: 0}[cased]
            ended = ((word in ("fi", "done", "esac") and word_at_cmd) or (word == "]]" and test)
                     or (word == "esac" and was_cased == 3))
            was_cased = cased
            test = (test or (word == "[[" and word_at_cmd)) and word != "]]"
            at_cmd = (keyword or (word == "-p" and lead == "time") or lead in ("function", "coproc")
                      or (word == "coproc" and word_at_cmd))
            lead = word if keyword or (word in ("function", "coproc") and word_at_cmd) else ""
            stage_blank = shut = False
        before, word, last_at_cmd = word, "", word_at_cmd

    while i < n:
        c = cmd[i]
        if single:
            single = c != "'"
        elif c == "\\":
            if not word:
                word_start, word_at_cmd, glued = i, at_cmd, i == sub_end + 1
            word += "\\x"
            i += 2
            continue
        elif double:
            double = c != '"'
        elif c in "'\"":
            single, double = c == "'", c == '"'
            if not word:
                word_start, word_at_cmd, glued = i, at_cmd, i == sub_end + 1
            word += "q"
        elif c in " \t":
            end_word(i)
        elif c in ";\n|&":
            end_word(i)
            if not (c == "&" and (cmd[i - 1:i] == ">" or cmd[i + 1:i + 2] == ">")):
                at_cmd = True
                stage_blank = True
        elif c == "(":
            substitution = dollar == i - 1 or (cmd[i - 1:i] in ("<", ">", "=") and i > 0)
            end_word(i)
            named_cmd = last_at_cmd  # the word these brackets follow was written as the command
            if substitution:
                stack.append(["sub", i, False])
                held.append((ended, shut, lead, test, cased, was_cased))
            elif at_cmd:
                stack.append(["(", i, stage_blank])
            else:
                stack.append(["other", i, named_cmd])
            at_cmd = stage_blank = True
        elif c == ")":
            end_word(i)
            kind = None
            if stack and stack[-1][0] != "{":
                kind, start, begins_stage = stack.pop()
                if kind == "(":
                    close(kind, start, begins_stage, i + 1)
            # A command can follow a closing bracket: the body of a function after `name()`, or the commands
            # of a case branch after its pattern. Not after a substitution, which is part of a word.
            # Nor after an extended glob, `@(x)`, which is part of a word as well.
            # Empty brackets are a function definition where the word before them is the command, `name()`,
            # whatever character the name ends in; after an argument they open nothing.
            if kind == "other" and not cmd[start + 1:i].strip():
                opens_cmd = begins_stage  # for these brackets: the word before them was the command
            else:
                opens_cmd = kind != "sub" and not (kind == "other" and start > 0 and cmd[start - 1] in "@?*+!")
            at_cmd, stage_blank = opens_cmd, False
            if kind == "sub" and held:
                # The words inside a substitution say nothing about what follows it: a `fi` in there ends no
                # condition out here, and a condition that ended before it has still ended.
                ended, shut, lead, test, cased, was_cased = held.pop()
                if cased == 1:
                    cased = 2  # the substitution was itself the word of the case, or the start of it
                sub_end = i
        elif c in "<>":
            # Digits just before a redirect are its file descriptor, not a word.
            if word.isdigit():
                word = ""
            end_word(i)
            target = cmd[i + 1:i + 2] != "("
        else:
            if not word:
                word_start, word_at_cmd, glued = i, at_cmd, i == sub_end + 1
            word += c
            if c == "$":
                dollar = i
        i += 1
    end_word(n)

    out, inner, pos = [], [], 0
    for start, end, body, begins_stage in spans:
        out.append(cmd[pos:start])
        simple = re.sub(r"[\s;]+$", "", body)
        # Not when stdout may be re-pointed from elsewhere (see check): a trap can do it between the group's
        # redirect and its command, which a bare command with the same redirect would not show.
        if begins_stage and simple.strip() and not re.search(r"[;\n|&(){}#\\<>]", simple) and not DISTRUST[0]:
            out.append(" " + simple + " ")
        else:
            out.append(" __group_%d__ " % len(inner))
            inner.append((body, cmd[start]))
        pos = end
    out.append(cmd[pos:])
    return "".join(out), inner


MAX_DEPTH = 40  # groups inside groups; far below the interpreter's own recursion limit
BUDGET = [5000]  # groups checked for one command, over all readings: a bound on the work, not on honest commands


DISTRUST = [False]  # see check
REBINDS = [False]  # some stage of the command may re-point stdout with exec


def check(cmd: str) -> None:
    # Read each way a # can be taken (see join_continuations): one misjudged in either direction then hides
    # nothing.
    for text in dict.fromkeys(join_continuations(cmd, how) for how in ("drop", "keep", "none", "split")):
        # A function that re-points stdout with exec does so for whoever calls it, wherever it was defined. Which
        # calls reach which function is not followed: with both in the command, no group's own output is trusted.
        # That is known only once the command has been read, so such a command is read a second time.
        DISTRUST[0] = REBINDS[0] = False
        check_commands(text, False, False)
        # The words that tell are looked for with quotes and backslashes taken out, as exec itself is.
        if REBINDS[0] and re.search(r"\bfunction\b|\(\s*\)|\btrap\b|\beval\b", re.sub(r"['\"\\]", "", text)):
            DISTRUST[0] = True
            check_commands(text, False, False)


def exec_redirects(stage: str) -> bool:
    """The stage names exec and holds an unquoted redirect, so it may re-point stdout for what follows.

    exec can be reached in more ways than are worth telling apart (after `name+=value` or a `{fd}>` redirect,
    inside a one-line `case` branch, through `command`), so any word that is exec counts, with or without a
    redirect attached. The price is a refusal when exec is only an argument (`echo exec > file`) or cannot reach
    the commands that follow (in a pipeline stage, in a function that is defined but not called)."""
    try:
        args = shlex.split(re.sub(r"\\+\s*$", "", stage))
        quoted = bool({"eval", "trap"} & {b.rsplit("/", 1)[-1] for a in args for b in re.split(r"[<>&;()]", a)})
        # eval and trap read a quoted argument as commands, so there its spaces separate words too; elsewhere
        # they are part of one word.
        # and may be quoted again inside it, so any exec in the text counts.
        parts = [b for a in args for b in re.split(r"[<>&;()]", a)]
        named = "exec" in re.sub(r"['\"\\]", "", stage) if quoted else "exec" in [b.rsplit("/", 1)[-1] for b in parts]
        # A command word that is an expansion may be exec too: `e=exec; $e >&2`.
        # A command word with an expansion anywhere in it may spell exec too: `e=exec; $e >&2`, `ex$c >&2`.
        # words() has taken off the assignments and redirects before it; `command` and `builtin` may remain.
        w = words(stage) or []
        while w[:1] in (["command"], ["builtin"]):
            w = w[1:]
        # So may one with a glob in it, `ex[e]c`, where a file of that name exists.
        named = named or bool(w and re.search(r"[$`*?\[]", w[0]))
        # Under eval or trap an expansion may hold the exec and its redirect both.
        if quoted and re.search(r"[$`*?\[]", stage):
            return True
    except ValueError:
        named, quoted = True, "eval" in stage or "trap" in stage
    # eval and trap run their arguments in this shell, so there a quoted redirect is a redirect all the same.
    return named and bool(re.search(r"[<>]", stage if quoted else masked(stage)))


def check_commands(cmd: str, outer_safe: bool, outer_hashed: bool, depth: int = 0) -> bool:
    """Check each command. outer_safe / outer_hashed: these commands sit in a subshell or group whose own output
    goes to a file or safe sink / to a file or a sink that prints only a hash or a count. Returns whether one of
    them re-points stdout with exec, here or in a `{ }` group inside (which runs in the same shell; a subshell
    keeps such a change to itself)."""
    rebound, whole = False, cmd
    if DISTRUST[0]:
        outer_safe = outer_hashed = False
    BUDGET[0] -= 1
    if depth > MAX_DEPTH or BUDGET[0] < 0:
        deny("This command nests subshells or groups too deeply to be checked for printed secrets. Flatten it.")
    cmd, inner = ungroup(cmd)
    # Whether an & inside brackets ends a command is read both ways; see split_unquoted.
    readings = [segments(cmd)]
    if segments(cmd, True) != readings[0]:
        readings.append(segments(cmd, True))
    for seg in (seg for reading in readings for seg in [None] + reading):
        if seg is None:  # the start of a reading
            inherit_safe, inherit_hashed = outer_safe, outer_hashed
            continue
        pipe = [part_redirects(st) for st in stages(seg)]
        # `exec` with a redirect and no command re-points stdout for everything after it here, so where the
        # group's own output goes no longer says where these commands print.
        if any(exec_redirects(st) for st in pipe):
            inherit_safe = inherit_hashed = False
            rebound = True
            REBINDS[0] = True
        for idx, st in enumerate(pipe):
            fate, hash_fate = output_fate(pipe, idx), output_fate(pipe, idx, HASH_SINK_STAGE)
            safe = fate == "safe" or (fate == "through" and inherit_safe)
            hashed = hash_fate == "safe" or (hash_fate == "through" and inherit_hashed)
            for g in GROUP.findall(st):
                if int(g) < len(inner):
                    body, bracket = inner[int(g)]
                    if check_commands(body, safe, hashed, depth + 1) and bracket == "{":
                        # What follows the group, in this stage or after it, no longer prints where this
                        # group's own output goes. A later group in the same stage is refused even when it has a
                        # redirect or a pipe of its own: which of the stage's redirects belongs to which group
                        # is not worth telling apart, and a refusal is the safe side.
                        inherit_safe = inherit_hashed = safe = hashed = False
                        rebound = True
            w = words(st)
            if not w:
                continue
            prog = w[0].rsplit("/", 1)[-1]
            # eval runs its arguments as commands, and trap runs its action later in this same shell, where no
            # redirect written here need still hold.
            given = w[2:] if w[1:2] == ["--"] else w[1:]  # the shell takes a leading -- for itself
            if (prog == "eval" and given) or (prog == "trap" and len(given) > 1):
                text = " ".join(given) if prog == "eval" else given[0]
                if check_commands(text, safe and prog == "eval", hashed and prog == "eval", depth + 1) and prog == "eval":
                    # eval ran it in this shell, so stdout has moved for what follows.
                    inherit_safe = inherit_hashed = False
                    rebound = REBINDS[0] = True
            # Environment dumps.
            if prog in ("env", "printenv"):
                operands = [a for a in w[1:] if not a.startswith("-")]
                # An operand that is a substitution may name a secret: its text is not read here.
                if (not operands or any(SECRETISH.search(a) or "$__sub__" in a for a in operands)) and not safe:
                    deny("This would print environment values, which include secrets. Check a variable by "
                         "length or hash instead, e.g. `[ -n \"$NAME\" ] && echo set`, or list names only with "
                         "`env | cut -d= -f1`.")
            if (prog == "export" and w[1:2] == ["-p"]) or (prog == "set" and len(w) == 1):
                if not safe:
                    deny("This would print every shell variable, secrets included. List names only.")
            if prog == "docker" and len(w) > 2 and w[1] == "compose" and "config" in w[2:]:
                if not any(a in w for a in ("--services", "--volumes", "--profiles", "--images", "--quiet", "-q")) and not hashed:
                    deny("`docker compose config` prints resolved environment values, secrets included. "
                         "Use `--services`, `--profiles` or `--images`, or redirect it to a file.")
            if prog == "docker" and len(w) > 1 and w[1] in ("inspect", "container") and "inspect" in w[1:3]:
                formats = inspect_formats(w)
                if not formats and not hashed:
                    deny("`docker inspect` prints the container's environment, secrets included. "
                         "Use `--format` with the exact fields you need.")
                if any(inspect_format_leaks(f) for f in formats) and not hashed:
                    deny("This `docker inspect --format` can print the container's environment (or all of it), "
                         "secrets included, and a filter on names does not hide every one. Ask for the exact "
                         "non-environment fields you need, hash or count the output, or redirect it to a file.")
            # Secret files read by a printing tool.
            if prog not in READERS:
                continue
            # Every word of the stage after quote removal, redirect targets included: `cat < ".env"` reads it too.
            try:
                every = [re.sub(r"^(?:\d*|&)[<>]+[&|]?", "", t) for t in shlex.split(re.sub(r"\\+\s*$", "", st))]
            except ValueError:
                every = w[1:]
            files = [f for f in SECRET_FILE.findall(unquoted(st) + " " + " ".join(every)) if not SAFE_FILE.search(f)]
            read = every
            if prog in ("grep", "egrep", "fgrep", "rg"):
                read = grep_args(w)[3] + stdin_files(st)
            files += [f for f in read if ALL_PROPERTIES.fullmatch(f)]
            if not files:
                continue
            if prog == "sed" and any(a.startswith("-i") or a == "--in-place" for a in w[1:]):
                continue
            if prog in ("grep", "egrep", "fgrep", "rg") and exact_key_grep(w):
                continue
            if safe:
                continue
            deny(DENY_FILE.format(f=files[0]))
    if rebound and (outer_safe or outer_hashed) and REPEATS.search(masked(whole)):  # as syntax, not quoted text
        # What runs before the exec runs after it too, the next time round.
        check_commands(whole, False, False, depth + 1)
    return rebound


def main() -> None:
    try:
        data = json.load(sys.stdin)
        cmd = data.get("tool_input", {}).get("command", "")
    except Exception:
        return
    if isinstance(cmd, str) and cmd:
        try:
            check(cmd)
        except SystemExit:
            raise
        except Exception:
            return


if __name__ == "__main__":
    main()
