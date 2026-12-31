use std::collections::BTreeMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use concord_common::mesh::{MeshClaims, NameClaim};
use concord_common::{CoreOptions, CoreEvent, EventSink, Tasks, TunnelMode};
use concord_config::compose::Recipe;
use concord_engine::{Engine, EngineConfig, GeneralPatch, HostProfile, Platform, ProfileSource, SetupRequest};
use concord_platform::NativePlatform;
use concord_proxy::stack::{Stack, StackConfig};
use gotatun::device::{DeviceBuilder, Peer};
use gotatun::udp::socket::{UdpSocket, UdpSocketFactory};
use gotatun::udp::{UdpTransportFactory, UdpTransportFactoryParams};
use gotatun::x25519::{PublicKey, StaticSecret};
use ipnetwork::IpNetwork;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UdpSocket as TokioUdp};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;

struct QuietSink;
impl EventSink for QuietSink {
    fn enabled(&self) -> bool { false }
    fn publish(&self, _: CoreEvent) {}
}

/// A tailnet the node has joined: a device name, its address and an accepted subnet route.
/// The real node library needs a login; the core asks this instead, before any rule.
struct JoinedTailnet { names: Vec<String>, addrs: Vec<IpAddr>, subnets: Vec<IpNetwork> }
impl JoinedTailnet {
    fn new(spec: &Value) -> Self {
        let list = |key: &str| -> Vec<String> {
            spec[key].as_array().into_iter().flatten().filter_map(|v| v.as_str().map(str::to_string)).collect()
        };
        Self {
            names: list("names"),
            addrs: list("addrs").iter().map(|a| a.parse().unwrap()).collect(),
            subnets: list("subnets").iter().map(|n| n.parse().unwrap()).collect(),
        }
    }
}
#[async_trait::async_trait]
impl MeshClaims for JoinedTailnet {
    fn name(&self, host: &str) -> NameClaim {
        if self.names.iter().any(|n| n == host) { NameClaim::Yes } else { NameClaim::No }
    }
    fn addr(&self, ip: IpAddr) -> Option<Arc<str>> {
        if self.addrs.contains(&ip) { Some(Arc::from("device")) } else { self.subnet(ip) }
    }
    fn subnet(&self, ip: IpAddr) -> Option<Arc<str>> {
        self.subnets.iter().find(|n| n.contains(ip)).map(|n| Arc::from(n.to_string()))
    }
    fn has_subnets(&self) -> bool { !self.subnets.is_empty() }
    async fn answer(&self, _host: &str, _query: &[u8]) -> std::io::Result<Vec<u8>> {
        Err(std::io::ErrorKind::Unsupported.into())
    }
    async fn settled(&self) {}
}

