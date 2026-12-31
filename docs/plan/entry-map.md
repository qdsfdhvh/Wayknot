# 改版入口对照表（旧入口 → 新位置）

本表按改版前的代码逐项列出全部导航入口，作为改版验收依据。
状态列只写两种：
- **通过**：在模拟器里实际进入/触发过（括号注明环境）。
- **模拟器测不了（仅核对代码）**：只核对代码路径，没有在界面上实际点到（注明原因）。

> 说明：`网络 › 代理`、`网络 › Tailscale`、`网络 › WireGuard`、添加网络、扫码确认、其余流量面板由线程 4 实现；本线程完成时它们仍是占位页，因此这些行标记为「模拟器测不了（仅核对代码）（代理/网络页占位）」。本线程已把路由对象与临时入口留好，待线程 4 接入后再回填实际点击结果。

## 1. 四个主标签

| 旧入口 | 新位置 | 状态 |
|---|---|---|
| 标签：仪表盘 | 标签：首页（现有 DashboardView） | 通过（模拟器） |
| 标签：代理 | 标签：网络 → 代理（NetworksView 内由线程 4 接入） | 模拟器测不了（仅核对代码）（网络页占位） |
| 标签：配置 | 标签：网络 → 代理 → 配置（订阅/配置归代理；NetworksView 内由线程 4 接入） | 模拟器测不了（仅核对代码）（网络页占位） |
| 标签：工具 | 拆分到 设置 / 活动 / 网络 各入口（见下表） | 通过（模拟器：设置、活动新入口） |

## 2. ToolsDestination 每一项（旧 Tools 页）

