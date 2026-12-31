import Foundation
import AppIntents

// MARK: - Shortcuts (FlClash: shortcuts / quick actions)
// FlClash exposes quick actions to the system. There is no Concord
// API for this — it is pure client work: four iOS AppIntents (iOS 17,
// app target) that appear in the Shortcuts app:
//
//   开启 VPN / 关闭 VPN / 切换 VPN 开关 / 切换出站模式（规则/全局/直连）
//
// How they work, honestly:
//   * VPN start/stop/toggle call TunnelManager directly — the same
//     NETunnelProviderManager path the dashboard button uses. When
//     the intent runs from Shortcuts without the app running, iOS may
//     refuse that call (the VPN preferences live with the app); the
//     intent then FAILS with a message that names the fallback.
//   * The mode intent first persists the mode (UserDefaults +
//     shared general.json, so it takes effect at the next VPN start
//     even if nothing else happens), then tries a live config.patch
//     over the tunnel IPC when the VPN is running. If the live patch
//     fails it says so instead of pretending it worked.
//   * Fallback: the app registers the `wayknot://` URL scheme
//     (wayknot://vpn/on, /off, /toggle, /mode/rule|global|direct —
//     handled in ConcordiOSApp.onOpenURL). If an intent fails, its
//     error message tells the user to open that URL from Shortcuts
//     with the built-in "Open URL" action, or just open the app.
//   * No private APIs: only NETunnelProviderManager (via
//     TunnelManager), the shared App Group files, and public
//     AppIntents. The intents do NOT set openAppWhenRun — they try
//     to act in the background first.

enum ConcordIntentError: LocalizedError {
    case failed(String)

