#!/usr/bin/env python3
"""Compile the pure usage grouping code and run behavior tests."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix='concord-usage-grouping-') as temporary:
    binary = Path(temporary) / 'usage-grouping-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkAttribution.swift'),
        str(ROOT / 'ConcordiOS/Models/UsageGrouping.swift'),
        str(ROOT / 'ConcordiOS/Models/UsageJournal.swift'),
        str(ROOT / 'tests/UsageGroupingTests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)
