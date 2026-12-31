import hashlib
import re
import subprocess
import sys
from pathlib import Path

BLOCK_SCALAR = re.compile(r":\s*[|>][-+0-9]*\s*$")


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


def normalise(text):
    out = []
    scalar_at = None
    for raw in text.splitlines():
        line = raw.rstrip()
        if not line.strip():
            continue
        if scalar_at is not None and indent(line) > scalar_at:
            out.append(line)
            continue
        scalar_at = None
        line = strip_comment(line)
        if not line.strip():
            continue
        if BLOCK_SCALAR.search(line):
            scalar_at = indent(line)
        out.append(line)
    return out


SHARED = ("env:", "defaults:")


def shared(lines):
    out = []
    keep = False
    for line in lines:
        if indent(line) == 0:
            keep = line.startswith(SHARED)
        if keep:
            out.append(line)
    return out


def jobs(lines):
    found = {}
    current = None
    child = None
    in_jobs = False
    for line in lines:
        level = indent(line)
        if level == 0:
            in_jobs = line == "jobs:"
            current = None
            continue
        if not in_jobs:
            continue
        child = level if child is None else child
        if level == child and line.endswith(":"):
            current = line.strip()[:-1].strip("'\"")
            found[current] = []
        if current is not None:
            found[current].append(line)
    return found


def needs(body):
    names = []
    key_at = None
    for line in body[1:]:
        text = line.strip()
        if key_at is not None:
            if indent(line) > key_at and text.startswith("- "):
                names.append(text[2:].strip("'\" "))
                continue
            key_at = None
        if text.startswith("needs:"):
            value = text[len("needs:"):].strip()
            if value:
                names += [n.strip("'\" ") for n in value.strip("[]").split(",")]
            else:
                key_at = indent(line)
    return names


def read(path):
    top = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True).stdout.strip()
    return normalise((Path(top) / path).read_text())


def main(mode, workflow, job, *rest):
    lines = read(workflow)
    defs = jobs(lines)
    if mode == "hash":
        chosen = shared(lines) + defs[job] if job in defs else lines
        print(hashlib.sha256("\n".join(chosen).encode()).hexdigest())
    elif mode == "dependents":
        pattern = re.compile(rest[0])
        for name, body in defs.items():
            if job in needs(body) and any(pattern.search(line) for line in body):
                print(name)
    else:
        sys.exit(f"unknown mode {mode}")


if __name__ == "__main__":
    main(*sys.argv[1:])
