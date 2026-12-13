#!/usr/bin/env python3
"""Reject a Swift file that declares the same `let`/`var` twice in one brace scope.

Why this exists (task 0c9926d0, see docs/ops/IOS-SCOPE-LINT.md): two branches can each be
individually clean and still produce `error: invalid redeclaration of 'sigma'` when they are
merged, because each added its own `let sigma` to the same function. That error is only visible
to a Swift compiler doing name binding, and the Mac lane is the only place that happens - so it
costs a full Xcode round trip to find (three of them on `feat/field-build-all`). `swiftc -parse`
does not see it (it is not a syntax error) and `swiftc -typecheck` cannot reach the body on Linux
because `import UIKit` fails first. This is the Linux-side guard for that exact class.

It is deliberately conservative: it reports only plain `let`/`var` statements that begin a
statement in the same brace scope. Conditional bindings (`if let`, `guard let`, `while let`,
`case let`), closure parameters, `for ... in`, tuple destructuring, `func` overloads and
`#if`/`#else` branches are all left alone, because each of those is either legal or legal in a
context this lint cannot model. Missing a duplicate is acceptable; a false positive would make
the gate useless, so every suppression below is a deliberate trade.

Usage:
    tools/ios/swift_scope_lint.py ios/LinkUp               # walk a tree
    tools/ios/swift_scope_lint.py --stdin-name Foo.swift < Foo.swift
    tools/ios/swift_scope_lint.py --self-test

Exit status: 0 clean, 1 duplicates found, 2 usage/IO error.
"""

from __future__ import annotations

import os
import re
import sys

# A plain binding at statement start. The name is the first simple identifier, so `let (a, b)`
# and `let a = 1, b = 2` are read as "a" only - conservative on purpose.
LET_VAR = re.compile(r"^(?:@[A-Za-z_][\w.]*\s+)*(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)")
DIRECTIVE = re.compile(r"^\s*#(if|elseif|else|endif)\b")

# Build products, not sources: never worth a finding, and Xcode/Pods trees can be huge.
SKIP_DIRS = {".build", "DerivedData", "Pods", ".swiftpm", "SourcePackages", "build"}


def mask(source: str) -> str:
    """Blank out comments and string literals, keeping newlines and length.

    A `{` inside a string or a comment must not move the brace depth, and a name inside a string
    must not be read as a declaration. Everything that survives is structure.
    """
    out = list(source)
    i, n = 0, len(source)
    depth_comment = 0
    while i < n:
        c = source[i]
        two = source[i : i + 2]
        if depth_comment:
            if two == "/*":
                depth_comment += 1
                out[i] = out[i + 1] = " "
                i += 2
                continue
            if two == "*/":
                depth_comment -= 1
                out[i] = out[i + 1] = " "
                i += 2
                continue
            if c != "\n":
                out[i] = " "
            i += 1
            continue
        if two == "//":
            while i < n and source[i] != "\n":
                out[i] = " "
                i += 1
            continue
        if two == "/*":
            depth_comment = 1
            out[i] = out[i + 1] = " "
            i += 2
            continue
        if c == '"' or (c == "#" and re.match(r'#+"', source[i:])):
            # Raw string (#"..."#) or plain string, single- or multi-line.
            hashes = 0
            while i + hashes < n and source[i + hashes] == "#":
                hashes += 1
            j = i + hashes
            if j < n and source[j] == '"':
                triple = source[j : j + 3] == '"""'
                close = ('"""' if triple else '"') + "#" * hashes
                j += 3 if triple else 1
                while j < n:
                    if source[j] == "\\" and hashes == 0:
                        j += 2
                        continue
                    if source.startswith(close, j):
                        j += len(close)
                        break
                    if source[j] == "\n" and not triple:
                        break
                    j += 1
                # Blank the interior only: the delimiters stay, so `let s = "..."` still ends in a
                # quote and is not mistaken for a line continuation ending in `=`.
                body_start = i + hashes + (3 if triple else 1)
                body_end = j - len(close)
                for k in range(body_start, min(max(body_end, body_start), n)):
                    if source[k] != "\n":
                        out[k] = " "
                i = j
                continue
        i += 1
    return "".join(out)


