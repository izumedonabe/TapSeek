// Read-only probe for DevicesApp (`com.apple.accessibility.axAuditDaemon.remoteAXService`)
// on a paired iPhone over CoreDevice RSD + raw DTX.
// Does not modify device state or send UI input.

use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

use idevice::dvt::message::{Aux, AuxValue, Message, MessageHeader, PayloadHeader};
use idevice::remote_pairing::{
    RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::adapter::Adapter;
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;

const REMOTE_AX_SERVICE: &str = "com.apple.accessibility.axAuditDaemon.remoteAXService";

// Minimal NSKeyedArchiver builder matching ipb's verified wire format for AXPTranslatorRequest.
struct KeyedArchiver {
    objects: Vec<plist::Value>,
    classes: std::collections::HashMap<String, plist::Uid>,
}

impl KeyedArchiver {
    fn new() -> Self {
        Self {
            objects: vec![plist::Value::String("$null".into())],
            classes: std::collections::HashMap::new(),
        }
    }

    fn add(&mut self, v: plist::Value) -> plist::Uid {
        self.objects.push(v);
        plist::Uid::new((self.objects.len() - 1) as u64)
    }

    fn cls(&mut self, name: &str) -> plist::Uid {
        if let Some(u) = self.classes.get(name) {
            return *u;
        }
        let mut d = plist::Dictionary::new();
        d.insert("$classname".into(), plist::Value::String(name.into()));
        d.insert(
            "$classes".into(),
            plist::Value::Array(vec![
                plist::Value::String(name.into()),
                plist::Value::String("NSObject".into()),
            ]),
        );
        let u = self.add(plist::Value::Dictionary(d));
        self.classes.insert(name.to_string(), u);
        u
    }

    fn add_dict(&mut self, entries: Vec<(plist::Uid, plist::Uid)>) -> plist::Uid {
        let keys: Vec<plist::Value> = entries.iter().map(|(k, _)| plist::Value::Uid(*k)).collect();
        let vals: Vec<plist::Value> = entries.iter().map(|(_, v)| plist::Value::Uid(*v)).collect();
        let c = self.cls("NSDictionary");
        let mut d = plist::Dictionary::new();
        d.insert("NS.keys".into(), plist::Value::Array(keys));
        d.insert("NS.objects".into(), plist::Value::Array(vals));
        d.insert("$class".into(), plist::Value::Uid(c));
        self.add(plist::Value::Dictionary(d))
    }

    fn add_array(&mut self, items: Vec<plist::Uid>) -> plist::Uid {
        let arr: Vec<plist::Value> = items.into_iter().map(plist::Value::Uid).collect();
        let c = self.cls("NSArray");
        let mut d = plist::Dictionary::new();
        d.insert("NS.objects".into(), plist::Value::Array(arr));
        d.insert("$class".into(), plist::Value::Uid(c));
        self.add(plist::Value::Dictionary(d))
    }

    fn add_translation(
        &mut self,
        pid: i64,
        object_id: u64,
        is_app: bool,
        did_pop: bool,
        raw_data: Option<Vec<u8>>,
        bridge_token: Option<String>,
    ) -> plist::Uid {
        let raw_uid = match raw_data {
            Some(b) => self.add(plist::Value::Data(b)),
            None => plist::Uid::new(0),
        };
        let bridge_uid = match bridge_token {
            Some(s) => self.add(plist::Value::String(s)),
            None => plist::Uid::new(0),
        };
        let obj_id_uid = self.add(plist::Value::Integer(object_id.into()));
        let c = self.cls("AXPTranslationObject");
        let mut d = plist::Dictionary::new();
        d.insert("rawElementData".into(), plist::Value::Uid(raw_uid));
        d.insert("bridgeDelegateToken".into(), plist::Value::Uid(bridge_uid));
        d.insert("objectID".into(), plist::Value::Uid(obj_id_uid));
        d.insert("pid".into(), plist::Value::Integer(pid.into()));
        d.insert("isApplicationElement".into(), plist::Value::Boolean(is_app));
        d.insert("didPopuldateAppInfo".into(), plist::Value::Boolean(did_pop));
        d.insert("$class".into(), plist::Value::Uid(c));
        self.add(plist::Value::Dictionary(d))
    }

    fn finish(self, root: plist::Uid) -> Vec<u8> {
        let mut top = plist::Dictionary::new();
        top.insert("root".into(), plist::Value::Uid(root));
        let mut doc = plist::Dictionary::new();
        doc.insert("$version".into(), plist::Value::Integer(100000.into()));
        doc.insert("$archiver".into(), plist::Value::String("NSKeyedArchiver".into()));
        doc.insert("$top".into(), plist::Value::Dictionary(top));
        doc.insert("$objects".into(), plist::Value::Array(self.objects));
        let mut buf = Vec::new();
        plist::to_writer_binary(&mut buf, &plist::Value::Dictionary(doc)).unwrap();
        buf
    }
}

fn build_axp_hit_test(x: f64, y: f64) -> Vec<u8> {
    let mut a = KeyedArchiver::new();
    let pt_str = a.add(plist::Value::String(format!("{{{x}, {y}}}")));
    let nsval_c = a.cls("NSValue");
    let mut pt_d = plist::Dictionary::new();
    pt_d.insert("NS.pointval".into(), plist::Value::Uid(pt_str));
    pt_d.insert("NS.special".into(), plist::Value::Integer(1.into()));
    pt_d.insert("$class".into(), plist::Value::Uid(nsval_c));
    let pt_uid = a.add(plist::Value::Dictionary(pt_d));

    let k_pt = a.add(plist::Value::String("point".into()));
    let k_disp = a.add(plist::Value::String("displayId".into()));
    let v_disp = a.add(plist::Value::Integer(0.into()));
    let params = a.add_dict(vec![(k_pt, pt_uid), (k_disp, v_disp)]);

    let token = a.add_translation(0, 0x123456789ABCDEF0, false, false, None, None);
    let req_c = a.cls("AXPTranslatorRequest");
    let mut req = plist::Dictionary::new();
    req.insert("requestType".into(), plist::Value::Integer(6.into()));
    req.insert("clientType".into(), plist::Value::Integer(0.into()));
    req.insert("actionType".into(), plist::Value::Integer(0.into()));
    req.insert("attributeType".into(), plist::Value::Integer(0.into()));
    req.insert("translation".into(), plist::Value::Uid(token));
    req.insert("parameters".into(), plist::Value::Uid(params));
    req.insert("$class".into(), plist::Value::Uid(req_c));
    let root = a.add(plist::Value::Dictionary(req));
    a.finish(root)
}

fn build_axp_app(pid: i64) -> Vec<u8> {
    let mut a = KeyedArchiver::new();
    let k_pid = a.add(plist::Value::String("pid".into()));
    let v_pid = a.add(plist::Value::Integer(pid.into()));
    let params = a.add_dict(vec![(k_pid, v_pid)]);
    let req_c = a.cls("AXPTranslatorRequest");
    let mut req = plist::Dictionary::new();
    req.insert("requestType".into(), plist::Value::Integer(1.into()));
    req.insert("clientType".into(), plist::Value::Integer(0.into()));
    req.insert("actionType".into(), plist::Value::Integer(0.into()));
    req.insert("attributeType".into(), plist::Value::Integer(0.into()));
    req.insert("translation".into(), plist::Value::Uid(plist::Uid::new(0)));
    req.insert("parameters".into(), plist::Value::Uid(params));
    req.insert("$class".into(), plist::Value::Uid(req_c));
    let root = a.add(plist::Value::Dictionary(req));
    a.finish(root)
}

fn build_axp_deep_snapshot(
    pid: i64,
    object_id: u64,
    is_app: bool,
    did_pop: bool,
    raw_data: Option<Vec<u8>>,
    bridge_token: Option<String>,
) -> Vec<u8> {
    let mut a = KeyedArchiver::new();
    let attr_ids = [2001i64, 2002, 2003, 2004, 5019, 2006, 2025, 5003, 5004, 3003];
    let attr_uids: Vec<plist::Uid> = attr_ids
        .iter()
        .map(|id| a.add(plist::Value::Integer((*id).into())))
        .collect();
    let attrs_arr = a.add_array(attr_uids);

    let k_attrs = a.add(plist::Value::String("attributes".into()));
    let k_depth = a.add(plist::Value::String("maxDepth".into()));
    let v_depth = a.add(plist::Value::Integer(48.into()));
    let k_children = a.add(plist::Value::String("maxChildren".into()));
    let v_children = a.add(plist::Value::Integer(512.into()));
    let k_arr = a.add(plist::Value::String("maxArrayCount".into()));
    let v_arr = a.add(plist::Value::Integer(512.into()));
    let k_trav = a.add(plist::Value::String("traverseFromParentsToChildren".into()));
    let v_trav = a.add(plist::Value::Boolean(true));
    let k_modal = a.add(plist::Value::String("snapshotKeyHonorModalViews".into()));
    let v_modal = a.add(plist::Value::Boolean(false));

    let inner = a.add_dict(vec![
        (k_attrs, attrs_arr),
        (k_depth, v_depth),
        (k_children, v_children),
        (k_arr, v_arr),
        (k_trav, v_trav),
        (k_modal, v_modal),
    ]);
    let k_param = a.add(plist::Value::String("parameter".into()));
    let params = a.add_dict(vec![(k_param, inner)]);

    let token = a.add_translation(pid, object_id, is_app, did_pop, raw_data, bridge_token);
    let req_c = a.cls("AXPTranslatorRequest");
    let mut req = plist::Dictionary::new();
    req.insert("requestType".into(), plist::Value::Integer(2.into()));
    req.insert("clientType".into(), plist::Value::Integer(0.into()));
    req.insert("actionType".into(), plist::Value::Integer(0.into()));
    req.insert("attributeType".into(), plist::Value::Integer(52.into()));
    req.insert("translation".into(), plist::Value::Uid(token));
    req.insert("parameters".into(), plist::Value::Uid(params));
    req.insert("$class".into(), plist::Value::Uid(req_c));
    let root = a.add(plist::Value::Dictionary(req));
    a.finish(root)
}

fn decode_nskeyed(bytes: &[u8]) -> Result<Value, String> {
    let pv = plist::from_bytes::<plist::Value>(bytes).map_err(|e| format!("plist({e})"))?;
    let plist::Value::Dictionary(ref d) = pv else {
        return Err("not dict".into());
    };
    let Some(plist::Value::Array(objs)) = d.get("$objects") else {
        return Err("no $objects".into());
    };
    let Some(plist::Value::Dictionary(top)) = d.get("$top") else {
        return Err("no $top".into());
    };
    let Some(root) = top.get("root") else {
        return Err("no root".into());
    };

    fn resolve(v: &plist::Value, objs: &[plist::Value], depth: usize) -> Value {
        if depth > 256 {
            return Value::Null;
        }
        match v {
            plist::Value::Uid(u) => {
                let idx = u.get() as usize;
                if idx == 0 || idx >= objs.len() {
                    Value::Null
                } else {
                    resolve(&objs[idx], objs, depth + 1)
                }
            }
            plist::Value::Dictionary(d) => {
                if let (Some(plist::Value::Array(keys)), Some(plist::Value::Array(vals))) =
                    (d.get("NS.keys"), d.get("NS.objects"))
                {
                    let mut m = serde_json::Map::new();
                    for (k, val) in keys.iter().zip(vals.iter()) {
                        let kj = resolve(k, objs, depth + 1);
                        let ks = match &kj {
                            Value::String(s) => s.clone(),
                            other => other.to_string(),
                        };
                        m.insert(ks, resolve(val, objs, depth + 1));
                    }
                    return Value::Object(m);
                }
                if let Some(plist::Value::Array(items)) = d.get("NS.objects") {
                    return Value::Array(items.iter().map(|i| resolve(i, objs, depth + 1)).collect());
                }
                if let Some(plist::Value::String(s)) = d.get("NS.string").or_else(|| d.get("NSString")) {
                    return Value::String(s.clone());
                }
                if let Some(rect_val) = d.get("NS.rectval") {
                    let s = resolve(rect_val, objs, depth + 1);
                    return json!({"rect": s});
                }
                let mut m = serde_json::Map::new();
                for (k, val) in d.iter() {
                    if k == "$class" {
                        continue;
                    }
                    m.insert(k.clone(), resolve(val, objs, depth + 1));
                }
                Value::Object(m)
            }
            plist::Value::Array(arr) => Value::Array(arr.iter().map(|i| resolve(i, objs, depth + 1)).collect()),
            plist::Value::String(s) => {
                if s == "$null" {
                    Value::Null
                } else {
                    Value::String(s.clone())
                }
            }
            plist::Value::Boolean(b) => Value::Bool(*b),
            plist::Value::Integer(i) => i
                .as_signed()
                .map(Value::from)
                .or_else(|| i.as_unsigned().map(Value::from))
                .unwrap_or(Value::Null),
            plist::Value::Real(r) => json!(r),
            plist::Value::Data(b) => {
                use base64::Engine as _;
                Value::String(format!("b64:{}", base64::engine::general_purpose::STANDARD.encode(b)))
            }
            _ => Value::Null,
        }
    }
    Ok(resolve(root, objs, 0))
}

fn header_ids(m: &Message) -> (u32, u32) {
    let raw = m.message_header.serialize();
    let id = u32::from_le_bytes([raw[16], raw[17], raw[18], raw[19]]);
    let conv = u32::from_le_bytes([raw[20], raw[21], raw[22], raw[23]]);
    (id, conv)
}

async fn send_dtx_invoke<W: AsyncWriteExt + Unpin>(
    w: &mut W,
    msg_id: &mut u32,
    selector: &str,
    args: Option<Vec<AuxValue>>,
    expects_reply: bool,
) -> Result<u32, String> {
    *msg_id += 1;
    let id = *msg_id;
    let mh = MessageHeader::new(0, 1, id, 0, 0, expects_reply);
    let ph = PayloadHeader::method_invocation();
    let aux = args.map(Aux::from_values);
    let msg = Message::new(mh, ph, aux, Some(plist::Value::String(selector.into())));
    w.write_all(&msg.serialize())
        .await
        .map_err(|e| format!("dtx_write({e})"))?;
    w.flush().await.map_err(|e| format!("dtx_flush({e})"))?;
    Ok(id)
}

async fn send_dtx_reply<W: AsyncWriteExt + Unpin>(
    w: &mut W,
    req_id: u32,
    req_conv: u32,
    val: Option<plist::Value>,
) -> Result<(), String> {
    let mh = MessageHeader::new(0, 1, req_id, req_conv + 1, 0, false);
    let ph = PayloadHeader::new();
    let msg = Message::new(mh, ph, None, val);
    w.write_all(&msg.serialize())
        .await
        .map_err(|e| format!("dtx_reply_write({e})"))?;
    w.flush().await.map_err(|e| format!("dtx_reply_flush({e})"))?;
    Ok(())
}

fn count_snapshot_nodes(node: &Value, depth: usize, total: &mut usize, frames: &mut usize, max_depth: &mut usize, samples: &mut Vec<String>) {
    *total += 1;
    if depth > *max_depth {
        *max_depth = depth;
    }
    if let Some(attrs) = node.get("UIAccessibilitySnapshotKeyAttributes").and_then(|v| v.as_object()) {
        if attrs.contains_key("2003") {
            *frames += 1;
        }
        if samples.len() < 15 {
            let label = attrs.get("2001").and_then(|v| v.as_str()).unwrap_or("");
            let ident = attrs.get("5019").and_then(|v| v.as_str()).unwrap_or("");
            let cls = attrs.get("5003").and_then(|v| v.as_str()).unwrap_or("");
            let vis = attrs.get("2025");
            let frame = attrs.get("2003");
            if !label.is_empty() || !ident.is_empty() || depth <= 2 {
                samples.push(format!(
                    "  d={depth} cls={cls:?} label={label:?} id={ident:?} vis={vis:?} frame={frame:?}"
                ));
            }
        }
    }
    if let Some(children) = node.get("UIAccessibilitySnapshotKeyChildren").and_then(|v| v.as_array()) {
        for ch in children {
            count_snapshot_nodes(ch, depth + 1, total, frames, max_depth, samples);
        }
    }
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 3 {
        eprintln!("Usage: probe_devicesapp <host_ip> <pairing_file>");
        std::process::exit(2);
    }
    let host_ip: IpAddr = args[1].parse().expect("valid IP");
    let pairing_path = &args[2];

    let t0 = Instant::now();
    let mut rpf = RpPairingFile::read_from_file(pairing_path)
        .await
        .expect("read pairing file");
    let rp_stream = tokio::net::TcpStream::connect(SocketAddr::new(host_ip, 49152))
        .await
        .expect("connect 49152");
    let mut rpc = RemotePairingClient::new(RpPairingSocket::new(rp_stream), "iua-probe");
    rpc.connect(&mut rpf, async || "000000".to_string())
        .await
        .expect("pair verify");
    let tunnel_port = rpc.create_tcp_listener().await.expect("create listener");
    let tun_stream = tokio::net::TcpStream::connect(SocketAddr::new(host_ip, tunnel_port))
        .await
        .expect("connect tunnel");
    let tunnel = connect_tls_psk_tunnel_native(tun_stream, rpc.encryption_key())
        .await
        .expect("tls psk");
    let client_ip: IpAddr = tunnel.info.client_address.parse().unwrap();
    let server_ip: IpAddr = tunnel.info.server_address.parse().unwrap();
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;
    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mtu.min(8192).saturating_sub(60).max(536));
    let mut adapter = adapter.to_async_handle();
    let rsd_stream = adapter.connect(rsd_port).await.expect("rsd connect");
    let handshake = RsdHandshake::new(rsd_stream).await.expect("rsd handshake");

    println!("=== RSD Services ({} total, connected in {}ms) ===", handshake.services.len(), t0.elapsed().as_millis());
    let mut names: Vec<&String> = handshake.services.keys().collect();
    names.sort();
    for n in &names {
        let low = n.to_ascii_lowercase();
        if low.contains("ax") || low.contains("access") || low.contains("device") || low.contains("testmanager") {
            let svc = &handshake.services[*n];
            println!("  MATCH: {n} port={} xpc={}", svc.port, svc.uses_remote_xpc);
        }
    }

    let Some(svc) = handshake.services.get(REMOTE_AX_SERVICE) else {
        println!("RESULT: {REMOTE_AX_SERVICE} NOT FOUND in RSD services!");
        return;
    };
    println!("\n=== Probing {REMOTE_AX_SERVICE} on port {} (uses_remote_xpc={}) ===", svc.port, svc.uses_remote_xpc);

    let t_ax = Instant::now();
    let mut stream = adapter.connect(svc.port).await.expect("connect remoteAXService");
    let mut msg_id = 0u32;

    // 1. DTX capabilities notification
    let mut caps = plist::Dictionary::new();
    caps.insert("com.apple.private.DTXBlockCompression".into(), plist::Value::Integer(2.into()));
    caps.insert("com.apple.private.DTXConnection".into(), plist::Value::Integer(1.into()));
    send_dtx_invoke(
        &mut stream,
        &mut msg_id,
        "_notifyOfPublishedCapabilities:",
        Some(vec![AuxValue::archived_value(plist::Value::Dictionary(caps))]),
        false,
    )
    .await
    .expect("notify caps");

    // Helper: read messages while automatically answering `hostAPIVersion` -> 7
    async fn wait_for_reply_or_packet<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(
        stream: &mut S,
        want_reply_id: Option<u32>,
        want_req_type: Option<i64>,
    ) -> Result<(Option<plist::Value>, Option<Value>), String> {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        loop {
            let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
            if rem.is_zero() {
                return Err("timeout".into());
            }
            let msg = tokio::time::timeout(rem, Message::from_reader(stream))
                .await
                .map_err(|_| "read_timeout".to_string())?
                .map_err(|e| format!("read_err({e})"))?;
            let (id, conv) = header_ids(&msg);
            if let Some(plist::Value::String(ref sel)) = msg.data {
                if sel == "hostAPIVersion" {
                    println!("  <- device invoked hostAPIVersion (id={id}), replying 7");
                    send_dtx_reply(stream, id, conv, Some(plist::Value::Integer(7.into()))).await?;
                    continue;
                }
                if sel == "_notifyOfPublishedCapabilities:" {
                    println!("  <- device sent _notifyOfPublishedCapabilities:");
                    continue;
                }
                if sel == "processDataFromRemoteDevice:" {
                    if let Some(aux) = msg.aux {
                        for v in aux.values {
                            if let AuxValue::Array(bytes) = v {
                                // AuxValue::Array wraps NSKeyedArchiver of NSData OR raw AXP archive
                                let decoded_outer = decode_nskeyed(&bytes);
                                let raw_axp: Vec<u8> = match &decoded_outer {
                                    Ok(Value::String(s)) if s.starts_with("b64:") => {
                                        use base64::Engine as _;
                                        base64::engine::general_purpose::STANDARD
                                            .decode(&s[4..])
                                            .unwrap_or_else(|_| bytes.clone())
                                    }
                                    Ok(Value::Object(m)) if m.contains_key("NS.data") => {
                                        if let Some(Value::String(s)) = m.get("NS.data") {
                                            use base64::Engine as _;
                                            base64::engine::general_purpose::STANDARD
                                                .decode(s.strip_prefix("b64:").unwrap_or(s))
                                                .unwrap_or_else(|_| bytes.clone())
                                        } else {
                                            bytes.clone()
                                        }
                                    }
                                    _ => bytes.clone(),
                                };
                                let resp = decode_nskeyed(&raw_axp)?;
                                let assoc = resp.get("associatedRequestType").and_then(|x| x.as_i64());
                                println!("  <- processDataFromRemoteDevice: bytes={} associatedRequestType={:?} err={:?}",
                                    raw_axp.len(), assoc, resp.get("error"));
                                if want_req_type.is_none() || assoc == want_req_type {
                                    return Ok((None, Some(resp)));
                                }
                            }
                        }
                    }
                    continue;
                }
                println!("  <- device selector: {sel} (id={id} conv={conv})");
            }
            if let Some(wid) = want_reply_id {
                if id == wid && conv > 0 {
                    return Ok((msg.data, None));
                }
            }
        }
    }

    // 2. deviceAPIVersion
    let api_id = send_dtx_invoke(&mut stream, &mut msg_id, "deviceAPIVersion", None, true)
        .await
        .expect("send deviceAPIVersion");
    let (api_val, _) = wait_for_reply_or_packet(&mut stream, Some(api_id), None)
        .await
        .expect("recv deviceAPIVersion");
    println!("  deviceAPIVersion = {:?}", api_val);

    // 3. clientNeedsAccessibility: true
    let sub_id = send_dtx_invoke(
        &mut stream,
        &mut msg_id,
        "clientNeedsAccessibility:",
        Some(vec![AuxValue::archived_value(plist::Value::Boolean(true))]),
        true,
    )
    .await
    .expect("send clientNeedsAccessibility:true");
    let _ = wait_for_reply_or_packet(&mut stream, Some(sub_id), None).await;
    println!("  clientNeedsAccessibility:(true) OK");

    // 4. Request type 6: hit-test at screen center (logical points ~215, 466)
    let hit_bytes = build_axp_hit_test(215.0, 466.0);
    let _ = send_dtx_invoke(
        &mut stream,
        &mut msg_id,
        "processDataFromHost:",
        Some(vec![AuxValue::archived_value(plist::Value::Data(hit_bytes))]),
        false,
    )
    .await
    .expect("send hit-test");
    let (_, hit_resp) = wait_for_reply_or_packet(&mut stream, None, Some(6))
        .await
        .expect("recv hit-test");
    let hit_resp = hit_resp.unwrap();
    let hit_pid = hit_resp
        .get("resultData")
        .and_then(|r| r.get("pid"))
        .and_then(|p| p.as_i64())
        .expect("hit-test pid");
    println!("  hit-test -> foreground pid = {hit_pid}");

    // 5. Request type 1: application root for pid
    let app_bytes = build_axp_app(hit_pid);
    let _ = send_dtx_invoke(
        &mut stream,
        &mut msg_id,
        "processDataFromHost:",
        Some(vec![AuxValue::archived_value(plist::Value::Data(app_bytes))]),
        false,
    )
    .await
    .expect("send app root");
    let (_, app_resp) = wait_for_reply_or_packet(&mut stream, None, Some(1))
        .await
        .expect("recv app root");
    let app_root = app_resp.unwrap().get("resultData").cloned().unwrap();
    let root_oid = app_root.get("objectID").and_then(|x| x.as_u64()).unwrap_or(0);
    let root_is_app = app_root.get("isApplicationElement").and_then(|x| x.as_bool()).unwrap_or(true);
    let root_did_pop = app_root.get("didPopuldateAppInfo").and_then(|x| x.as_bool()).unwrap_or(false);
    let root_raw = app_root.get("rawElementData").and_then(|x| x.as_str()).and_then(|s| {
        use base64::Engine as _;
        base64::engine::general_purpose::STANDARD.decode(s.strip_prefix("b64:").unwrap_or(s)).ok()
    });
    let root_bridge = app_root.get("bridgeDelegateToken").and_then(|x| x.as_str()).map(|s| s.to_string());
    println!("  app root -> pid={hit_pid} objectID={root_oid} isApp={root_is_app}");

    // 6. Request type 2 / attribute 52: Deep Snapshot!
    let t_snap = Instant::now();
    let snap_bytes = build_axp_deep_snapshot(hit_pid, root_oid, root_is_app, root_did_pop, root_raw, root_bridge);
    let _ = send_dtx_invoke(
        &mut stream,
        &mut msg_id,
        "processDataFromHost:",
        Some(vec![AuxValue::archived_value(plist::Value::Data(snap_bytes))]),
        false,
    )
    .await
    .expect("send deep snapshot");
    let (_, snap_resp) = wait_for_reply_or_packet(&mut stream, None, Some(2))
        .await
        .expect("recv deep snapshot");
    let snap_ms = t_snap.elapsed().as_millis();
    let snap_data = snap_resp.unwrap().get("resultData").cloned().unwrap_or(Value::Null);

    let mut total = 0usize;
    let mut frames = 0usize;
    let mut max_depth = 0usize;
    let mut samples = Vec::new();
    if snap_data.is_object() {
        count_snapshot_nodes(&snap_data, 0, &mut total, &mut frames, &mut max_depth, &mut samples);
    }
    println!(
        "\n=== DEEP SNAPSHOT RESULT: nodes={total} frames={frames} maxDepth={max_depth} snapMs={snap_ms} totalAxMs={} ===",
        t_ax.elapsed().as_millis()
    );
    for line in &samples {
        println!("{line}");
    }

    // 7. Cleanup: clientNeedsAccessibility: false
    let unsub_id = send_dtx_invoke(
        &mut stream,
        &mut msg_id,
        "clientNeedsAccessibility:",
        Some(vec![AuxValue::archived_value(plist::Value::Boolean(false))]),
        true,
    )
    .await
    .expect("send clientNeedsAccessibility:false");
    let _ = wait_for_reply_or_packet(&mut stream, Some(unsub_id), None).await;
    println!("  cleanup clientNeedsAccessibility:(false) OK");
}