fn key(seed: u8) -> StaticSecret { StaticSecret::from([seed; 32]) }
fn b64(bytes: &[u8]) -> String {
    use base64::Engine;
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

// ---- diagnostics ---------------------------------------------------------
/// The core's warnings, among them the rule and group each failed dial went through.
static WARNINGS: Mutex<Vec<String>> = Mutex::new(Vec::new());
struct Warnings;
impl tracing::Subscriber for Warnings {
    fn enabled(&self, metadata: &tracing::Metadata<'_>) -> bool { *metadata.level() <= tracing::Level::WARN }
    fn new_span(&self, _: &tracing::span::Attributes<'_>) -> tracing::span::Id { tracing::span::Id::from_u64(1) }
    fn record(&self, _: &tracing::span::Id, _: &tracing::span::Record<'_>) {}
    fn record_follows_from(&self, _: &tracing::span::Id, _: &tracing::span::Id) {}
    fn enter(&self, _: &tracing::span::Id) {}
    fn exit(&self, _: &tracing::span::Id) {}
    fn event(&self, event: &tracing::Event<'_>) {
        struct Line(String);
        impl tracing::field::Visit for Line {
            fn record_debug(&mut self, field: &tracing::field::Field, value: &dyn std::fmt::Debug) {
                use std::fmt::Write;
                let _ = write!(self.0, "{}={value:?} ", field.name());
            }
        }
        let mut line = Line(String::new());
        event.record(&mut line);
        WARNINGS.lock().unwrap().push(line.0);
    }
}

/// What a probe that missed `expect` went through, and whether the same request comes right
/// 20, 100, 500 and 2000 ms after the failure.
async fn diagnose(engine: &Arc<Engine>, spec: &Value, mixed: u16, http_port: u16, seen: usize) -> Value {
    let failed_at = Instant::now();
    let groups = views_groups(engine, &["PROXY", "auto", "GLOBAL"]);
    let now = |name: &str| groups[name]["now"].clone();
    let mut diag = json!({
        "warnings": WARNINGS.lock().unwrap().iter().skip(seen).take(8).cloned().collect::<Vec<_>>(),
        "now": {"PROXY": now("PROXY"), "auto": now("auto"), "GLOBAL": now("GLOBAL")},
        "recovered_ms": Value::Null,
    });
    let mut retries = Vec::new();
    for at in [20, 100, 500, 2000] {
        tokio::time::sleep(Duration::from_millis(at).saturating_sub(failed_at.elapsed())).await;
        let started = failed_at.elapsed().as_millis();
        let v = run_probe(engine, "http", spec, mixed, http_port, 4000).await;
        let ok = v["body"] == spec["expect"];
        let auto = views_groups(engine, &["auto"])["auto"]["now"].clone();
        retries.push(json!({"at_ms": started, "body": v["body"], "error": v["error"], "auto": auto}));
        if ok && diag["recovered_ms"].is_null() { diag["recovered_ms"] = json!(started); }
    }
    diag["retries"] = json!(retries);
    diag
}

// ---- fake local servers -------------------------------------------------
async fn serve_http_direct(port: u16, marker: &'static str) {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).await.unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = listener.accept().await {
            tokio::spawn(async move {
                let mut buf = [0u8; 512];
                let _ = tokio::time::timeout(Duration::from_secs(2), s.read(&mut buf)).await;
                let body = format!("{marker}\n");
                let resp = format!("HTTP/1.0 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                let _ = s.write_all(resp.as_bytes()).await;
                let _ = s.shutdown().await;
            });
        }
    });
}

/// Minimal SOCKS5 server that answers CONNECT with `marker` as a fixed HTTP response.
async fn serve_fake_socks(port: u16, marker: &'static str, dns_port: u16, dns_queries: Arc<Mutex<Vec<String>>>) {
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).await.unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = listener.accept().await {
            let dns_queries = dns_queries.clone();
            tokio::spawn(async move {
                let mut head = [0u8; 2];
                if s.read_exact(&mut head).await.is_err() || head[0] != 5 { return; }
                let mut methods = vec![0u8; head[1] as usize];
                if s.read_exact(&mut methods).await.is_err() { return; }
                let _ = s.write_all(&[5, 0]).await;
                let mut req = [0u8; 4];
                if s.read_exact(&mut req).await.is_err() { return; }
                let n = match req[3] { 1 => 4, 3 => { let mut l=[0u8;1]; let _=s.read_exact(&mut l).await; l[0] as usize }, 4 => 16, _ => return };
                let mut rest = vec![0u8; n + 2];
                if s.read_exact(&mut rest).await.is_err() { return; }
                let target_port = u16::from_be_bytes([rest[rest.len()-2], rest[rest.len()-1]]);
                let _ = s.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await;
                if target_port == dns_port {
                    loop {
                        let mut len = [0u8; 2];
                        if s.read_exact(&mut len).await.is_err() { break; }
                        let mut query = vec![0u8; u16::from_be_bytes(len) as usize];
                        if s.read_exact(&mut query).await.is_err() { break; }
                        let Some(ans) = dns_answer(&query, &dns_queries) else { break; };
                        let mut framed = (ans.len() as u16).to_be_bytes().to_vec();
                        framed.extend_from_slice(&ans);
                        if s.write_all(&framed).await.is_err() { break; }
                    }
                    return;
                }
                let mut buf = [0u8; 1024];
                let _ = tokio::time::timeout(Duration::from_millis(500), s.read(&mut buf)).await;
                let body = format!("{marker}\n");
                let resp = format!("HTTP/1.0 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                let _ = s.write_all(resp.as_bytes()).await;
                let _ = s.shutdown().await;
            });
        }
    });
}

