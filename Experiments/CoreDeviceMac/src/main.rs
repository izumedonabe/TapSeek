// Persistent macOS CoreDevice JSON-lines bridge for `iua-mcp`.
// Connects directly to a paired iPhone over LAN/USB (`<host>:49152` + `.cache/rp-pairing.plist`)
// using MIT-licensed `jkcoxson/idevice`, keeping one persistent RSD + ScreenCapture + HID session.

use std::io::{self, BufRead, Write};
use std::net::{IpAddr, SocketAddr};
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use idevice::core_device::hid::{
    ButtonState, DIGITIZER_SURFACE_TOUCHSCREEN_GESTURE, TOUCHSCREEN_STATE_CONTACT,
    TOUCHSCREEN_STATE_RELEASE,
};
use idevice::core_device::{
    AppServiceClient,  ImageFormat, PasteboardServiceClient,
    ScreenCaptureServiceClient,
};
use idevice::dvt::message::AuxValue;
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::remote_pairing::{
    RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::adapter::Adapter;
use idevice::tcp::handle::AdapterHandle;
use idevice::{IdeviceError, ReadWrite, RsdService};
use serde::Deserialize;
use serde_json::{Value, json};

const KEY_V: u64 = 0x19;

#[derive(Deserialize)]
struct Command {
    id: Value,
    op: String,
    #[serde(default)]
    x: Option<u16>,
    #[serde(default)]
    y: Option<u16>,
    #[serde(default)]
    x1: Option<u16>,
    #[serde(default)]
    y1: Option<u16>,
    #[serde(default)]
    x2: Option<u16>,
    #[serde(default)]
    y2: Option<u16>,
    #[serde(default)]
    steps: Option<u32>,
    #[serde(default)]
    delay_ms: Option<u64>,
    #[serde(default)]
    hold_ms: Option<u32>,
    #[serde(default)]
    gap_ms: Option<u32>,
    #[serde(default)]
    points: Option<Vec<[u16; 2]>>,
    #[serde(default)]
    text: Option<String>,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    bundle_id: Option<String>,
    #[serde(default)]
    duration_ms: Option<u32>,
    #[serde(default)]
    index: Option<usize>,
    #[serde(default)]
    query: Option<String>,
    #[serde(default)]
    max_elements: Option<usize>,
    #[serde(default)]
    show_visuals: Option<bool>,
    #[serde(default)]
    enabled: Option<bool>,
}

fn ax_passthrough(v: plist::Value) -> plist::Value {
    let mut d = plist::Dictionary::new();
    d.insert("ObjectType".into(), plist::Value::String("passthrough".into()));
    d.insert("Value".into(), v);
    plist::Value::Dictionary(d)
}

fn resolve_keyed_archive(v: &plist::Value, objects: &[plist::Value], depth: usize) -> Value {
    if depth > 64 {
        return Value::Null;
    }
    match v {
        plist::Value::Uid(uid) => {
            let idx = uid.get() as usize;
            if idx == 0 || idx >= objects.len() {
                Value::Null
            } else {
                resolve_keyed_archive(&objects[idx], objects, depth + 1)
            }
        }
        plist::Value::Dictionary(d) => {
            if let (Some(plist::Value::Array(keys)), Some(plist::Value::Array(vals))) =
                (d.get("NS.keys"), d.get("NS.objects"))
            {
                let mut map = serde_json::Map::new();
                for (k, val) in keys.iter().zip(vals.iter()) {
                    let kj = resolve_keyed_archive(k, objects, depth + 1);
                    let ks = kj
                        .as_str()
                        .map(|s| s.to_string())
                        .unwrap_or_else(|| kj.to_string());
                    map.insert(ks, resolve_keyed_archive(val, objects, depth + 1));
                }
                if map.len() == 2
                    && map.get("ObjectType").and_then(|x| x.as_str()) == Some("passthrough")
                {
                    return map.remove("Value").unwrap_or(Value::Null);
                }
                return Value::Object(map);
            }
            if d.contains_key("NS.key.0") {
                let mut map = serde_json::Map::new();
                for i in 0..64 {
                    let kk = format!("NS.key.{i}");
                    let vk = format!("NS.object.{i}");
                    if let (Some(k), Some(val)) = (d.get(&kk), d.get(&vk)) {
                        let kj = resolve_keyed_archive(k, objects, depth + 1);
                        let ks = kj
                            .as_str()
                            .map(|s| s.to_string())
                            .unwrap_or_else(|| kj.to_string());
                        map.insert(ks, resolve_keyed_archive(val, objects, depth + 1));
                    } else {
                        break;
                    }
                }
                if map.len() == 2
                    && map.get("ObjectType").and_then(|x| x.as_str()) == Some("passthrough")
                {
                    return map.remove("Value").unwrap_or(Value::Null);
                }
                return Value::Object(map);
            }
            if let Some(plist::Value::Array(items)) = d.get("NS.objects") {
                return Value::Array(
                    items
                        .iter()
                        .map(|i| resolve_keyed_archive(i, objects, depth + 1))
                        .collect(),
                );
            }
            if let Some(plist::Value::String(s)) = d.get("NS.string") {
                return Value::String(s.clone());
            }
            if let Some(plist::Value::Data(b)) = d.get("NS.data") {
                return Value::String(format!("data:{}", BASE64.encode(b)));
            }
            let mut map = serde_json::Map::new();
            for (k, val) in d.iter() {
                if k == "$class" {
                    continue;
                }
                map.insert(k.clone(), resolve_keyed_archive(val, objects, depth + 1));
            }
            Value::Object(map)
        }
        plist::Value::Array(arr) => Value::Array(
            arr.iter()
                .map(|i| resolve_keyed_archive(i, objects, depth + 1))
                .collect(),
        ),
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
        plist::Value::Data(b) => Value::String(format!("data:{}", BASE64.encode(b))),
        _ => Value::Null,
    }
}

fn decode_ax_archive(bytes: &[u8]) -> Value {
    let Ok(pv) = plist::from_bytes::<plist::Value>(bytes) else {
        return Value::Null;
    };
    if let plist::Value::Dictionary(ref d) = pv {
        if let (Some(plist::Value::Array(objs)), Some(plist::Value::Dictionary(top))) =
            (d.get("$objects"), d.get("$top"))
        {
            if let Some(root_uid) = top.get("root") {
                return resolve_keyed_archive(root_uid, objs, 0);
            }
        }
    }
    Value::Null
}

fn parse_role_and_label(caption: &str) -> (String, String) {
    let parts: Vec<&str> = caption.split(", ").map(|s| s.trim()).filter(|s| !s.is_empty()).collect();
    if parts.is_empty() {
        return ("element".to_string(), String::new());
    }
    let mut role = "element";
    let mut label_parts: Vec<&str> = Vec::new();
    for (idx, part) in parts.iter().enumerate() {
        let lower = part.to_ascii_lowercase();
        let matched = match lower.as_str() {
            "按钮" | "button" => Some("button"),
            "键盘键" | "keyboard key" => Some("key"),
            "标题" | "heading" => Some("heading"),
            "静态文本" | "static text" => Some("text"),
            "文本栏" | "text field" | "搜索栏" | "search field" => Some("textfield"),
            "开关按钮" | "switch" | "switch button" => Some("switch"),
            "链接" | "link" => Some("link"),
            "图像" | "image" => Some("image"),
            "标签" | "tab" => Some("tab"),
            "可调整" | "adjustable" => Some("slider"),
            _ => None,
        };
        if let Some(r) = matched {
            if role == "element" || r == "heading" || r == "button" || r == "switch" || r == "textfield" {
                role = r;
            }
        } else if idx == 0 || label_parts.is_empty() {
            label_parts.push(part);
        }
    }
    let label = if label_parts.is_empty() {
        parts[0].to_string()
    } else {
        label_parts.join(" · ")
    };
    (role.to_string(), label)
}

#[derive(Clone)]
struct AxCachedElement {
    index: usize,
    role: String,
    label: String,
    caption: String,
    identifier: String,
    actions: Vec<String>,
    platform_bytes: Vec<u8>,
}

impl AxCachedElement {
    fn to_ax_plist(&self) -> plist::Value {
        let mut d = plist::Dictionary::new();
        d.insert(
            "PlatformElementValue_v1".into(),
            ax_passthrough(plist::Value::Data(self.platform_bytes.clone())),
        );
        if !self.identifier.is_empty() {
            d.insert(
                "AccessibilityIdentifier_v1".into(),
                ax_passthrough(plist::Value::String(self.identifier.clone())),
            );
        }
        let mut outer = plist::Dictionary::new();
        outer.insert(
            "ObjectType".into(),
            plist::Value::String("AXAuditElement_v1".into()),
        );
        outer.insert("Value".into(), ax_passthrough(plist::Value::Dictionary(d)));
        plist::Value::Dictionary(outer)
    }

    fn format_codex_line(&self) -> String {
        let shown = if !self.label.is_empty() {
            self.label.as_str()
        } else if !self.caption.is_empty() {
            self.caption.as_str()
        } else {
            self.identifier.as_str()
        };
        let mut line = format!("[{}] {} {:?}", self.index, self.role, shown);
        if !self.identifier.is_empty() && self.identifier != shown {
            line.push_str(&format!(" id={:?}", self.identifier));
        }
        if !self.actions.is_empty() {
            line.push_str(&format!(" actions=[{}]", self.actions.join(",")));
        }
        line
    }

    fn to_json(&self) -> Value {
        json!({
            "index": self.index,
            "role": self.role,
            "label": self.label,
            "caption": self.caption,
            "identifier": self.identifier,
            "actions": self.actions,
        })
    }
}

struct PersistentAxClient {
    dtx: RemoteServerClient<Box<dyn ReadWrite>>,
    cached: Vec<AxCachedElement>,
    visuals_on: bool,
}

impl PersistentAxClient {
    async fn connect(
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Result<Self, String> {
        let svc_port = handshake
            .services
            .get("com.apple.accessibility.axAuditDaemon.remoteserver.shim.remote")
            .map(|s| s.port)
            .ok_or_else(|| "ax_service_not_found".to_string())?;
        let stream = tokio::time::timeout(Duration::from_secs(6), adapter.connect(svc_port))
            .await
            .map_err(|_| "ax_connect_timeout".to_string())?
            .map_err(|e| format!("ax_connect({e})"))?;
        let mut dev = idevice::Idevice::new(Box::new(stream), "iua-ax");
        tokio::time::timeout(Duration::from_secs(5), dev.rsd_checkin())
            .await
            .map_err(|_| "rsd_checkin_timeout".to_string())?
            .map_err(|e| format!("rsd_checkin({e})"))?;
        let raw_socket = dev
            .get_socket()
            .ok_or_else(|| "no_socket_after_checkin".to_string())?;

        let mut dtx = RemoteServerClient::new(raw_socket);
        {
            let mut root = dtx.root_channel();
            let mut caps = plist::Dictionary::new();
            caps.insert(
                "com.apple.private.DTXBlockCompression".into(),
                plist::Value::Integer(2.into()),
            );
            caps.insert(
                "com.apple.private.DTXConnection".into(),
                plist::Value::Integer(1.into()),
            );
            root.call_method(
                Some(plist::Value::String("_notifyOfPublishedCapabilities:".into())),
                Some(vec![AuxValue::archived_value(plist::Value::Dictionary(caps))]),
                false,
            )
            .await
            .map_err(|e| format!("ax_notify_caps({e})"))?;
            for _ in 0..4 {
                if tokio::time::timeout(Duration::from_millis(220), root.read_message())
                    .await
                    .is_err()
                {
                    break;
                }
            }
            let _ = root
                .call_method(
                    Some(plist::Value::String("deviceDidGetTargeted".into())),
                    None,
                    false,
                )
                .await;
            let _ = root
                .call_method(
                    Some(plist::Value::String("deviceInspectorEnable:".into())),
                    Some(vec![AuxValue::archived_value(plist::Value::Boolean(true))]),
                    false,
                )
                .await;
            let _ = root
                .call_method(
                    Some(plist::Value::String("deviceInspectorShowVisuals:".into())),
                    Some(vec![AuxValue::archived_value(plist::Value::Boolean(false))]),
                    false,
                )
                .await;
            let _ = root
                .call_method(
                    Some(plist::Value::String("deviceInspectorSetMonitoredEventType:".into())),
                    Some(vec![AuxValue::archived_value(plist::Value::Integer(2.into()))]),
                    false,
                )
                .await;
            tokio::time::sleep(Duration::from_millis(160)).await;
            for _ in 0..6 {
                if tokio::time::timeout(Duration::from_millis(80), root.read_message())
                    .await
                    .is_err()
                {
                    break;
                }
            }
        }
        Ok(Self {
            dtx,
            cached: Vec::new(),
            visuals_on: false,
        })
    }

    async fn set_visuals(&mut self, enabled: bool) -> Result<(), String> {
        let mut root = self.dtx.root_channel();
        root.call_method(
            Some(plist::Value::String("deviceInspectorShowVisuals:".into())),
            Some(vec![AuxValue::archived_value(plist::Value::Boolean(enabled))]),
            false,
        )
        .await
        .map_err(|e| format!("ax_visuals({e})"))?;
        self.visuals_on = enabled;
        Ok(())
    }

    async fn walk_tree(&mut self, max_elements: usize, show_visuals: bool) -> Result<Value, String> {
        let t0 = std::time::Instant::now();
        let limit = max_elements.clamp(1, 120);
        if self.visuals_on != show_visuals {
            self.set_visuals(show_visuals).await?;
        }
        let mut root = self.dtx.root_channel();
        // Drain any stale notifications
        for _ in 0..8 {
            if tokio::time::timeout(Duration::from_millis(30), root.read_message())
                .await
                .is_err()
            {
                break;
            }
        }

        let mut elements: Vec<AxCachedElement> = Vec::new();
        let mut seen: std::collections::HashSet<(Vec<u8>, String, String)> =
            std::collections::HashSet::new();

        for step_idx in 0..limit {
            let dir = if step_idx == 0 { 5i64 } else { 4i64 };
            let mut inner = plist::Dictionary::new();
            inner.insert(
                "direction".into(),
                ax_passthrough(plist::Value::Integer(dir.into())),
            );
            inner.insert(
                "allowNonAX".into(),
                ax_passthrough(plist::Value::Integer(0.into())),
            );
            inner.insert(
                "includeContainers".into(),
                ax_passthrough(plist::Value::Integer(0.into())),
            );
            root.call_method(
                Some(plist::Value::String("deviceInspectorMoveWithOptions:".into())),
                Some(vec![AuxValue::archived_value(ax_passthrough(
                    plist::Value::Dictionary(inner),
                ))]),
                false,
            )
            .await
            .map_err(|e| format!("ax_move({e})"))?;

            let mut received: Option<Value> = None;
            for _ in 0..6 {
                match tokio::time::timeout(Duration::from_millis(240), root.read_message()).await {
                    Ok(Ok(m)) => {
                        if matches!(m.data.as_ref(), Some(plist::Value::String(s)) if s == "hostInspectorCurrentElementChanged:")
                        {
                            if let Some(aux) = m.aux {
                                for v in aux.values {
                                    if let AuxValue::Array(b) = v {
                                        received = Some(decode_ax_archive(&b));
                                        break;
                                    }
                                }
                            }
                            break;
                        }
                    }
                    Ok(Err(e)) => return Err(format!("ax_read({e})")),
                    Err(_) => break,
                }
            }

            let Some(dec) = received else {
                break;
            };
            let val = dec.get("Value").unwrap_or(&dec);
            let caption = val
                .get("CaptionTextValue_v1")
                .and_then(|x| x.as_str())
                .or_else(|| val.get("SpokenDescriptionValue_v1").and_then(|x| x.as_str()))
                .unwrap_or("")
                .trim()
                .to_string();
            let ev = val
                .get("ElementValue_v1")
                .and_then(|e| e.get("Value"));
            let identifier = ev
                .and_then(|v| v.get("AccessibilityIdentifier_v1"))
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            let platform_bytes = ev
                .and_then(|v| v.get("PlatformElementValue_v1"))
                .and_then(|x| x.as_str())
                .and_then(|s| BASE64.decode(s.strip_prefix("data:").unwrap_or(s)).ok())
                .unwrap_or_default();

            let key = (platform_bytes.clone(), caption.clone(), identifier.clone());
            if !elements.is_empty() && seen.contains(&key) {
                break;
            }
            seen.insert(key);

            let mut actions: Vec<String> = Vec::new();
            if let Some(secs) = val.get("InspectorSectionsValue_v1").and_then(|x| x.as_array()) {
                for sec in secs {
                    if let Some(attrs) = sec
                        .get("Value")
                        .and_then(|v| v.get("ElementAttributesValue_v1"))
                        .and_then(|x| x.as_array())
                    {
                        for attr in attrs {
                            let av = attr.get("Value");
                            if av.and_then(|v| v.get("PerformsActionValue_v1")).and_then(|b| b.as_bool()) == Some(true) {
                                if let Some(name) = av.and_then(|v| v.get("HumanReadableNameValue_v1")).and_then(|s| s.as_str()) {
                                    actions.push(name.to_string());
                                }
                            }
                        }
                    }
                }
            }

            let (role, label) = parse_role_and_label(&caption);
            elements.push(AxCachedElement {
                index: elements.len(),
                role,
                label,
                caption,
                identifier,
                actions,
                platform_bytes,
            });
        }

        self.cached = elements;
        let text_tree = self
            .cached
            .iter()
            .map(|e| e.format_codex_line())
            .collect::<Vec<_>>()
            .join("\n");
        let elems_json: Vec<Value> = self.cached.iter().map(|e| e.to_json()).collect();
        Ok(json!({
            "source": "native_ios_axAuditDaemon",
            "count": elems_json.len(),
            "elapsed_ms": t0.elapsed().as_millis() as u64,
            "visuals_on": self.visuals_on,
            "text_tree": text_tree,
            "elements": elems_json,
        }))
    }

    fn resolve_cached(&self, index: Option<usize>, query: Option<&str>) -> Result<AxCachedElement, String> {
        if let Some(i) = index {
            return self
                .cached
                .get(i)
                .cloned()
                .ok_or_else(|| format!("ax_index_out_of_range({i}, cached={})", self.cached.len()));
        }
        if let Some(q) = query.map(|s| s.trim()).filter(|s| !s.is_empty()) {
            let ql = q.to_ascii_lowercase();
            if let Some(exact) = self.cached.iter().find(|e| {
                e.label.to_ascii_lowercase() == ql || e.identifier.to_ascii_lowercase() == ql
            }) {
                return Ok(exact.clone());
            }
            if let Some(sub) = self.cached.iter().find(|e| {
                e.label.to_ascii_lowercase().contains(&ql)
                    || e.caption.to_ascii_lowercase().contains(&ql)
                    || e.identifier.to_ascii_lowercase().contains(&ql)
            }) {
                return Ok(sub.clone());
            }
            return Err(format!("ax_element_not_found({q})"));
        }
        Err("ax_target_missing(provide index or query)".to_string())
    }

    async fn focus_element(
        &mut self,
        index: Option<usize>,
        query: Option<&str>,
        show_visuals: bool,
    ) -> Result<Value, String> {
        let el = self.resolve_cached(index, query)?;
        if show_visuals && !self.visuals_on {
            self.set_visuals(true).await?;
        }
        let mut root = self.dtx.root_channel();
        root.call_method(
            Some(plist::Value::String("deviceInspectorFocusOnElement:".into())),
            Some(vec![AuxValue::archived_value(el.to_ax_plist())]),
            false,
        )
        .await
        .map_err(|e| format!("ax_focus({e})"))?;
        // Drain confirmation event briefly
        let _ = tokio::time::timeout(Duration::from_millis(220), root.read_message()).await;
        Ok(json!({
            "focused": el.to_json(),
            "visuals_on": self.visuals_on,
        }))
    }

    async fn activate_element(&mut self, index: Option<usize>, query: Option<&str>) -> Result<Value, String> {
        let el = self.resolve_cached(index, query)?;
        if !self.visuals_on {
            self.set_visuals(true).await?;
        }
        let ax_plist = el.to_ax_plist();
        let mut act_d = plist::Dictionary::new();
        act_d.insert(
            "AttributeNameValue_v1".into(),
            ax_passthrough(plist::Value::String("AXAction-2010".into())),
        );
        act_d.insert(
            "HumanReadableNameValue_v1".into(),
            ax_passthrough(plist::Value::String("Activate".into())),
        );
        act_d.insert(
            "PerformsActionValue_v1".into(),
            ax_passthrough(plist::Value::Integer(1.into())),
        );
        act_d.insert(
            "SettableValue_v1".into(),
            ax_passthrough(plist::Value::Integer(0.into())),
        );
        act_d.insert(
            "DisplayAsTree_v1".into(),
            ax_passthrough(plist::Value::Integer(0.into())),
        );
        act_d.insert(
            "IsInternal_v1".into(),
            ax_passthrough(plist::Value::Integer(0.into())),
        );
        act_d.insert(
            "ValueTypeValue_v1".into(),
            ax_passthrough(plist::Value::Integer(1.into())),
        );
        let mut act_outer = plist::Dictionary::new();
        act_outer.insert(
            "ObjectType".into(),
            plist::Value::String("AXAuditElementAttribute_v1".into()),
        );
        act_outer.insert(
            "Value".into(),
            ax_passthrough(plist::Value::Dictionary(act_d)),
        );

        let mut root = self.dtx.root_channel();
        let _ = root
            .call_method(
                Some(plist::Value::String("deviceInspectorFocusOnElement:".into())),
                Some(vec![AuxValue::archived_value(ax_plist.clone())]),
                false,
            )
            .await;
        tokio::time::sleep(Duration::from_millis(80)).await;
        root.call_method(
            Some(plist::Value::String("deviceElement:performAction:withValue:".into())),
            Some(vec![
                AuxValue::archived_value(ax_plist),
                AuxValue::archived_value(plist::Value::Dictionary(act_outer)),
                AuxValue::archived_value(plist::Value::Integer(0.into())),
            ]),
            false,
        )
        .await
        .map_err(|e| format!("ax_activate({e})"))?;
        Ok(json!({
            "activated": el.to_json(),
            "visuals_on": self.visuals_on,
            "note": "Focused native highlight ring and sent AXAction-2010 Activate (note: iOS restricts AXAction-2010 execution to debug-entitled apps; use iphone_tap for system/App Store apps).",
        }))
    }

    async fn close(mut self) {
        let mut root = self.dtx.root_channel();
        let _ = root
            .call_method(
                Some(plist::Value::String("deviceInspectorShowVisuals:".into())),
                Some(vec![AuxValue::archived_value(plist::Value::Boolean(false))]),
                false,
            )
            .await;
        let _ = root
            .call_method(
                Some(plist::Value::String("deviceInspectorEnable:".into())),
                Some(vec![AuxValue::archived_value(plist::Value::Boolean(false))]),
                false,
            )
            .await;
    }
}

async fn ensure_ax<'a>(
    ax_client: &'a mut Option<PersistentAxClient>,
    adapter: &mut AdapterHandle,
    handshake: &mut RsdHandshake,
) -> Result<&'a mut PersistentAxClient, String> {
    if ax_client.is_none() {
        *ax_client = Some(PersistentAxClient::connect(adapter, handshake).await?);
    }
    Ok(ax_client.as_mut().unwrap())
}

