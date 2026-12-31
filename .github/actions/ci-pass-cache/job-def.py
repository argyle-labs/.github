import hashlib
import re
import subprocess
import sys
from pathlib import Path

BLOCK_SCALAR = re.compile(r"(:|^\s*-|\s-)\s*[|>][-+0-9]*\s*(#.*)?$")
KEY = re.compile(r"""^\s*(?:-\s+)*(?:[^\s'"#][^:#]*?|"[^"]*"|'[^']*')\s*:(?:\s+|$)""")
JOB_KEY = re.compile(r"""^\s*([^\s'"#][^:#]*?|"[^"]*"|'[^']*')\s*:\s*(#.*)?$""")
TOP_KEY = re.compile(r"^([^\s#][^:]*?)\s*:")
UNSHARED = ("jobs", "name")
USES = (
    ("action", re.compile(r"uses:\s*['\"]?argyle-labs/\.github/\.github/actions/([A-Za-z0-9_-]+)@")),
    ("workflow", re.compile(r"uses:\s*['\"]?argyle-labs/\.github/\.github/workflows/([A-Za-z0-9_.-]+\.ya?ml)@")),
    ("local", re.compile(r"uses:\s*['\"]?(\./[^\s'\"@]+)")),
)


def fail(message):
    sys.exit(f"::error title=job-def::{message}")


def indent(line):
    return len(line) - len(line.lstrip(" "))


def strip_comment(line):
    quote = None
    for i, c in enumerate(line):
        if quote:
            if c == quote:
                quote = None
        elif c in "'\"":
            quote = c
        elif c == "#" and (i == 0 or line[i - 1] in " \t"):
            return line[:i].rstrip()
    return line.rstrip()


def closes(text, quote):
    i = 0
    while i < len(text):
        c = text[i]
        if quote == '"' and c == "\\":
            i += 2
            continue
        if c == quote:
            if quote == "'" and text[i + 1 : i + 2] == "'":
                i += 2
                continue
            return i
        i += 1
    return None


def opens_quote(line):
    key = KEY.match(line)
    value = line[key.end() :] if key else re.sub(r"^\s*(-\s+)*", "", line)
    if not value or value[0] not in "'\"":
        return None
    return None if closes(value[1:], value[0]) is not None else value[0]


def normalise(text):
    out = []
    scalar_at = None
    quote = None
    for raw in text.splitlines():
        line = raw.rstrip()
        if quote:
            out.append(line)
            if closes(line, quote) is not None:
                quote = None
            continue
        if scalar_at is not None and (not line or indent(line) > scalar_at):
            out.append(line)
            continue
        scalar_at = None
        if line.lstrip().startswith("#"):
            continue
        if BLOCK_SCALAR.search(line):
            scalar_at = indent(line)
        else:
            quote = opens_quote(line)
        out.append(line)
    return out


def sections(lines):
    found = []
    for line in lines:
        top = TOP_KEY.match(line) if line and indent(line) == 0 else None
        if top:
            found.append([top.group(1).strip("'\""), []])
        if found:
            found[-1][1].append(line)
    return found


def jobs(lines):
    found = {}
    body = next((b for name, b in sections(lines) if name == "jobs"), [])
    child = next((indent(line) for line in body[1:] if line.strip()), None)
    current = None
    for line in body[1:]:
        key = JOB_KEY.match(line) if line.strip() and indent(line) == child else None
        if key:
            current = key.group(1).strip("'\"")
            found[current] = []
        if current is not None:
            found[current].append(line)
    return found


def needs(body):
    names = []
    key_at = None
    for line in body[1:]:
        text = strip_comment(line).strip()
        if key_at is not None:
            if not text:
                continue
            if indent(line) > key_at and text.startswith("- "):
                names.append(text[2:].strip("'\" "))
                continue
            key_at = None
        if text.startswith("needs:"):
            value = text[len("needs:") :].strip()
            if value:
                names += [n.strip("'\" ") for n in value.strip("[]").split(",")]
            else:
                key_at = indent(line)
    return names


def reach(graph, start):
    seen = set()
    todo = list(graph.get(start, []))
    while todo:
        name = todo.pop()
        if name not in seen:
            seen.add(name)
            todo += graph.get(name, [])
    return seen


def read(path):
    top = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    if top.returncode != 0:
        fail(f"not in a git checkout; cannot read workflow '{path}'")
    file = Path(top.stdout.strip()) / path
    if not path or not file.is_file():
        fail(f"workflow file '{path}' does not exist")
    return normalise(file.read_text())


def matching(defs, names, pattern):
    return sorted(n for n in names if n in defs and any(re.search(pattern, line) for line in defs[n]))


def main(mode, workflow, job, *rest):
    lines = read(workflow)
    defs = jobs(lines)
    graph = {name: needs(body) for name, body in defs.items()}
    if mode in ("hash", "uses"):
        ids = job.split("+")
        if not all(i in defs for i in ids):
            chosen = lines
        else:
            shared = [line for name, body in sections(lines) if name not in UNSHARED for line in body]
            chosen = shared + [line for i in ids for line in [f"@{i}"] + defs[i]]
        if mode == "hash":
            print(hashlib.sha256("\n".join(chosen).encode()).hexdigest())
        else:
            found = {f"{kind} {m}" for line in chosen for kind, pattern in USES for m in pattern.findall(strip_comment(line))}
            print("\n".join(sorted(found)))
    elif mode == "testers":
        found = matching(defs, [n for n in defs if job in reach(graph, n)], r"job-rust-(test|coverage)@")
        if not found:
            fail(f"no job in {workflow} needs {job} (directly or transitively) and runs job-rust-test or job-rust-coverage")
        print("\n".join(f"{n}+{job}" for n in found))
    elif mode == "test-key":
        found = matching(defs, reach(graph, job), r"job-rust-build@")
        if len(found) != 1:
            fail(f"need exactly one job-rust-build job among the jobs {job} needs in {workflow}, found: {' '.join(found) or 'none'}")
        print(f"{job}+{found[0]}")
    else:
        fail(f"unknown mode {mode}")


if __name__ == "__main__":
    main(*sys.argv[1:])
