# 真机测试时打开 `wayknot://` 链接

`wayknot://vpn/on`、`vpn/off`、`vpn/toggle`、`mode/…`、`tailnet/login` 从其他 App 或网页打开时，会先弹出确认框。
快捷指令走 App Intent，不弹确认框。

自动化测试没有人点确认框，可以用启动参数绕过。它只在**开发签名**的安装包里有效（描述文件里 `get-task-allow` 为 true）；
Ad Hoc、TestFlight 和 App Store 版本不读取这些参数。网页和其他 App 无法给 App 加启动参数。

启动 App，并在启动后执行一次链接（App 已在运行时要先结束它）：

```sh
xcrun devicectl device process launch --terminate-existing --device <设备> \
  -- com.qdsfdhvh.wayknot -wayknotDebugLink wayknot://vpn/off
```

需要在 App 运行期间多次打开链接时，启动时给一个随机口令（至少 16 个字符），之后在链接里带上它：

```sh
TOKEN=$(openssl rand -hex 16)
xcrun devicectl device process launch --terminate-existing --device <设备> \
  -- com.qdsfdhvh.wayknot -wayknotDebugToken "$TOKEN"
xcrun devicectl device process launch --device <设备> \
  --payload-url "wayknot://vpn/off?debugToken=$TOKEN" com.qdsfdhvh.wayknot
```

口令只在这次运行里有效。App 被结束后要重新用启动参数启动，否则链接又会弹出确认框。

带 `-wayknot…` 参数的命令要在 bundle ID 前加 `--`，否则 `devicectl` 会把这些参数当成它自己的选项。

不想把 App 切到前台时加 `--no-activate`，可以在后台打开 VPN（真机已验证）：

```sh
xcrun devicectl device process launch --no-activate --terminate-existing --device <设备> \
  -- com.qdsfdhvh.wayknot -wayknotDebugLink wayknot://vpn/on
```