| 旧入口（ToolsDestination） | 新位置 | 状态 |
|---|---|---|
| `.requests` 请求（ToolsView → ConnectionsView） | 活动 › 完整请求列表 | 通过（模拟器：活动页 › 完整请求列表） |
| `.resources` 资源（ResourcesView） | 设置 › 诊断 › 资源文件 | 通过（模拟器：设置根页行，子页见第 6 节） |
| `.logs` 日志（LogsView，仅日志捕获开启时出现） | 设置 › 诊断 › 日志（沿用 `settingsStore.openLogs` 显示条件） | 模拟器测不了（仅核对代码）（已验证开关联动显示「日志」行及活动页进入日志页；设置页这一行未实际点击） |
| `.theme` 主题（ThemePickerView） | 设置 › 应用 › 主题 | 通过（模拟器：设置根页行） |
| `.iconSets` 图标集（IconSetsView） | 网络 › 代理 › 进阶配置 › 图标集 | 模拟器测不了（仅核对代码）（代理页占位，临时入口 Paginated） |
| `.backup` 备份与恢复（BackupView） | 设置 › 应用 › 备份与恢复 | 通过（模拟器：设置根页行） |
| `.config` 进阶配置（AdvancedConfigView） | 网络 › 代理 › 进阶配置（代理页底部入口；设置临时入口已删除） | 通过（模拟器：临时入口打开进阶配置页；最终位置代理页占位） |
| `.advancedNetwork` 网络（NetworkSettingsView） | 设置 › 隧道 › 隧道参数 | 通过（模拟器：设置根页行） |
| `.advancedDns` DNS（DnsSettingsView） | 设置 › 隧道 › DNS | 通过（模拟器：设置根页行） |
| `.advancedRules` 附加规则（AddedRulesView） | 网络 › 代理 › 进阶配置 › 规则 | 模拟器测不了（仅核对代码）（代理页占位） |
| `.advancedScripts` 脚本（ScriptsView） | 网络 › 代理 › 进阶配置 › 脚本 | 模拟器测不了（仅核对代码）（代理页占位） |
| `.advancedProxies` 自定义代理（CustomProxiesView） | 网络 › 代理 › 进阶配置 › 自定义代理 | 模拟器测不了（仅核对代码）（代理页占位） |
| `.advancedProviders` 规则集/提供方（ProvidersView） | 网络 › 代理 › 进阶配置 › 提供方 | 模拟器测不了（仅核对代码）（代理页占位） |
| `.advancedFilters` 筛选（FiltersView） | 网络 › 代理 › 进阶配置 › 筛选 | 模拟器测不了（仅核对代码）（代理页占位） |
| `.settings` 常规（SettingsView） | 设置 › 应用 › 常规（同时 设置 › 隧道 的按需连接/DNS/隧道参数/局域网访问可直接到达原页；日志捕获、自动运行等仍在 常规 内） | 通过（模拟器：设置根页行） |
| `.disclaimer` 免责声明（DisclaimerView） | 设置 › 其他 › 免责声明 | 通过（模拟器：设置页 › 免责声明） |
| `.developer` 开发者模式（DeveloperView，仅开发者模式开启时出现） | 设置 › 其他 › 开发者模式（沿用 `settingsStore.developerMode` 显示条件） | 模拟器测不了（仅核对代码）（模拟器默认关闭） |
| `.about` 关于（AboutView） | 设置 › 其他 › 关于 | 通过（模拟器：设置页 › 关于） |
| `.shortcuts` 快捷指令（ShortcutsView） | 设置 › 其他 › 快捷指令 | 通过（模拟器：设置根页行） |
| `.tailnet` Tailnet（TailnetView） | 网络 › Tailscale（线程 4 的 TailscalePage；`wayknot://tailnet/login` 也走此路由） | 模拟器测不了（仅核对代码）（网络页占位；深链接流程保留） |
| `.wireguard` WireGuard（WireGuardView，ToolsView 内） | 网络 › WireGuard（线程 4 的 WireGuardPage） | 模拟器测不了（仅核对代码）（网络页占位） |
| `.usageHistory` 持久流量统计（UsageHistoryView） | 活动 › 完整流量统计（保留域名/主机/节点/应用排行、搜索、直连/代理筛选、CSV 导出、记录开关） | 通过（模拟器：活动页 › 完整流量统计） |
| `.coreDiagnostics` 核心诊断（CoreDiagnosticsView） | 设置 › 诊断 › 核心诊断 | 通过（模拟器：设置根页行） |
| `.inboundAccess` 局域网访问控制（InboundAccessView） | 设置 › 隧道 › 局域网访问 | 通过（模拟器：设置根页行） |

## 3. AdvancedConfigView 的每一项

| 旧入口 | 新位置 | 状态 |
|---|---|---|
| 网络（`.advancedNetwork`） | 设置 › 隧道 › 隧道参数（NetworkSettingsView） | 通过（模拟器：设置根页行） |
| DNS（`.advancedDns`） | 设置 › 隧道 › DNS（DnsSettingsView） | 通过（模拟器：设置根页行） |
| 附加规则（`.advancedRules`） | 网络 › 代理 › 进阶配置 › 规则（AddedRulesView）；临时 设置 › 其他 › 代理进阶配置 | 模拟器测不了（仅核对代码）（代理页占位） |
| 脚本（`.advancedScripts`） | 网络 › 代理 › 进阶配置 › 脚本（ScriptsView）；临时 设置 › 其他 › 代理进阶配置 | 模拟器测不了（仅核对代码）（代理页占位） |
| 自定义 › 代理（`.advancedProxies`） | 网络 › 代理 › 进阶配置 › 自定义代理（CustomProxiesView）；临时 设置 › 其他 › 代理进阶配置 | 模拟器测不了（仅核对代码）（代理页占位） |
| 自定义 › 规则集（`.advancedProviders`） | 网络 › 代理 › 进阶配置 › 提供方（ProvidersView）；临时 设置 › 其他 › 代理进阶配置 | 模拟器测不了（仅核对代码）（代理页占位） |
| 自定义 › 筛选（`.advancedFilters`） | 网络 › 代理 › 进阶配置 › 筛选（FiltersView）；临时 设置 › 其他 › 代理进阶配置 | 模拟器测不了（仅核对代码）（代理页占位） |
| 自定义 › 图标集（`.iconSets`） | 网络 › 代理 › 进阶配置 › 图标集（IconSetsView）；临时 设置 › 其他 › 代理进阶配置 | 模拟器测不了（仅核对代码）（代理页占位） |
| MITM › HTTPS 解密开关（MitmEnableToggle） | 网络 › 代理 › 进阶配置 › MITM 开关 | 模拟器测不了（仅核对代码）（代理页占位） |
| MITM › 模块（MitmModulesView） | 网络 › 代理 › 进阶配置 › 模块 | 模拟器测不了（仅核对代码）（代理页占位） |
| MITM › 主机名（MitmHostnameEditorView） | 网络 › 代理 › 进阶配置 › 主机名 | 模拟器测不了（仅核对代码）（代理页占位） |
| MITM › 选项（MitmOptionsView） | 网络 › 代理 › 进阶配置 › 选项 | 模拟器测不了（仅核对代码）（代理页占位） |

