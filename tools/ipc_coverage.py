#!/usr/bin/env python3
"""Inventory literal IPC requests and IPCClient wrapper calls in Classic tests.

Run from the checkout root. This is a static dependency index, not a pass
count. Dynamic commands, aliases and helpers in other test modules can be
missed, and unrelated objects with identical method names may be counted.
"""
import ast
from collections import defaultdict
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


def main():
    tests = Path("tests")
    module = ast.parse((tests / "ipc_client.py").read_text())
    client = next(n for n in module.body if isinstance(n, ast.ClassDef) and n.name == "IPCClient")
    methods = [n for n in client.body if isinstance(n, ast.FunctionDef)]
    wrappers = defaultdict(set)
    while True:
        count = sum(map(len, wrappers.values()))
        for method in methods:
            wrappers[method.name].update(requests(method, wrappers))
        if count == sum(map(len, wrappers.values())):
            break
    uses = defaultdict(set)
    for path in tests.glob("*.py"):
        if path.name == "ipc_client.py":
            continue
        for command in requests(ast.parse(path.read_text()), wrappers):
            uses[command].add(path.name)
    for name in sorted(commands()):
        if not sys.argv[1:] or name in sys.argv[1:]:
            print(name, len(uses[name]), *sorted(uses[name]))


if __name__ == "__main__":
    main()
