#!/usr/bin/env python3
"""Static navigation-stack check for SwiftUI pages.

Rules:
  * A page pushed with NavigationLink / navigationDestination must not own a
    root NavigationStack (one navigation chain = one NavigationStack).
  * A sheet/fullScreenCover that wraps its content in NavigationStack must not
    present a page that owns a root NavigationStack itself (no double stack).
  * Root-stack views are only allowed to be tab roots or sheet-root pages;
    they may never be pushed.

Run with --self-test for synthetic positive/negative checks (reverse checks
prove the checker rejects pushed-with-stack and double-wrapped sheets while
accepting the compliant versions).
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SWIFT_DIRS = [ROOT / "ConcordiOS", ROOT / "PacketTunnel"]

def strip_comments_and_strings(text: str) -> str:
    """Replace comments/string literals with spaces, keeping newlines."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            j = text.find("\n", i)
            if j == -1:
                j = n
            out.append(" " * (j - i))
            i = j
        elif c == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            j = n if j == -1 else j + 2
            out.append("".join("\n" if ch == "\n" else " " for ch in text[i:j]))
            i = j
        elif c == '"':
            j = i + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                    continue
                if text[j] == '"':
                    j += 1
                    break
                j += 1
            out.append('"' + " " * max(0, j - i - 2) + '"' if j - i >= 2 else " " * (j - i))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)

def brace_block(text: str, open_index: int) -> tuple[int, int]:
    """Given index of '{', return (start, end) indices of the balanced block."""
    depth = 0
    i = open_index
    while i < len(text):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return open_index, i + 1
        i += 1
    return open_index, len(text)

def parse_views(files: list[Path]):
    """Return {view_name: {file, line, body_text, root_stack, all_stacks}},
    and a raw stripped text map for destination extraction."""
    views = {}
    stripped = {f: strip_comments_and_strings(f.read_text(encoding="utf-8")) for f in files}
    for f, s in stripped.items():
        for m in re.finditer(r"\bstruct\s+(\w+)\s*:\s*View\b", s):
            name = m.group(1)
            open_i = s.find("{", m.end())
            if open_i < 0:
                continue
            start, end = brace_block(s, open_i)
            body = s[start:end]
            line = s[:m.start()].count("\n") + 1
            bm = re.search(r"\bvar\s+body\s*:\s*some\s+View\s*\{", body)
            root_stack = False
            body_text = ""
            if bm:
                bopen = body.find("{", bm.end() - 1)
                if bopen >= 0:
                    bs, be = brace_block(body, bopen)
                    body_text = body[bs + 1:be - 1]
                    first = re.match(r"\s*([A-Za-z_][A-Za-z0-9_]*)", body_text)
                    root_stack = bool(first and first.group(1) == "NavigationStack")
            # any NavigationStack anywhere in this struct's body
            all_stacks = len(re.findall(r"\bNavigationStack\b", body))
            views[name] = {
                "name": name, "file": f, "line": line, "body_text": body_text,
                "root_stack": root_stack, "all_stacks": all_stacks,
            }
    return views, stripped

def view_refs(text: str, view_names: set[str]) -> set[str]:
    refs = set()
    for name in view_names:
        if re.search(r"\b" + re.escape(name) + r"\b", text):
            refs.add(name)
    return refs

def closure_after(s: str, start: int, must_precede_colon: bool = False) -> str:
    """Return stripped text of the first brace block at/after start (before a
    top-level comma if must_precede_colon is false)."""
    i = start
    while i < len(s) and s[i] in " \t\n\r":
        i += 1
    if i < len(s) and s[i] == "{":
        a, b = brace_block(s, i)
        return s[a + 1:b - 1]
    return ""

def collect_pushed(stripped: dict[Path, str], view_names: set[str]):
    pushed = {}
    for f, s in stripped.items():
        for m in re.finditer(r"\bNavigationLink\b", s):
            pos = m.end()
            # forms:
            #  NavigationLink { Destination } label: { ... }
            #  NavigationLink("title") { Destination }
            #  NavigationLink("title", destination: Destination())  (no closure)
            rest = s[pos:]
            clos = closure_after(s, pos)
            if clos:
                # If label: follows the first closure, it's the destination.
                after = s[pos:].lstrip()
                if after.startswith("{"):
                    for name in view_refs(clos, view_names):
                        pushed.setdefault(name, []).append((f, "NavigationLink"))
                continue
            # NavigationLink("...") { Destination } — find first '{' after a string/parens
            # skip the string literal (represented by "   ") and optional args
            tail = re.match(r'\s*"[^"]*"\s*\)\s*', rest)
            if tail:
                clos = closure_after(s, pos + tail.end())
                if clos:
                    for name in view_refs(clos, view_names):
                        pushed.setdefault(name, []).append((f, "NavigationLink"))
                        continue
            # NavigationLink("...") { ... } with more args before ): find '(' then closing ')' heuristically
            p = rest.find("(")
            if p >= 0 and p < 80:
                depth = 0
                j = pos + p
                while j < len(s):
                    if s[j] == "(":
                        depth += 1
                    elif s[j] == ")":
                        depth -= 1
                        if depth == 0:
                            break
                    j += 1
                if j < len(s):
                    clos = closure_after(s, j + 1)
                    if clos:
                        for name in view_refs(clos, view_names):
                            pushed.setdefault(name, []).append((f, "NavigationLink"))
        for m in re.finditer(r"\.navigationDestination\s*\(", s):
            # skip the (...) arguments to find the trailing closure
            p = s.find("(", m.start())
            depth = 0
            j = p
            while j < len(s):
                if s[j] == "(":
                    depth += 1
                elif s[j] == ")":
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            if j < len(s):
                clos = closure_after(s, j + 1)
                if clos:
                    # resolve destinationView-style helper functions called from the closure
                    for fn in re.findall(r"\b(\w+)\s*\(", clos):
                        fm = re.search(r"\bfunc\s+" + re.escape(fn) + r"\s*\([^)]*\)\s*(?:->[^{]+)?\{", s)
                        if fm:
                            fstart = s.find("{", fm.end() - 1)
                            _, fend = brace_block(s, fstart)
                            clos += "\n" + s[fstart + 1:fend - 1]
                    for name in view_refs(clos, view_names):
                        pushed.setdefault(name, []).append((f, "navigationDestination"))
    return pushed

