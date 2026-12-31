use std::fs;
use std::process::ExitCode;

use concord_config::compose::{
    apply_patch, read_document, restrict_source, PatchEntry, Report, Source,
};
use concord_config::yaml::{write_entry, write_rules};
use concord_config::proxy::Transport;
use concord_config::{load_raw, parse_raw_str, LoadOptions, ProxyKind};
use concord_engine::ops::{validate_config, LoadContext};
use concord_engine::CallerScope;
use serde_json::Value;

fn nonempty_string(value: Option<&Value>) -> Option<bool> {
    value.and_then(Value::as_bool)
}

/// `sameAs`: the same config written in the standard spelling by hand. What the core
/// reads from both must be identical, section by section.
fn check_same(source: &str, standard: &str) -> Result<(), String> {
    let load = |text: &str| -> Result<Vec<(&'static str, String)>, String> {
        let raw = parse_raw_str(text).map_err(|error| format!("sameAs parse: {error}"))?;
        let rules = format!("{:?}", raw.rules.len());
        let mut profile = load_raw(raw, &LoadOptions::default())
            .map_err(|error| format!("sameAs load: {error}"))?;
        // Stash's own lines stay in the text; the core names them as read past.
        for proxy in &mut profile.proxies {
            proxy.ignored.retain(|item| !["ws-path", "ws-headers"].contains(&item.key.as_str()));
        }
        Ok(vec![
            ("proxies", format!("{:#?}", profile.proxies)),
            ("groups", format!("{:#?}", profile.groups)),
            ("dns", format!("{:#?}", profile.dns)),
            ("rules", rules),
        ])
    };
    for ((section, got), (_, want)) in load(source)?.into_iter().zip(load(standard)?) {
        if got != want {
            let line = got.lines().zip(want.lines()).find(|(a, b)| a != b);
            return Err(format!("sameAs: {section} differs: {line:?}"));
        }
    }
    Ok(())
}

