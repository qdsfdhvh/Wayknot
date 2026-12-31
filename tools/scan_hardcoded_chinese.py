#!/usr/bin/env python3
"""List Chinese string literals written directly in UI code.

Scans ConcordiOS/Views and ConcordiOS/Models for string literals that
contain CJK characters, strips comments, excludes logging/diagnostic
call sites, and reports literals that appear in user-interface
constructs (Text, Label, Toggle, Button, navigationTitle,
accessibilityLabel, alert, Section, Picker, TextField, title, etc.).

Usage:
  python3 tools/scan_hardcoded_chinese.py [--json] [--all]
"""
import json
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DIRS = [ROOT / 'ConcordiOS/Views', ROOT / 'ConcordiOS/Models']
CJK = re.compile(r'[\u3400-\u9fff\uf900-\ufaff]')
UI_CTX = re.compile(
    r'\b(?:Text|Label|Toggle|Button|NavigationLink|Link|Picker|TextField|'
    r'SecureField|TextEditor|Menu|Section|LabeledContent|ContentUnavailableView|'
    r'ProgressView|Gauge|Tab|alert|confirmationDialog|navigationTitle|'
    r'navigationBarTitleDisplayMode|accessibilityLabel|accessibilityValue|'
    r'accessibilityHint|placeholder|prompt|message|title|subtitle|header|footer|'
    r'help|footnote|rowTitle|rowSubtitle|emptyTitle|emptyDescription|'
    r'statusText|summary|banner|notice|label|chip)\b')
LOG_CTX = re.compile(
    r'\b(?:print|debugPrint|NSLog|os_log|logger|log|record|recordError|'
    r'Diagnostics|diagnostic|AppCore\.record|ZombieProbeDiagnostics|'
    r'IPLookupDiagnostics|assert|assertionFailure|fatalError|precondition)\b')
AREA_RULES = [
    ('首页', [r'Views/DashboardView\.swift$', r'Views/DashboardSheets\.swift$',
              r'Views/Networks/HomeNetworksView\.swift$']),
    ('网络', [r'Views/Networks/NetworksView\.swift$', r'Views/Networks/ProxyPage\.swift$',
              r'Views/Networks/NetworkUI\.swift$', r'Views/Networks/RestRouteSheet\.swift$']),
    ('WireGuard', [r'Views/Networks/WireGuardPage\.swift$',
                   r'Views/Networks/WireGuardScanConfirmView\.swift$']),
    ('Tailscale', [r'Views/Networks/TailscalePage\.swift$']),
    ('添加网络', [r'Views/Networks/AddNetworkSheet\.swift$']),
    ('活动', [r'Views/Networks/ActivityView\.swift$']),
    ('设置首页', [r'Views/Networks/SettingsHubView\.swift$']),
]
TARGET_FILES = {'ConcordiOS/' + x for x in {
    'Views/DashboardView.swift', 'Views/DashboardSheets.swift',
    'Views/Networks/HomeNetworksView.swift',
    'Views/Networks/NetworksView.swift', 'Views/Networks/ProxyPage.swift',
    'Views/Networks/NetworkUI.swift', 'Views/Networks/RestRouteSheet.swift',
    'Views/Networks/WireGuardPage.swift', 'Views/Networks/WireGuardScanConfirmView.swift',
    'Views/Networks/TailscalePage.swift', 'Views/Networks/AddNetworkSheet.swift',
    'Views/Networks/ActivityView.swift', 'Views/Networks/SettingsHubView.swift',
}}


def strip_comments(src: str) -> str:
    """Replace // and /* */ comments with spaces, preserving newlines and strings."""
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == '"':
            # scan string literal, honoring escapes and \\( interpolation) roughly
            j = i + 1
            while j < n:
                if src[j] == '\\':
                    j += 2
                    continue
                if src[j] == '"':
                    j += 1
                    break
                j += 1
            out.append(src[i:j])
            i = j
            continue
        if c == '/' and i + 1 < n and src[i + 1] == '/':
            j = src.find('\n', i)
            if j == -1:
                j = n
            out.append(' ' * (j - i))
            i = j
            continue
        if c == '/' and i + 1 < n and src[i + 1] == '*':
            j = src.find('*/', i + 2)
            j = n if j == -1 else j + 2
            out.append(''.join('\n' if ch == '\n' else ' ' for ch in src[i:j]))
            i = j
            continue
        out.append(c)
        i += 1
    return ''.join(out)


