#!/usr/bin/env python3
"""Inventory literal IPC requests and IPCClient wrapper calls in Classic tests.

Run from the checkout root. This is a static dependency index, not a pass
count. Dynamic commands, aliases and helpers in other test modules can be
missed, and unrelated objects with identical method names may be counted.
"""
import ast
import json
from collections import Counter, defaultdict
from pathlib import Path
import re
import sys


def commands():
    source = Path("src/ipc/commands.zig").read_text().split("pub const specs =", 1)[1]
    for entry in re.split(r"\.id\s*=\s*\.", source.split("\n};", 1)[0])[1:]:
        wire = re.search(r'\.wire_name\s*=\s*"([^"]+)"', entry)
        yield wire[1] if wire else re.match(r"\w+", entry)[0]


def literal(node):
    return node.value if isinstance(node, ast.Constant) and isinstance(node.value, str) else None


def requests(tree, wrappers):
    for node in ast.walk(tree):
        if isinstance(node, ast.Dict):
            for key, value in zip(node.keys, node.values):
                if literal(key) == "command":
                    yield literal(value)
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
            name = node.func.attr
            if name in ("action", "query") and node.args:
                yield literal(node.args[0])
            elif name == "request":
                for kw in node.keywords:
                    if kw.arg in ("action", "query"):
                        yield literal(kw.value)
            else:
                yield from wrappers.get(name, ())


def wrapper_map(client_file):
    module = ast.parse(client_file.read_text())
    client = next(n for n in module.body if isinstance(n, ast.ClassDef) and n.name == "IPCClient")
    methods = [n for n in client.body if isinstance(n, ast.FunctionDef)]
    wrappers = defaultdict(set)
    while True:
        count = sum(map(len, wrappers.values()))
        for method in methods:
            wrappers[method.name].update(requests(method, wrappers))
        if count == sum(map(len, wrappers.values())):
            return wrappers


def dict_field(node, key):
    if isinstance(node, ast.Dict):
        return next((value for name, value in zip(node.keys, node.values) if literal(name) == key), None)
    return None


def predicate(node):
    name = literal(node)
    if name is not None:
        return name
    if isinstance(node, ast.Dict) and len(node.keys) == 1:
        return literal(node.keys[0])
    return None


def literal_forms(tree, profile):
    """Recognize the subcontracts whose command names are only partial.

    None means an unresolved expression, never a successful capability.
    Imported helpers and runtime kwargs need execution or further analysis.
    """
    waits, shot_options = set(), set()
    unknown_wait = False
    unknown_shot = False
    shot_seen = False
    blocked_shot = set()

    def wait(node):
        nonlocal unknown_wait
        name = predicate(node)
        if name is None:
            unknown_wait = True
        else:
            waits.add(name)

    def screenshot(mapping):
        nonlocal unknown_shot, shot_seen
        shot_seen = True
        if mapping is None:
            unknown_shot = True
            return
        for key, value in mapping.items():
            if key is None:
                unknown_shot = True
                continue
            if key in profile["screenshot_options_unsupported"]:
                if isinstance(value, ast.Constant) and value.value in (None, False):
                    continue
                shot_options.add(key)
                blocked_shot.add(key)
            elif key == "mode":
                mode = literal(value)
                if isinstance(value, ast.Constant) and value.value is None:
                    continue
                if mode is None:
                    unknown_shot = True
                else:
                    shot_options.add("mode:" + mode)
                    if mode not in profile["screenshot_modes"]:
                        blocked_shot.add("mode:" + mode)

    def params(name, node):
        if name == "wait_for":
            wait(dict_field(node, "condition"))
        elif name == "screenshot":
            if isinstance(node, ast.Dict):
                screenshot({literal(k): v for k, v in zip(node.keys, node.values)})
            else:
                screenshot(None)

    for node in ast.walk(tree):
        if isinstance(node, ast.Dict):
            params(literal(dict_field(node, "command")), dict_field(node, "params"))
        if not isinstance(node, ast.Call) or not isinstance(node.func, ast.Attribute):
            continue
        attr = node.func.attr
        keywords = {kw.arg: kw.value for kw in node.keywords}
        if attr == "wait_for":
            wait(node.args[0] if node.args else keywords.get("condition"))
        elif attr == "screenshot":
            # IPCClient.screenshot's positional order, including path/output.
            order = ("path", "output", "window_id", "mode", "include_cursor", "crop", "crop_space")
            if any(isinstance(arg, ast.Starred) for arg in node.args) or len(node.args) > len(order):
                unknown_shot = True
            screenshot(dict(zip(order, node.args)) | keywords)
        elif attr in ("action", "query") and node.args:
            params(literal(node.args[0]), node.args[1] if len(node.args) > 1 else keywords.get("params"))
        elif attr == "request":
            params(literal(keywords.get("action")), keywords.get("params"))
        elif attr == "send_raw" and node.args:
            payload = literal(node.args[0])
            if payload:
                try:
                    raw = json.loads(payload)
                    if isinstance(raw, dict):
                        args = raw.get("params", {})
                        if raw.get("command") in ("wait_for", "screenshot"):
                            params(raw["command"], ast.parse(repr(args), mode="eval").body)
                except (ValueError, SyntaxError):
                    pass
    return {
        "wait_predicates": sorted(waits),
        "missing_wait_predicates": sorted(waits - set(profile["wait_predicates"])),
        "unresolved_wait_predicate": unknown_wait,
        "screenshot_options": sorted(shot_options),
        "unsupported_screenshot_options": sorted(blocked_shot),
        "unresolved_screenshot_form": unknown_shot,
        "screenshot_seen": shot_seen,
    }