static WG_ONLY: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();

fn dns_answer(query: &[u8], queries: &Arc<Mutex<Vec<String>>>) -> Option<Vec<u8>> {
    if query.len() < 12 { return None; }
    let mut pos = 12;
    let mut labels = Vec::new();
    while pos < query.len() && query[pos] != 0 {
        let len = query[pos] as usize;
        pos += 1;
        if pos + len > query.len() { return None; }
        labels.push(String::from_utf8_lossy(&query[pos..pos+len]).to_string());
        pos += len;
    }
    let name = labels.join(".");
    let question_end = (pos + 5).min(query.len());
    queries.lock().unwrap().push(name.clone());
    let qtype = if pos + 3 < query.len() { u16::from_be_bytes([query[pos+1], query[pos+2]]) } else { 1 };
    let ip: Option<[u8; 4]> = match name.as_str() {
        // Only WireGuard reaches this address, so an answer from it proves the way taken.
        name if WG_ONLY.get().is_some_and(|names| names.iter().any(|n| n == name)) => Some([10, 8, 0, 1]),
        "direct.test" | "proxied.test" | "direct-alias.test" | "site.test"
        | "proxy.test" | "wg-endpoint.test" | "tailnet-endpoint.test"
        // The local HTTP page stands in for Tailscale's sign-in page.
        | "login.tailscale.com" => Some([127, 0, 0, 1]),
        "wg.test" => Some([10, 8, 0, 1]),
        "nas.test" => Some([192, 168, 77, 10]),
        "tailscale.test" => Some([100, 64, 0, 7]),
        "controlplane.tailscale.com" | "derp1.tailscale.com" => Some([198, 51, 100, 77]),
        _ => None,
    };
    let mut out = Vec::new();
    out.extend_from_slice(&query[0..2]);
    let (flags, ancount) = if ip.is_some() && qtype == 1 { ([0x81, 0x80], 1u16) } else if ip.is_some() { ([0x81, 0x80], 0u16) } else { ([0x81, 0x83], 0u16) };
    out.extend_from_slice(&flags);
    out.extend_from_slice(&[0, 1]);
    out.extend_from_slice(&ancount.to_be_bytes());
    out.extend_from_slice(&[0, 0, 0, 0]);
    out.extend_from_slice(&query[12..question_end]);
    if let Some(octets) = ip {
        if qtype == 1 {
            out.extend_from_slice(&[0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4]);
            out.extend_from_slice(&octets);
        }
    }
    Some(out)
}

async fn serve_dns(port: u16, queries: Arc<Mutex<Vec<String>>>) {
    let udp = TokioUdp::bind((Ipv4Addr::LOCALHOST, port)).await.unwrap();
    let q = queries.clone();
    tokio::spawn(async move {
        let mut buf = [0u8; 2048];
        while let Ok((n, peer)) = udp.recv_from(&mut buf).await {
            if let Some(ans) = dns_answer(&buf[..n], &q) {
                let _ = udp.send_to(&ans, peer).await;
            }
        }
    });
    let tcp = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).await.unwrap();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = tcp.accept().await {
            let q = queries.clone();
            tokio::spawn(async move {
                loop {
                    let mut len = [0u8; 2];
                    if s.read_exact(&mut len).await.is_err() { break; }
                    let mut query = vec![0u8; u16::from_be_bytes(len) as usize];
                    if s.read_exact(&mut query).await.is_err() { break; }
                    let Some(ans) = dns_answer(&query, &q) else { break; };
                    let mut framed = (ans.len() as u16).to_be_bytes().to_vec();
                    framed.extend_from_slice(&ans);
                    if s.write_all(&framed).await.is_err() { break; }
                }
            });
        }
    });
}

struct Loopback(UdpSocketFactory);
impl UdpTransportFactory for Loopback {
    type Send = UdpSocket;
    type Recv = UdpSocket;
    async fn bind(&mut self, params: &UdpTransportFactoryParams) -> std::io::Result<(UdpSocket, UdpSocket)> {
        let params = UdpTransportFactoryParams { addr: Some(Ipv4Addr::LOCALHOST.into()), ..params.clone() };
        self.0.bind(&params).await
    }
}