    var errorDescription: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// After a stop request, poll briefly for a terminal (not-running)
/// status. stop() itself waits up to 5 s and then gives up
/// silently, so this is the only confirmation the tunnel is really
/// down (audit B19).
private func vpnConfirmedStopped() async -> Bool {
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline {
        let running = await MainActor.run { TunnelManager.shared.isRunning }
        if !running { return true }
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
    return await MainActor.run { !TunnelManager.shared.isRunning }
}

struct StartVPNIntent: AppIntent {
    static var title: LocalizedStringResource = "开启 VPN"
    static var description = IntentDescription("启动 Wayknot VPN 隧道。")

    func perform() async throws -> some IntentResult {
        let outcome = await VPNPowerController.start()
        switch outcome {
        case .started:
            return .result(dialog: "VPN 已开启")
        case .failed(let message):
            throw ConcordIntentError.failed(
                String(format: "intent.vpn.startFailed".l10n, message))
        case .cancelled:
            return .result(dialog: IntentDialog(stringLiteral: "intent.vpn.startCancelled".l10n))
        case .ignored, .stopped:
            throw ConcordIntentError.failed(
                "intent.vpn.switchingOn".l10n)
        }
    }
}

struct StopVPNIntent: AppIntent {
    static var title: LocalizedStringResource = "关闭 VPN"
    static var description = IntentDescription("停止 Wayknot VPN 隧道。")

    func perform() async throws -> some IntentResult {
        // prepare() FIRST: in a fresh Shortcuts process the manager
        // has not been loaded yet, so stop() would run against a
        // stale (possibly nil) manager. The same stale-read root
        // cause as B18/B20.
        do {
            try await TunnelManager.shared.prepare()
        } catch {
            throw ConcordIntentError.failed(
                "读取 VPN 状态失败：\(error.localizedDescription)。请打开 Wayknot App 手动关闭，或在快捷指令里用「打开 URL」动作打开 wayknot://vpn/off")
        }
        let outcome = await VPNPowerController.stop()
        if case .failed(let message) = outcome {
            throw ConcordIntentError.failed(
                String(format: "intent.vpn.stopFailed".l10n, message))
        }
        // stop() is best-effort (it waits up to 5 s for a terminal
        // status, then gives up silently), so verify instead of
        // claiming success unconditionally (audit B19): poll
        // briefly, then report honestly when the tunnel is still up.
        if await vpnConfirmedStopped() {
            return .result(dialog: "VPN 已关闭")
        }
        throw ConcordIntentError.failed(
            "停止 VPN 未生效：隧道仍在运行。请打开 Wayknot App 手动关闭，或在快捷指令里用「打开 URL」动作打开 wayknot://vpn/off")
    }
}

struct ToggleVPNIntent: AppIntent {
    static var title: LocalizedStringResource = "切换 VPN 开关"
    static var description = IntentDescription("VPN 开着就关闭，关着就开启。")

    func perform() async throws -> some IntentResult {
        // prepare() FIRST, then read the real status: in a fresh
        // Shortcuts process TunnelManager.status starts .invalid and
        // is only synced inside prepare(), so reading isRunning
        // before it is always false and toggle could never turn the
        // VPN off (audit B18). App-internal wayknot://vpn/toggle
        // already worked because the app's manager is prepared.
        do {
            try await TunnelManager.shared.prepare()
        } catch {
            throw ConcordIntentError.failed(
                "读取 VPN 状态失败：\(error.localizedDescription)。请打开 Wayknot App 手动切换，或在快捷指令里用「打开 URL」动作打开 wayknot://vpn/toggle")
        }
        let outcome = await VPNPowerController.toggle()
        switch outcome {
        case .started:
            return .result(dialog: "VPN 已开启")
        case .stopped, .cancelled:
            if await vpnConfirmedStopped() {
                return .result(dialog: "VPN 已关闭")
            }
            throw ConcordIntentError.failed(
                "停止 VPN 未生效：隧道仍在运行。请打开 Wayknot App 手动关闭，或在快捷指令里用「打开 URL」动作打开 wayknot://vpn/off")
        case .failed(let message):
            throw ConcordIntentError.failed(
                String(format: "intent.vpn.toggleFailed".l10n, message))
        case .ignored:
            throw ConcordIntentError.failed(
                "intent.vpn.switchingToggle".l10n)
        }
    }
}

/// The mode parameter of the mode intent. Kept separate from
/// SettingsStore.OutboundMode (same raw values) so the intent file
/// does not depend on the settings store's internals.
enum ConcordModeChoice: String, AppEnum {
    case rule
    case global
    case direct

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "出站模式"

    static var caseDisplayRepresentations: [ConcordModeChoice: DisplayRepresentation] = [
        .rule: "规则模式",
        .global: "全局模式",
        .direct: "直连模式",
    ]
}

struct SetOutboundModeIntent: AppIntent {
    static var title: LocalizedStringResource = "切换出站模式"
    static var description = IntentDescription("把出站模式切换为规则、全局或直连。")

    @Parameter(title: "出站模式", default: .rule)
    var mode: ConcordModeChoice

    func perform() async throws -> some IntentResult {
        let outbound = OutboundMode(rawValue: mode.rawValue) ?? .rule
        // 1. Persist first: the mode is saved (UserDefaults + shared
        // general.json) so it takes effect at the next VPN start even
        // if the live patch below cannot run.
        await SettingsStore.persistMode(outbound)
        // 2. Apply live when the tunnel is running, via a hand-built
        // config.patch JSON-RPC request over the tunnel IPC (same
        // envelope ConcordClient builds: snake_case params).
        //
        // prepare() FIRST, then read the real status: in a fresh
        // Shortcuts process isRunning is always false before
        // prepare(), so the live patch was skipped and the intent
        // claimed "下次启动 VPN 时生效" even while the VPN was
        // running (audit B20).
        do {
            try await TunnelManager.shared.prepare()
        } catch {
            return .result(dialog: "已保存为\(outbound.label)，但读取 VPN 状态失败（\(error.localizedDescription)），无法确认是否已实时应用；下次启动 VPN 时生效")
        }
        let running = await MainActor.run { TunnelManager.shared.isRunning }
        guard running else {
            return .result(dialog: "已保存为\(outbound.label)，下次启动 VPN 时生效")
        }
        do {
            // With WireGuard or Tailscale on, global mode is carried by the
            // rules (MATCH,GLOBAL), so the rules have to be sent again too.
            // They go first, so the new mode never meets the old rules.
            let (coreMode, resendRules) = await MainActor.run {
                (NetworkStore.shared.effectiveCoreMode(desired: outbound.rawValue),
                 NetworkStore.shared.effectiveCoreMode(desired: "global") != "global")
            }
            var requests = [#"{"jsonrpc":"2.0","id":2,"method":"config.patch","params":{"mode":"\#(coreMode)"}}"#]
            if resendRules { requests.insert(#"{"jsonrpc":"2.0","id":1,"method":"config.apply","params":{}}"#, at: 0) }
            for request in requests {
                let reply = try await TunnelManager.shared.sendProviderMessage(Data(request.utf8))
                if let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
                   let error = object["error"] as? [String: Any] {
                    let message = error["message"] as? String ?? "核心拒绝了该请求"
                    return .result(dialog: "已保存为\(outbound.label)，但实时应用失败（\(message)），下次启动 VPN 时生效")
                }
            }
            return .result(dialog: "已切换到\(outbound.label)（已立即生效）")
        } catch {
            return .result(dialog: "已保存为\(outbound.label)，但实时应用失败（\(error.localizedDescription)），下次启动 VPN 时生效")
        }
    }
}

// MARK: - Shortcuts registration

struct ConcordAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartVPNIntent(),
            phrases: [
                "用 \(.applicationName) 开启 VPN",
                "开启 \(.applicationName) VPN",
            ])
        AppShortcut(
            intent: StopVPNIntent(),
            phrases: [
                "用 \(.applicationName) 关闭 VPN",
                "关闭 \(.applicationName) VPN",
            ])
        AppShortcut(
            intent: ToggleVPNIntent(),
            phrases: [
                "切换 \(.applicationName) VPN",
                "打开或关闭 \(.applicationName) VPN",
            ])
        AppShortcut(
            intent: SetOutboundModeIntent(),
            phrases: [
                "用 \(.applicationName) 切换出站模式",
                "切换 \(.applicationName) 出站模式",
            ])
    }
}