fn check_expectations(case: &Value, source: &str) -> Result<(), String> {
    if let Some(standard) = case.get("sameAs").and_then(Value::as_str) {
        check_same(case.get("source").and_then(Value::as_str).unwrap_or(source), standard)?;
    }
    if let Some(expected) = case.get("expectPolicy").and_then(Value::as_object) {
        let raw = parse_raw_str(source).map_err(|error| format!("policy parse: {error}"))?;
        let profile = load_raw(raw, &LoadOptions::default())
            .map_err(|error| format!("policy load: {error}"))?;
        for (field, entries) in [
            ("nameserver-policy", &profile.dns.nameserver_policy),
            ("proxy-server-nameserver-policy", &profile.dns.proxy_server_nameserver_policy),
        ] {
            let Some(want) = expected.get(field) else { continue };
            let got: Vec<Value> = entries
                .iter()
                .map(|entry| {
                    let servers: Vec<Value> = entry
                        .servers
                        .iter()
                        .map(|server| {
                            serde_json::json!([
                                format!("{:?}", server.scheme),
                                server.host,
                                server.proxy,
                                server.params
                            ])
                        })
                        .collect();
                    serde_json::json!([format!("{:?}", entry.key), servers])
                })
                .collect();
            if Value::Array(got.clone()) != *want {
                return Err(format!("{field}: got {}", Value::Array(got)));
            }
        }
    }
    let has_expectations = case.get("expectCounts").is_some()
        || case.get("expectDnsRespectRules").is_some()
        || case.get("expectHysteria2").is_some()
        || case.get("expectVlessWs").is_some()
        || case.get("expectHysteria2Count").is_some();
    if !has_expectations {
        return Ok(());
    }
    let raw = parse_raw_str(source).map_err(|error| format!("inspect parse: {error}"))?;
    if let Some(counts) = case.get("expectCounts").and_then(Value::as_object) {
        let actual = [
            ("proxies", raw.proxies.len()),
            ("groups", raw.proxy_groups.len()),
            ("rules", raw.rules.len()),
        ];
        for (key, value) in actual {
            if let Some(expected) = counts.get(key).and_then(Value::as_u64) {
                if value as u64 != expected {
                    return Err(format!("count {key}: expected {expected}, got {value}"));
                }
            }
        }
    }
    let profile = load_raw(raw, &LoadOptions::default())
        .map_err(|error| format!("inspect load: {error}"))?;
    if let Some(expected) = case.get("expectDnsRespectRules").and_then(Value::as_bool) {
        if profile.dns.respect_rules != expected {
            return Err(format!(
                "dns.respect-rules: expected {expected}, got {}",
                profile.dns.respect_rules
            ));
        }
    }
    if let Some(expected) = case.get("expectHysteria2Count").and_then(Value::as_u64) {
        let actual = profile
            .proxies
            .iter()
            .filter(|proxy| matches!(proxy.kind, ProxyKind::Hysteria2(_)))
            .count();
        if actual as u64 != expected {
            return Err(format!("hysteria2 count: expected {expected}, got {actual}"));
        }
    }
    if let Some(true) = nonempty_string(case.get("expectHysteria2AllPasswordNonEmpty")) {
        let bad = profile
            .proxies
            .iter()
            .filter(|proxy| match &proxy.kind {
                ProxyKind::Hysteria2(opts) => opts.password.is_empty(),
                _ => false,
            })
            .count();
        if bad > 0 {
            return Err(format!("hysteria2 empty passwords: {bad}"));
        }
    }
    if let Some(expected) = case
        .get("expectHysteria2FingerprintNonEmptyCount")
        .and_then(Value::as_u64)
    {
        let actual = profile
            .proxies
            .iter()
            .filter(|proxy| match &proxy.kind {
                ProxyKind::Hysteria2(opts) => !opts.tls.fingerprint.is_empty(),
                _ => false,
            })
            .count();
        if actual as u64 != expected {
            return Err(format!(
                "hysteria2 fingerprint count: expected {expected}, got {actual}"
            ));
        }
    }
    if let Some(items) = case.get("expectHysteria2").and_then(Value::as_array) {
        for (index, item) in items.iter().enumerate() {
            let Some(expected) = item.as_object() else {
                return Err(format!("hysteria2 expectation #{index}: not an object"));
            };
            let Some(name) = expected.get("name").and_then(Value::as_str) else {
                return Err(format!("hysteria2 expectation #{index}: missing name"));
            };
            let Some(proxy) = profile.proxies.iter().find(|proxy| proxy.name == name) else {
                return Err(format!("hysteria2 expectation #{index}: proxy not found"));
            };
            let ProxyKind::Hysteria2(opts) = &proxy.kind else {
                return Err(format!("hysteria2 expectation #{index}: wrong proxy kind"));
            };
            if let Some(want) = expected.get("password").and_then(Value::as_str) {
                if opts.password != want {
                    return Err(format!("hysteria2 expectation #{index}: password mismatch"));
                }
            }
            if expected
                .get("passwordNonEmpty")
                .and_then(Value::as_bool)
                .unwrap_or(false)
                && opts.password.is_empty()
            {
                return Err(format!("hysteria2 expectation #{index}: empty password"));
            }
            if let Some(want) = expected.get("ports").and_then(Value::as_str) {
                if opts.ports != want {
                    return Err(format!("hysteria2 expectation #{index}: ports mismatch"));
                }
            }
            if expected
                .get("portsNonEmpty")
                .and_then(Value::as_bool)
                .unwrap_or(false)
                && opts.ports.is_empty()
            {
                return Err(format!("hysteria2 expectation #{index}: empty ports"));
            }
            if let Some(want) = expected.get("fingerprint").and_then(Value::as_str) {
                if opts.tls.fingerprint != want {
                    return Err(format!("hysteria2 expectation #{index}: fingerprint mismatch"));
                }
            }
            if expected
                .get("fingerprintNonEmpty")
                .and_then(Value::as_bool)
                .unwrap_or(false)
                && opts.tls.fingerprint.is_empty()
            {
                return Err(format!("hysteria2 expectation #{index}: empty fingerprint"));
            }
            if let Some(want) = expected.get("skipCertVerify").and_then(Value::as_bool) {
                if opts.tls.skip_cert_verify != want {
                    return Err(format!(
                        "hysteria2 expectation #{index}: skip-cert-verify mismatch"
                    ));
                }
            }
        }
    }
    if let Some(items) = case.get("expectVlessWs").and_then(Value::as_array) {
        for (index, item) in items.iter().enumerate() {
            let Some(expected) = item.as_object() else {
                return Err(format!("vless expectation #{index}: not an object"));
            };
            let Some(name) = expected.get("name").and_then(Value::as_str) else {
                return Err(format!("vless expectation #{index}: missing name"));
            };
            let Some(proxy) = profile.proxies.iter().find(|proxy| proxy.name == name) else {
                return Err(format!("vless expectation #{index}: proxy not found"));
            };
            let ProxyKind::Vless(opts) = &proxy.kind else {
                return Err(format!("vless expectation #{index}: wrong proxy kind"));
            };
            let Transport::Ws(ws) = &opts.transport else {
                return Err(format!("vless expectation #{index}: not ws transport"));
            };
            if let Some(want) = expected.get("path").and_then(Value::as_str) {
                if ws.path != want {
                    return Err(format!("vless expectation #{index}: ws path mismatch"));
                }
            }
            if let Some(want) = expected.get("headerHost").and_then(Value::as_str) {
                if ws.headers.get("Host").map(String::as_str) != Some(want) {
                    return Err(format!("vless expectation #{index}: ws Host mismatch"));
                }
            }
        }
    }
    Ok(())
}