## 4. SettingsView 的每一项

| 旧入口（SettingsView 分组/行） | 新位置 | 状态 |
|---|---|---|
| 启动与后台 › 自动运行（toggle） | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 启动与后台 › 按需运行（OnDemandView） | 设置 › 隧道 › 按需连接 | 通过（模拟器：设置根页行） |
| 请求 › 用户代理（UserAgentsView） | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 请求 › 校验 TLS 证书（toggle） | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 入站 › 端口（PortFormSheet） | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 入站 › 局域网代理（allowLan toggle） | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 入站 › 外部控制器 / 密钥 / CORS | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 入站 › 认证 / 账号 / 密码 | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 连接 › 延迟测试超时 | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 连接 › 始终查找进程 | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 连接 › 自动关闭连接 | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 连接 › 仅统计代理流量 | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 内核 › Hosts（HostsView） | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 内核 › 追加系统 DNS | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 内核 › 覆写项（OverrideSectionEditorCard / 添加覆写项） | 设置 › 应用 › 常规（SettingsView 原页） | 模拟器测不了（仅核对代码）（子页内行） |
| 日志与诊断 › 日志捕获（openLogs toggle） | 设置 › 诊断 › 日志捕获（与 SettingsView 原页同一设置） | 通过（模拟器：设置根页 toggle） |

## 5. ProfilesView（配置页）的每个操作

> 整页随「配置」标签并入 网络 › 代理 的「配置」分段（线程 4 的 ProxyPage 接入）。下列操作都由同一个 `ProfilesView` 保留，不改写；本线程未改 ProfilesView。

