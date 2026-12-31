//! One WireGuard node applied to the real core, with a fake home behind a userspace
//! WireGuard server: a NAS at 192.168.77.10 and a router (DNS) at 192.168.77.1.
//! Loopback only. Driven by tools/test_wireguard_home_core.py.
use std::collections::BTreeMap;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use concord_common::{CoreOptions, CoreEvent, EventSink, Tasks};
use concord_config::compose::Recipe;
use concord_engine::{Engine, EngineConfig, HostProfile, Platform, ProfileSource, SetupRequest};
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

#[derive(Default)]
struct RecSink { out: Mutex<Vec<String>> }
impl EventSink for RecSink {
    fn enabled(&self) -> bool { true }
    fn publish(&self, e: CoreEvent) {
        let line = match e {
            CoreEvent::Log(l) => { let p = l.payload.to_lowercase(); if p.contains("wireguard") || p.contains("wg-home") || p.contains("handshake") || p.contains("home") { format!("LOG {:?} {}", l.level, l.payload) } else { return } }
            CoreEvent::Request(r) => format!("REQ {}:{} rule={},{} chain={:?} fail={:?}", r.meta.host.to_string(), r.meta.dst_port, r.rule, r.rule_payload, r.chains, r.failure.get()),
            CoreEvent::Dns(d) => format!("DNS {} {} {:?} up={} ans={:?} rcode={} err={}", d.domain, d.qtype, d.initiator, d.upstream, d.answers, d.rcode, d.error),
            _ => return };
        self.out.lock().unwrap().push(line);
    }
}
static FAILS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
static FLIP: AtomicBool = AtomicBool::new(false);
static NAS: Ipv4Addr = Ipv4Addr::new(192, 168, 77, 10);
static ROUTER: Ipv4Addr = Ipv4Addr::new(192, 168, 77, 1);

fn key(seed: u8) -> StaticSecret { StaticSecret::from([seed; 32]) }

// ---- fake local servers -------------------------------------------------
/// Minimal SOCKS5 server that answers CONNECT with a fixed HTTP response ("PROXY-OK").
async fn serve_fake_socks(port: u16, dns_port: u16, dns_queries: Arc<Mutex<Vec<String>>>) {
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
                let body = "PROXY-OK\n";
                let resp = format!("HTTP/1.0 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                let _ = s.write_all(resp.as_bytes()).await;
                let _ = s.shutdown().await;
            });
        }
    });
}