STRING_RE = re.compile(r'"((?:[^"\\]|\\.)*)"', re.S)


def mask_debug_blocks(src: str) -> str:
    """Hide #if DEBUG ... #else/#endif blocks (previews/sample fixtures are not shipped UI)."""
    lines = src.splitlines(keepends=True)
    out = []
    depth = 0
    for line in lines:
        stripped = line.strip()
        if stripped.startswith('#if') and 'DEBUG' in stripped:
            depth += 1
            out.append('\n' if line.endswith('\n') else '')
            continue
        if depth > 0:
            if stripped.startswith('#if'):
                depth += 1
            elif stripped.startswith('#endif'):
                depth -= 1
            out.append('\n' if line.endswith('\n') else '')
            continue
        out.append(line)
    return ''.join(out)


def scan_file(path: Path):
    raw = path.read_text(encoding='utf-8')
    clean = strip_comments(raw)
    clean = mask_debug_blocks(clean)
    lines = clean.splitlines()
    results = []
    for m in STRING_RE.finditer(clean):
        text = m.group(1)
        if not CJK.search(text):
            continue
        # locate line/column
        start = m.start()
        line_no = clean.count('\n', 0, start) + 1
        line = lines[line_no - 1] if line_no - 1 < len(lines) else ''
        # gather a small statement window (previous non-empty line + current)
        prev = lines[line_no - 2] if line_no >= 2 else ''
        window = prev + '\n' + line
        if LOG_CTX.search(line):
            continue
        if not UI_CTX.search(window):
            continue
        rel = str(path.relative_to(ROOT))
        results.append({'file': rel, 'line': line_no, 'text': text})
    return results


def area_of(rel: str) -> str:
    for name, pats in AREA_RULES:
        if any(re.search(p, rel) for p in pats):
            return name
    if rel.startswith('Views/') or rel.startswith('Models/'):
        return '其他'
    return '其他'


def main():
    as_json = '--json' in sys.argv
    show_all = '--all' in sys.argv
    findings = []
    for d in DIRS:
        for path in sorted(d.rglob('*.swift')):
            findings.extend(scan_file(path))
    by_file = Counter(f['file'] for f in findings)
    by_area = Counter(area_of(f['file']) for f in findings)
    target = [f for f in findings if f['file'] in TARGET_FILES]
    target_by_area = Counter(area_of(f['file']) for f in target)
    if as_json:
        print(json.dumps({
            'total': len(findings),
            'by_file': dict(by_file),
            'by_area': dict(by_area),
            'target_total': len(target),
            'target_by_area': dict(target_by_area),
            'target': target,
            'all': findings,
        }, ensure_ascii=False, indent=2))
        return
    print(f'硬编码中文字面量（界面上下文，已排除注释/日志）：共 {len(findings)} 处，{len(by_file)} 个文件')
    print('按区域：')
    for area, count in sorted(by_area.items(), key=lambda x: (-x[1], x[0])):
        print(f'  {area}: {count}')
    print(f'目标范围（首页/网络/WireGuard/Tailscale/添加网络/活动/设置首页）：共 {len(target)} 处')
    for area in ['首页', '网络', 'WireGuard', 'Tailscale', '添加网络', '活动', '设置首页']:
        print(f'  {area}: {target_by_area.get(area, 0)}')
    print('\n目标范围明细：')
    cur = None
    for f in sorted(target, key=lambda x: (area_of(x['file']) != '首页', x['file'], x['line'], x['text'])):
        if f['file'] != cur:
            cur = f['file']
            print(f'\n[{cur}]')
        print(f"  {f['line']}: {f['text']}")
    if show_all:
        print('\n全部明细：')
        for f in findings:
            print(f"{f['file']}:{f['line']}: {f['text']}")


if __name__ == '__main__':
    main()