| 旧入口/操作 | 新位置 | 状态 |
|---|---|---|
| 顶栏更新全部（updateAll） | 网络 › 代理 › 配置 › 顶栏同步 | 模拟器测不了（仅核对代码）（代理页占位） |
| 顶栏排序（reorderSheet） | 网络 › 代理 › 配置 › 顶栏排序 | 模拟器测不了（仅核对代码）（代理页占位） |
| `+` 菜单 › 扫码导入（ScanImportView） | 网络 › 代理 › 配置 › `+` › 扫码导入 | 模拟器测不了（仅核对代码）（代理页占位） |
| `+` 菜单 › 文件导入（FileImportPresenter） | 网络 › 代理 › 配置 › `+` › 文件导入 | 模拟器测不了（仅核对代码）（代理页占位） |
| `+` 菜单 › 链接导入（UnifiedImportView） | 网络 › 代理 › 配置 › `+` › 链接导入 | 模拟器测不了（仅核对代码）（代理页占位） |
| `+` 菜单 › 新建自定义配置（CustomProfileView） | 网络 › 代理 › 配置 › `+` › 新建自定义配置 | 模拟器测不了（仅核对代码）（代理页占位） |
| 空状态「添加配置」菜单 | 网络 › 代理 › 配置 › 空状态添加菜单 | 模拟器测不了（仅核对代码）（代理页占位） |
| 点击 URL/文件配置卡片（激活） | 网络 › 代理 › 配置 › 卡片点击激活 | 模拟器测不了（仅核对代码）（代理页占位） |
| URL/文件卡片长按 › 编辑（EditProfileView） | 网络 › 代理 › 配置 › 长按菜单 › 编辑 | 模拟器测不了（仅核对代码）（代理页占位） |
| URL/文件卡片长按 › 扩展（ExtendConfigView） | 网络 › 代理 › 配置 › 长按菜单 › 扩展 | 模拟器测不了（仅核对代码）（代理页占位） |
| URL 卡片长按 › 同步（sync） | 网络 › 代理 › 配置 › 长按菜单 › 同步 | 模拟器测不了（仅核对代码）（代理页占位） |
| 长按 › 更多 › 运行时配置（ProfilePreviewView） | 网络 › 代理 › 配置 › 长按菜单 › 运行时配置 | 模拟器测不了（仅核对代码）（代理页占位） |
| URL 卡片长按 › 更多 › 复制链接 | 网络 › 代理 › 配置 › 长按菜单 › 复制链接 | 模拟器测不了（仅核对代码）（代理页占位） |
| URL 卡片长按 › 更多 › 二维码（ProfileQRCodeDialog） | 网络 › 代理 › 配置 › 长按菜单 › 二维码 | 模拟器测不了（仅核对代码）（代理页占位） |
| 长按 › 更多 › 导出文件（fileExporter） | 网络 › 代理 › 配置 › 长按菜单 › 导出文件 | 模拟器测不了（仅核对代码）（代理页占位） |
| 长按 › 删除（deleteTarget 确认） | 网络 › 代理 › 配置 › 长按菜单 › 删除 | 模拟器测不了（仅核对代码）（代理页占位） |
| 点击自定义配置卡片（激活） | 网络 › 代理 › 配置 › 自定义卡片点击激活 | 模拟器测不了（仅核对代码）（代理页占位） |
| 自定义卡片长按 › 编辑 | 网络 › 代理 › 配置 › 自定义长按 › 编辑 | 模拟器测不了（仅核对代码）（代理页占位） |
| 自定义卡片长按 › 复制 | 网络 › 代理 › 配置 › 自定义长按 › 复制 | 模拟器测不了（仅核对代码）（代理页占位） |
| 自定义卡片长按 › 删除（deleteCustomTarget 确认） | 网络 › 代理 › 配置 › 自定义长按 › 删除 | 模拟器测不了（仅核对代码）（代理页占位） |
| 配置导入的 age 私钥弹窗 | 网络 › 代理 › 配置 › 文件导入流程 | 模拟器测不了（仅核对代码）（代理页占位） |
| 配置导出的结果横幅/错误弹窗 | 网络 › 代理 › 配置 › 导出流程 | 模拟器测不了（仅核对代码）（代理页占位） |

## 6. 深链接与快捷指令 / App Intents

