// 「其余流量走哪里」选择面板。
import SwiftUI

struct RestRouteSheet: View {
    /// 由首页传入时接管选择后的应用动作（首页据此显示「正在应用」）；
    /// 不传时面板自己调用 NetworkStore。
    var onSelect: ((RestRoute) -> Void)? = nil

    @StateObject private var model = NetworkHomeModel()
    @EnvironmentObject private var client: ConcordClient
    @EnvironmentObject private var proxyStore: ProxyStore
    @Environment(\.dismiss) private var dismiss

    private struct Option: Identifiable {
        let route: RestRoute
        let kind: NetworkAttribution.Kind
        let state: NetworkState?

        var id: String {
            switch route {
            case .direct: return "direct"
            case .network(let id): return id.rawValue
            }
        }

        var isAvailable: Bool {
            if route == .direct { return true }
            guard let state else { return false }
            return state.isConfigured && state.canTakeRest
        }
    }

    private var options: [Option] {
        var result: [Option] = []
        let networks = model.snapshot.networks
        var ordered = NetworkID.allCases.filter { $0 != .proxy }
        ordered.append(contentsOf: NetworkID.allCases.filter { $0 == .proxy })
        for id in ordered {
            let state = networks.first(where: { $0.id == id })
            result.append(Option(route: .network(id), kind: .network(id), state: state))
        }
        result.append(Option(route: .direct, kind: .direct, state: nil))
        return result
    }

    private var currentRoute: RestRoute {
        let connected = model.snapshot.networks.contains(where: \.isLive)
        return connected ? model.snapshot.effectiveRest : model.snapshot.selectedRest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("home.rest.title".l10n)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color(.label))
                    .fixedSize(horizontal: false, vertical: true)
                Text("home.rest.subtitle".l10n)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 14)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                        if index > 0 {
                            Rectangle()
                                .fill(NetworkUI.hairline)
                                .frame(height: 1)
                                .padding(.leading, 16)
                        }
                        optionRow(option)
                    }
                }
                .background(ConcordTheme.cardBackground,
                            in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ConcordTheme.pageBackground)
    }

    private func optionRow(_ option: Option) -> some View {
        let selected = option.route == currentRoute
        let available = option.isAvailable
        return Button {
            choose(option.route)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                NetworkIconTile(kind: option.kind, isEnabled: option.state?.isLive ?? true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(NetworkUI.name(for: option.kind))
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(subtitle(for: option))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(Color(.label))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(available ? 1 : 0.45)
        }
        .buttonStyle(UpstreamInkButtonStyle(cornerRadius: 16))
        .disabled(!available)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func subtitle(for option: Option) -> String {
        switch option.route {
        case .direct:
            return "home.rest.directDetail".l10n
        case .network(let id):
            guard let state = option.state else { return "home.rest.unconfigured".l10n }
            if !state.isConfigured {
                return state.unavailableReason ?? "home.rest.unconfigured".l10n
            }
            if !state.canTakeRest {
                return state.unavailableReason ?? "home.rest.unavailable".l10n
            }
            if !state.isEnabled {
                return "home.rest.closedDetail".l10n
            }
            switch id {
            case .tailscale:
                let exit = model.snapshot.tailscaleExitNode.trimmingCharacters(in: .whitespacesAndNewlines)
                if exit.isEmpty { return "home.rest.unavailable".l10n }
                return String(format: "home.rest.tailscaleDetail".l10n, exit)
            case .wireguard:
                let node = model.snapshot.restNode ?? model.snapshot.wireGuardNodes.first?.name ?? ""
                if node.isEmpty { return "home.rest.unavailable".l10n }
                return String(format: "home.rest.wireguardDetail".l10n, node)
            case .proxy:
                if let node = proxyStore.selectedOutbound, !node.isEmpty {
                    return String(format: "home.rest.proxyDetailWithNode".l10n, node)
                }
                return "home.rest.proxyDetail".l10n
            }
        }
    }

    private func choose(_ route: RestRoute) {
        dismiss()
        if let onSelect {
            onSelect(route)
            return
        }
        Task { @MainActor in
            await NetworkStore.shared.selectRest(route, client: client)
        }
    }
}