fn explicit_group_members(root: &concord_config::Map) -> Vec<String> {
    let mut out = Vec::new();
    let Some(groups) = root.get("proxy-groups").and_then(Value::as_array) else {
        return out;
    };
    for group in groups {
        let Some(members) = group.get("proxies").and_then(Value::as_array) else {
            continue;
        };
        for member in members {
            if let Some(name) = member.as_str() {
                out.push(name.to_string());
            }
        }
    }
    out
}

fn patched_yaml(document: &concord_config::yaml::ParsedDocument) -> String {
    let mut out = String::new();
    for (key, value) in &document.root {
        write_entry(&mut out, key, value);
    }
    if let Some(rules) = &document.rules {
        write_rules(&mut out, "rules", rules);
    }
    if out.is_empty() {
        out.push_str("{}\n");
    }
    out
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 2 {
        eprintln!("usage: wireguard-core-verify <fixtures.json>");
        return ExitCode::from(2);
    }
    let fixtures: Value = match fs::read_to_string(&args[1])
        .map_err(|e| e.to_string())
        .and_then(|text| serde_json::from_str(&text).map_err(|e| e.to_string()))
    {
        Ok(value) => value,
        Err(error) => {
            eprintln!("FAIL: cannot read fixtures: {error}");
            return ExitCode::from(1);
        }
    };
    let cases = match fixtures.get("cases").and_then(Value::as_array) {
        Some(cases) => cases,
        None => {
            eprintln!("FAIL: fixtures has no cases");
            return ExitCode::from(1);
        }
    };
    let work = std::env::temp_dir().join(format!(
        "concord-wg-core-verify-{}",
        std::process::id()
    ));
    if let Err(error) = fs::create_dir_all(&work) {
        eprintln!("FAIL: temp dir: {error}");
        return ExitCode::from(1);
    }
    let mut failed = 0usize;
    for (index, case) in cases.iter().enumerate() {
        let name = case.get("name").and_then(Value::as_str).unwrap_or("?");
        let source = case.get("source").and_then(Value::as_str).unwrap_or("");
        let expect_valid = case
            .get("expectValid")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let expect_error = case
            .get("expectErrorContains")
            .and_then(Value::as_str)
            .unwrap_or("");
        let patch_value = case.get("patch").cloned().unwrap_or(Value::Array(vec![]));
        let patch: Vec<PatchEntry> = match serde_json::from_value(patch_value) {
            Ok(patch) => patch,
            Err(error) => {
                println!("FAIL {name}: bad patch JSON: {error}");
                failed += 1;
                continue;
            }
        };
        let source_path = work.join(format!("{index}-source.yaml"));
        let patched_path = work.join(format!("{index}-patched.yaml"));
        if let Err(error) = fs::write(&source_path, source.as_bytes()) {
            println!("FAIL {name}: write source: {error}");
            failed += 1;
            continue;
        }
        let mut document = match read_document(source.as_bytes()) {
            Ok(document) => document,
            Err(error) => {
                println!("FAIL {name}: source parse: {error}");
                failed += 1;
                continue;
            }
        };
        let source_spec = Source {
            path: source_path.to_string_lossy().into_owned(),
            inbounds: false,
            system: false,
        };
        let mut report = Report::default();
        let losses = restrict_source(&mut document.root, &source_spec, &mut report);
        if let Err(error) = apply_patch(&mut document, &patch, losses, &mut report) {
            println!("FAIL {name}: compose patch: {error}");
            failed += 1;
            continue;
        }
        let expect_present: Vec<String> = case
            .get("expectExplicitGroupMembers")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default();
        let expect_absent: Vec<String> = case
            .get("expectNoExplicitGroupMembers")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default();
        let explicit_members = explicit_group_members(&document.root);
        let mut group_error = None;
        for name in &expect_present {
            if !explicit_members.iter().any(|member| member == name) {
                group_error = Some(format!("expected explicit group member '{name}' missing"));
                break;
            }
        }
        if group_error.is_none() {
            for name in &expect_absent {
                if explicit_members.iter().any(|member| member == name) {
                    group_error = Some(format!("unexpected explicit group member '{name}'"));
                    break;
                }
            }
        }
        if let Some(message) = group_error {
            println!("FAIL {name}: {message}");
            failed += 1;
            continue;
        }
        let yaml = patched_yaml(&document);
        if let Err(error) = fs::write(&patched_path, yaml.as_bytes()) {
            println!("FAIL {name}: write patched: {error}");
            failed += 1;
            continue;
        }
        // Exact same entry point as the core's config.validate RPC.
        let issue = match validate_config(
            CallerScope::Standalone,
            patched_path.to_string_lossy().into_owned(),
            LoadContext::default(),
        )
        .await
        {
            Ok(issue) => issue,
            Err(error) => {
                println!("FAIL {name}: validate call: {error}");
                failed += 1;
                continue;
            }
        };
        match (expect_valid, issue) {
            (true, None) => match check_expectations(case, &yaml) {
                Ok(()) => println!("PASS {name}: core config.validate accepted patched config"),
                Err(message) => {
                    println!("FAIL {name}: {message}");
                    failed += 1;
                }
            },
            (true, Some(issue)) => {
                println!("FAIL {name}: expected accept, got: {issue}");
                failed += 1;
            }
            (false, Some(issue)) => {
                if expect_error.is_empty() || issue.contains(expect_error) {
                    println!("PASS {name}: core rejected as expected: {issue}");
                } else {
                    println!("FAIL {name}: rejected with unexpected issue: {issue}");
                    failed += 1;
                }
            }
            (false, None) => {
                println!("FAIL {name}: expected rejection, core accepted");
                failed += 1;
            }
        }
    }
    let _ = fs::remove_dir_all(&work);
    if failed == 0 {
        println!("PASS: all {} WireGuard core compose cases", cases.len());
        ExitCode::SUCCESS
    } else {
        println!("FAIL: {failed} of {} cases failed", cases.len());
        ExitCode::from(1)
    }
}