| 旧入口 | 新位置 | 状态 |
|---|---|---|
| `wayknot://vpn/on` | 保持动作：开启 VPN（不切页） | 模拟器测不了（仅核对代码）（真机 VPN 动作无法在模拟器验证） |
| `wayknot://vpn/off` | 保持动作：关闭 VPN（不切页） | 模拟器测不了（仅核对代码）（真机 VPN 动作无法在模拟器验证） |
| `wayknot://vpn/toggle` | 保持动作：切换 VPN（不切页） | 模拟器测不了（仅核对代码）（真机 VPN 动作无法在模拟器验证） |
| `wayknot://mode/rule` | 保持动作：设置出站模式为规则（不切页） | 模拟器测不了（仅核对代码）（真机核心动作无法在模拟器验证） |
| `wayknot://mode/global` | 保持动作：设置出站模式为全局 | 模拟器测不了（仅核对代码）（真机核心动作无法在模拟器验证） |
| `wayknot://mode/direct` | 保持动作：设置出站模式为直连 | 模拟器测不了（仅核对代码）（真机核心动作无法在模拟器验证） |
| `wayknot://tailnet/login` | 切到 标签：网络 → 打开 Tailscale（路由对象）并启动原浏览器登录流程 | 通过（模拟器：openurl 后切到网络页；Tailscale 页与登录完成需线程 4 / 真机浏览器） |
| `wayknot://tailnet/cancel` | 保持动作：取消登录等待 | 模拟器测不了（仅核对代码）（网络页占位） |
| App Intent：StartVPNIntent（开启 VPN） | 保持有效（动作，不依赖标签） | 模拟器测不了（仅核对代码）（模拟器无 Shortcuts 运行环境） |
| App Intent：StopVPNIntent（关闭 VPN） | 保持有效 | 模拟器测不了（仅核对代码） |
| App Intent：ToggleVPNIntent（切换 VPN） | 保持有效 | 模拟器测不了（仅核对代码） |
| App Intent：SetOutboundModeIntent（规则/全局/直连） | 保持有效 | 模拟器测不了（仅核对代码） |
| Shortcuts 说明页（`ShortcutsView` 展示上述 URL/Intent） | 设置 › 其他 › 快捷指令 | 通过（模拟器：设置根页行） |

## 7. 代码里的程序化跳转

| 旧入口/调用点 | 新位置 | 状态 |
|---|---|---|
| `ContentView.pageView` 四标签 switch | 四标签：`home` = `DashboardView`、`networks` = `NetworksView()`、`activity` = `ActivityView`、`settings` = `SettingsHubView` | 通过（模拟器：四个标签） |
| `DashboardView.onSelectTab(.proxies)`（状态卡/配置卡箭头） | 经 `AppTab` 兼容映射落到 标签：网络（后续线程 3 可改用路由对象打开代理页） | 模拟器测不了（仅核对代码）（DashboardView 归线程 3） |
| `DashboardView.onSelectTab(.profiles)` | 经 `AppTab` 兼容映射落到 标签：网络（配置并入网络 › 代理） | 模拟器测不了（仅核对代码）（DashboardView 归线程 3） |
| `DashboardView` 统计格 → `StatsDestination.live/.recent/.dns`（ContentView overlay） | 保持原 overlay；后续可点入 活动 页对应入口（`ConnectionsView` / `DnsQueriesView`） | 模拟器测不了（仅核对代码）（DashboardView 归线程 3） |
| `DashboardView` 服务状态卡 → `StatsDestination.services`（ServiceStatusSheet overlay） | 保持原 overlay，无旧入口丢失 | 模拟器测不了（仅核对代码）（DashboardView 归线程 3） |
| `DashboardUsageCard` → `UsageHistoryView` sheet | 保留；同时 活动 › 完整流量统计 可直接进入 | 模拟器测不了（仅核对代码）（DashboardView/CoreFeatures 归其他线程） |
| `DashboardTailnetCard` → `TailnetView` sheet | 保留；同时 网络 › Tailscale 仍可进入 | 模拟器测不了（仅核对代码）（网络页占位） |
| `DashboardView` 卡片组选择（`ProxiesView(picker:)` / `ProfilesView(picker:)` sheet） | 保留现有 sheet；不依赖标签 | 模拟器测不了（仅核对代码）（DashboardView 归线程 3） |
| `ProfilesView.navPath` 子页（`ProfileNavDestination`） | 网络 › 代理 › 配置 内部 push | 模拟器测不了（仅核对代码）（代理页占位） |
| `ToolsView.navPath`（旧 Tools 栈） | 不再作为标签；入口全部迁到上表；`ToolsView.swift` 已删除（含旧 ToolsView / WireGuardView / ToolsDestination 旧枚举），入口分别迁到 设置 / 网络 / 活动 | 通过（已核对无残留引用） |
| `NavDepthStore.setDepth(forTab: AppTab.settings.rawValue)` | 设置页 push 时隐藏底栏（与旧 Profiles/Tools 相同机制） | 通过（模拟器：设置子页返回/底栏） |
| `AppRouter`（本线程新增）：打开网络、添加网络、扫码、其余流量、tailnet 登录 | 供首页（线程 3）与深链接使用；`NetworksView`（线程 4）读取并消费 | 模拟器测不了（仅核对代码）（网络页占位） |
| 持久化「上次标签」迁移：旧 0/1/2/3 与旧名称 dashboard/proxies/profiles/tools | 迁移到 0 首页 / 1 网络 / 2 活动 / 3 设置；越界或未知值回退首页 | 通过（模拟器：旧值启动） |