/// Userspace WireGuard peer on 127.0.0.1:<port>, serving inner HTTP on port 80 of 10.8.0.1, a home NAS and
/// a 100.64 address of another operator -> "WG-OK".
async fn start_wireguard_peer(port: u16, key_seed: u8) -> (gotatun::device::Device<(Loopback, concord_proxy::stack::StackSend, concord_proxy::stack::StackRecv)>, u16) {
    let server_secret = key(key_seed);
    let client_public = PublicKey::from(&key(key_seed.wrapping_add(1)));
    let tracker = TaskTracker::new();
    let cancel = CancellationToken::new();
    let tasks = Tasks::current(tracker.clone(), cancel.clone());
    let wired = Stack::start_within(&StackConfig {
        addrs: vec![Ipv4Addr::new(10, 8, 0, 1).into(), Ipv4Addr::new(192, 168, 77, 10).into(), Ipv4Addr::new(100, 64, 0, 99).into()],
        mtu: 1408,
        gso: false,
    }, None, &tasks);
    // serve HTTP on inner port 80
    let stack = wired.stack.clone();
    let mut accepted = stack.listen_tcp(80);
    tokio::spawn(async move {
        while let Some(mut stream) = accepted.recv().await {
            tokio::spawn(async move {
                let mut buf = [0u8; 512];
                let _ = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut buf)).await;
                let body = "WG-OK\n";
                let resp = format!("HTTP/1.0 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                let _ = stream.write_all(resp.as_bytes()).await;
                let _ = stream.shutdown().await;
            });
        }
    });
    let peer = Peer::new(client_public)
        .with_allowed_ip(IpNetwork::new("10.8.0.2".parse().unwrap(), 32).unwrap());
    let device = DeviceBuilder::new()
        .with_udp(Loopback(UdpSocketFactory::default()))
        .with_ip_pair(wired.send, wired.recv)
        .with_listen_port(port)
        .with_private_key(server_secret)
        .with_peer(peer)
        .build()
        .await
        .unwrap();
    let actual = device.read(async |d| d.listen_port()).await;
    (device, actual)
}

// ---- SOCKS5 client probes ------------------------------------------------
async fn socks_http(mixed: u16, target: &str, ipv4: Option<[u8;4]>, port: u16) -> Result<String, String> {
    let mut s = tokio::time::timeout(Duration::from_secs(4), TcpStream::connect(("127.0.0.1", mixed)))
        .await.map_err(|_| "connect timeout".to_string())?.map_err(|e| e.to_string())?;
    s.write_all(&[5, 1, 0]).await.map_err(|e| e.to_string())?;
    let mut g = [0u8; 2];
    s.read_exact(&mut g).await.map_err(|e| e.to_string())?;
    if g != [5, 0] { return Err(format!("socks greeting {:?}", g)); }
    let mut req = vec![5, 1, 0];
    if let Some(ip) = ipv4 {
        req.push(1); req.extend_from_slice(&ip);
    } else {
        req.push(3); req.push(target.len() as u8); req.extend_from_slice(target.as_bytes());
    }
    req.extend_from_slice(&port.to_be_bytes());
    s.write_all(&req).await.map_err(|e| e.to_string())?;
    let mut head = [0u8; 4];
    s.read_exact(&mut head).await.map_err(|e| e.to_string())?;
    if head[1] != 0 { return Err(format!("socks reply {head:?}")); }
    let rest = match head[3] { 1 => 6, 4 => 18, 3 => { let mut l=[0u8;1]; s.read_exact(&mut l).await.map_err(|e| e.to_string())?; l[0] as usize + 2 }, _ => return Err("bad atyp".into()) };
    let mut tail = vec![0u8; rest];
    s.read_exact(&mut tail).await.map_err(|e| e.to_string())?;
    s.write_all(format!("GET / HTTP/1.0\r\nHost: {target}\r\n\r\n").as_bytes()).await.map_err(|e| e.to_string())?;
    let mut out = Vec::new();
    tokio::time::timeout(Duration::from_secs(4), s.read_to_end(&mut out)).await.map_err(|_| "read timeout".to_string())?.map_err(|e| e.to_string())?;
    let text = String::from_utf8_lossy(&out).to_string();
    if let Some(body) = text.split("\r\n\r\n").nth(1) {
        Ok(body.trim().to_string())
    } else {
        Err(format!("no http body: {}", text.chars().take(60).collect::<String>()))
    }
}

