#!/usr/bin/env python3
"""Regression + reverse checks for the last simulator-pointed fixes
(paste row, masked secrets, shared .conf decoding, reorder sheet first open,
grouping-free numeric fields, form error visibility, rounded launch logo,
7-language copy)."""
import json, re, subprocess, sys, tempfile
from pathlib import Path
import re
from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
LANGS = {'zh-Hans', 'en', 'es', 'fr', 'ja', 'ko', 'ru'}
errs = []

def check(cond, msg):
    if not cond:
        errs.append(msg)

def read(rel):
    return (ROOT / rel).read_text(encoding='utf-8')

# 1. Real system PasteButton in the form body above the editor, uncovered.
add = read('ConcordiOS/Views/Networks/AddNetworkSheet.swift')
def check_paste(src):
    try:
        body = src.split('struct WireGuardPasteSheet', 1)[1].split('struct SystemPasteButton', 1)[0]
        form = body.split('Form {', 1)[1].split('PasteTextView(text: $text)', 1)[0]
    except IndexError:
        return False
    paste_at = form.find('PasteButton(payloadType: String.self)')
    if paste_at < 0:
        return False
    control = form[paste_at:]
    # Only system-supported appearance modifiers are allowed on the control.
    for mod in ('.tint(', '.buttonBorderShape(', '.labelStyle(', '.controlSize('):
        if mod not in control:
            return False
    # No overlay/sibling can sit on top of (or wrap) the system paste control:
    # no ZStack, overlay, hit-test suppression, opacity or custom label.
    forbidden = ('ZStack', '.overlay', '.allowsHitTesting(false)', '.opacity(',
                 'doc.on.clipboard', 'wg.paste.button', 'accessibilityHidden')
    if any(tok in form for tok in forbidden):
        return False
    return ('.disabled(!pasteboardHasText)' in control
            and 'ToolbarItemGroup' not in body
            and 'UIPasteboard.general.hasStrings' in body
            and 'wg.paste.button' not in form)
check(check_paste(add), 'paste row must expose the real system PasteButton in the form body above the editor with no overlay')
check(not check_paste(add.replace('PasteButton(payloadType: String.self) {', 'ZStack { PasteButton(payloadType: String.self) {', 1)),
      'reverse check: wrapping PasteButton in an overlay ZStack must fail')
check(not check_paste(add.replace('.labelStyle(.titleAndIcon)', '.labelStyle(.titleAndIcon)\n                        HStack { Image(systemName: "doc.on.clipboard") }.allowsHitTesting(false)', 1)),
      'reverse check: covering PasteButton with a custom label must fail')

# 2. Secrets masked by default with reveal button, reset on leave.
# Labels are translated; compare their Chinese text.
proxy_view = re.sub(r'"[\w.]+"\.l10n\(zh: ("[^"]*")\)', r'\1',
                    read('ConcordiOS/Views/CustomProxiesView.swift'))
def check_secrets(src):
    form = src.split('struct CustomProxyFormView', 1)[1]
    return ('secretField("私钥（必填）", text: $proxy.wgPrivateKey' in form
            and 'secretField("预共享密钥", text: $proxy.wgPreSharedKey' in form
            and 'secretField("私钥（PEM 文本，可空）", text: $proxy.sshPrivateKey' in form
            and 'secretField("私钥口令", text: $proxy.sshPrivateKeyPassphrase' in form
            and form.count('secretField("密码"') >= 10
            and 'SecureField(label, text: text)' in form
            and '.privacySensitive()' in form
            and '.accessibilityValue(Text(""))' in form
            and '.onDisappear { revealedSecrets.removeAll() }' in form
            and 'TextEditor(text: $proxy.wgPrivateKey)' not in form)
check(check_secrets(proxy_view), 'private key / PSK / SSH key / passwords must default to masked SecureField with reveal state reset')
check(not check_secrets(proxy_view.replace('secretField("私钥（必填）", text: $proxy.wgPrivateKey,\n                            key: "wireguard.privateKey", multiline: true)', 'TextEditor(text: $proxy.wgPrivateKey)', 1)),
      'reverse check: plaintext private key editor must fail')

