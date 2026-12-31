# three_networks_verify

Userspace harness for the proxy / Tailscale / WireGuard combinations. `tools/test_three_networks.py`
compiles `ThreeNetworksFixtures.swift` with the production `StashCompat`, `WireGuardInjection`,
`NetworkRouting` and the extracted `PacketTunnelProvider.composeApplyParams/composePatch`, writes the
compose recipe the extension would send to `config.apply`, and runs it in the real Concord engine.

What is exercised:
- real core `config.apply` compose pipeline (profile source + patch + WireGuard injection + routing plan);
- core DNS resolver (`Engine::dns_query`) with a local DNS server;
- core local mixed-port SOCKS5 entry (TCP flows through the rule engine, proxies, WireGuard and direct);
- real SOCKS5 proxy target, userspace WireGuard peer (gotatun + concord-proxy stack), unreachable nodes,
  wrong hysteria2 passwords/endpoint, runtime re-applies for toggles, url-test health selection.

What is not exercised (and why):
- No system VPN/TUN/gVisor packet path: needs root/NetworkExtension; the harness enters through the
  core's mixed-port inbound instead of a TUN fd. Rules, DNS, outbound and connection handling are shared.
- No real Tailscale login/control server or tsnet data path (the local Go toolchain is 1.22 while tsnet
  needs Go 1.27, so no Tailscale library was built). Tailscale states tested are "enabled, unreachable
  control URL / not logged in", checking that other networks keep working; 100.64.0.7 is expected to
  fail because no node claims it.
- Hysteria2 servers are not started; the 13 hysteria2 wrong-password nodes exercise parse/connect
  failure against a closed UDP endpoint, not the server-side authentication path. VLESS nodes are
  parse/placeholder nodes too; the working proxy is SOCKS5 (explicitly allowed by the task).
- Synthetic profile keeps the 48 proxies / 13 groups / 644 rules shape (33 placeholder VLESS + 13
  hysteria2 + 2 test SOCKS5 nodes), not the user's private profile.