fn dns_answer(query: &[u8], queries: &Arc<Mutex<Vec<String>>>) -> Option<Vec<u8>> {
    if query.len() < 12 { return None; }
    let mut pos = 12; let mut labels = Vec::new();
    while pos < query.len() && query[pos] != 0 {
        let len = query[pos] as usize; pos += 1;
        if pos + len > query.len() { return None; }
        labels.push(String::from_utf8_lossy(&query[pos..pos+len]).to_string()); pos += len;
    }
    let name = labels.join("."); let end = (pos + 5).min(query.len());
    let qtype = u16::from_be_bytes([query[pos+1], query[pos+2]]);
    queries.lock().unwrap().push(format!("{name}/{qtype}"));
    let tunnel_side = queries.lock().unwrap().first().is_some_and(|q| q == "ROUTER");
    let dead = Ipv4Addr::new(198, 51, 100, 1); let lo = Ipv4Addr::LOCALHOST;
    // (A, AAAA, servfail)
    let (a, aaaa, fail) = match name.as_str() {
        "home4.test" => (Some(lo), false, false),
        "home6.test" => (None, true, false),
        "homedual.test" => (Some(dead), true, false),
        "homeflip.test" => (Some(if FLIP.load(Ordering::SeqCst) { lo } else { dead }), false, false),
        "homefail.test" => { let n = FAILS.fetch_add(1, Ordering::SeqCst); (Some(lo), false, n < 8) }
        "nas.home.test" if tunnel_side => (Some(NAS), false, false),
        "naspub.test" => (Some(NAS), false, false),
        _ => (None, false, false),
    };
    let known = a.is_some() || aaaa;
    let mut out = query[0..2].to_vec();
    out.extend_from_slice(if fail { &[0x81, 0x82] } else if known { &[0x81, 0x80] } else { &[0x81, 0x83] });
    let ans: Option<Vec<u8>> = if fail { None } else if qtype == 1 { a.map(|x| x.octets().to_vec()) } else if qtype == 28 && aaaa { Some(std::net::Ipv6Addr::LOCALHOST.octets().to_vec()) } else { None };
    out.extend_from_slice(&[0, 1, 0, ans.is_some() as u8, 0, 0, 0, 0]);
    out.extend_from_slice(&query[12..end]);
    if let Some(ip) = ans { out.extend_from_slice(&[0xc0, 0x0c, 0, qtype as u8, 0, 1, 0, 0, 0, 5, 0, ip.len() as u8]); out.extend_from_slice(&ip); }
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

struct Loopback(UdpSocketFactory, std::net::IpAddr);
impl UdpTransportFactory for Loopback {
    type Send = UdpSocket;
    type Recv = UdpSocket;
    async fn bind(&mut self, params: &UdpTransportFactoryParams) -> std::io::Result<(UdpSocket, UdpSocket)> {
        let params = UdpTransportFactoryParams { addr: Some(self.1), ..params.clone() };
        self.0.bind(&params).await
    }
}

/// Userspace WireGuard peer on 127.0.0.1:<port>, serving inner HTTP 10.8.0.1:80 -> "WG-OK".
async fn start_wireguard_peer(port: u16, key_seed: u8, listen: std::net::IpAddr) -> (gotatun::device::Device<(Loopback, concord_proxy::stack::StackSend, concord_proxy::stack::StackRecv)>, u16) {
    let server_secret = key(key_seed);
    let client_public = PublicKey::from(&key(key_seed.wrapping_add(1)));
    let tracker = TaskTracker::new();
    let cancel = CancellationToken::new();
    let tasks = Tasks::current(tracker.clone(), cancel.clone());
    let wired = Stack::start_within(&StackConfig {
        addrs: vec![Ipv4Addr::new(10, 8, 0, 1).into(), NAS.into(), ROUTER.into()],
        mtu: 1408,
        gso: false,
    }, None, &tasks);
    // serve HTTP on inner 10.8.0.1:80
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
    let mut dns = wired.stack.listen_tcp(53);
    tokio::spawn(async move { while let Some(mut s) = dns.recv().await { tokio::spawn(async move {
        let q = Arc::new(Mutex::new(vec!["ROUTER".to_string()]));
        loop { let mut l=[0u8;2]; if s.read_exact(&mut l).await.is_err() {break;} let mut b=vec![0u8;u16::from_be_bytes(l) as usize]; if s.read_exact(&mut b).await.is_err(){break;}
          let Some(a)=dns_answer(&b,&q) else {break;}; let mut f=(a.len() as u16).to_be_bytes().to_vec(); f.extend_from_slice(&a); if s.write_all(&f).await.is_err(){break;} let _ = s.flush().await; }
    }); } });
    let peer = Peer::new(client_public)
        .with_allowed_ip(IpNetwork::new("10.8.0.2".parse().unwrap(), 32).unwrap());
    let device = DeviceBuilder::new()
        .with_udp(Loopback(UdpSocketFactory::default(), listen))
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
        _ => json!({"ok": false, "error": format!("unknown probe kind {kind}")}),
    }
}

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() {
    let sc: Value = serde_json::from_str(&std::fs::read_to_string(std::env::args().nth(1).unwrap()).unwrap()).unwrap();
    let p = |k: &str| sc["ports"][k].as_u64().unwrap() as u16;
    let q = Arc::new(Mutex::new(Vec::new()));
    serve_dns(p("dns"), q.clone()).await;
    serve_fake_socks(p("socks"), p("dns"), Arc::new(Mutex::new(Vec::new()))).await;
    let listen: std::net::IpAddr = sc["wgListen"].as_str().unwrap_or("127.0.0.1").parse().unwrap();
    let silent_rx = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let mut dev = None;
    if sc["silent"].as_bool().unwrap_or(false) {
        let s = TokioUdp::bind((Ipv4Addr::LOCALHOST, p("wg"))).await.unwrap(); let c = silent_rx.clone();
        tokio::spawn(async move { let mut b=[0u8;2048]; while s.recv_from(&mut b).await.is_ok() { c.fetch_add(1, Ordering::SeqCst); } });
    } else { dev = Some(start_wireguard_peer(p("wg"), 1, listen).await.0); }
    let sink = Arc::new(RecSink::default());
    let engine = Engine::new(EngineConfig { sink: sink.clone(), host: HostProfile::native(), platform: Arc::new(NativePlatform::new()) });
    engine.init_async(sc["home"].as_str().unwrap(), 0).await.unwrap();
    let params: Value = serde_json::from_str(&std::fs::read_to_string(sc["apply"].as_str().unwrap()).unwrap()).unwrap();
    let c = &params["source"]["compose"];
    let applied = match Recipe::from_value(c["compose"].clone()) { Ok(r) => engine.setup(SetupRequest { source: ProfileSource::Recipe(r), selected: BTreeMap::new(), options: CoreOptions::default() }).await.map(|_| ()).map_err(|e| e.to_string()), Err(e) => Err(e.to_string()) };
    engine.start_listeners().await;
    let mut probes = Vec::new();
    for pr in sc["probes"].as_array().unwrap() {
        if let Some(ms) = pr["sleepMs"].as_u64() { tokio::time::sleep(Duration::from_millis(ms)).await; continue; }
        if pr["flip"].as_bool() == Some(true) { FLIP.store(true, Ordering::SeqCst); continue; }
        if pr["reset"].as_bool() == Some(true) { engine.reset_network(); continue; }
        if let Some(name) = pr["dns"].as_str() {
            let r = run_probe(&engine, "dns", &json!({"name": name}), p("mixed"), 80, 4000).await;
            probes.push(json!({"probe": name, "r": r, "events": []}));
            continue;
        }
        let mark = sink.out.lock().unwrap().len();
        let r = run_probe(&engine, "http", pr, p("mixed"), 80, pr["timeoutMs"].as_u64().unwrap_or(7000)).await;
        tokio::time::sleep(Duration::from_millis(150)).await;
        let ev: Vec<String> = sink.out.lock().unwrap()[mark..].to_vec();
        probes.push(json!({"probe": pr["target"], "r": r, "events": ev}));
    }
    let hs = match &dev { Some(d) => { let s = d.read(async |d| d.peers().await).await; json!({"handshake": s[0].stats.last_handshake.is_some(), "rx": s[0].stats.rx_bytes}) }, None => json!({"silentPackets": silent_rx.load(Ordering::SeqCst)}) };
    println!("{}", json!({"name": sc["name"], "apply": applied.err(), "server": hs, "probes": probes, "dns": q.lock().unwrap().clone()}));
    std::process::exit(0);
}
