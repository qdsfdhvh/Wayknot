import Foundation

/// What a `wayknot://` link may do. Any web page or app can open one, so a link
/// that changes the connection is shown to the user first. Shortcuts do not come
/// through here: they run the App Intents in ConcordIntents.swift.
enum ExternalLink {
    enum Action: Equatable {
        case vpnOn, vpnOff, vpnToggle
        /// The mode's raw value.
        case mode(String)
        case tailnetLogin, tailnetCancel
    }

    enum Decision: Equatable {
        case ignore
        case confirm(Action)
        case run(Action)
    }

    /// Device tests open these links without anybody to tap the prompt. They
    /// start the app with a token as launch argument and repeat it in the link.
    /// Links cannot set launch arguments, and only development-signed builds
    /// look at them. See docs/diagnostics/debug-links.md.
    struct DebugAccess {
        static let tokenArgument = "-wayknotDebugToken"
        static let linkArgument = "-wayknotDebugLink"
        static let tokenQuery = "debugToken"
        static let minimumTokenLength = 16

        let token: String?
        /// A link to run once after launch.
        let launchLink: URL?

        static let none = DebugAccess(arguments: [], isDevelopmentBuild: false)

        init(arguments: [String], isDevelopmentBuild: Bool) {
            func value(after name: String) -> String? {
                guard isDevelopmentBuild, let index = arguments.firstIndex(of: name),
                      arguments.indices.contains(index + 1) else { return nil }
                return arguments[index + 1]
            }
            token = value(after: Self.tokenArgument).flatMap { $0.count >= Self.minimumTokenLength ? $0 : nil }
            launchLink = value(after: Self.linkArgument).flatMap(URL.init(string:))
        }

        func allows(_ url: URL) -> Bool {
            guard let token else { return false }
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .contains { $0.name == Self.tokenQuery && $0.value == token } == true
        }
    }

    static func action(of url: URL, scheme: String) -> Action? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        let action = url.pathComponents.dropFirst().first
        switch (url.host, action) {
        case ("vpn", "on"): return .vpnOn
        case ("vpn", "off"): return .vpnOff
        case ("vpn", "toggle"): return .vpnToggle
        case ("mode", let mode?) where ["rule", "global", "direct"].contains(mode): return .mode(mode)
        case ("tailnet", "login"): return .tailnetLogin
        case ("tailnet", "cancel"): return .tailnetCancel
        default: return nil
        }
    }

    /// “切换”在弹框里要写明是开还是关，点“允许”后就做写明的那件事：回答之前状态可能
    /// 已经变了，再按当时的状态切换就会做相反的事。
    static func shown(_ action: Action, vpnIsOn: Bool) -> Action {
        guard action == .vpnToggle else { return action }
        return vpnIsOn ? .vpnOff : .vpnOn
    }

    static func decide(_ url: URL, scheme: String, debug: DebugAccess) -> Decision {
        guard let action = action(of: url, scheme: scheme) else { return .ignore }
        // Only closes a login that is waiting; nothing to protect.
        if action == .tailnetCancel || debug.allows(url) { return .run(action) }
        return .confirm(action)
    }

    /// Whether a provisioning profile is one for development: those let a
    /// debugger attach. App Store builds have no profile at all.
    static func isDevelopmentProfile(_ profile: Data?) -> Bool {
        // The property list is inside a signed container.
        guard let profile,
              let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let list = try? PropertyListSerialization.propertyList(
                from: profile[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let entitlements = list["Entitlements"] as? [String: Any] else { return false }
        return entitlements["get-task-allow"] as? Bool == true
    }

    static let isDevelopmentBuild: Bool = {
        #if targetEnvironment(simulator)
        return true
        #else
        return isDevelopmentProfile(Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) })
        #endif
    }()

    /// The arguments this process was started with, not UserDefaults: those
    /// could have been stored by something else.
    static let debug = DebugAccess(arguments: ProcessInfo.processInfo.arguments,
                                   isDevelopmentBuild: isDevelopmentBuild)
}

/// 所有“先问用户”的弹框排在这里：同一时间只显示一个，界面还没准备好时等它，
/// 不会叠加，也不会静默丢掉。
@MainActor
final class PromptTurns {
    enum Outcome: Equatable {
        case answered(Bool)
        /// 界面还没就绪（冷启动）或正在切换，弹框没有显示出来。
        case notShown
    }

    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var linkPending = false
    private let pause: () async -> Void

    init(pause: @escaping () async -> Void = { try? await Task.sleep(nanoseconds: 500_000_000) }) {
        self.pause = pause
    }

    /// 排队轮到自己后显示；显示不出来就隔一会儿再试，最多 `attempts` 次。
    func ask(attempts: Int, _ show: () async -> Outcome) async -> Outcome {
        if busy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            busy = true
        }
        defer {
            // 直接交给下一个，中间不会被别人插队。
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
        }
        for attempt in 1...max(1, attempts) {
            let outcome = await show()
            if outcome != .notShown { return outcome }
            if attempt < attempts { await pause() }
        }
        return .notShown
    }

    /// 外部链接：同时只留一个，网页反复打开链接不会排出一串弹框。返回用户同意的动作，
    /// 也就是弹框里写的那个；没有同意就是 nil，什么都不做。
    func askAboutLink(_ action: ExternalLink.Action, attempts: Int, vpnIsOn: () async -> Bool,
                      _ show: (ExternalLink.Action) async -> Outcome) async -> ExternalLink.Action? {
        guard !linkPending else { return nil }
        linkPending = true
        defer { linkPending = false }
        var shown = action
        let outcome = await ask(attempts: attempts) {
            // 显示的那一刻才看状态：弹框可能排过队，或等过界面。
            shown = ExternalLink.shown(action, vpnIsOn: await vpnIsOn())
            return await show(shown)
        }
        if outcome == .notShown { NSLog("wayknot link: the question could not be shown") }
        return outcome == .answered(true) ? shown : nil
    }
}