fn views_groups(engine: &Arc<Engine>, names: &[&str]) -> Value {
    let views = engine.proxy_views();
    let mut out = serde_json::Map::new();
    for (name, view) in views.proxies.iter() {
        if !names.iter().any(|n| *n == name.as_ref()) { continue; }
        if let concord_engine::ProxyView::Group(g) = view {
            out.insert(name.to_string(), json!({"now": g.now, "all": g.all, "kind": g.kind, "fixed": g.fixed}));
        }
    }
    Value::Object(out)
}

async fn run_probe(engine: &Arc<Engine>, kind: &str, arg: &Value, mixed: u16, http_port: u16, deadline_ms: u64) -> Value {
    let started = Instant::now();
    let deadline = Duration::from_millis(deadline_ms);
    match kind {
        "dns" => {
            let name = arg["name"].as_str().unwrap_or("proxied.test");
            match tokio::time::timeout(deadline, engine.dns_query(name, "A")).await {
                Ok(Ok(v)) => json!({"ok": !v.answers.is_empty(), "ms": started.elapsed().as_millis(), "answers": v.answers.iter().map(|r| r.data.clone()).collect::<Vec<_>>(), "rcode": v.rcode}),
                Ok(Err(e)) => json!({"ok": false, "ms": started.elapsed().as_millis(), "error": e.to_string()}),
                Err(_) => json!({"ok": false, "ms": started.elapsed().as_millis(), "error": "timeout"}),
            }
        }
        "http" => {
            let target = arg["target"].as_str().unwrap_or("direct.test");
            let ip = arg["ip"].as_str().and_then(|s| s.parse::<Ipv4Addr>().ok()).map(|ip| ip.octets());
            let port = arg["port"].as_u64().unwrap_or(http_port as u64) as u16;
            match tokio::time::timeout(deadline, socks_http(mixed, target, ip, port)).await {
                Ok(Ok(body)) => json!({"ok": true, "ms": started.elapsed().as_millis(), "body": body}),
                Ok(Err(e)) => json!({"ok": false, "ms": started.elapsed().as_millis(), "error": e}),
                Err(_) => json!({"ok": false, "ms": started.elapsed().as_millis(), "error": "timeout"}),
            }
        }
        "groups" => json!({"ok": true, "ms": started.elapsed().as_millis(), "groups": views_groups(engine, &["PROXY", "auto", "G1", "G2", "G3", "G4", "G5", "G6"]), "selections": engine.selections()}),
        "watch" => {
            let group = arg["group"].as_str().unwrap_or("auto");
            let until = arg["until"].as_str().unwrap_or("");
            let watch_ms = arg["ms"].as_u64().unwrap_or(12000);
            let begin = Instant::now();
            let mut first: Option<(String, u128)> = None;
            let mut changed: Option<(String, u128)> = None;
            let mut last = String::new();
            loop {
                let now = views_groups(engine, &[group]);
                let current = now.get(group).and_then(|g| g["now"].as_str()).unwrap_or("").to_string();
                if first.is_none() { first = Some((current.clone(), begin.elapsed().as_millis())); last = current.clone(); }
                if !until.is_empty() && current == until && changed.is_none() {
                    changed = Some((current.clone(), begin.elapsed().as_millis()));
                    if current != last { last = current; }
                }
                if begin.elapsed().as_millis() as u64 >= watch_ms { break; }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            let final_now = views_groups(engine, &[group]).get(group).cloned().unwrap_or(Value::Null);
            json!({"ok": true, "ms": begin.elapsed().as_millis(), "first": first, "reached": changed, "final": final_now})
        }
        _ => json!({"ok": false, "error": format!("unknown probe kind {kind}")}),
    }
}

async fn patch_mode(engine: &Arc<Engine>, mode: &str) {
    let mode = TunnelMode::ALL.into_iter().find(|m| format!("{m:?}").to_lowercase() == mode).unwrap();
    engine.update(GeneralPatch { mode: Some(mode), ..Default::default() }.into()).await.unwrap();
}

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() {
    tracing::subscriber::set_global_default(Warnings).unwrap();
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 2 { eprintln!("usage: three-networks-verify <scenario.json>"); std::process::exit(2); }
    let scenario: Value = serde_json::from_str(&std::fs::read_to_string(&args[1]).unwrap()).unwrap();
    let ports = &scenario["ports"];
    let http_port = ports["http"].as_u64().unwrap() as u16;
    let socks_port = ports["socks"].as_u64().unwrap() as u16;
    let dns_port = ports["dns"].as_u64().unwrap() as u16;
    let wg_port = ports["wg"].as_u64().unwrap() as u16;
    let mixed_port = ports["mixed"].as_u64().unwrap() as u16;

    let wg_only = scenario["wgOnlyNames"].as_array().into_iter().flatten();
    WG_ONLY.set(wg_only.filter_map(|n| n.as_str().map(str::to_string)).collect()).unwrap();
    serve_http_direct(http_port, "DIRECT-OK").await;
    let dns_queries = Arc::new(Mutex::new(Vec::new()));
    let proxy_dns_queries = Arc::new(Mutex::new(Vec::new()));
    serve_dns(dns_port, dns_queries.clone()).await;
    serve_fake_socks(socks_port, "PROXY-OK", dns_port, proxy_dns_queries.clone()).await;
    let tailnet = scenario["tailnet"].is_object().then(|| JoinedTailnet::new(&scenario["tailnet"]));
    if tailnet.is_some() {
        serve_fake_socks(ports["tailnet"].as_u64().unwrap() as u16, "TAILNET-OK", dns_port, proxy_dns_queries.clone()).await;
    }

    let wg_key_seed = scenario["wgKeySeed"].as_u64().unwrap_or(1) as u8;
    let wg_enabled_server = scenario["startWgPeer"].as_bool().unwrap_or(true);
    let (_wg_device, wg_actual_port) = if wg_enabled_server {
        let (device, actual) = start_wireguard_peer(wg_port, wg_key_seed).await;
        (Some(device), Some(actual))
    } else {
        // silent UDP socket: receives and never replies
        let sock = TokioUdp::bind((Ipv4Addr::LOCALHOST, wg_port)).await.unwrap();
        tokio::spawn(async move {
            let mut buf = [0u8; 2048];
            loop { if sock.recv_from(&mut buf).await.is_err() { break; } }
        });
        (None, None)
    };
    // allow tests to kill the SOCKS proxy mid-run by a flag file
    let socks_kill_file = scenario["killSocksFlag"].as_str().map(|s| s.to_string());

    let home = scenario["home"].as_str().unwrap().to_string();
    let joined = tailnet.is_some();
    let config = EngineConfig {
        sink: Arc::new(QuietSink),
        host: HostProfile::native(),
        platform: Arc::new(NativePlatform::new()),
    };
    let engine = match tailnet {
        Some(tailnet) => Engine::with_mesh(config, Arc::new(tailnet)),
        None => Engine::new(config),
    };
    let init = engine.init_async(&home, 0).await;
    let mut result = json!({
        "name": scenario["name"],
        "init": init.as_ref().map_err(|e| e.to_string()).ok().map(|_| "ok"),
        "wgPort": wg_actual_port,
        "socksPort": socks_port,
        "steps": [],
    });
    if init.is_err() {
        println!("{}", serde_json::to_string(&result).unwrap());
        return;
    }

    let steps = scenario["steps"].as_array().cloned().unwrap_or_default();
    let mut steps_out = Vec::new();
    for (idx, step) in steps.iter().enumerate() {
        let label = step["label"].as_str().unwrap_or("step").to_string();
        let t0 = Instant::now();
        let apply_path = step["apply"].as_str().unwrap();
        let params: Value = serde_json::from_str(&std::fs::read_to_string(apply_path).unwrap()).unwrap();
        let compose = &params["source"]["compose"];
        let mut recipe_json = compose["compose"].clone();
        if joined && let Some(patch) = recipe_json["patch"].as_array_mut() {
            // The profile's TAILSCALE node stands in for the node library.
            patch.retain(|entry| entry["path"] != "/mesh");
        }
        // config.patch {mode} in the order the app sends it around config.apply.
        if let Some(mode) = step["patchBefore"].as_str() { patch_mode(&engine, mode).await; }
        let selected: BTreeMap<String, String> = serde_json::from_value(compose["selection"].clone()).unwrap_or_default();
        let apply_res = match Recipe::from_value(recipe_json) {
            Ok(recipe) => {
                let req = SetupRequest {
                    source: ProfileSource::Recipe(recipe),
                    selected,
                    options: CoreOptions::default(),
                };
                engine.setup(req).await.map_err(|e| e.to_string())
            }
            Err(e) => Err(e.to_string()),
        };
        if apply_res.is_ok() && !engine.is_running() {
            engine.start_listeners().await;
        }
        if let Some(mode) = step["patchAfter"].as_str() { patch_mode(&engine, mode).await; }
        let mut step_out = json!({
            "mode": engine.general().await.map(|g| format!("{:?}", g.mode).to_lowercase()),
            "label": label,
            "apply_ok": apply_res.is_ok(),
            "apply_error": apply_res.as_ref().err(),
            "apply_ms": t0.elapsed().as_millis(),
        });
        if apply_res.is_ok() {
            if let Some(settle) = step["settleMs"].as_u64() {
                tokio::time::sleep(Duration::from_millis(settle)).await;
            }
            // Every apply starts url-test afresh: `auto` is its first member, the dead one,
            // until the first health check is back. 5 s is that check's own timeout.
            if step["awaitAuto"].as_bool() == Some(true) {
                let begin = Instant::now();
                step_out["auto_ready_ms"] = Value::Null;
                while begin.elapsed() < Duration::from_secs(5) {
                    if views_groups(&engine, &["auto"])["auto"]["now"] == "good" {
                        step_out["auto_ready_ms"] = json!(begin.elapsed().as_millis());
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            }
            let probes = step["probes"].as_object().cloned().unwrap_or_default();
            let mut probe_out = serde_json::Map::new();
            for (name, spec) in probes {
                let kind = spec["type"].as_str().unwrap_or("http");
                let deadline_ms = spec["timeoutMs"].as_u64().unwrap_or(6000);
                let seen = WARNINGS.lock().unwrap().len();
                let mut v = run_probe(&engine, kind, &spec, mixed_port, http_port, deadline_ms).await;
                if let Some(expect) = spec.get("expect") && v["body"] != *expect {
                    v["diag"] = diagnose(&engine, &spec, mixed_port, http_port, seen).await;
                }
                probe_out.insert(name, v);
            }
            // diagnostics
            let mtu = engine.proxy_views();
            let group_names: Vec<String> = mtu.proxies.iter().filter_map(|(n, v)| match v {
                concord_engine::ProxyView::Group(_) => Some(n.to_string()), _ => None
            }).collect();
            step_out["probe"] = Value::Object(probe_out);
            step_out["group_names"] = json!(group_names);
            step_out["selections"] = json!(engine.selections());
            step_out["dns_server_queries"] = json!(dns_queries.lock().unwrap().clone());
            step_out["proxy_dns_queries"] = json!(proxy_dns_queries.lock().unwrap().clone());
            step_out["socks_alive"] = json!(socks_kill_file.as_ref().map(|p| !std::path::Path::new(p).exists()).unwrap_or(true));
            let _ = idx;
        }
        steps_out.push(step_out);
    }
    result["steps"] = json!(steps_out);
    engine.shutdown().await;
    drop(_wg_device);
    println!("{}", serde_json::to_string(&result).unwrap());
    // give background tasks a brief moment, then exit explicitly so no server tasks linger
    std::process::exit(0);
}