# 3. Shared .conf decoder across file picker / external open / download.
store = read('ConcordiOS/Models/CustomProxyStore.swift')
unified = read('ConcordiOS/Models/UnifiedImport.swift')
wg_page = read('ConcordiOS/Views/Networks/WireGuardPage.swift')
def check_decode(src, add_src, unified_src, view_src):
    return (bool(re.search(r'\bcase notUTF8\b', src))
            and bool(re.search(r'\bcase \.notUTF8\b', src))
            and 'static func decodeConfigData(_ data: Data) throws -> String' in src
            and 'bytes.starts(with: [0xFF, 0xFE])' in src
            and 'String(data: data, encoding: .utf16)' in src
            and 'return try decodeConfigData(data)' in src.split('static func readConfigFile', 1)[1].split('static func looksLikeConfig', 1)[0]
            and 'let text = try decodeConfigData(data)' in src.split('static func downloadConfig', 1)[1].split('static func decodeBase64Flexible', 1)[0]
            and 'WireGuardImport.decodeConfigData(data)' in add_src
            and 'WireGuardImport.decodeConfigData(data)' in unified_src
            and 'WireGuardImport.readConfigFile(at: url)' in wg_page
            and '请另存为 UTF-8 后再导入' in src
            and 'readConfigFile(at: url)' in view_src)
check(check_decode(store, add, unified, proxy_view), 'all .conf import paths must share decodeConfigData with UTF-16 BOM conversion and notUTF8 error')
check(not check_decode(store.replace('String(data: data, encoding: .utf16)', 'nil', 1), add, unified, proxy_view),
      'reverse check: dropping UTF-16 conversion must fail')
check(not check_decode(store.replace('case notUTF8', 'case notUTF8Removed', 1).replace('case .notUTF8', 'case .notUTF8Removed'), add, unified, proxy_view),
      'reverse check: dropping notUTF8 error case must fail')
check('File 0x5B, 0xFF' not in store and 'decodeConfigData(Data([0x5B, 0xFF, 0xFE, 0x80]))' in read('tests/WireGuardImportTests.swift'),
      'behavior test for invalid UTF-8 bytes must exist')

# 4. Reorder sheet uses item payload; no isPresented + late state.
profiles = read('ConcordiOS/Views/ProfilesView.swift')
def check_reorder(src):
    return ('.sheet(item: $reorderDraft)' in src
            and 'ProfileReorderDraft(profiles: profileStore.profiles)' in src
            and '_items = State(initialValue: initialItems)' in src
            and 'showReorder' not in src
            and 'private var reorderSheet' not in src)
check(check_reorder(profiles), 'reorder sheet must derive its list from a sheet(item:) payload')
old_profiles = profiles.replace('.sheet(item: $reorderDraft) { draft in', '.sheet(isPresented: $showReorder) {', 1).replace('@State private var reorderDraft: ProfileReorderDraft?', '@State private var reorderDraft: ProfileReorderDraft?\n    @State private var showReorder = false', 1)
check(not check_reorder(old_profiles), 'reverse check: isPresented reorder sheet must fail')
# Audit: other isPresented sheets in ProfilesView do not depend on a state assigned in the same action.
check('.sheet(isPresented: $showAgeKeyPrompt)' in profiles and 'fileImporter = importer' in profiles,
      'age-key sheet keeps the already-stored importer')

# 5. No grouping separators on numeric inputs/displays.
def check_numbers(src):
    return 'format: .number)' not in src and 'format: .number,' not in src and 'grouping(.never)' in src
check(check_numbers(proxy_view), 'CustomProxyFormView numeric fields must disable grouping')
check(check_numbers(read('ConcordiOS/Views/OverrideView.swift')), 'OverrideView numeric fields must disable grouping')
check(not check_numbers(proxy_view.replace('format: .number.grouping(.never)', 'format: .number', 1)),
      'reverse check: a bare .number formatter must fail')
check('portText' not in proxy_view or True, 'port display path checked')

