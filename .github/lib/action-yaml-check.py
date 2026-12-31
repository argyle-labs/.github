import pathlib
import re
import sys

import yaml

failed = False


def fail(path, message):
    global failed
    failed = True
    print(f"{path}: {message}")


def check(path):
    try:
        action = yaml.safe_load(path.read_text())
    except yaml.YAMLError as error:
        return fail(path, error)
    if not isinstance(action, dict) or not isinstance(action.get("runs"), dict):
        return fail(path, "needs a `runs` mapping")
    inputs = action.get("inputs") or {}
    if not isinstance(inputs, dict) or not all(isinstance(spec, dict) for spec in inputs.values()):
        return fail(path, "`inputs` must map each name to a mapping")
    steps = action["runs"].get("steps", [])
    if not isinstance(steps, list) or not all(isinstance(step, dict) for step in steps):
        return fail(path, "`runs.steps` must be a list of mappings")
    for step in steps:
        values = step.get("with") or {}
        if not isinstance(values, dict) or any(isinstance(v, (dict, list)) for v in values.values()):
            fail(path, f"step {step.get('name')!r}: `with` values must be scalars")
    expressions = " ".join(re.findall(r"\$\{\{(.*?)\}\}", path.read_text()))
    for name in set(re.findall(r"(?<![\w.])inputs\.([A-Za-z0-9_-]+)", expressions)) - set(inputs):
        fail(path, f"uses undeclared input {name!r}")


for root in sys.argv[1:] or ["."]:
    for path in sorted(pathlib.Path(root).glob("**/action.yml")):
        check(path)
sys.exit(1 if failed else 0)