## 8. 本线程新增（原型里的新入口）

| 新入口 | 位置 | 状态 |
|---|---|---|
| 首页（原型新标签） | 标签：首页 | 通过（模拟器） |
| 网络（原型新标签） | 标签：网络（线程 4 实现） | 通过（模拟器：占位页） |
| 活动（原型新标签） | 标签：活动 | 通过（模拟器） |
| 设置（原型新标签） | 标签：设置 | 通过（模拟器） |
| 活动 › 时间范围（今天/7 天/30 天/90 天）、按网络筛选、总流量、堆叠柱状图、各网络流量与占比、最近请求、DNS/HTTP/请求/流量统计入口 | ActivityView | 通过（模拟器：核心交互与各入口） |
| 设置 › 隧道（按需连接/DNS/隧道参数/局域网访问） | SettingsHubView | 通过（模拟器） |
| 设置 › 应用（首页卡片/主题/备份与恢复/常规） | SettingsHubView | 通过（模拟器） |
| 设置 › 应用 › 语言 | SettingsHubView | 模拟器测不了（仅核对代码）（内联菜单行未实际展开选择） |
| 设置 › 诊断（核心诊断/资源文件/日志捕获/日志） | SettingsHubView | 通过（模拟器：核心诊断、资源文件、日志捕获开关；日志页从活动页实际点到） |
| 设置 › 其他（快捷指令/免责声明/关于/临时代理进阶配置） | SettingsHubView | 通过（模拟器） |
| 设置 › 其他 › 开发者模式（仅开关开启时显示） | SettingsHubView | 模拟器测不了（仅核对代码）（模拟器未开启开发者模式） |


## 9. 当前已知问题与整合注意事项

1. **网络页仍是占位**：本分支的 `NetworksView` 是线程 4 的占位 `EmptyView`，所以「网络」标签、`网络 › 代理/配置`、`网络 › Tailscale/WireGuard`、添加网络、扫码确认、其余流量面板在界面上是空白。`AppRouter` 的 `networkRoute`（`.open / .addNetwork / .scan / .rest / .tailscaleLogin`）和 `pendingTab` 已留给线程 4 / 首页消费；外壳用 ZStack 包住每页以保证占位 `EmptyView` 也占满整页宽度。
2. **首页仍是本分支合并时的 `DashboardView`**：线程 3 的首页网络区还在 `feat/ui-home` 开发中（当前中间提交与 2A 的 `NetworkRateStore` 接口不兼容，且不在本线程允许改动的文件范围）。整合时需要：把 `DashboardView(onOpenNetwork:onAddNetwork:onScan:)` 接到 `AppRouter`；同步更新 `SettingsHubView.swift` 里的「首页卡片」编辑页（当前映射的是本分支 `DashboardView` 的旧卡片键；线程 3 新首页改为 `today` 卡并移除 routing/vpn/tailnet 卡后，需改为 `ConcordiOS.dashboard.show.today` 等新键）。
3. **ToolsView 未删除**：本线程未改 `ToolsView.swift`；确认 `ContentView` 已不再渲染 `ToolsView()`，仍被引用的是 `ToolsDestination`（`AdvancedConfigView(navigate:)` 仍在用）以及 `AdvancedConfigView` 迁到设置临时入口。`WireGuardView` 只在 `ToolsView.swift` 内部引用；整合删 `ToolsView` 时需把 `AdvancedConfigView` 的导航闭包改成不依赖 `ToolsDestination`（或保留该枚举）。
4. **免责声明页重复**：原 `DisclaimerView` 是 `ToolsView.swift` 内的 private 类型；为不修改 `ToolsView.swift`，`SettingsHubView.swift` 按原版式放了一个同名私有内容的 `SettingsDisclaimerView`。删除 `ToolsView.swift` 时可合并为一个共享视图。
5. **代理/配置页操作**：第 2 节的 `.advanced*` 最终入口及第 5 节 `ProfilesView` 全部操作仍需线程 4 在 `NetworksView › 代理` 接入后才可点；当前仅验证了临时入口能打开 `AdvancedConfigView` 本身。


