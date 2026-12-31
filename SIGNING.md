# 签名说明

GitHub Actions 只构建未签名的 IPA。签名需要你自己的 Apple 开发者证书和描述文件，在本地完成。

## 需要的权限

主 App 和 PacketTunnel 扩展的 App ID 与描述文件都要包含：

- Network Extension：`packet-tunnel-provider`
- App Groups：两者使用同一个组
- Access Wi-Fi Information（`com.apple.developer.networking.wifi-info`）

对应的声明在 `ConcordiOS/ConcordiOS.entitlements` 和 `PacketTunnel/PacketTunnel.entitlements`。

## 换成自己的标识

默认值：

| 标识 | 默认值 |
| --- | --- |
| App Bundle ID | `com.qdsfdhvh.wayknot` |
| 扩展 Bundle ID | `com.qdsfdhvh.wayknot.packettunnel` |
| App Group | `group.com.qdsfdhvh.wayknot` |

需要一起修改的文件：

- `ConcordiOS.xcodeproj/project.pbxproj`
- `ConcordiOS/Info.plist`、`PacketTunnel/Info.plist`
- `ConcordiOS/ConcordiOS.entitlements`、`PacketTunnel/PacketTunnel.entitlements`
- `ConcordiOS/Models/AppIdentity.swift`
- `tools/check_app_identity.py`、`tools/sim-preview.sh`
- `ExportOptions.plist`

用 `git grep com.qdsfdhvh` 确认没有遗漏。

## ExportOptions.plist

| 占位值 | 填什么 |
| --- | --- |
| `YOUR_TEAM_ID` | 你的 Team ID |
| `YOUR_APP_PROVISIONING_PROFILE_NAME` | 主 App 描述文件的名称（不是文件名） |
| `YOUR_TUNNEL_PROVISIONING_PROFILE_NAME` | 扩展描述文件的名称 |

`method` 默认是 `ad-hoc`，要和描述文件的类型一致。归档后导出：

    xcodebuild -exportArchive -archivePath <归档路径> -exportOptionsPlist ExportOptions.plist -exportPath <输出目录>

## 不要提交

证书（`.p12`）、描述文件（`.mobileprovision`）和密码都不要提交到仓库。填了真实值的 `ExportOptions.plist` 也不要提交。

已签名的 IPA 里嵌有描述文件，其中包含团队名称和已登记设备的 UDID，不要公开分发。