fn parse_png_dimensions(data: &[u8]) -> Option<(u32, u32)> {
    const MAGIC: &[u8; 8] = b"\x89PNG\r\n\x1a\n";
    if data.len() < 24 || &data[..8] != MAGIC || &data[12..16] != b"IHDR" {
        return None;
    }
    let w = u32::from_be_bytes([data[16], data[17], data[18], data[19]]);
    let h = u32::from_be_bytes([data[20], data[21], data[22], data[23]]);
    Some((w, h))
}

fn key_name_to_usage(name: &str) -> Option<u64> {
    if name == " " { return Some(0x2C); }
    match name.trim().to_ascii_lowercase().as_str() {
        "return" | "enter" => Some(0x28),
        "esc" | "escape" => Some(0x29),
        "backspace" | "delete_backward" => Some(0x2A),
        "tab" => Some(0x2B),
        "space" => Some(0x2C),
        "delete" | "del" | "forward_delete" => Some(0x4C),
        "right" | "arrowright" => Some(0x4F),
        "left" | "arrowleft" => Some(0x50),
        "down" | "arrowdown" => Some(0x51),
        "up" | "arrowup" => Some(0x52),
        "home" => Some(0x4A),
        "end" => Some(0x4D),
        "pageup" | "page_up" => Some(0x4B),
        "pagedown" | "page_down" => Some(0x4E),
        other if other.len() == 1 => {
            let c = other.chars().next()?;
            ascii_to_hid_usage(c).map(|(u, _)| u)
        }
        _ => None,
    }
}