def sheet_wrappers(stripped: dict[Path, str], view_names: set[str]):
    """Return (wrapped_view_name, file, source) for sheet/fullScreenCover
    contents of the form `{ NavigationStack { SomeView(...) } }`."""
    out = []
    for f, s in stripped.items():
        for m in re.finditer(r"\.(?:sheet|fullScreenCover)\s*(?:\([^}]*?\))?\s*\{", s):
            # locate the trailing closure of the modifier: find the '{' preceding its body
            brace_pos = m.end() - 1
            a, b = brace_block(s, brace_pos)
            body = s[a + 1:b - 1]
            if not re.match(r"\s*NavigationStack\b", body):
                continue
            for name in view_refs(body, view_names):
                out.append((name, f, "NavigationStack wrapper"))
    return out

def analyze(files: list[Path]):
    views, stripped = parse_views(files)
    names = set(views)
    pushed = collect_pushed(stripped, names)
    errs = []
    for name, sites in sorted(pushed.items()):
        v = views.get(name)
        if v and v["root_stack"]:
            for f, how in sites:
                errs.append(f"{name} owns a root NavigationStack but is pushed ({how}, {f.relative_to(ROOT) if f.is_relative_to(ROOT) else f})")
    for name, f, how in sheet_wrappers(stripped, names):
        v = views.get(name)
        if v and v["root_stack"]:
            errs.append(f"{name} owns a root NavigationStack AND is wrapped in NavigationStack in a sheet ({f.relative_to(ROOT) if f.is_relative_to(ROOT) else f})")
    return views, pushed, errs

def self_test():
    # Synthetic check proving the positive (compliant) and negative cases.
    cases = {
        "Good": '''import SwiftUI
struct GoodView: View { var body: some View { Text("ok") } }
struct Host: View {
  var body: some View {
    NavigationStack {
      NavigationLink { GoodView() } label: { Text("go") }
    }
  }
}''',
        "BadStack": '''import SwiftUI
struct BadView: View { var body: some View { NavigationStack { Text("bad") } } }
struct Host: View {
  var body: some View {
    NavigationStack {
      NavigationLink { BadView() } label: { Text("go") }
    }
  }
}''',
        "BadDoubleSheet": '''import SwiftUI
struct SheetView: View { var body: some View { NavigationStack { Text("sheet") } } }
struct Host: View {
  var body: some View {
    Text("host").sheet(isPresented: .constant(true)) { NavigationStack { SheetView() } }
  }
}''',
        "GoodSheet": '''import SwiftUI
struct SheetView: View { var body: some View { Text("sheet") } }
struct Host: View {
  var body: some View {
    Text("host").sheet(isPresented: .constant(true)) { NavigationStack { SheetView() } }
  }
}''',
    }
    import tempfile
    with tempfile.TemporaryDirectory(prefix="nav-check-selftest-") as td:
        for label, src in cases.items():
            f = Path(td) / f"{label}.swift"
            f.write_text(src, encoding="utf-8")
            _, _, errs = analyze([f])
            if label.startswith("Bad"):
                assert errs, f"self-test reverse check failed: {label} should fail"
                print(f"self-test OK: {label} rejected ({errs[0]})")
            else:
                assert not errs, f"self-test positive check failed: {label} should pass: {errs}"
                print(f"self-test OK: {label} accepted")
    print("PASS: navigation-stack self-test (positive + reverse checks)")

def main():
    if "--self-test" in sys.argv:
        self_test()
    files = []
    for d in SWIFT_DIRS:
        if d.exists():
            files.extend(sorted(d.rglob("*.swift")))
    views, pushed, errs = analyze(files)
    if errs:
        print("FAIL: navigation stack violations:")
        for e in errs:
            print(" -", e)
        sys.exit(1)
    root_stacks = sorted(n for n, v in views.items() if v["root_stack"])
    print(f"PASS: {len(views)} views, {len(pushed)} pushed views without root NavigationStack")
    print(f"      root-stack views (tab/sheet roots only): {', '.join(root_stacks)}")
    print(f"      pushed: {', '.join(sorted(pushed))}")
    if "--verbose" in sys.argv:
        for n in sorted(pushed):
            print(f"  pushed {n}: {pushed[n][0][1]}")

if __name__ == "__main__":
    main()