def scan(source: str):
    """Yield (scope_path, name, line) for every plain let/var binding, plus the directive lines."""
    masked = mask(source)
    # 1-based line numbers, so a finding reads exactly like the compiler's: `file:422`.
    line_of = [1]
    for ch in masked:
        line_of.append(line_of[-1] + (1 if ch == "\n" else 0))

    # Every `{` opens a scope with a fresh id, so two sibling blocks - two `var body` in two
    # structs in one file - are different scopes and never collide. A brace level is one scope.
    #
    # `switch` bodies are NOT brace-delimited: `case "Point": let coords ...` and
    # `case "LineString": let coords ...` are sibling scopes that share the switch's braces, so
    # each `case`/`default` advances a counter and the effective scope key includes it.
    stack = [0]
    next_id = 0
    case_index = [0]  # parallel to `stack`: how many cases have opened in that brace scope
    bindings = []  # (scope_key, name, line)
    directives = []  # line numbers of #if/#elseif/#else/#endif
    stmt_start = True
    stmt = []
    stmt_line = 1

    def flush():
        nonlocal stmt
        text = "".join(stmt)
        stmt = []
        stripped = text.lstrip()
        if not stripped:
            return
        if stripped.startswith("case ") or stripped == "case" or stripped.startswith("default:"):
            case_index[-1] += 1
            return
        m = LET_VAR.match(stripped)
        if m:
            bindings.append(((stack[-1], case_index[-1]), m.group(1), stmt_line))

    # A newline does not end a statement inside parentheses/brackets or after a trailing operator,
    # so `if let rawEd = ...,` + `let loaded = ...` on the next line stays ONE conditional binding
    # instead of being read as a fresh plain `let`. Without this, every multi-line `guard let` /
    # `if let` in the tree looks like a redeclaration.
    CONTINUES = set(",=+-*/&|.?:<>(")
    paren = 0

    for idx, ch in enumerate(masked):
        line = line_of[idx]
        if ch == "\n":
            tail = "".join(stmt).rstrip()
            if paren > 0 or (tail and tail[-1] in CONTINUES):
                stmt.append(" ")
                continue
            flush()
            stmt_start = True
            stmt_line = line + 1
            continue
        if ch in "([":
            paren += 1
        elif ch in ")]":
            paren = max(0, paren - 1)
        if ch == "{":
            flush()
            next_id += 1
            stack.append(next_id)
            case_index.append(0)
            stmt_start = True
            stmt_line = line
            continue
        if ch == "}":
            flush()
            if len(stack) > 1:
                stack.pop()
                case_index.pop()
            stmt_start = True
            stmt_line = line
            continue
        if ch == ";":
            flush()
            stmt_start = True
            stmt_line = line
            continue
        if stmt_start and not ch.isspace():
            stmt_start = False
            stmt_line = line
            if DIRECTIVE.match(masked[idx : idx + 12]):
                directives.append(line)
        stmt.append(ch)
    flush()
    return bindings, directives


def check(source: str):
    """Return [(name, first_line, duplicate_line)] for every duplicate in one scope."""
    bindings, directives = scan(source)
    seen = {}
    problems = []
    for scope, name, line in bindings:
        first = seen.get((scope, name))
        if first is None:
            seen[(scope, name)] = line
            continue
        # A #if/#else pair legally redeclares the same name in the same brace scope.
        if any(first < d < line for d in directives):
            continue
        problems.append((name, first, line))
    return problems


def report(path: str, problems) -> int:
    for name, first, line in problems:
        print(f"{path}:{line}: error: invalid redeclaration of '{name}'")
        print(f"    note: '{name}' previously declared here at line {first}")
    return 1 if problems else 0


def self_test() -> int:
    # (label, source, expected finding count, expected findings or None).
    # Two cases pin the line numbers as well: the diagnostic is worthless if it points at the wrong
    # line, and this lint's report is meant to be quoted next to the compiler's own.
    cases = [
        ("plain duplicate is caught", "func f() {\n let a = 1\n let a = 2\n}\n", 1, [("a", 2, 3)]),
        ("same name in nested scopes is legal", "func f() {\n let a = 1\n if x {\n  let a = 2\n }\n}\n", 0, None),
        ("guard-let is not a plain binding", "func f() {\n guard let a = b else { return }\n let a = 2\n}\n", 0, None),
        ("if-let then plain let is legal", "func f() {\n if let a = b { }\n let a = 2\n}\n", 0, None),
        ("a duplicate inside a string is invisible", 'let s = "let a = 1"\nlet a = 1\nlet a = 2\n', 1, None),
        ("a brace inside a string does not open a scope", 'let s = "{"\nlet a = 1\nlet a = 2\n}\n', 1, None),
        ("a duplicate inside a comment is invisible", "// let a = 1\nlet a = 1\nlet a = 2\n", 1, None),
        ("#if/#else redeclaration is legal", "#if X\nlet a = 1\n#else\nlet a = 2\n#endif\n", 0, None),
        ("semicolon-separated statement start", "let a = 1; let a = 2\n", 1, None),
        ("for-in binding is not a plain binding", "for a in xs {\n let a = 2\n}\n", 0, None),
        ("closure param shadows legally", "let f = { a in\n let a = 2\n _ = a\n}\n", 0, None),
        ("three in one scope reports twice", "let a = 1\nlet a = 2\nlet a = 3\n", 2, [("a", 1, 2), ("a", 1, 3)]),
        ("var then let in one scope is caught", "var a = 1\nlet a = 2\n", 1, None),
        ("different names never collide", "let a = 1\nlet b = 2\n", 0, None),
    ]
    bad = 0
    for label, src, want, want_lines in cases:
        got = check(src)
        if len(got) != want:
            print(f"FAIL {label}: want {want} duplicate(s), got {len(got)}: {got}")
            bad += 1
            continue
        if want_lines is not None and got != want_lines:
            print(f"FAIL {label}: want {want_lines}, got {got}")
            bad += 1
            continue
        print(f"PASS {label}")
    print(f"\nself-test: {len(cases) - bad}/{len(cases)}")
    return 1 if bad else 0


def main(argv) -> int:
    if "--self-test" in argv:
        return self_test()
    if "--stdin-name" in argv:
        name = argv[argv.index("--stdin-name") + 1]
        return report(name, check(sys.stdin.read()))
    roots = [a for a in argv[1:] if not a.startswith("-")]
    if not roots:
        print(__doc__)
        return 2
    rc = 0
    files = []
    for root in roots:
        if os.path.isdir(root):
            for dirpath, dirnames, names in os.walk(root):
                dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
                for name in names:
                    if name.endswith(".swift"):
                        files.append(os.path.join(dirpath, name))
        else:
            files.append(root)
    for path in sorted(files):
        try:
            source = open(path, encoding="utf-8", errors="replace").read()
        except OSError as exc:
            print(f"error: {path}: {exc}", file=sys.stderr)
            return 2
        rc |= report(path, check(source))
    print(f"swift_scope_lint: {len(files)} file(s) scanned, {'FAIL' if rc else 'clean'}")
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