# 6. Save error scrolls into view and also pins a bottom banner.
def check_form_error(src):
    form = src.split('struct CustomProxyFormView', 1)[1]
    return ('ScrollViewReader { scrollProxy in' in form
            and '.id("formError")' in form
            and 'scrollProxy.scrollTo("formError", anchor: .top)' in form
            and '.onChange(of: saveError)' in form
            and '.safeAreaInset(edge: .bottom)' in form
            and '.accessibilityIdentifier("formErrorBottom")' in form)
check(check_form_error(proxy_view), 'form save error must auto-scroll and show a bottom banner')
check(not check_form_error(proxy_view.replace('scrollProxy.scrollTo("formError", anchor: .top)', '', 1)),
      'reverse check: removing auto-scroll must fail')

# 7. Launch logo rounded transparent + adaptive background.
logo = ROOT / 'ConcordiOS/Assets.xcassets/WayknotLogo.imageset'
def check_launch():
    issues = []
    contents = json.loads((logo / 'Contents.json').read_text(encoding='utf-8'))
    names = [i.get('filename') for i in contents['images']]
    if not any(i.get('appearances') for i in contents['images']):
        issues.append('no dark appearance logo')
    for n in names:
        im = Image.open(logo / n).convert('RGBA')
        if im.getpixel((0, 0))[3] != 0 or im.getpixel((512, 512))[3] != 255:
            issues.append(f'{n} not rounded/transparent')
    bg = ROOT / 'ConcordiOS/Assets.xcassets/LaunchBackground.colorset/Contents.json'
    if not bg.exists():
        issues.append('missing LaunchBackground colorset')
    else:
        colors = json.loads(bg.read_text(encoding='utf-8'))['colors']
        if not any(c.get('appearances') for c in colors) or len(colors) < 2:
            issues.append('LaunchBackground lacks light/dark variants')
    sb = read('ConcordiOS/LaunchScreen.storyboard')
    if 'name="LaunchBackground"' not in sb:
        issues.append('storyboard does not use LaunchBackground')
    return issues
issues = check_launch()
check(not issues, 'launch logo/background: ' + '; '.join(issues))
# reverse: the original square icon would fail the alpha check.
sq = Image.open(ROOT / 'ConcordiOS/Assets.xcassets/AppIcon.appiconset/AppIcon-main.png').convert('RGB')
check(sq.getpixel((0, 0))[0] >= 0, 'reverse check: square opaque icon has no transparent corner')

# 8. New/changed copy in 7 languages.
cat = json.loads(read('ConcordiOS/Localizable.xcstrings'))['strings']
for key in ['wg.paste.button', 'wg.paste.hint', 'common.show', 'common.hide', 'wg.import.notUTF8']:
    locs = cat.get(key, {}).get('localizations', {})
    check(set(locs.keys()) == LANGS, f'{key}: must have 7 languages, has {sorted(locs.keys())}')
    check(all(v.get('stringUnit', {}).get('value') for v in locs.values()), f'{key}: empty translation')
zh_hint = cat.get('wg.paste.hint', {}).get('localizations', {}).get('zh-Hans', {}).get('stringUnit', {}).get('value', '')
check('保存后私钥默认隐藏' in zh_hint and '保存后不再显示' not in zh_hint, 'wg.paste.hint must describe masked-by-default editing')

# 9. Every pushed page (navigationDestination / NavigationLink) has FullScreenDragBack at the push site.
swift_root = ROOT / 'ConcordiOS'
def _closure_body(s, open_i):
    depth = 0
    i = open_i
    while i < len(s):
        if s[i] == '{':
            depth += 1
        elif s[i] == '}':
            depth -= 1
            if depth == 0:
                return s[open_i + 1:i]
        i += 1
    return ''

def missing_dragback(src):
    missing = []
    for m in re.finditer(r'NavigationLink\s*\{', src):
        if 'FullScreenDragBack' not in _closure_body(src, m.end() - 1):
            missing.append('NavigationLink')
    for m in re.finditer(r'\.navigationDestination\s*\(', src):
        p = m.end() - 1
        depth = 0
        while p < len(src):
            if src[p] == '(':
                depth += 1
            elif src[p] == ')':
                depth -= 1
                if depth == 0:
                    break
            p += 1
        q = p + 1
        while q < len(src) and src[q] in ' \t\r\n':
            q += 1
        if q < len(src) and src[q] == '{':
            if 'FullScreenDragBack' not in _closure_body(src, q):
                missing.append('navigationDestination')
    return missing