#[path = "../../control_stream.rs"]
mod control_stream;
use control_stream::ActiveHidGate;
#[path = "../../hid_text.rs"]
mod hid_text;
use hid_text::ascii_to_hid_usage;

async fn establish_rsd_lan(
    host_ip: IpAddr,
    rp_port: u16,
    pairing_path: &str,
) -> Result<(AdapterHandle, RsdHandshake, u16), String> {
    let mut rpf = RpPairingFile::read_from_file(pairing_path)
        .await
        .map_err(|e| format!("read_pairing({e})"))?;

    let rp_addr = SocketAddr::new(host_ip, rp_port);
    let rp_stream = tokio::time::timeout(
        Duration::from_secs(8),
        tokio::net::TcpStream::connect(rp_addr),
    )
    .await
    .map_err(|_| "rp_connect_timeout".to_string())?
    .map_err(|e| format!("rp_connect({e})"))?;

    let socket = RpPairingSocket::new(rp_stream);
    let mut rpc = RemotePairingClient::new(socket, "iua-mac");
    tokio::time::timeout(
        Duration::from_secs(12),
        rpc.connect(&mut rpf, async || "000000".to_string()),
    )
    .await
    .map_err(|_| "pair_verify_timeout".to_string())?
    .map_err(|e: IdeviceError| format!("pair_verify({e})"))?;

    let tunnel_port = tokio::time::timeout(Duration::from_secs(8), rpc.create_tcp_listener())
        .await
        .map_err(|_| "create_listener_timeout".to_string())?
        .map_err(|e| format!("create_listener({e})"))?;

    let tun_addr = SocketAddr::new(host_ip, tunnel_port);
    let tun_stream = tokio::time::timeout(
        Duration::from_secs(8),
        tokio::net::TcpStream::connect(tun_addr),
    )
    .await
    .map_err(|_| "tun_connect_timeout".to_string())?
    .map_err(|e| format!("tun_connect({e})"))?;

    let tunnel = tokio::time::timeout(
        Duration::from_secs(12),
        connect_tls_psk_tunnel_native(tun_stream, rpc.encryption_key()),
    )
    .await
    .map_err(|_| "tls_psk_timeout".to_string())?
    .map_err(|e| format!("tls_psk({e})"))?;

    let client_ip: IpAddr = tunnel
        .info
        .client_address
        .parse()
        .map_err(|e| format!("client_ip({e})"))?;
    let server_ip: IpAddr = tunnel
        .info
        .server_address
        .parse()
        .map_err(|e| format!("server_ip({e})"))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;

    let raw = tunnel.into_inner();
    let mut adapter = Adapter::new(Box::new(raw), client_ip, server_ip);
    adapter.set_mss(mtu.min(8192).saturating_sub(60).max(536));
    let mut adapter = adapter.to_async_handle();

    let rsd_stream = tokio::time::timeout(Duration::from_secs(8), adapter.connect(rsd_port))
        .await
        .map_err(|_| "rsd_connect_timeout".to_string())?
        .map_err(|e| format!("rsd_connect({e})"))?;

    let handshake = tokio::time::timeout(Duration::from_secs(8), RsdHandshake::new(rsd_stream))
        .await
        .map_err(|_| "rsd_handshake_timeout".to_string())?
        .map_err(|e| format!("rsd_handshake({e})"))?;

    Ok((adapter, handshake, tunnel_port))
}

