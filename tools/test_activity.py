#!/usr/bin/env python3
"""Compile the production pure activity aggregation code and run behavior tests."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / 'ConcordiOS/Views/Networks/ActivityView.swift').read_text(encoding='utf-8')
start_marker = '// MARK: - PURE ACTIVITY BEGIN'
end_marker = '// MARK: - PURE ACTIVITY END'
start = source.index(start_marker) + len(start_marker)
end = source.index(end_marker)
pure = source[start:end]

with tempfile.TemporaryDirectory(prefix='concord-activity-') as temporary:
    directory = Path(temporary)
    (directory / 'ActivityPure.swift').write_text('import Foundation\n' + pure, encoding='utf-8')
    binary = directory / 'activity-tests'
    subprocess.run([
        'swiftc', '-swift-version', '5', '-parse-as-library',
        str(ROOT / 'ConcordiOS/Models/Localization.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkRouting.swift'),
        str(ROOT / 'ConcordiOS/Models/NetworkAttribution.swift'),
        str(ROOT / 'ConcordiOS/Models/UsageGrouping.swift'),
        str(ROOT / 'ConcordiOS/Models/UsageJournal.swift'),
        str(directory / 'ActivityPure.swift'),
        str(ROOT / 'tests/ActivityStatsTests.swift'),
        '-o', str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)

activity = (ROOT / 'ConcordiOS/Views/Networks/ActivityView.swift').read_text(encoding='utf-8')
assert 'usageStore.error' in activity and 'Text(usageError)' in activity, 'activity shows whole-read failure reason'
assert 'usageStore.unreadableFiles' in activity and 'usage.unreadableFiles' in activity, 'activity shows unreadable files sentence'
assert 'Text(String(format: "usage.unreadableFiles".l10n, "\(usageStore.unreadableFiles.count)"))' in activity
core = (ROOT / 'ConcordiOS/Views/CoreFeaturesView.swift').read_text(encoding='utf-8')
assert 'Text(String(format: "usage.unreadableFiles".l10n, "\(store.unreadableFiles.count)"))' in core, 'same sentence as CoreFeaturesView'
print('PASS: ActivityView shows unreadable-file and read-error diagnostics')
core = (ROOT / 'ConcordiOS/Views/CoreFeaturesView.swift').read_text(encoding='utf-8')
assert '应用' not in core.split('let dimensions', 1)[1].split('\n', 1)[0], 'no app dimension in usage history'
assert '域名、主机、节点或应用' not in core and '域名、主机、节点' in core, 'search prompt drops 应用'
assert 'iOS 无法识别连接所属 App' not in core, 'app explanation removed'
journal = (ROOT / 'ConcordiOS/Models/UsageJournal.swift').read_text(encoding='utf-8')
assert 'var output = "slot,domain,host,node,direct,up,down' in journal and 'var output = "slot,app' not in journal

app_views = (ROOT / 'ConcordiOS/Views/Networks/ActivityView.swift').read_text(encoding='utf-8')
assert 'UsageAppIcon' not in app_views and 'ActivityAppDetailView' not in app_views, 'activity no longer uses app icons'
connections = (ROOT / 'ConcordiOS/Views/ConnectionsView.swift').read_text(encoding='utf-8')
assert 'ConnectionAppWell' not in connections and 'UsageAppIcon' not in connections, 'connections drops app well/icon'
for swift in (ROOT / 'ConcordiOS').rglob('*.swift'):
    text = swift.read_text(encoding='utf-8')
    assert 'itunes.apple.com' not in text or swift.name == 'MitmModuleParser.swift', f'{swift.name} still references itunes.apple.com'
    assert 'mzstatic.com' not in text or swift.name == 'MitmModuleParser.swift', f'{swift.name} still references mzstatic.com'
launch = (ROOT / 'ConcordiOS/ConcordiOSApp.swift').read_text(encoding='utf-8')
assert 'LegacyAppIconCacheCleanup.schedule()' in launch and 'AppIcons' in launch, 'one-time legacy icon cache cleanup at launch'
print('PASS: activity/usage/connections free of app grouping and icon fetching; cleanup wired')
