# 网络同级改造

代理、Tailscale、WireGuard 是同级的「网络」：各自有开关，各自接管一部分流量，都可以接其余流量。以后加 OpenVPN、EasyTier 这类网络时，只在列表里加一项。
界面以 docs/prototype/three-networks.prototype.html 为准，视觉上贴合原生 iOS 和现有 DesignSystem，不要求逐像素。

## 约定
1. **匹配顺序**：Tailscale（核心固定最先）→ 各网络的具体网段（前缀长的优先，相同时按列表顺序）→ 用户规则与代理规则（仅当其余流量走代理）→ 其余流量。
2. **其余流量** `rest`：`proxy` / `tailscale` / `wireguard` / `direct`，存进 App Group 的 routing-switches.json，可附带 WireGuard 节点名 `restNode`。
   - WireGuard 配置里的 0.0.0.0/0、::/0 只表示「能接其余流量」，不再自动生成 MATCH。
   - `wireguardRoutes` 每一项可带可选 `claims: [String]`（该节点实际接管的网段，来自该节点自己的 `wgClaims` / `effectiveWireGuardClaims`，不按名字从旧路由继承）；没有这个键时取 `allowedIPs` 里前缀不为 0 的部分。`allowedIPs` 保持原样。
   - `routing-switches.json` 保存全部 WireGuard 节点的路由，不因当前订阅过滤。可用节点在应用配置时决定：App 内核心（AppCore）和扩展（PacketTunnelProvider.buildRoutingPlan）都对同一份源配置只分析一次，用同一次分析同时得到注入补丁和 `injectableNodeNames`，规则只为其中节点生成；只有这样才能避免切换/更新订阅后规则指向未注入节点导致整份配置被核心拒绝。
   - 走 WireGuard：一律用 `MATCH,<节点名>`（包括只有 IPv4 的节点，避免 IPv6 悄悄走别处），不按默认路由生成 `IP-CIDR,0.0.0.0/0,<节点名>`。走 Tailscale：需要已选出口节点，最后一条是 `MATCH,TAILSCALE`。走代理：沿用现在的规则 / 全局 / 直连。
   - 所选网络关闭或没配好、节点不存在、所选的 WireGuard 节点当前不可注入、Tailscale 没有出口节点时，实际去向是直连，界面必须显示「直连」，不能继续显示原选择；所选 WireGuard 节点不可用时还要给出原因。
   - NetworkStore 里的过滤只用于显示（`wireGuardUnavailableReasons`、`effectiveRest`、`canTakeRest`），在订阅切换/更新、节点增删后重新计算；不得写回 `routing-switches.json`。
   - 只有代理开着、其余流量走代理且没有任何具体 WireGuard 网段时，输出与改造前完全一致（不覆盖核心模式，baseRules 原样）。
3. **升级不改变行为**：旧的 routing-switches.json 没有 `rest`。WireGuard 已开启、且存在第一个包含 `0.0.0.0/0`（不论有没有 `::/0`）的节点时，迁移为 `wireguard` + 该节点；只有 `::/0` 的节点按 `proxy` 迁移。旧键 proxy / wireguard / wireguardRoutes 继续读写。
4. **规则只写一份**：组装规则的纯函数放在 NetworkRouting.swift，App 和扩展共用，删掉现在两处重复的 `wireGuardFeatureRules`。该文件只依赖 Foundation；旧文件解析与迁移也在这里，两边共用。
5. **WireGuard 不依赖订阅**：没有订阅时也能保存、开启和运行，以 MinimalConfig 为底稿；不在订阅列表里生成一份假配置。应用配置时把节点按补丁注入，不写进订阅文件；节点准备走 `ProfileStore.prepareWireGuardNodes`，打开 WireGuard 时由 NetworkStore 触发准备并在同一次流程里只应用一次配置，失败仍走 NetworkStore 的回滚。旧的订阅文件 bake 路径只保留给非 WireGuard 本地代理和临时校验副本。
6. **扫码、文件、粘贴** 得到的 WireGuard 配置都加进 WireGuard，先进确认页。确认页要填名称；配置含默认路由时询问「只访问内网」或「其余流量也走这里」，默认前者。私钥只显示「已读取」，不进日志。
7. **按网络归类流量**：NetworkAttribution.swift 用连接的出站名称和链路归到某个网络、直连或拦截，是纯函数。归类看最终出站（链路的叶子）：TAILSCALE → Tailscale；WireGuard 节点名 → WireGuard（即使由代理组选中）；DIRECT → 直连；REJECT 类 → 拦截；其余 → 代理。
8. **不丢功能**：原型页面里「原来的入口去了哪里」这张表里的每个旧入口，改版后都要能到达；可自定义的仪表盘卡片保留。
9. 最低支持 iOS 17；颜色只表示流量走了哪个网络，并始终配图标和名称：Tailscale #0a9d7e / 深色 #00a888，WireGuard #6a4ce2 / #9887ef，代理 #ec6236 / #ea6a45，直连 #a3a7b0 / #6d717b。开关、选中态以外的控件用中性色。
10. **开关文件读写安全**：`routing-switches.json` 暂时读不到时仍照常读取 Tailscale 设置和 WireGuard 节点信息；用户点开关前先重读一次该文件，仍读不到则不写入、不拿默认值覆盖原设置；确认文件已损坏（解析失败）时先把原文件备份为 `.bak` 再写入新文件。

## 首页布局（文件状态与速率接口，2026-12-29 用户确定）

- 网络卡片连续排列：Tailscale、WireGuard、代理，中间不插别的东西。
- 「其余流量」一行放在所有网络卡片的最下面，与卡片同宽；左边写「其余流量」，右边是实际去向的图标、名称和右箭头。
- 最左边那股线一直通到这一行，按实际去向着色；每个正在承接流量的网络各有一股线到自己的卡片。代理开着但没有流量会走它时，没有线，显示「待命」。
- 「添加网络」在「其余流量」下面。

（首页线程请按此修改，并同步更新 docs/prototype/three-networks.prototype.html；原型由 #6 修改。）

## 分工
| 线程 | 内容 | 依赖 |
|---|---|---|
| 1 | 基线、骨架、模拟器预览 | — |
| 2 | 底层：NetworkRouting、NetworkStore、迁移、WireGuard 脱离订阅、归类、测试 | 1 |
| 3 | 首页与其余流量面板 | 2 |
| 4 | 网络页（Tailscale、WireGuard、代理）、添加网络、扫码确认 | 2 |
| 5 | 四标签外壳、活动、设置 | 2 |
| 6 | 整合、独立审查、修复、截图对照 | 3 4 5 |

## 每个线程的完成标准
- tools/ 下的测试和 typecheck-ios.sh 全部通过；新逻辑有能失败的测试。
- 模拟器截图自己看过，浅色和深色都有。
- 模拟器不能运行 VPN 扩展：凡是没有在真机上验证的行为，汇报里要写明。