def matrix(tests, wrappers, canonical, profile):
    rows = []
    for path in sorted(tests.glob("*.py")):
        if path.name == "ipc_client.py":
            continue
        tree = ast.parse(path.read_text())
        needed = set(requests(tree, wrappers)) & canonical
        missing = needed - set(profile["commands"])
        forms = literal_forms(tree, profile)
        partial = {name for name in needed if profile["commands"].get(name) == "partial"}
        # The form audit can remove the two known partial commands only
        # if every observed call has a supported form; never imply parity
        # for an unobserved alias or arbitrary imported helper.
        if forms["wait_predicates"] and not forms["missing_wait_predicates"] and not forms["unresolved_wait_predicate"]:
            partial.discard("wait_for")
        if forms["screenshot_seen"] and not forms["unsupported_screenshot_options"] and not forms["unresolved_screenshot_form"]:
            partial.discard("screenshot")
        blocked = bool(missing or forms["missing_wait_predicates"] or forms["unsupported_screenshot_options"])
        classification = ("blocked" if blocked else
                          "needs_contract_review" if partial or forms["unresolved_wait_predicate"] or forms["unresolved_screenshot_form"] else
                          "candidate" if needed else "no_detected_ipc")
        rows.append({
            "file": path.name,
            "required_commands": sorted(needed),
            "missing_commands": sorted(missing),
            "partial_commands": sorted(partial),
            "classification": classification,
            "end_to_end": "not_verified",
            **forms,
        })
    return {
        "scope": profile["scope"],
        "source_checkpoint": profile["source_checkpoint"],
        "limitations": [
            "Static literal analysis only; imported helpers, aliases and computed arguments can be missed.",
            "Candidate means command/form coverage, not an executable or passing suite.",
            "All suites still need the private backend launcher and behavioral qualification.",
        ],
        "total_tests": len(rows),
        "canonical_commands": len(canonical),
        "routed_command_names": len(profile["commands"]),
        "classifications": dict(Counter(row["classification"] for row in rows)),
        "missing_command_callers": dict(Counter(name for row in rows for name in row["missing_commands"]).most_common()),
        "missing_wait_predicate_callers": dict(Counter(name for row in rows for name in row["missing_wait_predicates"]).most_common()),
        "tests": rows,
    }


def main():
    tests = Path("tests")
    wrappers = wrapper_map(tests / "ipc_client.py")
    canonical = set(commands())
    if sys.argv[1:] == ["--matrix"]:
        profile = json.loads(Path("tools/clint_ipc_contracts.json").read_text())
        print(json.dumps(matrix(tests, wrappers, canonical, profile), indent=2))
        return
    uses = defaultdict(set)
    for path in tests.glob("*.py"):
        if path.name == "ipc_client.py":
            continue
        for command in requests(ast.parse(path.read_text()), wrappers):
            uses[command].add(path.name)
    for name in sorted(canonical):
        if not sys.argv[1:] or name in sys.argv[1:]:
            print(name, len(uses[name]), *sorted(uses[name]))


if __name__ == "__main__":
    main()