async fn ensure_hid<'a>(
    hid_gate: &'a mut Option<ActiveHidGate>,
    adapter: &mut AdapterHandle,
    handshake: &mut RsdHandshake,
) -> Result<&'a mut ActiveHidGate, String> {
    if hid_gate.is_none() {
        *hid_gate = Some(ActiveHidGate::open(adapter, handshake, || eprintln!("IUA_MEDIA_STOP status=unconfirmed"), |_| {}).await?);
    }
    Ok(hid_gate.as_mut().unwrap())
}

#[tokio::main]
async fn main() {
    let mut args = std::env::args().skip(1);
    let mut host_str = String::new();
    let mut rp_port: u16 = 49152;
    let mut pairing_path = String::new();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--host" => host_str = args.next().unwrap_or_default(),
            "--rp-port" => rp_port = args.next().and_then(|s| s.parse().ok()).unwrap_or(49152),
            "--pairing-file" => pairing_path = args.next().unwrap_or_default(),
            _ => {}
        }
    }

    let host_ip: IpAddr = match host_str.parse() {
        Ok(ip) => ip,
        Err(e) => {
            eprintln!("invalid --host '{host_str}': {e}");
            std::process::exit(2);
        }
    };

    let (mut adapter, mut handshake, tunnel_port) =
        match establish_rsd_lan(host_ip, rp_port, &pairing_path).await {
            Ok(v) => v,
            Err(e) => {
                eprintln!("connect_failed: {e}");
                std::process::exit(1);
            }
        };

    let services_count = handshake.services.len();
    let mut screen_capture: Option<ScreenCaptureServiceClient<Box<dyn ReadWrite>>> = None;
    let mut app_service: Option<AppServiceClient<Box<dyn ReadWrite>>> = None;
    let mut hid_gate: Option<ActiveHidGate> = None;
    let mut ax_client: Option<PersistentAxClient> = None;
    let mut last_cursor: (u16, u16) = (32768, 32768);

    // Emit ready banner on stdout so parent `iua_mcp.py` knows session is up.
    let mut stdout = io::stdout().lock();
    let _ = writeln!(
        stdout,
        "{}",
        json!({"event": "ready", "host": host_ip.to_string(), "tunnel_port": tunnel_port, "services": services_count})
    );
    let _ = stdout.flush();
    drop(stdout);

    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();
    std::thread::spawn(move || {
        let stdin = io::stdin();
        for line in stdin.lock().lines() {
            match line {
                Ok(l) => {
                    if tx.send(l).is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
    });

    while let Some(line) = rx.recv().await {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let cmd: Command = match serde_json::from_str(trimmed) {
            Ok(c) => c,
            Err(e) => {
                let mut out = io::stdout().lock();
                let _ = writeln!(out, "{}", json!({"id": null, "ok": false, "error": format!("bad_json: {e}")}));
                let _ = out.flush();
                continue;
            }
        };

        let mut resp: Value = match cmd.op.as_str() {
            "status" => json!({
                "id": cmd.id,
                "ok": true,
                "host": host_ip.to_string(),
                "tunnel_port": tunnel_port,
                "services": services_count,
                "hid_ready": hid_gate.is_some(),
                "ax_ready": ax_client.is_some(),
            }),
            "services" => {
                let mut names: Vec<String> = handshake.services.keys().cloned().collect();
                names.sort();
                json!({"id": cmd.id, "ok": true, "services": names})
            }
            "hid_surfaces" => {
                let res: Result<Vec<Value>, String> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake).await?;
                    let surfaces = gate
                        .universal
                        .list_connected_services()
                        .await
                        .map_err(|e| format!("list_hid({e})"))?;
                    Ok(surfaces
                        .into_iter()
                        .map(|s| {
                            json!({
                                "service_id": s.service_id,
                                "product": s.product,
                                "primary_usage_page": s.primary_usage_page,
                                "primary_usage": s.primary_usage,
                            })
                        })
                        .collect())
                }
                .await;
                match res {
                    Ok(list) => json!({"id": cmd.id, "ok": true, "surfaces": list}),
                    Err(e) => json!({"id": cmd.id, "ok": false, "error": e}),
                }
            }
            "list_apps" => {
                let res: Result<Vec<Value>, String> = async {
                    if app_service.is_none() {
                        let svc = AppServiceClient::connect_rsd(&mut adapter, &mut handshake)
                            .await
                            .map_err(|e| format!("app_connect({e})"))?;
                        app_service = Some(svc);
                    }
                    let svc = app_service.as_mut().unwrap();
                    let apps = tokio::time::timeout(
                        Duration::from_secs(6),
                        svc.list_apps(false, true, false, false, true),
                    )
                    .await
                    .map_err(|_| "list_apps_timeout".to_string())?
                    .map_err(|e| format!("list_apps({e})"))?;
                    Ok(apps
                        .into_iter()
                        .filter(|a| !a.is_hidden)
                        .map(|a| {
                            json!({
                                "name": a.name,
                                "bundle_id": a.bundle_identifier,
                                "first_party": a.is_first_party,
                                "version": a.version,
                            })
                        })
                        .collect())
                }
                .await;
                match res {
                    Ok(list) => json!({"id": cmd.id, "ok": true, "apps": list}),
                    Err(e) => {
                        app_service = None;
                        json!({"id": cmd.id, "ok": false, "error": e})
                    }
                }
            }
            "long_press" => {
                let x = cmd.x.unwrap_or(32768);
                let y = cmd.y.unwrap_or(32768);
                let dur = Duration::from_millis(cmd.duration_ms.unwrap_or(650).clamp(150, 5000) as u64);
                let res: Result<(), String> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake).await?;
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, x, y, None)
                        .await
                        .map_err(|e| format!("lp_down({e})"))?;
                    tokio::time::sleep(dur).await;
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x, y, None)
                        .await
                        .map_err(|e| format!("lp_up({e})"))?;
                    tokio::time::sleep(Duration::from_millis(45)).await;
                    Ok(())
                }
                .await;
                match res {
                    Ok(()) => json!({"id": cmd.id, "ok": true, "message": format!("long pressed ({x}, {y})")}),
                    Err(e) => json!({"id": cmd.id, "ok": false, "error": e}),
                }
            }
            "home" => {
                // Swipe up from bottom edge (y=64800 -> y=42000) to go Home cleanly on Face ID iPhones.
                let res: Result<(), String> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake).await?;
                    gate.universal
                        .drag(32768, 64800, 32768, 42000, 8, 10)
                        .await
                        .map_err(|e| format!("home_swipe({e})"))?;
                    tokio::time::sleep(Duration::from_millis(60)).await;
                    Ok(())
                }
                .await;
                match res {
                    Ok(()) => json!({"id": cmd.id, "ok": true, "message": "went home"}),
                    Err(e) => json!({"id": cmd.id, "ok": false, "error": e}),
                }
            }
            "paste_text" => {
                let text = cmd.text.unwrap_or_default();
                let res: Result<(), String> = async {
                    let mut pb = PasteboardServiceClient::connect_rsd(&mut adapter, &mut handshake)
                        .await
                        .map_err(|e| format!("pb_connect({e})"))?;
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake).await?;
                    let indigo = gate.indigo.as_mut().ok_or("no_indigo_hid")?;
                    tokio::time::timeout(Duration::from_secs(4),
                        pb.set_text(&text, "com.apple.UIKit.pboard.general"))
                        .await.map_err(|_| "pb_set_timeout")?
                        .map_err(|e| format!("pb_set({e})"))?;
                    hid_text::command(indigo, KEY_V).await
                        .map_err(|e| format!("paste_dispatch_unconfirmed({e})"))?;
                    tokio::time::sleep(Duration::from_millis(40)).await;
                    Ok(())
                }
                .await;
                match res {
                    Ok(()) => json!({"id": cmd.id, "ok": true, "message": "sent paste command, verify field before submitting"}),
                    Err(e) => json!({"id": cmd.id, "ok": false, "error": e}),
                }
            }
            "ax_tree" => {
                let max_el = cmd.max_elements.unwrap_or(60);
                let show_vis = cmd.show_visuals.unwrap_or(false);
                let res: Result<Value, String> = async {
                    let ax = ensure_ax(&mut ax_client, &mut adapter, &mut handshake).await?;
                    ax.walk_tree(max_el, show_vis).await
                }
                .await;
                match res {
                    Ok(v) => json!({"id": cmd.id, "ok": true, "ax": v}),
                    Err(e) => {
                        ax_client = None;
                        json!({"id": cmd.id, "ok": false, "error": e})
                    }
                }
            }
            "ax_focus" => {
                let show_vis = cmd.show_visuals.unwrap_or(true);
                let res: Result<Value, String> = async {
                    let ax = ensure_ax(&mut ax_client, &mut adapter, &mut handshake).await?;
                    ax.focus_element(cmd.index, cmd.query.as_deref(), show_vis).await
                }
                .await;
                match res {
                    Ok(v) => json!({"id": cmd.id, "ok": true, "ax": v}),
                    Err(e) => {
                        if e.contains("socket") || e.contains("io") || e.contains("closed") {
                            ax_client = None;
                        }
                        json!({"id": cmd.id, "ok": false, "error": e})
                    }
                }
            }
            "ax_activate" => {
                let res: Result<Value, String> = async {
                    let ax = ensure_ax(&mut ax_client, &mut adapter, &mut handshake).await?;
                    ax.activate_element(cmd.index, cmd.query.as_deref()).await
                }
                .await;
                match res {
                    Ok(v) => json!({"id": cmd.id, "ok": true, "ax": v}),
                    Err(e) => {
                        if e.contains("socket") || e.contains("io") || e.contains("closed") {
                            ax_client = None;
                        }
                        json!({"id": cmd.id, "ok": false, "error": e})
                    }
                }
            }
            "ax_visuals" => {
                let enabled = cmd.enabled.unwrap_or(true);
                let res: Result<(), String> = async {
                    let ax = ensure_ax(&mut ax_client, &mut adapter, &mut handshake).await?;
                    ax.set_visuals(enabled).await
                }
                .await;
                match res {
                    Ok(()) => json!({"id": cmd.id, "ok": true, "visuals_on": enabled}),
                    Err(e) => {
                        ax_client = None;
                        json!({"id": cmd.id, "ok": false, "error": e})
                    }
                }
            }
            "screenshot" => {
                let res: Result<(Vec<u8>, u32, u32), String> = async {
                    if screen_capture.is_none() {
                        let sc =
                            ScreenCaptureServiceClient::connect_rsd(&mut adapter, &mut handshake)
                                .await
                                .map_err(|e| format!("sc_connect({e})"))?;
                        screen_capture = Some(sc);
                    }
                    let sc = screen_capture.as_mut().unwrap();
                    let png = tokio::time::timeout(
                        Duration::from_secs(10),
                        sc.take_screenshot(None, ImageFormat::Png),
                    )
                    .await
                    .map_err(|_| "sc_timeout".to_string())?
                    .map_err(|e| format!("sc_take({e})"))?;
                    let (w, h) = parse_png_dimensions(&png).ok_or_else(|| "bad_png".to_string())?;
                    Ok((png, w, h))
                }
                .await;
                match res {
                    Ok((png, w, h)) => json!({
                        "id": cmd.id,
                        "ok": true,
                        "width": w,
                        "height": h,
                        "bytes": png.len(),
                        "png_base64": BASE64.encode(&png),
                    }),
                    Err(e) => {
                        screen_capture = None;
                        json!({"id": cmd.id, "ok": false, "error": e})
                    }
                }
            }
            "tap" => {
                let x = cmd.x.unwrap_or(32768);
                let y = cmd.y.unwrap_or(32768);
                let hold = Duration::from_millis(cmd.hold_ms.unwrap_or(24).clamp(12, 200) as u64);
                let (from_x, from_y) = last_cursor;
                let res: Result<(), String> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake).await?;
                    // Smooth ease-out pointer glide on virtual mouse surface (1281) before tapping
                    let steps = 8u32;
                    for i in 1..=steps {
                        let t = i as f64 / steps as f64;
                        let eased = 1.0 - (1.0 - t).powi(3);
                        let px = (from_x as f64 + (x as f64 - from_x as f64) * eased).round() as i32;
                        let py = (from_y as f64 + (y as f64 - from_y as f64) * eased).round() as i32;
                        let _ = gate
                            .universal
                            .send_digitizer(px, py, DIGITIZER_SURFACE_TOUCHSCREEN_GESTURE, None)
                            .await;
                        tokio::time::sleep(Duration::from_millis(8)).await;
                    }
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, x, y, None)
                        .await
                        .map_err(|e| format!("tap_down({e})"))?;
                    tokio::time::sleep(hold).await;
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x, y, None)
                        .await
                        .map_err(|e| format!("tap_up({e})"))?;
                    tokio::time::sleep(Duration::from_millis(30)).await;
                    Ok(())
                }
                .await;
                if res.is_ok() {
                    last_cursor = (x, y);
                }
                match res {
                    Ok(()) => json!({"id": cmd.id, "ok": true, "message": format!("tapped ({x}, {y})")}),
                    Err(e) => json!({"id": cmd.id, "ok": false, "error": e}),
                }
            }
            "tap_batch" => {
                let points = cmd.points.unwrap_or_default();
                let hold = Duration::from_millis(cmd.hold_ms.unwrap_or(24).clamp(12, 150) as u64);
                let gap = Duration::from_millis(cmd.gap_ms.unwrap_or(40).clamp(10, 400) as u64);
                let res: Result<usize, String> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake).await?;
                    for (idx, pt) in points.iter().enumerate() {
                        gate.universal
                            .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, pt[0], pt[1], None)
                            .await
                            .map_err(|e| format!("batch_down({e})"))?;
                        tokio::time::sleep(hold).await;
                        gate.universal
                            .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, pt[0], pt[1], None)
                            .await
                            .map_err(|e| format!("batch_up({e})"))?;
                        if idx + 1 < points.len() {
                            tokio::time::sleep(gap).await;
                        }
                    }
                    tokio::time::sleep(Duration::from_millis(45)).await;
                    Ok(points.len())
                }
                .await;
                match res {
                    Ok(n) => json!({"id": cmd.id, "ok": true, "count": n, "message": format!("batch tapped {n} points")}),
                    Err(e) => json!({"id": cmd.id, "ok": false, "error": e}),
                }
            }
            "drag" => {
                let x1 = cmd.x1.unwrap_or(32768);
                let y1 = cmd.y1.unwrap_or(32768);
                let x2 = cmd.x2.unwrap_or(32768);
                let y2 = cmd.y2.unwrap_or(32768);
                let steps = cmd.steps.unwrap_or(12).max(1);
                let delay_ms = cmd.delay_ms.unwrap_or(12);
                let res: Result<(), String> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake).await?;
                    gate.universal
                        .drag(x1, y1, x2, y2, steps, delay_ms)
                        .await
                        .map_err(|e| format!("drag({e})"))?;
                    tokio::time::sleep(Duration::from_millis(45)).await;
                    Ok(())
                }
                .await;
                match res {
                    Ok(()) => json!({"id": cmd.id, "ok": true, "message": format!("dragged ({x1},{y1})->({x2},{y2})")}),
                    Err(e) => json!({"id": cmd.id, "ok": false, "error": e}),
                }
            }
            "type" => {
                let text = cmd.text.unwrap_or_default();
                let res: Result<usize, String> = async {
                    let keys = hid_text::encode(&text).ok_or("unsupported HID text")?;
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake).await?;
                    let indigo = gate
                        .indigo
                        .as_mut()
                        .ok_or_else(|| "no_indigo_hid".to_string())?;
                    hid_text::send(indigo, keys).await
                        .map_err(|e| format!("type_partial({e})"))?;
                    Ok(text.len())
                }
                .await;
                match res {
                    Ok(n) => json!({"id": cmd.id, "ok": true, "message": format!("sent {n} HID keys, verify field before submitting")}),
                    Err(e) => json!({"id": cmd.id, "ok": false, "error": e}),
                }
            }
            "key" => {
                let name = cmd.name.unwrap_or_default();
                let res: Result<(), String> = async {
                    let usage =
                        key_name_to_usage(&name).ok_or_else(|| format!("unknown_key({name})"))?;
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake).await?;
                    let indigo = gate
                        .indigo
                        .as_mut()
                        .ok_or_else(|| "no_indigo_hid".to_string())?;
                    indigo
                        .send_keyboard(usage, ButtonState::Down)
                        .await
                        .map_err(|e| format!("key_down({e})"))?;
                    tokio::time::sleep(Duration::from_millis(20)).await;
                    indigo
                        .send_keyboard(usage, ButtonState::Up)
                        .await
                        .map_err(|e| format!("key_up({e})"))?;
                    Ok(())
                }
                .await;
                match res {
                    Ok(()) => json!({"id": cmd.id, "ok": true, "message": format!("pressed {name}")}),
                    Err(e) => json!({"id": cmd.id, "ok": false, "error": e}),
                }
            }
            "launch" => {
                let bundle = cmd.bundle_id.unwrap_or_default();
                let res: Result<(), String> = async {
                    if app_service.is_none() {
                        let svc = AppServiceClient::connect_rsd(&mut adapter, &mut handshake)
                            .await
                            .map_err(|e| format!("app_connect({e})"))?;
                        app_service = Some(svc);
                    }
                    let svc = app_service.as_mut().unwrap();
                    svc.launch_application(&bundle, &[], false, false, None, None, None)
                        .await
                        .map_err(|e| format!("launch({e})"))?;
                    Ok(())
                }
                .await;
                match res {
                    Ok(()) => json!({"id": cmd.id, "ok": true, "message": format!("launched {bundle}")}),
                    Err(e) => {
                        app_service = None;
                        json!({"id": cmd.id, "ok": false, "error": e})
                    }
                }
            }
            "close" => {
                let mut out = io::stdout().lock();
                let _ = writeln!(out, "{}", json!({"id": cmd.id, "ok": true}));
                let _ = out.flush();
                break;
            }
            other => json!({"id": cmd.id, "ok": false, "error": format!("unknown_op({other})")}),
        };

        // Never keep capture running while a person or model decides the next step.
        if let Some(gate) = hid_gate.take() {
            if let Err(reason) = gate.close().await {
                resp = json!({"id": cmd.id, "ok": false, "error": format!("{reason}: action may have completed, do not retry")});
            }
        }
        let mut out = io::stdout().lock();
        let _ = writeln!(out, "{}", resp);
        let _ = out.flush();
    }

    if let Some(ax) = ax_client.take() {
        ax.close().await;
    }
}
