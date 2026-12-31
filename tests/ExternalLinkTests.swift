import Foundation

@main
struct ExternalLinkTests {
    static var failures = 0
    static func check(_ condition: Bool, _ message: String) {
        if !condition { failures += 1; print("FAIL: \(message)") }
    }

    static func profile(getTaskAllow: Bool?) -> Data {
        let entitlements = getTaskAllow.map { "<key>get-task-allow</key><\($0 ? "true" : "false")/>" } ?? ""
        // The way a real one looks: a property list inside signature bytes.
        return Data([0x30, 0x82, 0xFF, 0x00]) + Data("""
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Name</key><string>get-task-allow</string>\
            <key>Entitlements</key><dict>\(entitlements)</dict></dict></plist>
            """.utf8) + Data([0x00, 0xFE, 0x31])
    }

    /// 冷启动的链接要等到界面能显示弹框；两种弹框不能同时出现。
    @MainActor static func prompts() async {
        var pauses = 0
        let turns = PromptTurns(pause: { pauses += 1; await Task.yield() })
        var tries = 0
        let late = await turns.askAboutLink(.vpnOn, attempts: 20, vpnIsOn: { false }) { _ in tries += 1; return tries < 4 ? .notShown : .answered(true) }
        check(late == .vpnOn && tries == 4 && pauses == 3, "a link on a cold start waits for the screen")
        tries = 0
        let never = await turns.askAboutLink(.vpnOn, attempts: 5, vpnIsOn: { false }) { _ in tries += 1; return .notShown }
        check(never == nil && tries == 5, "but not forever")

        // “切换”：弹框写什么就做什么，回答之前状态变了也一样。
        for on in [true, false] {
            var vpnIsOn = on, asked: [ExternalLink.Action] = []
            let agreed = await turns.askAboutLink(.vpnToggle, attempts: 3, vpnIsOn: { vpnIsOn }) { action in
                asked.append(action)
                // 第一次没显示出来；重试之前状态变了，重新写。
                if asked.count == 1 { vpnIsOn.toggle(); return .notShown }
                vpnIsOn.toggle()
                return .answered(true)
            }
            check(asked == (on ? [.vpnOff, .vpnOn] : [.vpnOn, .vpnOff]), "the question names what will happen: \(asked)")
            check(agreed == asked.last, "and that is what happens: \(String(describing: agreed))")
        }
        let refused = await turns.askAboutLink(.vpnToggle, attempts: 1, vpnIsOn: { true }) { _ in .answered(false) }
        check(refused == nil, "cancel does nothing")

        var visible = 0, most = 0, order: [String] = [], release = false
        func show(_ name: String) async -> PromptTurns.Outcome {
            visible += 1; most = max(most, visible); order.append(name)
            while !release { await Task.yield() }
            visible -= 1
            return .answered(true)
        }
        let link = Task { @MainActor in await turns.askAboutLink(.vpnOn, attempts: 1, vpnIsOn: { false }) { _ in await show("link") } }
        while order.isEmpty { await Task.yield() }
        let download = Task { @MainActor in await turns.ask(attempts: 1) { await show("download") } }
        let second = await turns.askAboutLink(.vpnOn, attempts: 1, vpnIsOn: { false }) { _ in await show("second link") }
        check(second == nil, "a second link gets no prompt")
        for _ in 0..<20 { await Task.yield() }
        check(order == ["link"], "the download question waits: \(order)")
        release = true
        let answers = (await link.value, await download.value)
        check(answers.0 == .vpnOn && answers.1 == .answered(true) && most == 1 && order == ["link", "download"], "one at a time: \(order)")
    }

    @MainActor static func main() async {
        let token = "0123456789abcdef"
        let actions: [(String, ExternalLink.Action)] = [
            ("vpn/on", .vpnOn), ("vpn/off", .vpnOff), ("vpn/toggle", .vpnToggle), ("mode/global", .mode("global")),
            ("mode/rule", .mode("rule")), ("mode/direct", .mode("direct")), ("tailnet/login", .tailnetLogin),
        ]
        func decide(_ link: String, _ debug: ExternalLink.DebugAccess = .none) -> ExternalLink.Decision {
            ExternalLink.decide(URL(string: link)!, scheme: "wayknot", debug: debug)
        }
        let arguments = ["Wayknot", "-wayknotDebugToken", token, "-wayknotDebugLink", "wayknot://vpn/off"]
        let development = ExternalLink.DebugAccess(arguments: arguments, isDevelopmentBuild: true)
        let release = ExternalLink.DebugAccess(arguments: arguments, isDevelopmentBuild: false)
        for (path, action) in actions {
            check(decide("wayknot://\(path)") == .confirm(action), "\(path) asks")
            check(decide("wayknot://\(path)?debugToken=\(token)") == .confirm(action), "\(path): a token alone opens nothing")
            check(decide("wayknot://\(path)?debugToken=\(token)", release) == .confirm(action), "\(path): not in other builds")
            check(decide("wayknot://\(path)", development) == .confirm(action), "\(path): still asks without the token")
            check(decide("wayknot://\(path)?debugToken=", development) == .confirm(action), "\(path): empty token")
            check(decide("wayknot://\(path)?debugToken=\(token)x", development) == .confirm(action), "\(path): wrong token")
            check(decide("wayknot://\(path)?debugToken=\(token)", development) == .run(action), "\(path): device test")
        }
        check(decide("wayknot://tailnet/cancel") == .run(.tailnetCancel), "cancel needs no question")
        for link in ["wayknot://vpn", "wayknot://vpn/reset", "wayknot://mode/other", "wayknot://x/on", "https://vpn/on", "wayknot:vpn/on"] {
            check(decide(link, development) == .ignore, "\(link) is ignored")
        }
        check(development.launchLink?.absoluteString == "wayknot://vpn/off" && release.launchLink == nil, "launch link")
        let short = ExternalLink.DebugAccess(arguments: ["-wayknotDebugToken", "123"], isDevelopmentBuild: true)
        check(short.token == nil && decide("wayknot://vpn/off?debugToken=123", short) == .confirm(.vpnOff), "short tokens do not count")
        check(ExternalLink.DebugAccess(arguments: ["-wayknotDebugToken"], isDevelopmentBuild: true).token == nil, "missing value")

        check(ExternalLink.isDevelopmentProfile(profile(getTaskAllow: true)), "development profile")
        check(!ExternalLink.isDevelopmentProfile(profile(getTaskAllow: false)), "ad hoc profile")
        check(!ExternalLink.isDevelopmentProfile(profile(getTaskAllow: nil)), "profile without the entitlement")
        check(!ExternalLink.isDevelopmentProfile(nil), "App Store build")
        check(!ExternalLink.isDevelopmentProfile(Data("get-task-allow true".utf8)), "unreadable profile")
        await prompts()
        print(failures == 0 ? "PASS: external links ask first" : "FAIL: \(failures) checks")
        exit(failures == 0 ? 0 : 1)
    }
}