## 9. 最终整合复核（feat/wayknot，2026-12-29）

本轮在合并 `feat/ui-wireguard` 与 `feat/ui-shell` 后补充核对：

| 入口/项目 | 结果 | 说明 |
|---|---|---|
| 首页三张网络卡、其余流量、添加网络 | 通过 | Maestro 实际点击进入对应网络页/面板 |
| 首页首次使用四个按钮（浏览器登录/扫码导入/其他方式/添加订阅） | 通过 | 扫码导入直达扫码；其他方式定位 WireGuard；添加订阅定位代理；添加网络打开完整面板 |
| 网络页三网络切换、Proxy/Tailscale/WireGuard 头部卡 | 通过 | 共用 NetworkPresentationRules + NetworkSwitchCoordinator；头部卡统一 NetworkHeaderCard |
| WireGuard 页节点重命名、删除 | 通过 | 模拟器新增节点后重命名为 home2 再删除，列表回到「还没有 WireGuard 节点」 |
| 扫码页无权限状态 | 通过 | 出现「需要相机权限才能扫码」、打开系统设置、从相册选图、直接粘贴链接导入 |
| 相册识别二维码 → 确认页 → 保存 | 通过 | 用示例二维码图片走 `uiPreviewAlbumFile` 识别到确认页并保存节点（写入本地 custom-proxies） |
| 外部 .conf 冷启动打开 | 通过 | 终止 App 后 `simctl openurl file://.../external.conf` 冷启动进入确认页（英文系统语言显示 Confirm WireGuard） |
| 粘贴 .conf | 不通过（自动化未完成确认页跳转） | 粘贴面板可输入完整 .conf 并点击「识别并继续」，但模拟器自动化未弹出确认页；外部 .conf / 相册 / 确认页保存路径已通过 |
| 手动填写 | 模拟器测不了（仅打开面板核对） | 添加面板可进入「手动填写」表单（类型 wireguard、必填字段可见），未在模拟器完成整表提交 |
| 活动页时间范围、网络筛选、应用详情 | 通过 | 7 天 + WireGuard 筛选出 81.9 MB / 应用 office.example；点按应用行进入详情 |
| 设置根页每行 | 通过（部分子页） | 按需连接、DNS、隧道参数、局域网访问、首页卡片、主题、备份与恢复、常规已实际进入；其余行沿用 ui-shell 线程实际点击记录 |
| 首页卡片开关 | 通过（键位对齐） | 编辑页改用 DashboardView 当前实际 11 个键与顺序；逐项开关尚未全部自动化复测 |
| 备份导出 / 恢复选择 | 通过 | 生成备份文件出现「分享备份文件」与 zip 文件名；「选择备份文件…」→「恢复所有数据」打开文件选择器 |
| 最大字号四标签 | 通过 | 首页网段不再从 `/` 中间断开；四标签最大字号截图已复核 |
| 真机 VPN / 真实相机扫码 / 真实 Tailscale 登录 / Shortcuts Intent | 模拟器测不了 | 需要真机与真实账号/隧道 |