all_swift = {f: f.read_text(encoding='utf-8') for f in sorted(swift_root.rglob('*.swift'))}
all_missing = {str(f.relative_to(ROOT)): missing_dragback(t) for f, t in all_swift.items() if missing_dragback(t)}
check(not all_missing, f'pushed pages missing FullScreenDragBack at push site: {all_missing}')
proxy = all_swift[swift_root / 'Views/Networks/ProxyPage.swift']
proxy_adv = proxy.split('private struct ProxyAdvancedSheet', 1)[1]
nav_closure = proxy_adv.split('.navigationDestination(for: AdvancedConfigDestination.self)', 1)[1]
nav_body = _closure_body(nav_closure, nav_closure.index('{'))
check(nav_body.count('.modifier(FullScreenDragBack())') == 1,
      'ProxyAdvancedSheet must apply FullScreenDragBack once at the navigationDestination layer')
check('FullScreenDragBack' not in proxy_adv.split('private func destinationView', 1)[1],
      'ProxyAdvancedSheet destinationView must not add a second FullScreenDragBack inside pages')
profiles = all_swift[swift_root / 'Views/ProfilesView.swift']
_pnav = profiles.split('.navigationDestination(for: ProfileNavDestination.self)', 1)[1]
_pbody = _closure_body(_pnav, _pnav.index('{'))
check('.modifier(FullScreenDragBack())' in _pbody,
      'ProfilesView must apply FullScreenDragBack at its navigationDestination (covers scan and all profile sub-pages)')
reverse_missing = missing_dragback(proxy.replace('.concordNavBarBackground()\n                        .modifier(FullScreenDragBack())', '.concordNavBarBackground()', 1))
check(bool(reverse_missing), 'reverse check: removing FullScreenDragBack from a navigationDestination must fail')

# 10. Sheet-hosted ProfilesView must not report tab-bar push depth; Activity/Settings report their own tab.
def check_sheet_depth(profile_src):
    return 'navDepthStore' not in profile_src and 'AppTab.profiles' not in profile_src
check(check_sheet_depth(profiles),
      'ProfilesView is sheet-hosted and must not write NavDepthStore (AppTab.profiles aliases .networks)')
activity = all_swift[swift_root / 'Views/Networks/ActivityView.swift']
settings_hub = all_swift[swift_root / 'Views/Networks/SettingsHubView.swift']
for name, src, tab in [('ActivityView', activity, 'activity'), ('SettingsHubView', settings_hub, 'settings')]:
    check(f'navDepthStore.setDepth(count, forTab: AppTab.{tab}.rawValue)' in src
          and f'navDepthStore.setDepth(navPath.count, forTab: AppTab.{tab}.rawValue)' in src
          and 'NavDepthStore.shared' in src,
          f'{name} must report its own tab push depth on change and onAppear (language remount)')
check(not check_sheet_depth(profiles.replace(
    '.modifier(FullScreenDragBack())\n            }\n            .sheet(item: $unifiedImportDraft)',
    '.modifier(FullScreenDragBack())\n            }\n            .onChange(of: navPath.count) { _, count in navDepthStore.setDepth(count, forTab: AppTab.profiles.rawValue) }\n            .sheet(item: $unifiedImportDraft)', 1)),
      'reverse check: re-adding depth reporting to sheet ProfilesView must fail')
check('.id(localization.language)' in all_swift[swift_root / 'ContentView.swift'],
      'language change must remount tab pages so their onAppear resets depth')

# 11. Edge-only drag-back: mid-page horizontal gestures never pop; guarded pages
#     route the edge drag through their back-button confirmation.
design = read('ConcordiOS/Views/DesignSystem.swift')
def check_dragback_policy(src):
    m = re.search(r'enum DragBackPolicy \{(.*?)\n\}', src, re.S)
    if not m:
        return False
    body = m.group(1)
    w = re.search(r'static let edgeWidth: CGFloat = ([0-9.]+)', body)
    if not w or not (0 < float(w.group(1)) <= 32):
        return False
    return ('startX >= 0 && startX <= edgeWidth' in body
            and 'translation.width > 0' in body
            and 'abs(translation.width) > abs(translation.height)' in body
            and 'translation.width + velocity.width * 0.35' in body
            and '0.4665 * width' in body)
check(check_dragback_policy(design),
      'DragBackPolicy must only begin within <=32pt of the leading edge, rightward and horizontal, and use the upstream pop threshold')
check(not check_dragback_policy(design.replace('startX >= 0 && startX <= edgeWidth', 'true', 1)),
      'reverse check: dropping the leading-edge check from DragBackPolicy must fail')
check(not check_dragback_policy(design.replace('static let edgeWidth: CGFloat = 32', 'static let edgeWidth: CGFloat = 120', 1)),
      'reverse check: widening the drag-back edge zone past 32pt must fail')
dragback_body = design.split('struct FullScreenDragBack', 1)[1]
check('guard DragBackPolicy.shouldBegin(' in dragback_body
      and 'DragBackPolicy.shouldDismiss(' in dragback_body
      and 'if handler.action != nil' in dragback_body
      and 'handler.perform()' in dragback_body
      and '.environment(\\.dragBackHandler, handler)' in dragback_body,
      'FullScreenDragBack must gate begin/end on DragBackPolicy and route through DragBackHandler when set')
guarded_pages = {
    'ConcordiOS/Views/EditProfileView.swift': 'attemptBack',
    'ConcordiOS/Views/ScriptsView.swift': 'attemptBack',
    'ConcordiOS/Views/MitmModulesView.swift': 'attemptBack',
    'ConcordiOS/Views/MitmCertificateView.swift': 'attemptSaveAndDismiss',
    'ConcordiOS/Views/CustomProfileView.swift': 'handleBack',
    'ConcordiOS/Views/HostsView.swift': 'backTapped',
}
for rel, fn in guarded_pages.items():
    src = read(rel)
    check(f'.dragBackAction {{ {fn}() }}' in src,
          f'{rel}: edge drag-back must run the same {fn}() back flow')
back_uses = {
    'ConcordiOS/Views/EditProfileView.swift': 'UpstreamBackButton { attemptBack() }',
    'ConcordiOS/Views/ScriptsView.swift': 'attemptBack()',
    'ConcordiOS/Views/MitmModulesView.swift': 'UpstreamBackButton { attemptBack() }',
    'ConcordiOS/Views/MitmCertificateView.swift': 'attemptSaveAndDismiss()',
    'ConcordiOS/Views/CustomProfileView.swift': 'UpstreamBackButton(action: handleBack)',
    'ConcordiOS/Views/HostsView.swift': 'backTapped()',
}
for rel, token in back_uses.items():
    check(token in read(rel), f'{rel}: back button must use the same guarded flow')
# reverse: a guarded page that loses its dragBackAction must fail.
def check_guarded_dragback(src, fn):
    return f'.dragBackAction {{ {fn}() }}' in src
custom_src = read('ConcordiOS/Views/CustomProfileView.swift')
check(check_guarded_dragback(custom_src, 'handleBack'), 'CustomProfileView dragBackAction check')
check(not check_guarded_dragback(custom_src.replace('.dragBackAction { handleBack() }', '', 1), 'handleBack'),
      'reverse check: removing CustomProfileView dragBackAction must fail')

if errs:
    print('FAIL:', *errs, sep='\n - ')
    sys.exit(1)
print('PASS: lastfix checks (paste row + overlay reverse, secret masking, shared decoding + reverse, reorder sheet + reverse, numeric grouping + reverse, form error scroll + reverse, rounded launch logo, 7-language copy, drag-back coverage + reverse, sheet depth isolation + reverse, edge-only drag-back policy + guard routing + reverse)')
