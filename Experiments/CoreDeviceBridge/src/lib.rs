// On-device CoreDevice bridge for IUA.
// Uses MIT-licensed `idevice` (Copyright 2026 Jackson Coxson) over either
// direct local TUN loopback or IUA's local WireGuard TCP forwarder.
//
// Features:
// - Persistent RSD + ScreenCapture + AppService, short-lived DisplayService and HID
// - Live DisplayService HEVC (H.265) RTP depacketizer streaming Annex-B NALUs to iOS VideoToolbox (<15ms capture)
// - Ultra-fast single tap (~45ms) and multi-tap batch execution inside one FFI roundtrip
// - Virtual USB HID Absolute Pointer/Mouse service for native iOS cross-App cursor animation

use std::ffi::{CStr, c_char};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc as std_mpsc};
use std::thread::JoinHandle;
use std::time::Duration;

// Swift reads the error synchronously on the FFI caller thread. One global
// slot allowed unrelated commands to replace or clear an outstanding error.
thread_local! {
    static LAST_ERROR: std::cell::RefCell<String> = const { std::cell::RefCell::new(String::new()) };
}

fn set_last_error(msg: impl Into<String>) {
    LAST_ERROR.with_borrow_mut(|slot| *slot = msg.into());
}

fn clear_last_error() {
    LAST_ERROR.with_borrow_mut(String::clear);
}

fn last_error() -> String {
    LAST_ERROR.with_borrow(Clone::clone)
}

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use idevice::core_device::hid::{
    ButtonState, IndigoHidClient, TOUCHSCREEN_STATE_CONTACT, TOUCHSCREEN_STATE_RELEASE,
};
use idevice::core_device::{
    AppListEntry, AppServiceClient, CoreDeviceError,
    HevcDepacketizer, ImageFormat, PasteboardServiceClient, RtpPacket,
    ScreenCaptureServiceClient,
};
use idevice::dvt::message::{Aux, AuxValue, Message, MessageHeader, PayloadHeader};
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::remote_pairing::{
    RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::adapter::Adapter;
use idevice::tcp::handle::AdapterHandle;
use idevice::{IdeviceError, ReadWrite, RemoteXpcClient, RsdService};
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;
use tokio::sync::mpsc;

const KEY_A: u64 = 0x04;
const KEY_H: u64 = 0x0B;
const KEY_V: u64 = 0x19;
const KEY_BACKSPACE: u64 = 0x2A;
const HID_PAGE_CONSUMER: u64 = 0x0C;
const HID_USAGE_AC_HOME: u64 = 0x0040;
const GENERAL_PASTEBOARD: &str = "com.apple.UIKit.pboard.general";
const CORE_DEVICE_VERSION_STR: &str = "629.3";
const FEATURE_STREAM_APP_LIST: &str = "com.apple.coredevice.feature.streamapplist";
const APP_LIST_CACHE_TTL: Duration = Duration::from_secs(60);

/// Semantic C-ABI error classification so callers only tear down WireGuard/RSD
/// on transport/timeout failures (`-2`, `-3`, `-4`), never on AX misses (`-5`),
/// CoreDevice semantic RPC errors (`-6`), or local action refusals (`-7`).
#[derive(Debug, Clone, PartialEq, Eq)]
enum SessionErr {
    Transport(String),
    AxMiss(String),
    Semantic(String),
    Refusal(String),
}

impl SessionErr {
    fn code(&self) -> i32 {
        match self {
            SessionErr::Transport(_) => -3,
            SessionErr::AxMiss(_) => -5,
            SessionErr::Semantic(_) => -6,
            SessionErr::Refusal(_) => -7,
        }
    }

    fn into_message(self) -> String {
        match self {
            SessionErr::Transport(s)
            | SessionErr::AxMiss(s)
            | SessionErr::Semantic(s)
            | SessionErr::Refusal(s) => s,
        }
    }
}

fn is_idevice_semantic_error(e: &IdeviceError) -> bool {
    match e {
        IdeviceError::CoreDevice(ce) => matches!(
            ce,
            CoreDeviceError::DeviceError(_)
                | CoreDeviceError::InvalidArgument(_)
                | CoreDeviceError::TooManyTouchscreenContacts(_)
                | CoreDeviceError::InvalidTouchscreenContactIdentity(_)
                | CoreDeviceError::DuplicateTouchscreenContactIdentity(_)
                | CoreDeviceError::NoTouchscreenContacts
        ),
        IdeviceError::NotFound
        | IdeviceError::ServiceNotFound
        | IdeviceError::DeviceLocked
        | IdeviceError::DeveloperModeNotEnabled
        | IdeviceError::GetProhibited
        | IdeviceError::MalformedCommand
        | IdeviceError::CanceledByUser
        | IdeviceError::UnsupportedWatchKey
        | IdeviceError::UnknownErrorType(_) => true,
        _ => false,
    }
}

fn is_idevice_broken_stream_error(e: &IdeviceError) -> bool {
    match e {
        IdeviceError::Socket(_)
        | IdeviceError::Timeout
        | IdeviceError::NoEstablishedConnection
        | IdeviceError::SessionInactive
        | IdeviceError::NotEnoughBytes(_, _)
        | IdeviceError::Xpc(_)
        | IdeviceError::CdTunnel(_)
        | IdeviceError::Heartbeat(_) => true,
        IdeviceError::UnexpectedResponse(msg) => {
            let low = msg.to_ascii_lowercase();
            low.contains("closed") || low.contains("eof") || low.contains("reset")
        }
        _ => false,
    }
}

fn extract_debug_string_values(raw: &str, key: &str) -> Vec<String> {
    let needle = format!("\"{key}\": String(\"");
    let mut results = Vec::new();
    let mut rest = raw;
    while let Some(pos) = rest.find(&needle) {
        let after = &rest[pos + needle.len()..];
        let mut out = String::new();
        let mut chars = after.chars();
        let mut escaped = false;
        let mut consumed = 0usize;
        for ch in chars.by_ref() {
            consumed += ch.len_utf8();
            if escaped {
                match ch {
                    'n' => out.push(' '),
                    't' => out.push(' '),
                    'r' => {}
                    other => out.push(other),
                }
                escaped = false;
                continue;
            }
            if ch == '\\' {
                escaped = true;
                continue;
            }
            if ch == '"' {
                break;
            }
            out.push(ch);
        }
        let trimmed = out.trim().to_string();
        if !trimmed.is_empty() && !results.contains(&trimmed) {
            results.push(trimmed);
        }
        rest = &after[consumed..];
    }
    results
}

fn extract_debug_int_value(raw: &str, key: &str) -> Option<String> {
    let needle = format!("\"{key}\": Integer(");
    let pos = raw.find(&needle)?;
    let after = &raw[pos + needle.len()..];
    let digits: String = after
        .chars()
        .skip_while(|c| !c.is_ascii_digit() && *c != '-')
        .take_while(|c| c.is_ascii_digit() || *c == '-')
        .collect();
    if digits.is_empty() { None } else { Some(digits) }
}

fn strip_data_arrays(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(320));
    let mut rest = raw;
    while let Some(pos) = rest.find("Data([") {
        out.push_str(&rest[..pos]);
        out.push_str("Data(<omitted>)");
        let after = &rest[pos + 6..];
        if let Some(end) = after.find("])") {
            rest = &after[end + 2..];
        } else {
            rest = "";
            break;
        }
        if out.len() >= 280 {
            break;
        }
    }
    if out.len() < 280 {
        out.push_str(rest);
    }
    if out.chars().count() > 240 {
        let mut truncated: String = out.chars().take(240).collect();
        truncated.push_str("...");
        truncated
    } else {
        out
    }
}

fn summarize_coredevice_error(raw: &str) -> String {
    let domains = extract_debug_string_values(raw, "domain");
    let code = extract_debug_int_value(raw, "code");
    let mut reasons = Vec::new();
    for key in [
        "NSLocalizedFailureReason",
        "NSLocalizedDescription",
        "NSDebugDescription",
    ] {
        for v in extract_debug_string_values(raw, key) {
            if !reasons.contains(&v) {
                reasons.push(v);
            }
        }
    }

    if !reasons.is_empty() || !domains.is_empty() || code.is_some() {
        let mut head = String::from("device_error(");
        let mut has_meta = false;
        if let Some(d) = domains.first() {
            head.push_str("domain=");
            head.push_str(d);
            has_meta = true;
        }
        if let Some(c) = code {
            if has_meta {
                head.push_str(", ");
            }
            head.push_str("code=");
            head.push_str(&c);
            has_meta = true;
        }
        if !reasons.is_empty() {
            if has_meta {
                head.push_str(": ");
            }
            head.push_str(&reasons.join(" | "));
        }
        head.push(')');
        if head.chars().count() > 320 {
            let mut truncated: String = head.chars().take(317).collect();
            truncated.push_str("...)");
            return truncated;
        }
        return head;
    }

    format!("device_error({})", strip_data_arrays(raw))
}

fn format_idevice_error_concise(e: &IdeviceError) -> String {
    match e {
        IdeviceError::CoreDevice(CoreDeviceError::DeviceError(raw)) => {
            summarize_coredevice_error(raw)
        }
        other => other.to_string(),
    }
}

fn classify_idevice_err(prefix: &str, e: &IdeviceError) -> SessionErr {
    let msg = format!("{prefix}({})", format_idevice_error_concise(e));
    if is_idevice_semantic_error(e) {
        SessionErr::Semantic(msg)
    } else {
        SessionErr::Transport(msg)
    }
}

fn normalize_ios_app_path(path: &str) -> String {
    let mut s = path.trim();
    if let Some(stripped) = s.strip_prefix("file://") {
        s = stripped;
    }
    if let Some(stripped) = s.strip_prefix("/private/") {
        let owned = format!("/{stripped}");
        return normalize_ios_app_path(&owned);
    }
    let s = s.trim_end_matches('/');
    if let Some(idx) = s.find(".app/") {
        return s[..idx + 4].to_string();
    }
    s.to_string()
}

fn app_bundle_basename(path: &str) -> Option<&str> {
    path.split('/').find(|seg| seg.ends_with(".app"))
}

fn builtin_ios_app_from_basename(app_dir: &str) -> Option<(&'static str, &'static str)> {
    match app_dir.to_ascii_lowercase().as_str() {
        "springboard.app" => Some(("com.apple.springboard", "SpringBoard")),
        "mobilesafari.app" => Some(("com.apple.mobilesafari", "Safari")),
        "preferences.app" | "settings.app" => Some(("com.apple.Preferences", "设置")),
        "calculator.app" => Some(("com.apple.calculator", "计算器")),
        "mobilecal.app" => Some(("com.apple.mobilecal", "日历")),
        "mobilenotes.app" => Some(("com.apple.mobilenotes", "备忘录")),
        "mobiletimer.app" => Some(("com.apple.mobiletimer", "时钟")),
        "appstore.app" => Some(("com.apple.AppStore", "App Store")),
        "mobilesms.app" => Some(("com.apple.MobileSMS", "信息")),
        "mobilephone.app" => Some(("com.apple.mobilephone", "电话")),
        "mobilemail.app" => Some(("com.apple.mobilemail", "邮件")),
        "maps.app" => Some(("com.apple.Maps", "地图")),
        "weather.app" => Some(("com.apple.weather", "天气")),
        "camera.app" => Some(("com.apple.camera", "相机")),
        "mobileslideshow.app" => Some(("com.apple.mobileslideshow", "照片")),
        _ => None,
    }
}

fn match_executable_to_app(
    exec_rel: &str,
    app_entries_by_path: &[(String, String, String)],
) -> Option<(String, String)> {
    if exec_rel.trim().is_empty() {
        return None;
    }
    let norm = normalize_ios_app_path(exec_rel);
    if let Some((_, bid, name)) = app_entries_by_path
        .iter()
        .find(|(p, _, _)| !p.is_empty() && p == &norm)
    {
        return Some((bid.clone(), name.clone()));
    }
    if let Some(base) = app_bundle_basename(&norm) {
        if let Some((_, bid, name)) = app_entries_by_path.iter().find(|(p, _, _)| {
            app_bundle_basename(p).is_some_and(|b| b.eq_ignore_ascii_case(base))
        }) {
            return Some((bid.clone(), name.clone()));
        }
        if let Some((bid, name)) = builtin_ios_app_from_basename(base) {
            return Some((bid.to_string(), name.to_string()));
        }
    }
    None
}

fn is_ax_miss_error(e: &str) -> bool {
    e == "ax_target_missing"
        || e.starts_with("ax_index_out_of_range")
        || e.starts_with("ax_element_not_found")
        || e.starts_with("ax_element_offscreen")
}

fn classify_ax_err(e: String) -> SessionErr {
    if is_ax_miss_error(&e) {
        SessionErr::AxMiss(e)
    } else {
        SessionErr::Transport(e)
    }
}

fn handshake_supports_stream_apps(handshake: &RsdHandshake) -> bool {
    let app_service_name = AppServiceClient::rsd_service_name();
    handshake
        .services
        .get(app_service_name.as_ref())
        .and_then(|service| service.features.as_ref())
        .is_some_and(|features| {
            features
                .iter()
                .any(|feature| feature == FEATURE_STREAM_APP_LIST)
        })
}

/// Streams installed applications over a dedicated `com.apple.coredevice.appservice`
/// RemoteXPC connection using `com.apple.coredevice.feature.streamapplist` (required on iOS 27+
/// where legacy `listapps` is no longer advertised). Using a dedicated stream also keeps the
/// persistent `AppServiceClient` connection clean for `launch_application`.
async fn stream_apps_via_rsd(
    adapter: &mut AdapterHandle,
    handshake: &RsdHandshake,
    app_clips: bool,
    removable_apps: bool,
    hidden_apps: bool,
    internal_apps: bool,
    default_apps: bool,
) -> Result<Vec<AppListEntry>, IdeviceError> {
    let app_service_name = AppServiceClient::rsd_service_name();
    let svc_port = handshake
        .services
        .get(app_service_name.as_ref())
        .map(|s| s.port)
        .ok_or(IdeviceError::ServiceNotFound)?;

    let raw_stream = tokio::time::timeout(Duration::from_secs(6), adapter.connect(svc_port))
        .await
        .map_err(|_| IdeviceError::Timeout)??;
    let mut client = RemoteXpcClient::new(Box::new(raw_stream) as Box<dyn ReadWrite>).await?;
    client.do_handshake().await?;

    let mut options = plist::Dictionary::new();
    options.insert("includeAppClips".into(), plist::Value::Boolean(app_clips));
    options.insert(
        "includeRemovableApps".into(),
        plist::Value::Boolean(removable_apps),
    );
    options.insert("includeHiddenApps".into(), plist::Value::Boolean(hidden_apps));
    options.insert(
        "includeInternalApps".into(),
        plist::Value::Boolean(internal_apps),
    );
    options.insert(
        "includeDefaultApps".into(),
        plist::Value::Boolean(default_apps),
    );
    options.insert(
        "includeAppGroupIdentifiers".into(),
        plist::Value::Boolean(false),
    );
    options.insert(
        "includeContainerPaths".into(),
        plist::Value::Boolean(false),
    );
    options.insert(
        "requireContainerAccess".into(),
        plist::Value::Boolean(false),
    );

    let side_channel = uuid::Uuid::new_v4();
    let mut stream_proxy = idevice::xpc::Dictionary::new();
    stream_proxy.insert(
        "sideChannel".into(),
        idevice::xpc::XPCObject::Uuid(side_channel),
    );
    let mut stream_input = idevice::xpc::Dictionary::new();
    stream_input.insert(
        "actualInput".into(),
        idevice::xpc::XPCObject::from(plist::Value::Dictionary(options)),
    );
    stream_input.insert("streamProxy".into(), stream_proxy.into());

    let mut version_dict = idevice::xpc::Dictionary::new();
    version_dict.insert(
        "originalComponentsCount".into(),
        idevice::xpc::XPCObject::Int64(2),
    );
    version_dict.insert(
        "components".into(),
        idevice::xpc::XPCObject::Array(vec![
            idevice::xpc::XPCObject::UInt64(629),
            idevice::xpc::XPCObject::UInt64(3),
        ]),
    );
    version_dict.insert(
        "stringValue".into(),
        idevice::xpc::XPCObject::String(CORE_DEVICE_VERSION_STR.into()),
    );

    let mut req = idevice::xpc::Dictionary::new();
    req.insert(
        "CoreDevice.CoreDeviceDDIProtocolVersion".into(),
        idevice::xpc::XPCObject::Int64(2),
    );
    req.insert(
        "CoreDevice.action".into(),
        idevice::xpc::Dictionary::new().into(),
    );
    req.insert("CoreDevice.coreDeviceVersion".into(), version_dict.into());
    req.insert(
        "CoreDevice.deviceIdentifier".into(),
        idevice::xpc::XPCObject::String(uuid::Uuid::new_v4().to_string()),
    );
    req.insert(
        "CoreDevice.featureIdentifier".into(),
        idevice::xpc::XPCObject::String(FEATURE_STREAM_APP_LIST.into()),
    );
    req.insert("CoreDevice.input".into(), stream_input.into());
    req.insert(
        "CoreDevice.invocationIdentifier".into(),
        idevice::xpc::XPCObject::String(uuid::Uuid::new_v4().to_string()),
    );

    client.send_object(req, true).await?;

    let mut apps = Vec::new();
    loop {
        let response = client.recv_root().await?;
        let mut resp_dict = response
            .into_dictionary()
            .ok_or(CoreDeviceError::MalformedField("(root)"))?;
        let mut status = match resp_dict.remove("CoreDevice.XPCMessageKey.sideChannelStatus") {
            Some(plist::Value::Dictionary(status)) => status,
            Some(_) => return Err(CoreDeviceError::MalformedField("sideChannelStatus").into()),
            None => {
                return match resp_dict.get("CoreDevice.error") {
                    Some(err) => Err(CoreDeviceError::DeviceError(format!("{err:?}")).into()),
                    None => Err(CoreDeviceError::MissingField("sideChannelStatus").into()),
                };
            }
        };

        if let Some(err) = status.remove("receivedError") {
            return Err(CoreDeviceError::DeviceError(format!("{err:?}")).into());
        }
        if status.contains_key("finishStreaming") {
            break;
        }

        let pushing = status
            .remove("pushing")
            .and_then(plist::Value::into_dictionary)
            .ok_or(CoreDeviceError::MissingField("pushing"))?;
        let elements = pushing
            .get("elements")
            .and_then(plist::Value::as_array)
            .ok_or(CoreDeviceError::MalformedField("elements"))?;
        for element in elements {
            let entry: AppListEntry = plist::from_value(element).map_err(|_| {
                IdeviceError::UnexpectedResponse("failed to parse streamed app list entry".into())
            })?;
            apps.push(entry);
        }
    }

    Ok(apps)
}

type ForwardPortFn = extern "C" fn(u16) -> u16;
type VideoNaluCallbackFn = extern "C" fn(*const u8, usize);

fn parse_png_dimensions(data: &[u8]) -> Option<(u32, u32)> {
    const MAGIC: &[u8; 8] = b"\x89PNG\r\n\x1a\n";
    if data.len() < 24 || &data[..8] != MAGIC || &data[12..16] != b"IHDR" {
        return None;
    }
    let w = u32::from_be_bytes([data[16], data[17], data[18], data[19]]);
    let h = u32::from_be_bytes([data[20], data[21], data[22], data[23]]);
    Some((w, h))
}

enum TransportTarget {
    Bridge {
        rp_local_port: u16,
        forward_fn: ForwardPortFn,
    },
    Direct {
        ip: IpAddr,
        rp_port: u16,
    },
}

fn validate_direct_loopback_ip(raw: &str) -> Result<IpAddr, String> {
    let trimmed = raw.trim();
    let ip: IpAddr = trimmed
        .parse()
        .map_err(|_| format!("invalid_loopback_ip({trimmed})"))?;
    let allowed = match ip {
        IpAddr::V4(v4) => {
            !v4.is_unspecified()
                && !v4.is_broadcast()
                && !v4.is_multicast()
                && (v4.is_private() || v4.is_loopback() || v4.is_link_local())
        }
        IpAddr::V6(v6) => {
            let seg0 = v6.segments()[0];
            let is_ula = (seg0 & 0xfe00) == 0xfc00;
            let is_link_local = (seg0 & 0xffc0) == 0xfe80;
            !v6.is_unspecified() && !v6.is_multicast() && (v6.is_loopback() || is_ula || is_link_local)
        }
    };
    if !allowed {
        return Err(format!("non_local_loopback_ip({trimmed})"));
    }
    Ok(ip)
}

fn missing_core_ddi_services(handshake: &RsdHandshake) -> Vec<&'static str> {
    let mut missing = Vec::new();
    if !handshake
        .services
        .contains_key(AppServiceClient::rsd_service_name().as_ref())
    {
        missing.push("appservice");
    }
    if !handshake
        .services
        .contains_key(ScreenCaptureServiceClient::rsd_service_name().as_ref())
    {
        missing.push("screencapture");
    }
    missing
}

fn format_ddi_missing_error(missing: &[&str]) -> String {
    format!("ddi_not_mounted(missing={})", missing.join(","))
}

async fn refresh_rsd_handshake(
    adapter: &mut AdapterHandle,
    rsd_port: u16,
    budget: Duration,
) -> Result<RsdHandshake, String> {
    let deadline = tokio::time::Instant::now() + budget;
    let connect_left = deadline.saturating_duration_since(tokio::time::Instant::now());
    let rsd_stream = tokio::time::timeout(connect_left, adapter.connect(rsd_port))
        .await
        .map_err(|_| "rsd_connect_timeout".to_string())?
        .map_err(|e| format!("rsd_connect({e})"))?;
    let hs_left = deadline.saturating_duration_since(tokio::time::Instant::now());
    tokio::time::timeout(hs_left, RsdHandshake::new(rsd_stream))
        .await
        .map_err(|_| "rsd_handshake_timeout".to_string())?
        .map_err(|e| format!("rsd_handshake({e})"))
}

fn rsd_service_port(handshake: &RsdHandshake, name: &str) -> Option<u16> {
    handshake.services.get(name).map(|s| s.port)
}

fn ax_service_ports_changed(old_hs: &RsdHandshake, new_hs: &RsdHandshake) -> bool {
    const AX_SVC_NAMES: [&str; 2] = [
        "com.apple.accessibility.axAuditDaemon.remoteserver",
        "com.apple.instruments.dtservicehub",
    ];
    AX_SVC_NAMES
        .iter()
        .any(|name| rsd_service_port(old_hs, name) != rsd_service_port(new_hs, name))
}

fn is_connect_retryable_via_rsd_refresh(err: &IdeviceError) -> bool {
    matches!(err, IdeviceError::ServiceNotFound) || is_idevice_broken_stream_error(err)
}

async fn establish_rsd_session(
    pairing_path: &str,
    target: TransportTarget,
) -> Result<(AdapterHandle, RsdHandshake, u16, u16), String> {
    let mut rpf = RpPairingFile::read_from_file(pairing_path)
        .await
        .map_err(|e| format!("read_pairing({e})"))?;

    let rp_addr = match target {
        TransportTarget::Bridge { rp_local_port, .. } => {
            SocketAddr::from(([127, 0, 0, 1], rp_local_port))
        }
        TransportTarget::Direct { ip, rp_port } => SocketAddr::new(ip, rp_port),
    };
    let rp_stream = tokio::time::timeout(
        Duration::from_secs(8),
        tokio::net::TcpStream::connect(rp_addr),
    )
    .await
    .map_err(|_| "rp_connect_timeout".to_string())?
    .map_err(|e| format!("rp_connect({e})"))?;

    let socket = RpPairingSocket::new(rp_stream);
    let mut rpc = RemotePairingClient::new(socket, "iua-host");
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

    let tun_addr = match target {
        TransportTarget::Bridge { forward_fn, .. } => {
            let tun_local_port = forward_fn(tunnel_port);
            if tun_local_port == 0 {
                return Err(format!("forward_failed({tunnel_port})"));
            }
            SocketAddr::from(([127, 0, 0, 1], tun_local_port))
        }
        TransportTarget::Direct { ip, .. } => SocketAddr::new(ip, tunnel_port),
    };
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

    let mut handshake = tokio::time::timeout(Duration::from_secs(8), RsdHandshake::new(rsd_stream))
        .await
        .map_err(|_| "rsd_handshake_timeout".to_string())?
        .map_err(|e| format!("rsd_handshake({e})"))?;

    if !missing_core_ddi_services(&handshake).is_empty() {
        tokio::time::sleep(Duration::from_millis(400)).await;
        // Propagate transport/timeout errors from refresh rather than misreporting them as missing DDI.
        handshake = refresh_rsd_handshake(&mut adapter, rsd_port, Duration::from_secs(4)).await?;
        let missing = missing_core_ddi_services(&handshake);
        // Only fail fast at open time when BOTH core DDI services are absent (strong DDI-unmounted signal).
        // If only one service is slow to register, allow session open and refresh on demand.
        if missing.len() >= 2 {
            return Err(format_ddi_missing_error(&missing));
        }
    }

    Ok((adapter, handshake, tunnel_port, rsd_port))
}

struct SharedVideoState {
    startup_uncertain: AtomicBool,
    rtp_packets: AtomicU64,
    annexb_bytes: AtomicU64,
    has_param_sets: AtomicU64,
    callback: Mutex<Option<VideoNaluCallbackFn>>,
}

impl SharedVideoState {
    fn new() -> Self {
        Self {
            startup_uncertain: AtomicBool::new(false),
            rtp_packets: AtomicU64::new(0),
            annexb_bytes: AtomicU64::new(0),
            has_param_sets: AtomicU64::new(0),
            callback: Mutex::new(None),
        }
    }

    /// Resets stream counters and parameter-set flag after closing `ActiveHidGate`
    /// while keeping `callback` registered so a subsequent `ensure_hid` cleanly
    /// detects fresh VPS/SPS/PPS and resumes feeding Swift VideoToolbox.
    fn reset_stream_state(&self) {
        self.has_param_sets.store(0, Ordering::Relaxed);
        self.rtp_packets.store(0, Ordering::Relaxed);
        self.annexb_bytes.store(0, Ordering::Relaxed);
    }
}

#[path = "../../control_stream.rs"]
mod control_stream;
use control_stream::ActiveHidGate;
#[path = "../../hid_text.rs"]
mod hid_text;

// MARK: - Native iOS Accessibility Tree (DevicesApp remoteAXService)

const REMOTE_AX_SERVICE: &str = "com.apple.accessibility.axAuditDaemon.remoteAXService";
const AX_AUDIT_REMOTESERVER_SHIM_SERVICE: &str =
    "com.apple.accessibility.axAuditDaemon.remoteserver.shim.remote";
const AX_AUDIT_REMOTESERVER_SERVICE: &str =
    "com.apple.accessibility.axAuditDaemon.remoteserver";

fn find_ax_remoteserver_port(handshake: &RsdHandshake) -> Option<u16> {
    handshake
        .services
        .get(AX_AUDIT_REMOTESERVER_SHIM_SERVICE)
        .or_else(|| handshake.services.get(AX_AUDIT_REMOTESERVER_SERVICE))
        .map(|s| s.port)
}

fn classify_ax_visuals_reset_result(res: Result<(), String>) -> Result<(), SessionErr> {
    match res {
        Ok(()) => Ok(()),
        Err(e) if e == "ax_service_not_found" => Ok(()),
        Err(e) => Err(SessionErr::Semantic(e)),
    }
}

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

    fn finish(self, root: plist::Uid) -> Result<Vec<u8>, String> {
        let mut top = plist::Dictionary::new();
        top.insert("root".into(), plist::Value::Uid(root));
        let mut doc = plist::Dictionary::new();
        doc.insert("$version".into(), plist::Value::Integer(100000.into()));
        doc.insert("$archiver".into(), plist::Value::String("NSKeyedArchiver".into()));
        doc.insert("$top".into(), plist::Value::Dictionary(top));
        doc.insert("$objects".into(), plist::Value::Array(self.objects));
        let mut buf = Vec::new();
        plist::to_writer_binary(&mut buf, &plist::Value::Dictionary(doc))
            .map_err(|e| format!("axp_plist_encode({e})"))?;
        Ok(buf)
    }
}

fn build_axp_hit_test(x: f64, y: f64) -> Result<Vec<u8>, String> {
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

fn build_axp_frontmost() -> Result<Vec<u8>, String> {
    let mut a = KeyedArchiver::new();
    let k_disp = a.add(plist::Value::String("displayId".into()));
    let v_disp = a.add(plist::Value::Integer(0.into()));
    let params = a.add_dict(vec![(k_disp, v_disp)]);

    let req_c = a.cls("AXPTranslatorRequest");
    let mut req = plist::Dictionary::new();
    req.insert("requestType".into(), plist::Value::Integer(4.into()));
    req.insert("clientType".into(), plist::Value::Integer(0.into()));
    req.insert("actionType".into(), plist::Value::Integer(0.into()));
    req.insert("attributeType".into(), plist::Value::Integer(0.into()));
    req.insert("translation".into(), plist::Value::Uid(plist::Uid::new(0)));
    req.insert("parameters".into(), plist::Value::Uid(params));
    req.insert("$class".into(), plist::Value::Uid(req_c));
    let root = a.add(plist::Value::Dictionary(req));
    a.finish(root)
}

fn build_axp_app(pid: i64) -> Result<Vec<u8>, String> {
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

#[derive(Clone, Copy)]
enum SnapshotKind {
    Page,
    Focus,
}

fn build_axp_snapshot(
    pid: i64,
    object_id: u64,
    is_app: bool,
    did_pop: bool,
    raw_data: Option<Vec<u8>>,
    bridge_token: Option<String>,
    kind: SnapshotKind,
) -> Result<Vec<u8>, String> {
    let mut a = KeyedArchiver::new();
    let (attr_ids, depth, count): (&[i64], i64, i64) = match kind {
        SnapshotKind::Page => (&[2001, 2002, 2003, 2004, 5019, 2006, 2025, 5003, 5004, 3003], 48, 512),
        SnapshotKind::Focus => (&[3002, 2003, 2004, 2006, 5003, 5004], 1, 8),
    };
    let attr_uids: Vec<plist::Uid> = attr_ids
        .iter()
        .map(|id| a.add(plist::Value::Integer((*id).into())))
        .collect();
    let attrs_arr = a.add_array(attr_uids);

    let k_attrs = a.add(plist::Value::String("attributes".into()));
    let k_depth = a.add(plist::Value::String("maxDepth".into()));
    let v_depth = a.add(plist::Value::Integer(depth.into()));
    let k_children = a.add(plist::Value::String("maxChildren".into()));
    let v_children = a.add(plist::Value::Integer(count.into()));
    let k_arr = a.add(plist::Value::String("maxArrayCount".into()));
    let v_arr = a.add(plist::Value::Integer(count.into()));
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
        return Err("nskeyed_not_dict".into());
    };
    let Some(plist::Value::Array(objs)) = d.get("$objects") else {
        return Err("nskeyed_no_objects".into());
    };
    let Some(plist::Value::Dictionary(top)) = d.get("$top") else {
        return Err("nskeyed_no_top".into());
    };
    let Some(root) = top.get("root") else {
        return Err("nskeyed_no_root".into());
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
                if d.contains_key("NS.key.0") {
                    let mut m = serde_json::Map::new();
                    for i in 0..128 {
                        let kk = format!("NS.key.{i}");
                        let vk = format!("NS.object.{i}");
                        if let (Some(k), Some(val)) = (d.get(&kk), d.get(&vk)) {
                            let kj = resolve(k, objs, depth + 1);
                            let ks = match &kj {
                                Value::String(s) => s.clone(),
                                other => other.to_string(),
                            };
                            m.insert(ks, resolve(val, objs, depth + 1));
                        } else {
                            break;
                        }
                    }
                    return Value::Object(m);
                }
                if let Some(plist::Value::Array(items)) = d.get("NS.objects") {
                    return Value::Array(
                        items.iter().map(|i| resolve(i, objs, depth + 1)).collect(),
                    );
                }
                if let Some(s_val) = d.get("NS.string").or_else(|| d.get("NSString")) {
                    let resolved = resolve(s_val, objs, depth + 1);
                    if let Value::String(s) = resolved {
                        return Value::String(s);
                    }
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
            plist::Value::Array(arr) => {
                Value::Array(arr.iter().map(|i| resolve(i, objs, depth + 1)).collect())
            }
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
            plist::Value::Data(b) => Value::String(format!("b64:{}", BASE64.encode(b))),
            _ => Value::Null,
        }
    }
    Ok(resolve(root, objs, 0))
}

fn dtx_header_ids(m: &Message) -> (u32, u32) {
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
    *msg_id = msg_id.wrapping_add(1).max(1);
    let id = *msg_id;
    let mh = MessageHeader::new(0, 1, id, 0, 0, expects_reply);
    let ph = PayloadHeader::method_invocation();
    let aux = args.map(Aux::from_values);
    let msg = Message::new(mh, ph, aux, Some(plist::Value::String(selector.into())));
    w.write_all(&msg.serialize())
        .await
        .map_err(|e| format!("remote_ax_write({e})"))?;
    w.flush()
        .await
        .map_err(|e| format!("remote_ax_flush({e})"))?;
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
        .map_err(|e| format!("remote_ax_reply_write({e})"))?;
    w.flush()
        .await
        .map_err(|e| format!("remote_ax_reply_flush({e})"))?;
    Ok(())
}

async fn wait_for_remote_ax_reply<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(
    stream: &mut S,
    want_reply_id: Option<u32>,
    want_req_type: Option<i64>,
    timeout: Duration,
) -> Result<(Option<plist::Value>, Option<Value>), String> {
    let deadline = tokio::time::Instant::now() + timeout;
    loop {
        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
        if rem.is_zero() {
            return Err("remote_ax_timeout".to_string());
        }
        let msg = tokio::time::timeout(rem, Message::from_reader(stream))
            .await
            .map_err(|_| "remote_ax_read_timeout".to_string())?
            .map_err(|e| format!("remote_ax_read({e})"))?;
        let (id, conv) = dtx_header_ids(&msg);
        if let Some(plist::Value::String(ref sel)) = msg.data {
            if sel == "hostAPIVersion" {
                send_dtx_reply(stream, id, conv, Some(plist::Value::Integer(7.into()))).await?;
                continue;
            }
            if sel == "_notifyOfPublishedCapabilities:" {
                continue;
            }
            if sel == "processDataFromRemoteDevice:" {
                if let Some(aux) = msg.aux {
                    for v in aux.values {
                        if let AuxValue::Array(bytes) = v {
                            let decoded_outer = decode_nskeyed(&bytes);
                            let raw_axp: Vec<u8> = match &decoded_outer {
                                Ok(Value::String(s)) if s.starts_with("b64:") => BASE64
                                    .decode(&s[4..])
                                    .unwrap_or_else(|_| bytes.clone()),
                                Ok(Value::Object(m)) if m.contains_key("NS.data") => {
                                    if let Some(Value::String(s)) = m.get("NS.data") {
                                        BASE64
                                            .decode(s.strip_prefix("b64:").unwrap_or(s))
                                            .unwrap_or_else(|_| bytes.clone())
                                    } else {
                                        bytes.clone()
                                    }
                                }
                                _ => bytes.clone(),
                            };
                            let Ok(resp) = decode_nskeyed(&raw_axp) else {
                                continue;
                            };
                            let assoc =
                                resp.get("associatedRequestType").and_then(|x| x.as_i64());
                            if want_req_type.is_none() || assoc == want_req_type {
                                return Ok((None, Some(resp)));
                            }
                        }
                    }
                }
                continue;
            }
        }
        if let Some(wid) = want_reply_id {
            if id == wid && conv > 0 {
                return Ok((msg.data, None));
            }
        }
    }
}

#[derive(Clone, Copy, Debug)]
struct AxRect {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
}

impl AxRect {
    fn is_non_zero(&self) -> bool {
        self.x.is_finite()
            && self.y.is_finite()
            && self.w.is_finite()
            && self.h.is_finite()
            && self.w > 0.0
            && self.h > 0.0
    }

    fn overlaps_screen(&self, root_w: f64, root_h: f64) -> bool {
        self.is_non_zero()
            && (self.x + self.w) > 0.0
            && self.x < root_w
            && (self.y + self.h) > 0.0
            && self.y < root_h
    }

    fn center(&self) -> (f64, f64) {
        (self.x + self.w * 0.5, self.y + self.h * 0.5)
    }

    fn to_json(&self) -> Value {
        json!({
            "x": (self.x * 100.0).round() / 100.0,
            "y": (self.y * 100.0).round() / 100.0,
            "w": (self.w * 100.0).round() / 100.0,
            "h": (self.h * 100.0).round() / 100.0,
        })
    }
}

fn parse_cgrect(v: &Value) -> Option<AxRect> {
    let s = v
        .as_str()
        .or_else(|| v.get("rect").and_then(|r| r.as_str()))?;
    let cleaned = s.replace(['{', '}'], "");
    let mut parts = cleaned.split(',').map(|p| p.trim().parse::<f64>().ok());
    let x = parts.next()??;
    let y = parts.next()??;
    let w = parts.next()??;
    let h = parts.next()??;
    if parts.next().is_some() {
        return None;
    }
    if x.is_finite() && y.is_finite() && w.is_finite() && h.is_finite() {
        Some(AxRect { x, y, w, h })
    } else {
        None
    }
}

fn extract_ax_string(v: Option<&Value>) -> String {
    let Some(val) = v else {
        return String::new();
    };
    match val {
        Value::String(s) if s != "$null" => s.trim().to_string(),
        Value::Object(m) => m
            .get("NSString")
            .or_else(|| m.get("NS.string"))
            .and_then(|x| x.as_str())
            .filter(|s| *s != "$null")
            .map(|s| s.trim().to_string())
            .unwrap_or_default(),
        _ => String::new(),
    }
}

fn extract_ax_value(v: Option<&Value>) -> String {
    let Some(val) = v else {
        return String::new();
    };
    match val {
        Value::String(s) if s != "$null" => s.trim().to_string(),
        Value::Number(n) => n.to_string(),
        Value::Bool(b) => if *b { "1" } else { "0" }.to_string(),
        Value::Object(m) => m
            .get("NSString")
            .or_else(|| m.get("NS.string"))
            .and_then(|x| x.as_str())
            .filter(|s| *s != "$null")
            .map(|s| s.trim().to_string())
            .unwrap_or_default(),
        _ => String::new(),
    }
}

fn extract_foreground_app_info(root: &Value) -> (String, String) {
    let root_attrs = root
        .get("UIAccessibilitySnapshotKeyAttributes")
        .and_then(|v| v.as_object());
    let mut bundle_id = root_attrs
        .and_then(|a| a.get("3003"))
        .map(|v| extract_ax_string(Some(v)))
        .unwrap_or_default();
    let mut app_name = root_attrs
        .and_then(|a| a.get("2001"))
        .map(|v| extract_ax_string(Some(v)))
        .unwrap_or_default();

    if bundle_id.is_empty() {
        fn find_descendant_bundle(
            node: &Value,
            depth: usize,
            visited: &mut usize,
        ) -> Option<(String, String)> {
            if depth > 16 || *visited >= 256 {
                return None;
            }
            *visited += 1;
            if let Some(children) = node
                .get("UIAccessibilitySnapshotKeyChildren")
                .and_then(|v| v.as_array())
            {
                for ch in children {
                    if let Some(attrs) = ch
                        .get("UIAccessibilitySnapshotKeyAttributes")
                        .and_then(|v| v.as_object())
                    {
                        let b = extract_ax_string(attrs.get("3003"));
                        if !b.is_empty() {
                            let n = extract_ax_string(attrs.get("2001"));
                            return Some((b, n));
                        }
                    }
                    if let Some(found) = find_descendant_bundle(ch, depth + 1, visited) {
                        return Some(found);
                    }
                }
            }
            None
        }
        let mut visited = 0usize;
        if let Some((b, n)) = find_descendant_bundle(root, 0, &mut visited) {
            bundle_id = b;
            if app_name.is_empty() {
                app_name = n;
            }
        }
    }

    (bundle_id, app_name)
}

fn extract_ax_visible_opt(v: Option<&Value>) -> Option<bool> {
    match v {
        Some(Value::Bool(b)) => Some(*b),
        Some(Value::Number(n)) => n.as_i64().map(|i| i != 0),
        _ => None,
    }
}

fn extract_ax_visible(v: Option<&Value>) -> bool {
    extract_ax_visible_opt(v).unwrap_or(true)
}

// Read only the first responder. A missing AX value is not an empty string.
// Keep the original whitespace and never log the value.
struct FocusedText {
    pid: i64,
    object: u64,
    value: String,
}

impl FocusedText {
    fn parse(snapshot: &Value, expected_pid: i64) -> Option<Self> {
        let node = &snapshot["UIAccessibilitySnapshotKeyAttributes"]["3002"];
        let element = &node["UIAccessibilitySnapshotKeyElement"];
        let pid = element["pid"].as_i64()?;
        let object = element["objectID"].as_u64()?;
        if pid <= 0 || pid != expected_pid || object == 0 {
            return None;
        }
        let attrs = &node["UIAccessibilitySnapshotKeyAttributes"];
        let class = extract_ax_string(attrs.get("5003"));
        let extra = extract_ax_string(attrs.get("5004"));
        let (role, _) = classify_ax_role(&class, &extra, 0);
        if !matches!(role, "textfield" | "searchfield")
            || class.to_ascii_lowercase().contains("secure")
            || extra.to_ascii_lowercase().contains("secure")
        {
            return None;
        }
        let raw = &attrs["2006"];
        let value = raw.as_str().or_else(|| raw["NSString"].as_str())
            .or_else(|| raw["NS.string"].as_str()).filter(|v| *v != "$null")?;
        Some(Self { pid, object, value: value.to_owned() })
    }

    fn verify_clear(&self, after: Option<Self>) -> Result<(), SessionErr> {
        match after {
            Some(field) if self.pid == field.pid && self.object == field.object && field.value.is_empty() => Ok(()),
            _ => Err(SessionErr::Refusal("未确认原输入框已清空。请检查焦点和剩余文本，勿直接追加或重试。".into())),
        }
    }

    fn missing_spaces(&self, expected: &str) -> bool {
        let joined = expected.replace(' ', "");
        !joined.is_empty() && !self.value.contains(expected) && self.value.contains(&joined)
    }
}

// The collapsed Safari address bar has a title container, not a UITextField.
fn is_safari_address(cls: &str) -> bool {
    matches!(cls, "SFUnifiedTabBarItemTitleContainerView" | "SFURLField" | "_SFURLField")
}

fn safari_address_node(node: &Value) -> Option<&Value> {
    let attrs = &node["UIAccessibilitySnapshotKeyAttributes"];
    if attrs["5003"].as_str().is_some_and(is_safari_address)
        && extract_ax_visible(attrs.get("2025"))
    {
        return Some(node);
    }
    node.get("UIAccessibilitySnapshotKeyChildren")?.as_array()?.iter().find_map(safari_address_node)
}

fn classify_ax_role(class_name: &str, extra_class: &str, traits: u64) -> (&'static str, bool) {
    let cls_low = class_name.to_ascii_lowercase();
    let ext_low = extra_class.to_ascii_lowercase();
    let has_cls = |needle: &str| cls_low.contains(needle) || ext_low.contains(needle);

    let interactive_class = has_cls("tabbarbutton")
        || has_cls("searchfield")
        || has_cls("searchbar")
        || has_cls("textfield")
        || has_cls("textview")
        || has_cls("switch")
        || has_cls("toggle")
        || has_cls("slider")
        || has_cls("stepper")
        || has_cls("keyboardkey")
        || (cls_low.ends_with("key") && !cls_low.contains("hotkey"))
        || has_cls("button");

    if is_safari_address(class_name) {
        return ("searchfield", true);
    }
    if has_cls("securetextfield") {
        return ("securetextfield", true);
    }
    if has_cls("inputswitchertablecell") || has_cls("menuitem") {
        return ("cell", true);
    }
    if has_cls("tabbarbutton") {
        return ("tab", true);
    }
    if has_cls("searchfield") || has_cls("searchbar") {
        return ("searchfield", true);
    }
    if has_cls("textfield") || has_cls("textview") {
        return ("textfield", true);
    }
    if has_cls("switch") || has_cls("toggle") {
        return ("switch", true);
    }
    if has_cls("slider") || has_cls("stepper") {
        return ("slider", true);
    }
    if has_cls("keyboardkey") || (cls_low.ends_with("key") && !cls_low.contains("hotkey")) {
        return ("key", true);
    }

    // UIAccessibilityTraits bitmask (attribute 2004)
    if (traits & (1u64 << 53)) != 0 {
        return ("switch", true);
    }
    if (traits & (1u64 << 10)) != 0 {
        return ("searchfield", true);
    }
    if (traits & (1u64 << 18)) != 0 {
        return ("textfield", true);
    }
    if (traits & (1u64 << 5)) != 0 {
        return ("key", true);
    }
    if (traits & (1u64 << 12)) != 0 {
        return ("slider", true);
    }
    if (traits & (1u64 << 1)) != 0 {
        return ("link", true);
    }
    if (traits & (1u64 << 20)) != 0 {
        return ("tab", true);
    }
    if (traits & (1u64 << 0)) != 0 || (traits & (1u64 << 19)) != 0 || has_cls("button") {
        return ("button", true);
    }
    if (traits & (1u64 << 16)) != 0 || has_cls("heading") || has_cls("header") {
        return ("heading", interactive_class);
    }
    if (traits & (1u64 << 2)) != 0 || has_cls("imageview") {
        return ("image", interactive_class);
    }
    if has_cls("tablecell") || has_cls("collectionviewcell") {
        return ("cell", true);
    }
    if traits & (1u64 << 6) != 0 || has_cls("label") || has_cls("statictext") {
        return ("text", interactive_class);
    }
    ("element", interactive_class)
}

#[derive(Clone)]
struct RemoteAxElement {
    index: usize,
    role: String,
    class_name: String,
    label: String,
    value: String,
    hint: String,
    caption: String,
    identifier: String,
    actions: Vec<String>,
    frame: AxRect,
    visible: bool,
    visible_known: bool,
    depth: usize,
    interactive: bool,
}

impl RemoteAxElement {
    fn format_text_line(&self, root_w: f64, root_h: f64) -> String {
        let shown = if !self.label.is_empty() {
            self.label.as_str()
        } else if !self.value.is_empty() {
            self.value.as_str()
        } else if !self.identifier.is_empty() {
            self.identifier.as_str()
        } else if !self.hint.is_empty() {
            self.hint.as_str()
        } else {
            ""
        };
        let (cx, cy) = self.frame.center();
        let norm_x = ((cx / root_w).clamp(0.0, 1.0) * 1000.0).round() as i64;
        let norm_y = ((cy / root_h).clamp(0.0, 1.0) * 1000.0).round() as i64;

        let mut line = format!("[{}] {} {:?}", self.index, self.role, shown);
        if !self.identifier.is_empty() && self.identifier != shown {
            line.push_str(&format!(" id={:?}", self.identifier));
        }
        if !self.value.is_empty() && self.value != shown && self.value != self.label {
            line.push_str(&format!(" val={:?}", self.value));
        }
        if !self.visible {
            line.push_str(" hidden");
        }
        line.push_str(&format!(" @({norm_x},{norm_y})"));
        line
    }

    fn to_json(&self) -> Value {
        json!({
            "index": self.index,
            "role": self.role,
            "class_name": self.class_name,
            "label": self.label,
            "value": self.value,
            "caption": self.caption,
            "identifier": self.identifier,
            "actions": self.actions,
            "frame": self.frame.to_json(),
            "visible": self.visible,
            "visible_known": self.visible_known,
            "depth": self.depth,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ParsedAxQuery {
    role: Option<String>,
    text: String,
    index_only: Option<usize>,
}

fn is_known_ax_role(role: &str) -> bool {
    matches!(
        role,
        "button"
            | "searchfield"
            | "textfield"
            | "securetextfield"
            | "statictext"
            | "text"
            | "cell"
            | "link"
            | "image"
            | "heading"
            | "switch"
            | "tab"
            | "element"
            | "key"
            | "checkbox"
            | "slider"
            | "stepper"
            | "picker"
            | "menuitem"
            | "navigationbar"
            | "toolbar"
            | "textview"
            | "textarea"
            | "listitem"
            | "scrollview"
            | "webarea"
            | "dialog"
            | "alert"
            | "sheet"
    )
}

fn ax_role_matches(element_role: &str, query_role: &str) -> bool {
    let er = element_role.to_ascii_lowercase();
    let qr = query_role.to_ascii_lowercase();
    if er == qr {
        return true;
    }
    (er == "text" && qr == "statictext") || (er == "statictext" && qr == "text")
}

fn strip_trailing_at_coord(s: &str) -> Option<&str> {
    let trimmed = s.trim_end();
    if !trimmed.ends_with(')') {
        return None;
    }
    let open = trimmed.rfind("@(")?;
    let inside = &trimmed[open + 2..trimmed.len() - 1];
    let mut parts = inside.split(',');
    let x = parts.next()?.trim();
    let y = parts.next()?.trim();
    if parts.next().is_some() || x.is_empty() || y.is_empty() {
        return None;
    }
    if x.parse::<i64>().is_err() || y.parse::<i64>().is_err() {
        return None;
    }
    let prefix = &trimmed[..open];
    if prefix.is_empty() || prefix.chars().last().is_some_and(char::is_whitespace) {
        Some(prefix.trim_end())
    } else {
        None
    }
}

fn strip_trailing_hidden(s: &str) -> Option<&str> {
    let trimmed = s.trim_end();
    if trimmed.len() <= 6 {
        return None;
    }
    let split_at = trimmed.len() - 6;
    if !trimmed.is_char_boundary(split_at) {
        return None;
    }
    let (prefix, suffix) = trimmed.split_at(split_at);
    if suffix.eq_ignore_ascii_case("hidden")
        && prefix.chars().last().is_some_and(char::is_whitespace)
    {
        Some(prefix.trim_end())
    } else {
        None
    }
}

fn strip_trailing_kv_attr(s: &str) -> Option<&str> {
    let trimmed = s.trim_end();
    let quote = if trimmed.ends_with('"') {
        b'"'
    } else if trimmed.ends_with('\'') {
        b'\''
    } else {
        return None;
    };
    let without_end = &trimmed[..trimmed.len() - 1];
    let bytes = without_end.as_bytes();
    let mut open_quote = None;
    let mut i = bytes.len();
    while i > 0 {
        i -= 1;
        if bytes[i] == quote {
            let mut backslashes = 0usize;
            let mut j = i;
            while j > 0 && bytes[j - 1] == b'\\' {
                backslashes += 1;
                j -= 1;
            }
            if backslashes % 2 == 0 {
                open_quote = Some(i);
                break;
            }
        }
    }
    let open_idx = open_quote?;
    let before_quote = &trimmed[..open_idx];
    for key in ["id=", "val="] {
        if before_quote.len() > key.len()
            && before_quote.is_char_boundary(before_quote.len() - key.len())
        {
            let (prefix, kw) = before_quote.split_at(before_quote.len() - key.len());
            if kw.eq_ignore_ascii_case(key)
                && prefix.chars().last().is_some_and(char::is_whitespace)
            {
                let cleaned = prefix.trim_end();
                if !cleaned.is_empty() {
                    return Some(cleaned);
                }
            }
        }
    }
    None
}

fn strip_trailing_actions(s: &str) -> Option<&str> {
    let trimmed = s.trim_end();
    if !trimmed.ends_with(']') {
        return None;
    }
    let open = trimmed.rfind('[')?;
    let before = &trimmed[..open];
    let key = "actions=";
    if before.len() > key.len() && before.is_char_boundary(before.len() - key.len()) {
        let (prefix, kw) = before.split_at(before.len() - key.len());
        if kw.eq_ignore_ascii_case(key) && prefix.chars().last().is_some_and(char::is_whitespace) {
            let cleaned = prefix.trim_end();
            if !cleaned.is_empty() {
                return Some(cleaned);
            }
        }
    }
    None
}

fn unwrap_ax_quotes(s: &str) -> String {
    let trimmed = s.trim();
    if let Some(inner) = trimmed.strip_prefix('"').and_then(|v| v.strip_suffix('"')) {
        return inner.replace("\\\"", "\"");
    }
    if let Some(inner) = trimmed
        .strip_prefix('\'')
        .and_then(|v| v.strip_suffix('\''))
    {
        return inner.to_string();
    }
    if let Some(inner) = trimmed.strip_prefix('「').and_then(|v| v.strip_suffix('」')) {
        return inner.to_string();
    }
    trimmed.to_string()
}

fn parse_ax_query(raw: &str) -> ParsedAxQuery {
    let mut s = raw.trim();
    if s.is_empty() {
        return ParsedAxQuery {
            role: None,
            text: String::new(),
            index_only: None,
        };
    }

    // Strip optional leading [N] bracket prefix
    if let Some(after_open) = s.strip_prefix('[') {
        if let Some(close_idx) = after_open.find(']') {
            let digits = &after_open[..close_idx];
            if !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()) {
                if let Ok(idx) = digits.parse::<usize>() {
                    let rest = after_open[close_idx + 1..].trim();
                    if rest.is_empty() {
                        return ParsedAxQuery {
                            role: None,
                            text: String::new(),
                            index_only: Some(idx),
                        };
                    }
                    s = rest;
                }
            }
        }
    }

    // Strip optional trailing @(x,y), hidden, actions=[...], id="...", val="..."
    loop {
        if let Some(next) = strip_trailing_at_coord(s) {
            s = next;
            continue;
        }
        if let Some(next) = strip_trailing_hidden(s) {
            s = next;
            continue;
        }
        if let Some(next) = strip_trailing_actions(s) {
            s = next;
            continue;
        }
        if let Some(next) = strip_trailing_kv_attr(s) {
            s = next;
            continue;
        }
        break;
    }

    // Recognize optional leading AX role prefix followed by whitespace + label text
    let mut role = None;
    if let Some((first, rest)) = s.split_once(char::is_whitespace) {
        let rest_trimmed = rest.trim();
        let cand_role = first.to_ascii_lowercase();
        if is_known_ax_role(&cand_role) && !rest_trimmed.is_empty() {
            role = Some(cand_role);
            s = rest_trimmed;
        }
    }

    ParsedAxQuery {
        role,
        text: unwrap_ax_quotes(s),
        index_only: None,
    }
}

fn resolve_remote_ax_elements(
    cached: &[RemoteAxElement],
    root_w: f64,
    root_h: f64,
    index: Option<usize>,
    query: Option<&str>,
) -> Result<RemoteAxElement, String> {
    if let Some(i) = index {
        return cached
            .get(i)
            .cloned()
            .ok_or_else(|| format!("ax_index_out_of_range(index={i}, count={})", cached.len()));
    }
    let Some(raw_q) = query.map(|s| s.trim()).filter(|s| !s.is_empty()) else {
        return Err("ax_target_missing".to_string());
    };
    let parsed = parse_ax_query(raw_q);
    if let Some(i) = parsed.index_only {
        return cached
            .get(i)
            .cloned()
            .ok_or_else(|| format!("ax_index_out_of_range(index={i}, count={})", cached.len()));
    }
    if parsed.text.is_empty() {
        return Err("ax_target_missing".to_string());
    }
    let ql = parsed.text.to_ascii_lowercase();
    let is_onscreen = |e: &RemoteAxElement| e.visible && e.frame.overlaps_screen(root_w, root_h);
    let role_ok = |e: &RemoteAxElement, role_filter: Option<&str>| match role_filter {
        Some(r) => ax_role_matches(&e.role, r),
        None => true,
    };

    let find_exact = |role_filter: Option<&str>| -> Option<RemoteAxElement> {
        // 1. Exact label/identifier match (visible & onscreen first, interactive preferred)
        if let Some(el) = cached.iter().find(|e| {
            role_ok(e, role_filter)
                && is_onscreen(e)
                && e.interactive
                && (e.label.to_ascii_lowercase() == ql || e.identifier.to_ascii_lowercase() == ql)
        }) {
            return Some(el.clone());
        }
        if let Some(el) = cached.iter().find(|e| {
            role_ok(e, role_filter)
                && is_onscreen(e)
                && (e.label.to_ascii_lowercase() == ql || e.identifier.to_ascii_lowercase() == ql)
        }) {
            return Some(el.clone());
        }
        // 2. Exact value match (visible & onscreen)
        if let Some(el) = cached.iter().find(|e| {
            role_ok(e, role_filter) && is_onscreen(e) && e.value.to_ascii_lowercase() == ql
        }) {
            return Some(el.clone());
        }
        // 3. Exact label/identifier/value match (any visibility — will be caught by offscreen check)
        cached
            .iter()
            .find(|e| {
                role_ok(e, role_filter)
                    && (e.label.to_ascii_lowercase() == ql
                        || e.identifier.to_ascii_lowercase() == ql
                        || e.value.to_ascii_lowercase() == ql)
            })
            .cloned()
    };

    let find_substring = |role_filter: Option<&str>| -> Option<RemoteAxElement> {
        // 4. Case-insensitive substring on label/identifier (visible & onscreen, interactive preferred)
        if let Some(el) = cached.iter().find(|e| {
            role_ok(e, role_filter)
                && is_onscreen(e)
                && e.interactive
                && (e.label.to_ascii_lowercase().contains(&ql)
                    || e.identifier.to_ascii_lowercase().contains(&ql))
        }) {
            return Some(el.clone());
        }
        if let Some(el) = cached.iter().find(|e| {
            role_ok(e, role_filter)
                && is_onscreen(e)
                && (e.label.to_ascii_lowercase().contains(&ql)
                    || e.identifier.to_ascii_lowercase().contains(&ql))
        }) {
            return Some(el.clone());
        }
        // 5. Case-insensitive substring on value/caption/hint (visible & onscreen)
        if let Some(el) = cached.iter().find(|e| {
            role_ok(e, role_filter)
                && is_onscreen(e)
                && (e.value.to_ascii_lowercase().contains(&ql)
                    || e.caption.to_ascii_lowercase().contains(&ql)
                    || e.hint.to_ascii_lowercase().contains(&ql))
        }) {
            return Some(el.clone());
        }
        // 6. Case-insensitive substring (any visibility)
        cached
            .iter()
            .find(|e| {
                role_ok(e, role_filter)
                    && (e.label.to_ascii_lowercase().contains(&ql)
                        || e.identifier.to_ascii_lowercase().contains(&ql)
                        || e.value.to_ascii_lowercase().contains(&ql)
                        || e.caption.to_ascii_lowercase().contains(&ql)
                        || e.hint.to_ascii_lowercase().contains(&ql))
            })
            .cloned()
    };

    if let Some(ref r) = parsed.role {
        if let Some(el) = find_exact(Some(r)) {
            return Ok(el);
        }
        if let Some(el) = find_substring(Some(r)) {
            return Ok(el);
        }
    }
    if let Some(el) = find_exact(None) {
        return Ok(el);
    }
    if let Some(el) = find_substring(None) {
        return Ok(el);
    }

    Err(format!("ax_element_not_found({raw_q})"))
}

fn resolve_persistent_ax_elements(
    cached: &[AxCachedElement],
    index: Option<usize>,
    query: Option<&str>,
) -> Result<AxCachedElement, String> {
    if let Some(i) = index {
        return cached
            .get(i)
            .cloned()
            .ok_or_else(|| format!("ax_index_out_of_range(index={i}, count={})", cached.len()));
    }
    let Some(raw_q) = query.map(|s| s.trim()).filter(|s| !s.is_empty()) else {
        return Err("ax_target_missing".to_string());
    };
    let parsed = parse_ax_query(raw_q);
    if let Some(i) = parsed.index_only {
        return cached
            .get(i)
            .cloned()
            .ok_or_else(|| format!("ax_index_out_of_range(index={i}, count={})", cached.len()));
    }
    if parsed.text.is_empty() {
        return Err("ax_target_missing".to_string());
    }
    let ql = parsed.text.to_ascii_lowercase();
    let role_ok = |e: &AxCachedElement, role_filter: Option<&str>| match role_filter {
        Some(r) => ax_role_matches(&e.role, r),
        None => true,
    };

    let find_exact = |role_filter: Option<&str>| -> Option<AxCachedElement> {
        cached
            .iter()
            .find(|e| {
                role_ok(e, role_filter)
                    && (e.label.to_ascii_lowercase() == ql
                        || e.identifier.to_ascii_lowercase() == ql)
            })
            .cloned()
    };
    let find_sub = |role_filter: Option<&str>| -> Option<AxCachedElement> {
        cached
            .iter()
            .find(|e| {
                role_ok(e, role_filter)
                    && (e.label.to_ascii_lowercase().contains(&ql)
                        || e.caption.to_ascii_lowercase().contains(&ql)
                        || e.identifier.to_ascii_lowercase().contains(&ql))
            })
            .cloned()
    };

    if let Some(ref r) = parsed.role {
        if let Some(el) = find_exact(Some(r)) {
            return Ok(el);
        }
        if let Some(el) = find_sub(Some(r)) {
            return Ok(el);
        }
    }
    if let Some(el) = find_exact(None) {
        return Ok(el);
    }
    if let Some(el) = find_sub(None) {
        return Ok(el);
    }
    Err(format!("ax_element_not_found({raw_q})"))
}

fn decode_ax_tree_flags(ax_flags: i32) -> (bool, bool) {
    let show_visuals = (ax_flags & 0x1) != 0;
    let allow_legacy_fallback = (ax_flags & 0x2) != 0;
    (show_visuals, allow_legacy_fallback)
}

fn is_known_real_app_pid(
    pid: i64,
    pid_app_cache: &std::collections::HashMap<i64, (String, String)>,
) -> bool {
    let Some((bid, _)) = pid_app_cache.get(&pid) else {
        return false;
    };
    let trimmed = bid.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    !lower.ends_with(".appex") && !lower.contains(".appex.") && !lower.contains("webcontent")
}

fn should_probe_toolbar_pids(
    primary_pid: i64,
    pid_app_cache: &std::collections::HashMap<i64, (String, String)>,
) -> bool {
    !is_known_real_app_pid(primary_pid, pid_app_cache)
}

fn is_allow_paste_label(raw: &str) -> bool {
    let s = raw.trim();
    if s.is_empty() {
        return false;
    }
    s == "允许粘贴" || s.eq_ignore_ascii_case("allow paste")
}

fn find_allow_paste_button(
    elements: &[RemoteAxElement],
    root_w: f64,
    root_h: f64,
) -> Option<RemoteAxElement> {
    elements
        .iter()
        .find(|el| {
            el.visible
                && el.frame.overlaps_screen(root_w, root_h)
                && (el.role == "button" || el.interactive)
                && (is_allow_paste_label(&el.label)
                    || (el.label.trim().is_empty() && is_allow_paste_label(&el.caption)))
        })
        .cloned()
}

fn build_devicesapp_unavailable_snapshot(elapsed_ms: u64, err_msg: &str) -> Value {
    json!({
        "source": "native_ios_devicesapp",
        "count": 0,
        "elapsed_ms": elapsed_ms,
        "visuals_on": false,
        "text_tree": "",
        "elements": [],
        "devicesapp_error": err_msg,
    })
}

struct RemoteAxClient {
    stream: Box<dyn ReadWrite>,
    msg_id: u32,
    cached: Vec<RemoteAxElement>,
    root_w: f64,
    root_h: f64,
    last_hit_pid: i64,
    last_pid_candidates: Vec<i64>,
}

impl RemoteAxClient {
    async fn connect(
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Result<Self, String> {
        let svc_port = handshake
            .services
            .get(REMOTE_AX_SERVICE)
            .map(|s| s.port)
            .ok_or_else(|| "remote_ax_service_not_found".to_string())?;
        let raw_stream = tokio::time::timeout(Duration::from_secs(6), adapter.connect(svc_port))
            .await
            .map_err(|_| "remote_ax_connect_timeout".to_string())?
            .map_err(|e| format!("remote_ax_connect({e})"))?;
        let mut stream: Box<dyn ReadWrite> = Box::new(raw_stream);
        let mut msg_id = 0u32;

        // 1. DTX capabilities notification
        let mut caps = plist::Dictionary::new();
        caps.insert(
            "com.apple.private.DTXBlockCompression".into(),
            plist::Value::Integer(2.into()),
        );
        caps.insert(
            "com.apple.private.DTXConnection".into(),
            plist::Value::Integer(1.into()),
        );
        send_dtx_invoke(
            &mut stream,
            &mut msg_id,
            "_notifyOfPublishedCapabilities:",
            Some(vec![AuxValue::archived_value(plist::Value::Dictionary(caps))]),
            false,
        )
        .await?;

        // 2. Verify deviceAPIVersion (>= 20; iOS 27 returns 26) while answering hostAPIVersion -> 7
        let api_id =
            send_dtx_invoke(&mut stream, &mut msg_id, "deviceAPIVersion", None, true).await?;
        let (api_val, _) =
            wait_for_remote_ax_reply(&mut stream, Some(api_id), None, Duration::from_secs(6))
                .await?;
        let api_ver = match api_val {
            Some(plist::Value::Integer(i)) => i.as_signed().unwrap_or(0),
            _ => 0,
        };
        if api_ver < 20 {
            return Err(format!("remote_ax_api_version_too_low({api_ver})"));
        }

        // 3. Enable accessibility translation on device
        let sub_id = send_dtx_invoke(
            &mut stream,
            &mut msg_id,
            "clientNeedsAccessibility:",
            Some(vec![AuxValue::archived_value(plist::Value::Boolean(true))]),
            true,
        )
        .await?;
        let _ =
            wait_for_remote_ax_reply(&mut stream, Some(sub_id), None, Duration::from_secs(5)).await?;

        Ok(Self {
            stream,
            msg_id,
            cached: Vec::new(),
            root_w: 430.0,
            root_h: 932.0,
            last_hit_pid: 0,
            last_pid_candidates: Vec::new(),
        })
    }

    fn clear_cache(&mut self) {
        self.cached.clear();
        self.last_hit_pid = 0;
        self.last_pid_candidates.clear();
    }

    async fn probe_hit_pid_at(
        &mut self,
        hx: f64,
        hy: f64,
        timeout: Duration,
    ) -> Result<Option<i64>, String> {
        let hit_bytes = build_axp_hit_test(hx, hy)?;
        send_dtx_invoke(
            &mut self.stream,
            &mut self.msg_id,
            "processDataFromHost:",
            Some(vec![AuxValue::archived_value(plist::Value::Data(hit_bytes))]),
            false,
        )
        .await?;
        let (_, hit_resp) =
            wait_for_remote_ax_reply(&mut self.stream, None, Some(6), timeout).await?;
        Ok(hit_resp
            .as_ref()
            .and_then(|r| r.get("resultData"))
            .and_then(|rd| rd.get("pid"))
            .and_then(|p| p.as_i64())
            .filter(|&p| p > 0))
    }

    async fn probe_frontmost_pids(&mut self, timeout: Duration) -> Result<Vec<i64>, String> {
        let req_bytes = build_axp_frontmost()?;
        send_dtx_invoke(
            &mut self.stream,
            &mut self.msg_id,
            "processDataFromHost:",
            Some(vec![AuxValue::archived_value(plist::Value::Data(req_bytes))]),
            false,
        )
        .await?;
        let (_, resp) =
            wait_for_remote_ax_reply(&mut self.stream, None, Some(4), timeout).await?;
        let mut out = Vec::new();
        if let Some(rd) = resp.as_ref().and_then(|r| r.get("resultData")) {
            collect_pids_from_json(rd, &mut out);
        }
        Ok(out)
    }

    async fn hit_test_pids(
        &mut self,
        pid_app_cache: &std::collections::HashMap<i64, (String, String)>,
    ) -> Result<(i64, Vec<i64>), String> {
        self.hit_test_pids_with_timeouts(
            pid_app_cache,
            Duration::from_millis(1500),
            Duration::from_millis(1000),
        )
        .await
    }

    async fn hit_test_pids_with_timeouts(
        &mut self,
        pid_app_cache: &std::collections::HashMap<i64, (String, String)>,
        primary_timeout: Duration,
        toolbar_timeout: Duration,
    ) -> Result<(i64, Vec<i64>), String> {
        self.last_hit_pid = 0;
        self.last_pid_candidates.clear();
        let w = if self.root_w >= 100.0 {
            self.root_w
        } else {
            430.0
        };
        let h = if self.root_h >= 100.0 {
            self.root_h
        } else {
            932.0
        };
        // Probe screen center first (fast path for primary content), then top-left header/content
        // band (for sparse SwiftUI/navigation screens like AXStressVerifyView), then bottom/top
        // toolbars, Dock, and secondary content zones.
        let primary_points: [(f64, f64); 13] = [
            (w * 0.50, h * 0.50),
            (w * 0.20, h * 0.10),
            (w * 0.22, h * 0.13),
            (w * 0.20, h * 0.17),
            (w * 0.12, h * 0.09),
            (w * 0.50, h * 0.92),
            (w * 0.50, h * 0.84),
            (w * 0.50, h * 0.09),
            (w * 0.14, h * 0.90),
            (w * 0.86, h * 0.90),
            (w * 0.42, h * 0.38),
            (w * 0.25, h * 0.26),
            (w * 0.50, h * 0.22),
        ];
        let mut primary_pid: Option<i64> = None;
        let mut pids: Vec<i64> = Vec::new();
        let mut probed: Vec<(i32, i32)> = Vec::new();
        let mut timed_out_any = false;
        let mut consecutive_timeouts: usize = 0;

        for (hx, hy) in primary_points {
            probed.push((hx.round() as i32, hy.round() as i32));
            match self.probe_hit_pid_at(hx, hy, primary_timeout).await {
                Ok(Some(pid)) => {
                    if !pids.contains(&pid) {
                        pids.push(pid);
                    }
                    primary_pid = Some(pid);
                    break;
                }
                Ok(None) => {
                    consecutive_timeouts = 0;
                    continue;
                }
                Err(e) if e.contains("timeout") => {
                    timed_out_any = true;
                    consecutive_timeouts += 1;
                    if consecutive_timeouts >= 4 {
                        break;
                    }
                    continue;
                }
                Err(e) => return Err(e),
            }
        }

        // If all hit-test points returned empty (e.g. a completely blank/sparse screen) while
        // the DTX stream is still responsive, query DevicesApp frontmostApplication (requestType=4)
        // non-intrusively before giving up (never touching axAuditDaemon!).
        if primary_pid.is_none() && consecutive_timeouts < 4 {
            if let Ok(frontmost_pids) = self.probe_frontmost_pids(primary_timeout).await {
                for pid in frontmost_pids {
                    if pid > 0 {
                        if !pids.contains(&pid) {
                            pids.push(pid);
                        }
                        if primary_pid.is_none() {
                            primary_pid = Some(pid);
                        }
                    }
                }
            }
        }

        let Some(hit_pid) = primary_pid else {
            return Err(if timed_out_any {
                "remote_ax_hit_test_timeout".to_string()
            } else {
                "remote_ax_hit_test_no_pid".to_string()
            });
        };

        // Only probe extra bottom/top toolbar points when `hit_pid` is NOT yet known in
        // `pid_app_cache` as a real `.app` (e.g. first hit on Safari WebContentExtension.appex).
        // Toolbar probes are strictly best-effort and must NEVER abort a healthy snapshot.
        if should_probe_toolbar_pids(hit_pid, pid_app_cache) {
            let toolbar_points: [(f64, f64); 2] = [(w * 0.50, h * 0.92), (w * 0.50, h * 0.08)];
            for (hx, hy) in toolbar_points {
                let key = (hx.round() as i32, hy.round() as i32);
                if probed.contains(&key) {
                    continue;
                }
                probed.push(key);
                if let Ok(Some(pid)) = self.probe_hit_pid_at(hx, hy, toolbar_timeout).await {
                    if !pids.contains(&pid) {
                        pids.push(pid);
                    }
                }
            }
        }

        self.last_hit_pid = hit_pid;
        self.last_pid_candidates = pids.clone();
        Ok((hit_pid, pids))
    }

    async fn hit_test_pid(
        &mut self,
        pid_app_cache: &std::collections::HashMap<i64, (String, String)>,
    ) -> Result<i64, String> {
        self.hit_test_pids(pid_app_cache).await.map(|(pid, _)| pid)
    }

    async fn request_snapshot(
        &mut self, hit_pid: i64, kind: SnapshotKind,
    ) -> Result<(Value, Value), String> {
        // 2. Request application root translation object for PID
        let app_bytes = build_axp_app(hit_pid)?;
        send_dtx_invoke(
            &mut self.stream,
            &mut self.msg_id,
            "processDataFromHost:",
            Some(vec![AuxValue::archived_value(plist::Value::Data(app_bytes))]),
            false,
        )
        .await?;
        let (_, app_resp) = wait_for_remote_ax_reply(
            &mut self.stream,
            None,
            Some(1),
            Duration::from_secs(6),
        )
        .await?;
        let app_root = app_resp
            .and_then(|r| r.get("resultData").cloned())
            .ok_or_else(|| "remote_ax_no_app_root".to_string())?;
        let root_oid = app_root
            .get("objectID")
            .and_then(|x| x.as_u64())
            .unwrap_or(0);
        let root_is_app = app_root
            .get("isApplicationElement")
            .and_then(|x| x.as_bool())
            .unwrap_or(true);
        let root_did_pop = app_root
            .get("didPopuldateAppInfo")
            .and_then(|x| x.as_bool())
            .unwrap_or(false);
        let root_raw = app_root
            .get("rawElementData")
            .and_then(|x| x.as_str())
            .and_then(|s| BASE64.decode(s.strip_prefix("b64:").unwrap_or(s)).ok());
        let root_bridge = app_root
            .get("bridgeDelegateToken")
            .and_then(|x| x.as_str())
            .map(|s| s.to_string());

        // 3. Request deep accessibility snapshot (requestType=2, attributeType=52)
        let snap_bytes = build_axp_snapshot(
            hit_pid,
            root_oid,
            root_is_app,
            root_did_pop,
            root_raw,
            root_bridge,
            kind,
        )?;
        send_dtx_invoke(
            &mut self.stream,
            &mut self.msg_id,
            "processDataFromHost:",
            Some(vec![AuxValue::archived_value(plist::Value::Data(snap_bytes))]),
            false,
        )
        .await?;
        let (_, snap_resp) = wait_for_remote_ax_reply(
            &mut self.stream,
            None,
            Some(2),
            Duration::from_secs(12),
        )
        .await?;
        let snap_data = snap_resp
            .and_then(|r| r.get("resultData").cloned())
            .unwrap_or(Value::Null);

        Ok((app_root, snap_data))
    }

    async fn snapshot(
        &mut self,
        max_elements: usize,
        pid_app_cache: &std::collections::HashMap<i64, (String, String)>,
    ) -> Result<Value, String> {
        let t0 = std::time::Instant::now();
        let limit = max_elements.clamp(1, 300);
        self.last_hit_pid = 0;
        self.last_pid_candidates.clear();

        // 1. Hit-test screen center (+ optional non-fatal toolbar points) to locate foreground PIDs
        let (hit_pid, mut pid_candidates) = self.hit_test_pids(pid_app_cache).await?;

        let (app_root, snap_data) = self.request_snapshot(hit_pid, SnapshotKind::Page).await?;

        // 4. Derive logical screen dimensions from root node's frame (2003), default 430x932
        let mut root_w = 430.0f64;
        let mut root_h = 932.0f64;
        let mut root_frame_reliable = false;
        if let Some(root_rect) = snap_data
            .get("UIAccessibilitySnapshotKeyAttributes")
            .and_then(|a| a.get("2003"))
            .and_then(parse_cgrect)
            .filter(|r| r.w >= 100.0 && r.h >= 100.0)
        {
            root_w = root_rect.w;
            root_h = root_rect.h;
            root_frame_reliable = true;
        } else if let Some(children) = snap_data
            .get("UIAccessibilitySnapshotKeyChildren")
            .and_then(|c| c.as_array())
        {
            let mut best_area = 0.0f64;
            for ch in children {
                if let Some(r) = ch
                    .get("UIAccessibilitySnapshotKeyAttributes")
                    .and_then(|a| a.get("2003"))
                    .and_then(parse_cgrect)
                    .filter(|r| r.w >= 100.0 && r.h >= 100.0)
                {
                    let area = r.w * r.h;
                    if area > best_area {
                        best_area = area;
                        root_w = r.w;
                        root_h = r.h;
                    }
                }
            }
        }
        self.root_w = root_w;
        self.root_h = root_h;

        // 5. DFS prune + deduplicate identical (label, identifier, value, rounded_cx, rounded_cy) twins
        let mut collected: Vec<RemoteAxElement> = Vec::new();
        let mut dedup: std::collections::HashMap<(String, String, String, i32, i32), usize> =
            std::collections::HashMap::new();

        #[allow(clippy::too_many_arguments)]
        fn dfs(
            node: &Value,
            depth: usize,
            root_w: f64,
            root_h: f64,
            out: &mut Vec<RemoteAxElement>,
            dedup: &mut std::collections::HashMap<(String, String, String, i32, i32), usize>,
        ) {
            if depth > 64 {
                return;
            }
            if let Some(attrs) = node
                .get("UIAccessibilitySnapshotKeyAttributes")
                .and_then(|v| v.as_object())
            {
                if let Some(frame) = attrs.get("2003").and_then(parse_cgrect) {
                    if frame.overlaps_screen(root_w, root_h) {
                        let label = extract_ax_string(attrs.get("2001"));
                        let hint = extract_ax_string(attrs.get("2002"));
                        let identifier = extract_ax_string(attrs.get("5019"));
                        let value = extract_ax_value(attrs.get("2006"));
                        let visible_opt = extract_ax_visible_opt(attrs.get("2025"));
                        let visible_known = visible_opt.is_some();
                        let visible = visible_opt.unwrap_or(true);
                        let class_name = extract_ax_string(attrs.get("5003"));
                        let extra_class = extract_ax_string(attrs.get("5004"));
                        let traits = attrs
                            .get("2004")
                            .and_then(|v| {
                                v.as_u64()
                                    .or_else(|| v.as_i64().map(|i| i as u64))
                            })
                            .unwrap_or(0);
                        let (role_str, interactive) =
                            classify_ax_role(&class_name, &extra_class, traits);
                        let label = if is_safari_address(&class_name) && label.is_empty() {
                            "地址栏".to_string()
                        } else { label };

                        let has_content = !label.is_empty()
                            || !identifier.is_empty()
                            || !value.is_empty()
                            || !hint.is_empty()
                            || interactive;

                        if has_content {
                            let mut actions: Vec<String> = Vec::new();
                            if let Some(arr) = attrs.get("3003").and_then(|v| v.as_array()) {
                                for item in arr {
                                    let s = extract_ax_string(Some(item));
                                    if !s.is_empty() && !actions.contains(&s) {
                                        actions.push(s);
                                    }
                                }
                            }
                            if actions.is_empty() && interactive {
                                actions.push("Activate".to_string());
                            }

                            let caption = if !label.is_empty() && !value.is_empty() && value != label
                            {
                                format!("{label}: {value}")
                            } else if !label.is_empty() {
                                label.clone()
                            } else if !value.is_empty() {
                                value.clone()
                            } else if !identifier.is_empty() {
                                identifier.clone()
                            } else {
                                hint.clone()
                            };

                            let (cx, cy) = frame.center();
                            let key = (
                                label.clone(),
                                identifier.clone(),
                                value.clone(),
                                cx.round() as i32,
                                cy.round() as i32,
                            );

                            let elem = RemoteAxElement {
                                index: 0,
                                role: role_str.to_string(),
                                class_name: class_name.clone(),
                                label,
                                value,
                                hint,
                                caption,
                                identifier,
                                actions,
                                frame,
                                visible,
                                visible_known,
                                depth,
                                interactive,
                            };

                            if let Some(&existing_idx) = dedup.get(&key) {
                                let existing = &out[existing_idx];
                                let prefer_new = (elem.visible && !existing.visible)
                                    || (elem.visible == existing.visible
                                        && elem.interactive
                                        && !existing.interactive);
                                if prefer_new {
                                    out[existing_idx] = elem;
                                }
                            } else {
                                let idx = out.len();
                                dedup.insert(key, idx);
                                out.push(elem);
                            }
                        }
                    }
                }
            }
            if let Some(children) = node
                .get("UIAccessibilitySnapshotKeyChildren")
                .and_then(|v| v.as_array())
            {
                for ch in children {
                    dfs(ch, depth + 1, root_w, root_h, out, dedup);
                }
            }
        }

        // Include the address field before truncating the page. When the centre
        // hit is in WebContent, a toolbar hit can belong to a different process.
        let mut toolbar = None;
        let mut address = safari_address_node(&snap_data);
        if address.is_none() && snap_data["UIAccessibilitySnapshotKeyAttributes"]["5003"]
            .as_str().is_some_and(|c| c.contains("WebAccessibility"))
        {
            for &candidate in pid_candidates.iter().filter(|&&p| p != hit_pid).take(2) {
                if !pid_app_cache.get(&candidate).is_some_and(|(bundle, _)|
                    bundle == "com.apple.mobilesafari") {
                    continue;
                }
                // A missing toolbar must not discard a valid WebContent tree.
                let Ok((_, host)) = self.request_snapshot(candidate, SnapshotKind::Page).await else {
                    break;
                };
                if let Some(node) = safari_address_node(&host) {
                    toolbar = Some(node.clone());
                    break;
                }
            }
            address = toolbar.as_ref();
        }
        if let Some(node) = address {
            dfs(node, 0, root_w, root_h, &mut collected, &mut dedup);
        }
        if snap_data.is_object() {
            dfs(&snap_data, 0, root_w, root_h, &mut collected, &mut dedup);
        }

        if collected.len() > limit {
            let mut visible_elems: Vec<RemoteAxElement> = Vec::with_capacity(limit);
            let mut hidden_elems: Vec<RemoteAxElement> = Vec::new();
            for el in collected {
                if el.visible {
                    visible_elems.push(el);
                } else {
                    hidden_elems.push(el);
                }
            }
            visible_elems.truncate(limit);
            if visible_elems.len() < limit {
                let rem = limit - visible_elems.len();
                visible_elems.extend(hidden_elems.into_iter().take(rem));
            }
            collected = visible_elems;
        }
        for (i, el) in collected.iter_mut().enumerate() {
            el.index = i;
        }
        self.cached = collected;

        let (mut app_bundle_id, mut app_name) = extract_foreground_app_info(&snap_data);
        collect_pids_from_json(&app_root, &mut pid_candidates);
        collect_pids_from_json(&snap_data, &mut pid_candidates);
        self.last_pid_candidates = pid_candidates;
        if app_bundle_id.is_empty() {
            for key in ["bundleIdentifier", "appBundleId", "applicationBundleIdentifier"] {
                let candidate = extract_ax_string(app_root.get(key));
                if !candidate.is_empty() {
                    app_bundle_id = candidate;
                    break;
                }
            }
        }
        if app_name.is_empty() {
            for key in ["localizedName", "applicationName", "name"] {
                let candidate = extract_ax_string(app_root.get(key));
                if !candidate.is_empty() {
                    app_name = candidate;
                    break;
                }
            }
        }

        let text_tree = self
            .cached
            .iter()
            .map(|e| e.format_text_line(self.root_w, self.root_h))
            .collect::<Vec<_>>()
            .join("\n");
        let elems_json: Vec<Value> = self.cached.iter().map(|e| e.to_json()).collect();

        Ok(json!({
            "source": "native_ios_devicesapp",
            "count": elems_json.len(),
            "elapsed_ms": t0.elapsed().as_millis() as u64,
            "visuals_on": false,
            "app_pid": hit_pid,
            "app_bundle_id": app_bundle_id,
            "app_name": app_name,
            "root_w": self.root_w,
            "root_h": self.root_h,
            "root_frame_reliable": root_frame_reliable,
            "text_tree": text_tree,
            "elements": elems_json,
        }))
    }

    fn resolve_cached(
        &self,
        index: Option<usize>,
        query: Option<&str>,
    ) -> Result<RemoteAxElement, String> {
        resolve_remote_ax_elements(&self.cached, self.root_w, self.root_h, index, query)
    }

    fn validate_and_map_hid(&self, el: &RemoteAxElement) -> Result<(u16, u16, i64, i64), String> {
        if !el.visible || !el.frame.overlaps_screen(self.root_w, self.root_h) {
            return Err(format!(
                "ax_element_offscreen(index={}, label={:?}, visible={})",
                el.index, el.label, el.visible
            ));
        }
        let (cx, cy) = el.frame.center();
        let nx = (cx / self.root_w).clamp(0.0, 1.0);
        let ny = (cy / self.root_h).clamp(0.0, 1.0);
        let hid_x = (nx * 65535.0).round() as u16;
        let hid_y = (ny * 65535.0).round() as u16;
        let norm_x = (nx * 1000.0).round() as i64;
        let norm_y = (ny * 1000.0).round() as i64;
        Ok((hid_x, hid_y, norm_x, norm_y))
    }

    async fn close(mut self) {
        if let Ok(unsub_id) = send_dtx_invoke(
            &mut self.stream,
            &mut self.msg_id,
            "clientNeedsAccessibility:",
            Some(vec![AuxValue::archived_value(plist::Value::Boolean(false))]),
            true,
        )
        .await
        {
            let _ = wait_for_remote_ax_reply(
                &mut self.stream,
                Some(unsub_id),
                None,
                Duration::from_millis(800),
            )
            .await;
        }
    }
}

// MARK: - Native iOS Accessibility Tree (axAuditDaemon)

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
    let parts: Vec<&str> = caption
        .split(", ")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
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
            if role == "element"
                || r == "heading"
                || r == "button"
                || r == "switch"
                || r == "textfield"
            {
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
    activate_attr_name: String,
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

fn find_json_pid(v: &Value, depth: usize) -> Option<i64> {
    if depth > 8 {
        return None;
    }
    match v {
        Value::Object(m) => {
            for key in ["pid", "PID", "processIdentifier", "AXAuditElementPID"] {
                if let Some(p) = m.get(key).and_then(|x| x.as_i64()).filter(|&p| p > 1) {
                    return Some(p);
                }
            }
            for val in m.values() {
                if let Some(p) = find_json_pid(val, depth + 1) {
                    return Some(p);
                }
            }
            None
        }
        Value::Array(arr) => arr.iter().find_map(|x| find_json_pid(x, depth + 1)),
        _ => None,
    }
}

fn extract_platform_pid_candidates(blobs: &[&[u8]]) -> (Vec<i64>, String) {
    let mut cands: Vec<i64> = Vec::new();
    let mut push_unique = |p: i64| {
        if (10..=200_000).contains(&p) && !cands.contains(&p) {
            cands.push(p);
        }
    };

    let sample_hex = blobs
        .first()
        .map(|b| {
            b.iter()
                .take(24)
                .map(|byte| format!("{byte:02x}"))
                .collect::<String>()
        })
        .unwrap_or_default();

    // 1. Check for binary plist (`bplist00`) archives containing an explicit PID field.
    for blob in blobs.iter().take(4) {
        if blob.starts_with(b"bplist00") {
            let decoded = decode_ax_archive(blob);
            if let Some(p) = find_json_pid(&decoded, 0) {
                push_unique(p);
            } else if let Ok(pv) = plist::from_bytes::<plist::Value>(blob) {
                if let Ok(jv) = serde_json::to_value(&pv) {
                    if let Some(p) = find_json_pid(&jv, 0) {
                        push_unique(p);
                    }
                }
            }
        }
    }

    // 2. Scan raw AXUIElement binary tokens (e.g. 20/24-byte AXRuntime element tokens).
    // Offsets 0 and 16 are checked first; slots constant across >=2 elements are prioritized
    // because all walked elements share the foreground app PID while object IDs vary.
    let raw_blobs: Vec<&[u8]> = blobs
        .iter()
        .copied()
        .filter(|b| !b.is_empty() && !b.starts_with(b"bplist00"))
        .collect();
    if let Some(first) = raw_blobs.first() {
        const OFFSETS: &[usize] = &[0, 16, 4, 8, 12, 20, 24, 28];
        let mut fallback_cands: Vec<i64> = Vec::new();
        for &off in OFFSETS {
            if off + 4 > first.len() {
                continue;
            }
            let val = i32::from_le_bytes([
                first[off],
                first[off + 1],
                first[off + 2],
                first[off + 3],
            ]) as i64;
            if !(10..=200_000).contains(&val) {
                continue;
            }
            let constant_across_peers = raw_blobs.len() >= 2
                && raw_blobs[1..raw_blobs.len().min(4)].iter().all(|peer| {
                    off + 4 <= peer.len()
                        && i32::from_le_bytes([
                            peer[off],
                            peer[off + 1],
                            peer[off + 2],
                            peer[off + 3],
                        ]) as i64
                            == val
                });
            if constant_across_peers {
                push_unique(val);
            } else if !fallback_cands.contains(&val) {
                fallback_cands.push(val);
            }
        }
        for p in fallback_cands {
            push_unique(p);
        }
    }

    (cands, sample_hex)
}

impl PersistentAxClient {
    fn extract_pid_candidates(&self) -> (Vec<i64>, String) {
        let blobs: Vec<&[u8]> = self
            .cached
            .iter()
            .map(|e| e.platform_bytes.as_slice())
            .filter(|b| !b.is_empty())
            .collect();
        extract_platform_pid_candidates(&blobs)
    }
}

struct PersistentAxClient {
    dtx: RemoteServerClient<Box<dyn ReadWrite>>,
    cached: Vec<AxCachedElement>,
    visuals_on: bool,
    inspector_enabled: bool,
}

impl PersistentAxClient {
    async fn connect_dtx_root(
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Result<RemoteServerClient<Box<dyn ReadWrite>>, String> {
        let svc_port = find_ax_remoteserver_port(handshake)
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
        }
        Ok(dtx)
    }

    async fn connect(
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Result<Self, String> {
        let dtx = Self::connect_dtx_root(adapter, handshake).await?;
        let mut client = Self {
            dtx,
            cached: Vec::new(),
            visuals_on: false,
            inspector_enabled: false,
        };
        client.ensure_enabled().await?;
        Ok(client)
    }

    async fn ensure_enabled(&mut self) -> Result<(), String> {
        if self.inspector_enabled {
            return Ok(());
        }
        let mut root = self.dtx.root_channel();
        root.call_method(
            Some(plist::Value::String("deviceInspectorEnable:".into())),
            Some(vec![AuxValue::archived_value(plist::Value::Boolean(true))]),
            false,
        )
        .await
        .map_err(|e| format!("ax_enable({e})"))?;
        root.call_method(
            Some(plist::Value::String("deviceInspectorShowVisuals:".into())),
            Some(vec![AuxValue::archived_value(plist::Value::Boolean(
                self.visuals_on,
            ))]),
            false,
        )
        .await
        .map_err(|e| format!("ax_visuals_init({e})"))?;
        root.call_method(
            Some(plist::Value::String(
                "deviceInspectorSetMonitoredEventType:".into(),
            )),
            Some(vec![AuxValue::archived_value(plist::Value::Integer(
                2.into(),
            ))]),
            false,
        )
        .await
        .map_err(|e| format!("ax_monitored_event({e})"))?;
        tokio::time::sleep(Duration::from_millis(160)).await;
        for _ in 0..6 {
            if tokio::time::timeout(Duration::from_millis(80), root.read_message())
                .await
                .is_err()
            {
                break;
            }
        }
        self.inspector_enabled = true;
        Ok(())
    }

    async fn reset_visuals(&mut self) -> Result<(), String> {
        let mut root = self.dtx.root_channel();
        let r1 = root
            .call_method(
                Some(plist::Value::String("deviceInspectorShowVisuals:".into())),
                Some(vec![AuxValue::archived_value(plist::Value::Boolean(false))]),
                false,
            )
            .await;
        let r2 = root
            .call_method(
                Some(plist::Value::String("deviceInspectorEnable:".into())),
                Some(vec![AuxValue::archived_value(plist::Value::Boolean(false))]),
                false,
            )
            .await;
        self.visuals_on = false;
        self.inspector_enabled = false;
        tokio::time::sleep(Duration::from_millis(40)).await;
        if let Err(e) = r1 {
            return Err(format!("ax_reset_visuals({e})"));
        }
        if let Err(e) = r2 {
            return Err(format!("ax_reset_enable({e})"));
        }
        Ok(())
    }

    /// Connects a lightweight DTX root channel to `axAuditDaemon` and sends ONLY
    /// `deviceInspectorShowVisuals: false` + `deviceInspectorEnable: false` (never enabling
    /// the inspector first) so any leftover highlight box from an earlier error or run is wiped.
    async fn force_reset_visuals_ephemeral(
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Result<(), String> {
        let mut dtx = Self::connect_dtx_root(adapter, handshake).await?;
        let mut root = dtx.root_channel();
        let r1 = root
            .call_method(
                Some(plist::Value::String("deviceInspectorShowVisuals:".into())),
                Some(vec![AuxValue::archived_value(plist::Value::Boolean(false))]),
                false,
            )
            .await;
        let r2 = root
            .call_method(
                Some(plist::Value::String("deviceInspectorEnable:".into())),
                Some(vec![AuxValue::archived_value(plist::Value::Boolean(false))]),
                false,
            )
            .await;
        tokio::time::sleep(Duration::from_millis(40)).await;
        if let Err(e) = r1 {
            return Err(format!("ax_reset_visuals({e})"));
        }
        if let Err(e) = r2 {
            return Err(format!("ax_reset_enable({e})"));
        }
        Ok(())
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

    async fn query_move_element(
        root: &mut idevice::dvt::remote_server::Channel<'_, Box<dyn ReadWrite>>,
        dir: i64,
        allow_non_ax: i64,
        include_containers: i64,
        timeout_ms: u64,
    ) -> Result<Option<Value>, String> {
        let mut inner = plist::Dictionary::new();
        inner.insert(
            "direction".into(),
            ax_passthrough(plist::Value::Integer(dir.into())),
        );
        inner.insert(
            "allowNonAX".into(),
            ax_passthrough(plist::Value::Integer(allow_non_ax.into())),
        );
        inner.insert(
            "includeContainers".into(),
            ax_passthrough(plist::Value::Integer(include_containers.into())),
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

        let deadline = tokio::time::Instant::now() + Duration::from_millis(timeout_ms);
        for _ in 0..32 {
            let now = tokio::time::Instant::now();
            if now >= deadline {
                break;
            }
            let rem = (deadline - now).min(Duration::from_millis(260));
            match tokio::time::timeout(rem, root.read_message()).await {
                Ok(Ok(m)) => {
                    if matches!(m.data.as_ref(), Some(plist::Value::String(s)) if s == "hostInspectorCurrentElementChanged:")
                    {
                        if let Some(aux) = m.aux {
                            for v in aux.values {
                                if let AuxValue::Array(b) = v {
                                    return Ok(Some(decode_ax_archive(&b)));
                                }
                            }
                        }
                        return Ok(None);
                    }
                }
                Ok(Err(e)) => return Err(format!("ax_read({e})")),
                Err(_) => break,
            }
        }
        Ok(None)
    }

    async fn walk_tree(&mut self, max_elements: usize, show_visuals: bool) -> Result<Value, String> {
        let t0 = std::time::Instant::now();
        let limit = max_elements.clamp(1, 120);
        self.ensure_enabled().await?;
        if self.visuals_on != show_visuals {
            self.set_visuals(show_visuals).await?;
        }
        let mut root = self.dtx.root_channel();
        for _ in 0..64 {
            if tokio::time::timeout(Duration::from_millis(15), root.read_message())
                .await
                .is_err()
            {
                break;
            }
        }

        let mut elements: Vec<AxCachedElement> = Vec::new();
        let mut seen: std::collections::HashSet<(Vec<u8>, String, String)> =
            std::collections::HashSet::new();
        let mut walk_allow_non_ax: i64 = 0;
        let mut walk_include_containers: i64 = 0;
        let mut walk_dir: i64 = 4; // forward (next)

        for step_idx in 0..limit {
            let received: Option<Value> = if step_idx == 0 {
                // After horizontal drags (e.g., Calendar week strip) or sheet transitions,
                // direction=5 (first) can time out with no focused element. Probe fallback
                // directions [5=first, 4=next, 6=last, 3=prev] and finally allowNonAX=1.
                let probes: &[(i64, i64, i64, i64)] = &[
                    (5, 0, 0, 4), // first -> step forward
                    (4, 0, 0, 4), // next -> step forward
                    (6, 0, 0, 3), // last -> step backward
                    (3, 0, 0, 3), // prev -> step backward
                    (5, 1, 1, 4), // fallback including non-AX containers
                    (4, 1, 1, 4),
                ];
                let mut found: Option<Value> = None;
                for &(start_dir, non_ax, inc_cont, next_dir) in probes {
                    if let Some(v) = Self::query_move_element(
                        &mut root,
                        start_dir,
                        non_ax,
                        inc_cont,
                        360,
                    )
                    .await?
                    {
                        walk_allow_non_ax = non_ax;
                        walk_include_containers = inc_cont;
                        walk_dir = next_dir;
                        found = Some(v);
                        break;
                    }
                }
                found
            } else {
                Self::query_move_element(
                    &mut root,
                    walk_dir,
                    walk_allow_non_ax,
                    walk_include_containers,
                    420,
                )
                .await?
            };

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
            let ev = val.get("ElementValue_v1").and_then(|e| e.get("Value"));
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
            let mut activate_attr_name = String::new();
            if let Some(secs) = val.get("InspectorSectionsValue_v1").and_then(|x| x.as_array()) {
                for sec in secs {
                    if let Some(attrs) = sec
                        .get("Value")
                        .and_then(|v| v.get("ElementAttributesValue_v1"))
                        .and_then(|x| x.as_array())
                    {
                        for attr in attrs {
                            let av = attr.get("Value");
                            if av
                                .and_then(|v| v.get("PerformsActionValue_v1"))
                                .and_then(|b| b.as_bool())
                                == Some(true)
                            {
                                if let Some(name) = av
                                    .and_then(|v| v.get("HumanReadableNameValue_v1"))
                                    .and_then(|s| s.as_str())
                                {
                                    actions.push(name.to_string());
                                    if let Some(attr_name) = av
                                        .and_then(|v| v.get("AttributeNameValue_v1"))
                                        .and_then(|s| s.as_str())
                                    {
                                        if name.eq_ignore_ascii_case("Activate")
                                            || name == "激活"
                                            || activate_attr_name.is_empty()
                                        {
                                            activate_attr_name = attr_name.to_string();
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if activate_attr_name.is_empty() {
                activate_attr_name = "AXAction-2010".to_string();
            }

            let (role, label) = parse_role_and_label(&caption);
            elements.push(AxCachedElement {
                index: elements.len(),
                role,
                label,
                caption,
                identifier,
                actions,
                activate_attr_name,
                platform_bytes,
            });
        }

        self.cached = elements;
        if !show_visuals {
            let _ = self.reset_visuals().await;
        }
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

    fn resolve_cached(
        &self,
        index: Option<usize>,
        query: Option<&str>,
    ) -> Result<AxCachedElement, String> {
        resolve_persistent_ax_elements(&self.cached, index, query)
    }

    async fn focus_element(
        &mut self,
        index: Option<usize>,
        query: Option<&str>,
        show_visuals: bool,
    ) -> Result<Value, String> {
        let el = self.resolve_cached(index, query)?;
        self.ensure_enabled().await?;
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
        let _ = tokio::time::timeout(Duration::from_millis(200), root.read_message()).await;
        Ok(json!({
            "focused": el.to_json(),
            "visuals_on": self.visuals_on,
        }))
    }

    async fn activate_element(
        &mut self,
        index: Option<usize>,
        query: Option<&str>,
    ) -> Result<Value, String> {
        let el = self.resolve_cached(index, query)?;
        self.ensure_enabled().await?;
        if self.visuals_on {
            let _ = self.set_visuals(false).await;
        }
        let ax_plist = el.to_ax_plist();
        let attr_name = if el.activate_attr_name.is_empty() {
            "AXAction-2010"
        } else {
            el.activate_attr_name.as_str()
        };
        let mut act_d = plist::Dictionary::new();
        act_d.insert(
            "AttributeNameValue_v1".into(),
            ax_passthrough(plist::Value::String(attr_name.into())),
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
        act_outer.insert("Value".into(), ax_passthrough(plist::Value::Dictionary(act_d)));

        {
            let mut root = self.dtx.root_channel();
            let _ = root
                .call_method(
                    Some(plist::Value::String("deviceInspectorFocusOnElement:".into())),
                    Some(vec![AuxValue::archived_value(ax_plist.clone())]),
                    false,
                )
                .await;
            tokio::time::sleep(Duration::from_millis(60)).await;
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
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
        let _ = self.reset_visuals().await;
        Ok(json!({
            "activated": el.to_json(),
            "visuals_on": self.visuals_on,
        }))
    }

    async fn close(mut self) {
        let _ = self.reset_visuals().await;
    }
}

// MARK: - Persistent Session Worker

enum SessionCmd {
    WarmupStream(std_mpsc::Sender<Result<(), SessionErr>>),
    Screenshot(std_mpsc::Sender<Result<(Vec<u8>, u32, u32), SessionErr>>),
    Tap {
        x: u16,
        y: u16,
        hold_ms: u32,
        settle_ms: u32,
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    TapBatch {
        points: Vec<(u16, u16)>,
        hold_ms: u32,
        gap_ms: u32,
        reply: std_mpsc::Sender<Result<u32, SessionErr>>,
    },
    LongPress {
        x: u16,
        y: u16,
        duration_ms: u32,
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    Drag {
        x1: u16,
        y1: u16,
        x2: u16,
        y2: u16,
        steps: u32,
        delay_ms: u64,
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    PointerGlideTap {
        x1: u16,
        y1: u16,
        x2: u16,
        y2: u16,
        steps: u32,
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    TypeText {
        text: String,
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    PressKey {
        usage: u64,
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    LaunchApp {
        bundle_id: String,
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    ListApps(std_mpsc::Sender<Result<String, SessionErr>>),
    Home(std_mpsc::Sender<Result<(), SessionErr>>),
    PasteText {
        text: String,
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    ClearText(std_mpsc::Sender<Result<(), SessionErr>>),
    AxTree {
        max_elements: usize,
        show_visuals: bool,
        allow_legacy_fallback: bool,
        reply: std_mpsc::Sender<Result<String, SessionErr>>,
    },
    AxFocus {
        index: Option<usize>,
        query: Option<String>,
        show_visuals: bool,
        reply: std_mpsc::Sender<Result<String, SessionErr>>,
    },
    AxActivate {
        index: Option<usize>,
        query: Option<String>,
        reply: std_mpsc::Sender<Result<String, SessionErr>>,
    },
    AxVisuals {
        enabled: bool,
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    ReleaseControl {
        reply: std_mpsc::Sender<Result<(), SessionErr>>,
    },
    Close(std_mpsc::Sender<()>),
}

impl SessionCmd {
    fn reuses_control(&self) -> bool {
        matches!(self, Self::WarmupStream(_) | Self::Tap {..} | Self::TapBatch {..}
            | Self::LongPress {..} | Self::Drag {..} | Self::PointerGlideTap {..}
            | Self::TypeText {..} | Self::PressKey {..} | Self::Home(_)
            | Self::ClearText(_))
    }
}

pub struct CoreDeviceSessionHandle {
    tx: mpsc::UnboundedSender<SessionCmd>,
    thread: Option<JoinHandle<()>>,
    services_count: usize,
    tunnel_port: u16,
    video_state: Arc<SharedVideoState>,
}

fn collect_pids_from_json(val: &Value, out: &mut Vec<i64>) {
    fn walk(v: &Value, depth: usize, visited: &mut usize, out: &mut Vec<i64>) {
        if depth > 16 || *visited >= 512 || out.len() >= 16 {
            return;
        }
        *visited += 1;
        match v {
            Value::Object(map) => {
                if let Some(p) = map.get("pid").and_then(|x| x.as_i64()).filter(|&p| p > 0) {
                    if !out.contains(&p) {
                        out.push(p);
                    }
                }
                for child in map.values() {
                    walk(child, depth + 1, visited, out);
                }
            }
            Value::Array(arr) => {
                for item in arr {
                    walk(item, depth + 1, visited, out);
                }
            }
            _ => {}
        }
    }
    let mut visited = 0usize;
    walk(val, 0, &mut visited, out);
}

fn select_fallback_pid_candidates(
    ax_pids: &[i64],
    remote_pids: &[i64],
    remote_ax_failed: bool,
) -> Vec<i64> {
    let mut out: Vec<i64> = Vec::new();
    for &p in ax_pids {
        if p > 0 && !out.contains(&p) {
            out.push(p);
        }
    }
    if !remote_ax_failed {
        for &p in remote_pids {
            if p > 0 && !out.contains(&p) {
                out.push(p);
            }
        }
    }
    out
}

fn resolve_app_identity_from_procs(
    ordered_pids: &[i64],
    procs: &[(i64, &str)],
    app_entries_by_path: &[(String, String, String)],
    pid_app_cache: &mut std::collections::HashMap<i64, (String, String)>,
) -> Option<(i64, String, String)> {
    let mut springboard_fallback: Option<(i64, String, String)> = None;
    for &cand in ordered_pids {
        let resolved = if let Some((cbid, cname)) = pid_app_cache.get(&cand) {
            if !cbid.is_empty() {
                Some((cbid.clone(), cname.clone()))
            } else {
                None
            }
        } else {
            procs
                .iter()
                .find(|(p, _)| *p == cand)
                .and_then(|(_, exec_rel)| match_executable_to_app(exec_rel, app_entries_by_path))
                .map(|(bid, name)| {
                    pid_app_cache.insert(cand, (bid.clone(), name.clone()));
                    (bid, name)
                })
        };
        if let Some((bid, name)) = resolved {
            if bid.eq_ignore_ascii_case("com.apple.springboard") {
                if springboard_fallback.is_none() {
                    springboard_fallback = Some((cand, bid, name));
                }
            } else {
                return Some((cand, bid, name));
            }
        }
    }
    springboard_fallback
}

async fn run_session_loop(
    mut adapter: AdapterHandle,
    mut handshake: RsdHandshake,
    rsd_port: u16,
    video_state: Arc<SharedVideoState>,
    mut rx: mpsc::UnboundedReceiver<SessionCmd>,
) -> Option<std_mpsc::Sender<()>> {
    let mut screen_capture: Option<ScreenCaptureServiceClient<Box<dyn ReadWrite>>> = None;
    let mut app_service: Option<AppServiceClient<Box<dyn ReadWrite>>> = None;
    let mut app_list_cache: Option<(std::time::Instant, String)> = None;
    let mut app_entries_by_bundle: std::collections::HashMap<String, (String, String)> =
        std::collections::HashMap::new();
    let mut app_entries_by_path: Vec<(String, String, String)> = Vec::new();
    let mut pid_app_cache: std::collections::HashMap<i64, (String, String)> =
        std::collections::HashMap::new();
    let mut hid_gate: Option<ActiveHidGate> = None;
    let mut remote_ax: Option<RemoteAxClient> = None;
    let mut ax_client: Option<PersistentAxClient> = None;
    let mut ax_visuals_dirty: bool = false;

    async fn refresh_handshake_and_reset_stale(
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
        rsd_port: u16,
        screen_capture: &mut Option<ScreenCaptureServiceClient<Box<dyn ReadWrite>>>,
        app_service: &mut Option<AppServiceClient<Box<dyn ReadWrite>>>,
        remote_ax: &mut Option<RemoteAxClient>,
        ax_client: &mut Option<PersistentAxClient>,
    ) -> Result<(), String> {
        let fresh = refresh_rsd_handshake(adapter, rsd_port, Duration::from_secs(3)).await?;
        if ax_service_ports_changed(handshake, &fresh) {
            *remote_ax = None;
            *ax_client = None;
        }
        *screen_capture = None;
        *app_service = None;
        *handshake = fresh;
        Ok(())
    }

    async fn fetch_running_processes(
        app_service: &mut Option<AppServiceClient<Box<dyn ReadWrite>>>,
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Option<Vec<idevice::core_device::ProcessToken>> {
        for attempt in 0..2 {
            if app_service.is_none() {
                let Ok(Ok(svc)) = tokio::time::timeout(
                    Duration::from_secs(4),
                    AppServiceClient::connect_rsd(adapter, handshake),
                )
                .await
                else {
                    return None;
                };
                *app_service = Some(svc);
            }
            let svc = app_service.as_mut().unwrap();
            match tokio::time::timeout(Duration::from_secs(4), svc.list_processes()).await {
                Ok(Ok(procs)) => return Some(procs),
                Ok(Err(e)) => {
                    if is_idevice_semantic_error(&e) {
                        return None;
                    }
                    *app_service = None;
                    if attempt == 0 && is_idevice_broken_stream_error(&e) {
                        continue;
                    }
                    return None;
                }
                Err(_) => {
                    *app_service = None;
                    return None;
                }
            }
        }
        None
    }

    #[allow(clippy::too_many_arguments)]
    async fn enrich_ax_foreground_meta(
        snap_val: &mut Value,
        fallback_hit_pid: i64,
        pid_candidates: &[i64],
        platform_hex: &str,
        remote_ax_err: Option<&str>,
        app_service: &mut Option<AppServiceClient<Box<dyn ReadWrite>>>,
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
        pid_app_cache: &mut std::collections::HashMap<i64, (String, String)>,
        app_entries_by_bundle: &std::collections::HashMap<String, (String, String)>,
        app_entries_by_path: &[(String, String, String)],
    ) {
        let source = snap_val
            .get("source")
            .and_then(|v| v.as_str())
            .unwrap_or("unknown")
            .to_string();
        let count = snap_val
            .get("count")
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let mut pid = snap_val
            .get("app_pid")
            .and_then(|v| v.as_i64())
            .filter(|&p| p > 0)
            .unwrap_or(fallback_hit_pid);
        let orig_bid = snap_val
            .get("app_bundle_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        let orig_name = snap_val
            .get("app_name")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();

        let mut bid = orig_bid.clone();
        let mut name = orig_name.clone();

        if !bid.is_empty() {
            if name.is_empty() {
                if let Some((cached_name, _)) = app_entries_by_bundle.get(&bid) {
                    name = cached_name.clone();
                }
            }
            if pid > 0 {
                pid_app_cache.insert(pid, (bid.clone(), name.clone()));
            }
        } else {
            // 1. Check known pid or candidate PIDs against instant in-session `pid_app_cache`,
            // preferring any non-SpringBoard app over SpringBoard.
            let mut ordered_pids: Vec<i64> = Vec::new();
            if pid > 0 {
                ordered_pids.push(pid);
            }
            for &cand in pid_candidates {
                if cand > 0 && !ordered_pids.contains(&cand) {
                    ordered_pids.push(cand);
                }
            }

            let mut cached_sb: Option<(i64, String, String)> = None;
            let mut any_uncached = false;
            for &cand in &ordered_pids {
                if let Some((cached_bid, cached_name)) = pid_app_cache.get(&cand) {
                    if !cached_bid.is_empty() {
                        if cached_bid.eq_ignore_ascii_case("com.apple.springboard") {
                            if cached_sb.is_none() {
                                cached_sb = Some((cand, cached_bid.clone(), cached_name.clone()));
                            }
                        } else {
                            pid = cand;
                            bid = cached_bid.clone();
                            if name.is_empty() {
                                name = cached_name.clone();
                            }
                            break;
                        }
                    }
                } else {
                    any_uncached = true;
                }
            }

            // 2. If still unresolved (or only SpringBoard hit cache while other candidates are
            // uncached), query `list_processes` once and match against running `.app`s.
            if bid.is_empty() && !ordered_pids.is_empty() && any_uncached {
                if let Some(procs) = fetch_running_processes(app_service, adapter, handshake).await
                {
                    let proc_pairs: Vec<(i64, &str)> = procs
                        .iter()
                        .filter_map(|p| {
                            p.executable_url
                                .as_ref()
                                .map(|u| (p.pid as i64, u.relative.as_str()))
                        })
                        .collect();
                    if let Some((resolved_pid, resolved_bid, resolved_name)) =
                        resolve_app_identity_from_procs(
                            &ordered_pids,
                            &proc_pairs,
                            app_entries_by_path,
                            pid_app_cache,
                        )
                    {
                        pid = resolved_pid;
                        bid = resolved_bid;
                        if name.is_empty() {
                            name = resolved_name;
                        }
                    }
                }
            }

            if bid.is_empty() {
                if let Some((sb_pid, sb_bid, sb_name)) = cached_sb {
                    pid = sb_pid;
                    bid = sb_bid;
                    if name.is_empty() {
                        name = sb_name;
                    }
                }
            }

            if !bid.is_empty() && name.is_empty() {
                if let Some((cached_name, _)) = app_entries_by_bundle.get(&bid) {
                    name = cached_name.clone();
                }
            }
        }

        if let Some(obj) = snap_val.as_object_mut() {
            if pid > 0 {
                obj.insert("app_pid".into(), json!(pid));
            }
            obj.insert("app_bundle_id".into(), json!(bid));
            obj.insert("app_name".into(), json!(name));
        }

        if orig_bid.is_empty() || source != "native_ios_devicesapp" {
            let err_tag = remote_ax_err
                .map(|e| format!(" remote_ax_err={}", e.replace(' ', "_")))
                .unwrap_or_default();
            let hex_tag = if pid == 0 && !platform_hex.is_empty() {
                format!(" platform_hex={platform_hex}")
            } else {
                String::new()
            };
            println!(
                "IUA_CD_AX_META source={} pid={} bid={} name={} count={}{}{}",
                source,
                pid,
                if bid.is_empty() { "empty" } else { bid.as_str() },
                if name.is_empty() { "empty" } else { name.as_str() },
                count,
                err_tag,
                hex_tag
            );
        }
    }

    async fn ensure_remote_ax<'a>(
        rax: &'a mut Option<RemoteAxClient>,
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Result<&'a mut RemoteAxClient, String> {
        if rax.is_none() {
            *rax = Some(Box::pin(RemoteAxClient::connect(adapter, handshake)).await?);
        }
        Ok(rax.as_mut().unwrap())
    }

    async fn focused_text(
        remote: &mut Option<RemoteAxClient>,
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Option<FocusedText> {
        let result = tokio::time::timeout(Duration::from_secs(2), async {
            let client = ensure_remote_ax(remote, adapter, handshake).await?;
            let pid = client.probe_hit_pid_at(
                client.root_w * 0.45, client.root_h * 0.35, Duration::from_millis(600),
            ).await?;
            let Some(pid) = pid else { return Ok::<_, String>(None) };
            let (_, root) = client.request_snapshot(pid, SnapshotKind::Focus).await?;
            Ok(FocusedText::parse(&root, pid))
        }).await;
        match result {
            Ok(Ok(field)) => field,
            _ => {
                // The DTX stream may have an outstanding reply after a timeout.
                *remote = None;
                None
            }
        }
    }

    async fn ensure_ax<'a>(
        ax: &'a mut Option<PersistentAxClient>,
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
    ) -> Result<&'a mut PersistentAxClient, String> {
        if ax.is_none() {
            *ax = Some(Box::pin(PersistentAxClient::connect(adapter, handshake)).await?);
        }
        Ok(ax.as_mut().unwrap())
    }

    async fn ensure_hid<'a>(
        gate: &'a mut Option<ActiveHidGate>,
        adapter: &mut AdapterHandle,
        handshake: &mut RsdHandshake,
        video_state: &Arc<SharedVideoState>,
    ) -> Result<&'a mut ActiveHidGate, String> {
        if gate.is_none() {
            let vs = Arc::clone(video_state);
            let mut depacketizer = HevcDepacketizer::new();
            let opened = Box::pin(ActiveHidGate::open(adapter, handshake, || {
                video_state.startup_uncertain.store(true, Ordering::Relaxed);
            }, move |data| {
                if let Some(pkt) = RtpPacket::parse(data) {
                    vs.rtp_packets.fetch_add(1, Ordering::Relaxed);
                    depacketizer.push(pkt.sequence_number, pkt.timestamp, pkt.payload);
                    if depacketizer.has_parameter_sets() {
                        vs.has_param_sets.store(1, Ordering::Relaxed);
                    }
                    let out = depacketizer.take_output();
                    if !out.is_empty() {
                        vs.annexb_bytes.fetch_add(out.len() as u64, Ordering::Relaxed);
                        let cb_opt = vs.callback.lock().ok().and_then(|g| *g);
                        if let Some(cb) = cb_opt {
                            cb(out.as_ptr(), out.len());
                        }
                    }
                }
            })).await.inspect_err(|_| video_state.reset_stream_state())?;
            *gate = Some(opened);
        }
        Ok(gate.as_mut().unwrap())
    }

    // Keep transport and AX warm, but only reuse the media stream between
    // consecutive input commands. Observations must not extend the capture.
    let mut close_done: Option<std_mpsc::Sender<()>> = None;
    let mut stop_error: Option<String> = None;
    loop {
        let next = if hid_gate.is_some() {
            tokio::time::timeout(Duration::from_secs(2), rx.recv()).await
        } else {
            Ok(rx.recv().await)
        };
        let keep = matches!(&next, Ok(Some(cmd)) if cmd.reuses_control());
        let mut hid_closed = false;
        if !keep {
            if let Some(gate) = hid_gate.take() {
                match gate.close().await {
                    Ok(()) => hid_closed = true,
                    Err(reason) => stop_error = Some(reason),
                }
                video_state.reset_stream_state();
            }
        }
        let cmd = match next {
            Err(_) => continue,
            Ok(None) => break,
            Ok(Some(cmd)) => cmd,
        };
        match cmd {
            SessionCmd::WarmupStream(reply) => {
                let res = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                    .await
                    .map(|_| ())
                    .map_err(SessionErr::Transport);
                let _ = reply.send(res);
            }
            SessionCmd::Screenshot(reply) => {
                let res: Result<(Vec<u8>, u32, u32), SessionErr> = async {
                    for rsd_attempt in 0..2 {
                        if screen_capture.is_none() {
                            let connect_budget = if rsd_attempt == 0 {
                                Duration::from_secs(4)
                            } else {
                                Duration::from_secs(3)
                            };
                            match tokio::time::timeout(
                                connect_budget,
                                ScreenCaptureServiceClient::connect_rsd(&mut adapter, &mut handshake),
                            )
                            .await
                            {
                                Ok(Ok(sc)) => screen_capture = Some(sc),
                                Ok(Err(e))
                                    if rsd_attempt == 0
                                        && is_connect_retryable_via_rsd_refresh(&e) =>
                                {
                                    refresh_handshake_and_reset_stale(
                                        &mut adapter,
                                        &mut handshake,
                                        rsd_port,
                                        &mut screen_capture,
                                        &mut app_service,
                                        &mut remote_ax,
                                        &mut ax_client,
                                    )
                                    .await
                                    .map_err(|re| {
                                        SessionErr::Transport(format!("sc_rsd_refresh({re})"))
                                    })?;
                                    let missing = missing_core_ddi_services(&handshake);
                                    if missing.contains(&"screencapture") {
                                        return Err(SessionErr::Semantic(
                                            format_ddi_missing_error(&missing),
                                        ));
                                    }
                                    continue;
                                }
                                Err(_) if rsd_attempt == 0 => {
                                    refresh_handshake_and_reset_stale(
                                        &mut adapter,
                                        &mut handshake,
                                        rsd_port,
                                        &mut screen_capture,
                                        &mut app_service,
                                        &mut remote_ax,
                                        &mut ax_client,
                                    )
                                    .await
                                    .map_err(|re| {
                                        SessionErr::Transport(format!("sc_rsd_refresh({re})"))
                                    })?;
                                    let missing = missing_core_ddi_services(&handshake);
                                    if missing.contains(&"screencapture") {
                                        return Err(SessionErr::Semantic(
                                            format_ddi_missing_error(&missing),
                                        ));
                                    }
                                    continue;
                                }
                                Ok(Err(IdeviceError::ServiceNotFound)) => {
                                    let missing = missing_core_ddi_services(&handshake);
                                    if !missing.is_empty() {
                                        return Err(SessionErr::Semantic(
                                            format_ddi_missing_error(&missing),
                                        ));
                                    }
                                    return Err(classify_idevice_err(
                                        "sc_connect",
                                        &IdeviceError::ServiceNotFound,
                                    ));
                                }
                                Ok(Err(e)) => return Err(classify_idevice_err("sc_connect", &e)),
                                Err(_) => {
                                    return Err(SessionErr::Transport("sc_connect_timeout".into()));
                                }
                            }
                        }
                        break;
                    }
                    let sc = screen_capture.as_mut().unwrap();
                    let png = tokio::time::timeout(
                        Duration::from_secs(4),
                        sc.take_screenshot(None, ImageFormat::Png),
                    )
                    .await
                    .map_err(|_| SessionErr::Transport("sc_timeout".to_string()))?
                    .map_err(|e| classify_idevice_err("sc_take", &e))?;
                    let (w, h) = parse_png_dimensions(&png)
                        .ok_or_else(|| SessionErr::Transport("bad_png".to_string()))?;
                    Ok((png, w, h))
                }
                .await;
                if matches!(&res, Err(SessionErr::Transport(_))) {
                    screen_capture = None;
                }
                let _ = reply.send(res);
            }
            SessionCmd::Tap {
                x,
                y,
                hold_ms,
                settle_ms,
                reply,
            } => {
                let res: Result<(), SessionErr> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await
                        .map_err(SessionErr::Transport)?;
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, x, y, None)
                        .await
                        .map_err(|e| classify_idevice_err("hid_down", &e))?;
                    tokio::time::sleep(Duration::from_millis(hold_ms.clamp(12, 200) as u64)).await;
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x, y, None)
                        .await
                        .map_err(|e| classify_idevice_err("hid_up", &e))?;
                    if settle_ms > 0 {
                        tokio::time::sleep(Duration::from_millis(settle_ms.min(400) as u64)).await;
                    }
                    Ok(())
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::TapBatch {
                points,
                hold_ms,
                gap_ms,
                reply,
            } => {
                let res: Result<u32, SessionErr> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await
                        .map_err(SessionErr::Transport)?;
                    let hold = Duration::from_millis(hold_ms.clamp(12, 150) as u64);
                    let gap = Duration::from_millis(gap_ms.clamp(10, 400) as u64);
                    let mut count = 0u32;
                    for (idx, (x, y)) in points.iter().enumerate() {
                        gate.universal
                            .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, *x, *y, None)
                            .await
                            .map_err(|e| classify_idevice_err("batch_down", &e))?;
                        tokio::time::sleep(hold).await;
                        gate.universal
                            .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, *x, *y, None)
                            .await
                            .map_err(|e| classify_idevice_err("batch_up", &e))?;
                        count += 1;
                        if idx + 1 < points.len() {
                            tokio::time::sleep(gap).await;
                        }
                    }
                    tokio::time::sleep(Duration::from_millis(45)).await;
                    Ok(count)
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::LongPress {
                x,
                y,
                duration_ms,
                reply,
            } => {
                let res: Result<(), SessionErr> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await
                        .map_err(SessionErr::Transport)?;
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, x, y, None)
                        .await
                        .map_err(|e| classify_idevice_err("hid_down", &e))?;
                    tokio::time::sleep(Duration::from_millis(duration_ms.max(80) as u64)).await;
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x, y, None)
                        .await
                        .map_err(|e| classify_idevice_err("hid_up", &e))?;
                    tokio::time::sleep(Duration::from_millis(60)).await;
                    Ok(())
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::Drag {
                x1,
                y1,
                x2,
                y2,
                steps,
                delay_ms,
                reply,
            } => {
                let res: Result<(), SessionErr> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await
                        .map_err(SessionErr::Transport)?;
                    gate.universal
                        .drag(x1, y1, x2, y2, steps.max(1), delay_ms)
                        .await
                        .map_err(|e| classify_idevice_err("hid_drag", &e))?;
                    tokio::time::sleep(Duration::from_millis(60)).await;
                    Ok(())
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::PointerGlideTap {
                x1,
                y1,
                x2,
                y2,
                steps,
                reply,
            } => {
                // Smoothly glide via Digitizer pointer surface (if AssistiveTouch/pointer active)
                // followed by a crisp touchscreen tap at the destination so input always lands.
                let res: Result<(), SessionErr> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await
                        .map_err(SessionErr::Transport)?;
                    let n = steps.clamp(4, 24);
                    for i in 0..=n {
                        let t = i as f64 / n as f64;
                        // Ease-out cubic interpolation for natural Apple-like pointer glide.
                        let eased = 1.0 - (1.0 - t).powi(3);
                        let px = (x1 as f64 + (x2 as f64 - x1 as f64) * eased).round() as i32;
                        let py = (y1 as f64 + (y2 as f64 - y1 as f64) * eased).round() as i32;
                        let _ = gate
                            .universal
                            .send_digitizer(
                                px,
                                py,
                                idevice::core_device::hid::DIGITIZER_SURFACE_TOUCHSCREEN_GESTURE,
                                None,
                            )
                            .await;
                        tokio::time::sleep(Duration::from_millis(10)).await;
                    }
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, x2, y2, None)
                        .await
                        .map_err(|e| classify_idevice_err("glide_tap_down", &e))?;
                    tokio::time::sleep(Duration::from_millis(24)).await;
                    gate.universal
                        .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x2, y2, None)
                        .await
                        .map_err(|e| classify_idevice_err("glide_tap_up", &e))?;
                    tokio::time::sleep(Duration::from_millis(35)).await;
                    Ok(())
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::TypeText { text, reply } => {
                let res: Result<(), SessionErr> = async {
                    let keys = hid_text::encode(&text)
                        .ok_or_else(|| SessionErr::Refusal("文本包含不支持的 HID 字符，未发送。".into()))?;
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await
                        .map_err(SessionErr::Transport)?;
                    let indigo = gate
                        .indigo
                        .as_mut()
                        .ok_or_else(|| SessionErr::Refusal("no_indigo_hid".to_string()))?;
                    hid_text::send(indigo, keys).await
                        .map_err(|e| classify_idevice_err("type_partial", &e))?;
                    if text.contains(' ') && !text.contains(['\r', '\n', '\t']) {
                        if let Some(field) = focused_text(&mut remote_ax, &mut adapter, &mut handshake).await {
                            if field.missing_spaces(&text) {
                                return Err(SessionErr::Refusal(
                                    "回读文本疑似丢失空格。请检查当前输入法和输入框，不要直接重输或提交。".into()
                                ));
                            }
                        }
                    }
                    Ok(())
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::PressKey { usage, reply } => {
                let res: Result<(), SessionErr> = async {
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await
                        .map_err(SessionErr::Transport)?;
                    let indigo = gate
                        .indigo
                        .as_mut()
                        .ok_or_else(|| SessionErr::Refusal("no_indigo_hid".to_string()))?;
                    indigo
                        .send_keyboard(usage, ButtonState::Down)
                        .await
                        .map_err(|e| classify_idevice_err("key_down", &e))?;
                    tokio::time::sleep(Duration::from_millis(16)).await;
                    indigo
                        .send_keyboard(usage, ButtonState::Up)
                        .await
                        .map_err(|e| classify_idevice_err("key_up", &e))?;
                    tokio::time::sleep(Duration::from_millis(35)).await;
                    Ok(())
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::LaunchApp { bundle_id, reply } => {
                let res: Result<(), SessionErr> = async {
                    let trimmed = bundle_id.trim();
                    if trimmed.is_empty() {
                        return Err(SessionErr::Semantic("launch_empty_bundle_id".into()));
                    }
                    let target_bundle = trimmed.to_string();

                    let mut refreshed_rsd = false;
                    for attempt in 0..2 {
                        if app_service.is_none() {
                            match tokio::time::timeout(
                                Duration::from_secs(4),
                                AppServiceClient::connect_rsd(&mut adapter, &mut handshake),
                            )
                            .await
                            {
                                Ok(Ok(svc)) => app_service = Some(svc),
                                Ok(Err(e))
                                    if !refreshed_rsd
                                        && is_connect_retryable_via_rsd_refresh(&e) =>
                                {
                                    refreshed_rsd = true;
                                    refresh_handshake_and_reset_stale(
                                        &mut adapter,
                                        &mut handshake,
                                        rsd_port,
                                        &mut screen_capture,
                                        &mut app_service,
                                        &mut remote_ax,
                                        &mut ax_client,
                                    )
                                    .await
                                    .map_err(|re| {
                                        SessionErr::Transport(format!("app_svc_rsd_refresh({re})"))
                                    })?;
                                    let missing = missing_core_ddi_services(&handshake);
                                    if missing.contains(&"appservice") {
                                        return Err(SessionErr::Semantic(
                                            format_ddi_missing_error(&missing),
                                        ));
                                    }
                                    continue;
                                }
                                Err(_) if !refreshed_rsd => {
                                    refreshed_rsd = true;
                                    refresh_handshake_and_reset_stale(
                                        &mut adapter,
                                        &mut handshake,
                                        rsd_port,
                                        &mut screen_capture,
                                        &mut app_service,
                                        &mut remote_ax,
                                        &mut ax_client,
                                    )
                                    .await
                                    .map_err(|re| {
                                        SessionErr::Transport(format!("app_svc_rsd_refresh({re})"))
                                    })?;
                                    let missing = missing_core_ddi_services(&handshake);
                                    if missing.contains(&"appservice") {
                                        return Err(SessionErr::Semantic(
                                            format_ddi_missing_error(&missing),
                                        ));
                                    }
                                    continue;
                                }
                                Ok(Err(IdeviceError::ServiceNotFound)) => {
                                    let missing = missing_core_ddi_services(&handshake);
                                    if !missing.is_empty() {
                                        return Err(SessionErr::Semantic(
                                            format_ddi_missing_error(&missing),
                                        ));
                                    }
                                    return Err(classify_idevice_err(
                                        "app_svc_connect",
                                        &IdeviceError::ServiceNotFound,
                                    ));
                                }
                                Ok(Err(e)) => {
                                    return Err(classify_idevice_err("app_svc_connect", &e));
                                }
                                Err(_) => {
                                    return Err(SessionErr::Transport(
                                        "app_svc_connect_timeout".into(),
                                    ));
                                }
                            }
                        }
                        let svc = app_service.as_mut().unwrap();
                        let timeout_secs = if attempt == 0 { 10 } else { 8 };
                        match tokio::time::timeout(
                            Duration::from_secs(timeout_secs),
                            svc.launch_application(
                                target_bundle.clone(),
                                &[],
                                false,
                                false,
                                None,
                                None,
                                None,
                            ),
                        )
                        .await
                        {
                            Ok(Ok(launch_resp)) => {
                                let launched_pid = launch_resp.pid as i64;
                                let known_name = app_entries_by_bundle
                                    .get(&target_bundle)
                                    .map(|(n, _)| n.clone())
                                    .unwrap_or_default();
                                if launched_pid > 0 {
                                    pid_app_cache.insert(
                                        launched_pid,
                                        (target_bundle.clone(), known_name.clone()),
                                    );
                                }
                                let norm_exec =
                                    normalize_ios_app_path(&launch_resp.executable_url.relative);
                                if !norm_exec.is_empty()
                                    && !app_entries_by_path.iter().any(|(p, _, _)| p == &norm_exec)
                                {
                                    app_entries_by_path.push((
                                        norm_exec,
                                        target_bundle.clone(),
                                        known_name,
                                    ));
                                }
                                return Ok(());
                            }
                            Ok(Err(e)) => {
                                let concise = format_idevice_error_concise(&e);
                                if is_idevice_semantic_error(&e) {
                                    // Clean CoreDevice semantic rejection (e.g. invalid bundle ID):
                                    // keep `app_service` open and return -6 without WG teardown.
                                    return Err(SessionErr::Semantic(format!(
                                        "launch_err({concise})"
                                    )));
                                }
                                app_service = None;
                                if attempt == 0 && is_idevice_broken_stream_error(&e) {
                                    continue;
                                }
                                return Err(SessionErr::Transport(format!(
                                    "launch_err({concise})"
                                )));
                            }
                            Err(_) => {
                                app_service = None;
                                return Err(SessionErr::Transport("launch_timeout".into()));
                            }
                        }
                    }
                    Err(SessionErr::Transport("launch_retry_exhausted".into()))
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::ListApps(reply) => {
                if let Some((cached_at, cached_json)) = app_list_cache.as_ref() {
                    if cached_at.elapsed() < APP_LIST_CACHE_TTL {
                        let _ = reply.send(Ok(cached_json.clone()));
                        continue;
                    }
                }
                let res: Result<String, SessionErr> = async {
                    let mut refreshed_rsd = false;
                    if !handshake
                        .services
                        .contains_key(AppServiceClient::rsd_service_name().as_ref())
                    {
                        refreshed_rsd = true;
                        refresh_handshake_and_reset_stale(
                            &mut adapter,
                            &mut handshake,
                            rsd_port,
                            &mut screen_capture,
                            &mut app_service,
                            &mut remote_ax,
                            &mut ax_client,
                        )
                        .await
                        .map_err(|e| {
                            SessionErr::Transport(format!("list_apps_rsd_refresh({e})"))
                        })?;
                        let missing = missing_core_ddi_services(&handshake);
                        if missing.contains(&"appservice") {
                            return Err(SessionErr::Semantic(format_ddi_missing_error(&missing)));
                        }
                    }
                    let apps: Vec<AppListEntry> = if handshake_supports_stream_apps(&handshake) {
                        match tokio::time::timeout(
                            Duration::from_secs(10),
                            stream_apps_via_rsd(
                                &mut adapter,
                                &handshake,
                                false,
                                true,
                                false,
                                false,
                                true,
                            ),
                        )
                        .await
                        {
                            Ok(Ok(v)) => v,
                            Ok(Err(e))
                                if !refreshed_rsd && is_connect_retryable_via_rsd_refresh(&e) =>
                            {
                                refresh_handshake_and_reset_stale(
                                    &mut adapter,
                                    &mut handshake,
                                    rsd_port,
                                    &mut screen_capture,
                                    &mut app_service,
                                    &mut remote_ax,
                                    &mut ax_client,
                                )
                                .await
                                .map_err(|re| {
                                    SessionErr::Transport(format!("stream_apps_rsd_refresh({re})"))
                                })?;
                                let missing = missing_core_ddi_services(&handshake);
                                if missing.contains(&"appservice") {
                                    return Err(SessionErr::Semantic(format_ddi_missing_error(
                                        &missing,
                                    )));
                                }
                                tokio::time::timeout(
                                    Duration::from_secs(6),
                                    stream_apps_via_rsd(
                                        &mut adapter,
                                        &handshake,
                                        false,
                                        true,
                                        false,
                                        false,
                                        true,
                                    ),
                                )
                                .await
                                .map_err(|_| SessionErr::Transport("stream_apps_timeout".into()))?
                                .map_err(|e| classify_idevice_err("stream_apps", &e))?
                            }
                            Ok(Err(e)) => return Err(classify_idevice_err("stream_apps", &e)),
                            Err(_) => {
                                return Err(SessionErr::Transport("stream_apps_timeout".into()));
                            }
                        }
                    } else {
                        let mut fetched: Option<Vec<AppListEntry>> = None;
                        for attempt in 0..2 {
                            if app_service.is_none() {
                                match tokio::time::timeout(
                                    Duration::from_secs(4),
                                    AppServiceClient::connect_rsd(&mut adapter, &mut handshake),
                                )
                                .await
                                {
                                    Ok(Ok(svc)) => app_service = Some(svc),
                                    Ok(Err(e))
                                        if !refreshed_rsd
                                            && is_connect_retryable_via_rsd_refresh(&e) =>
                                    {
                                        refreshed_rsd = true;
                                        refresh_handshake_and_reset_stale(
                                            &mut adapter,
                                            &mut handshake,
                                            rsd_port,
                                            &mut screen_capture,
                                            &mut app_service,
                                            &mut remote_ax,
                                            &mut ax_client,
                                        )
                                        .await
                                        .map_err(|re| {
                                            SessionErr::Transport(format!(
                                                "app_svc_rsd_refresh({re})"
                                            ))
                                        })?;
                                        let missing = missing_core_ddi_services(&handshake);
                                        if missing.contains(&"appservice") {
                                            return Err(SessionErr::Semantic(
                                                format_ddi_missing_error(&missing),
                                            ));
                                        }
                                        continue;
                                    }
                                    Ok(Err(IdeviceError::ServiceNotFound)) => {
                                        let missing = missing_core_ddi_services(&handshake);
                                        if !missing.is_empty() {
                                            return Err(SessionErr::Semantic(
                                                format_ddi_missing_error(&missing),
                                            ));
                                        }
                                        return Err(classify_idevice_err(
                                            "app_svc_connect",
                                            &IdeviceError::ServiceNotFound,
                                        ));
                                    }
                                    Ok(Err(e)) => {
                                        return Err(classify_idevice_err("app_svc_connect", &e));
                                    }
                                    Err(_) => {
                                        return Err(SessionErr::Transport(
                                            "app_svc_connect_timeout".into(),
                                        ));
                                    }
                                }
                            }
                            let svc = app_service.as_mut().unwrap();
                            match tokio::time::timeout(
                                Duration::from_secs(15),
                                svc.list_apps(false, true, false, false, true),
                            )
                            .await
                            {
                                Ok(Ok(v)) => {
                                    fetched = Some(v);
                                    break;
                                }
                                Ok(Err(e)) => {
                                    let concise = format_idevice_error_concise(&e);
                                    if is_idevice_semantic_error(&e) {
                                        return Err(SessionErr::Semantic(format!(
                                            "list_apps({concise})"
                                        )));
                                    }
                                    app_service = None;
                                    if attempt == 0 && is_idevice_broken_stream_error(&e) {
                                        continue;
                                    }
                                    return Err(SessionErr::Transport(format!(
                                        "list_apps({concise})"
                                    )));
                                }
                                Err(_) => {
                                    app_service = None;
                                    return Err(SessionErr::Transport("list_apps_timeout".into()));
                                }
                            }
                        }
                        fetched.ok_or_else(|| {
                            SessionErr::Transport("list_apps_retry_exhausted".into())
                        })?
                    };

                    app_entries_by_bundle.clear();
                    app_entries_by_path.clear();
                    for a in &apps {
                        let norm_path = normalize_ios_app_path(&a.path);
                        app_entries_by_bundle.insert(
                            a.bundle_identifier.clone(),
                            (a.name.clone(), norm_path.clone()),
                        );
                        if !norm_path.is_empty() {
                            app_entries_by_path.push((
                                norm_path,
                                a.bundle_identifier.clone(),
                                a.name.clone(),
                            ));
                        }
                    }
                    for (bid, name) in pid_app_cache.values_mut() {
                        if name.is_empty() {
                            if let Some((known_name, _)) = app_entries_by_bundle.get(bid) {
                                *name = known_name.clone();
                            }
                        }
                    }

                    let list: Vec<Value> = apps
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
                        .collect();
                    Ok(Value::Array(list).to_string())
                }
                .await;
                match &res {
                    Ok(json_str) => {
                        app_list_cache = Some((std::time::Instant::now(), json_str.clone()));
                    }
                    Err(_) => {
                        app_list_cache = None;
                    }
                }
                let _ = reply.send(res);
            }
            SessionCmd::Home(reply) => {
                let res: Result<(), SessionErr> = async {
                    ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await
                        .map_err(SessionErr::Transport)?;
                    if hid_gate.as_ref().is_some_and(|g| g.indigo.is_none()) {
                        if let Ok(ind) = IndigoHidClient::connect_rsd(&mut adapter, &mut handshake).await {
                            if let Some(g) = hid_gate.as_mut() {
                                g.indigo = Some(ind);
                            }
                        }
                    }
                    let gate = hid_gate.as_mut().unwrap();

                    // 1. Primary: hardware Consumer AC Menu/Home button via Indigo HID (iOS 27).
                    if let Some(indigo) = gate.indigo.as_mut() {
                        let btn_ok = match indigo
                            .send_button(HID_PAGE_CONSUMER, HID_USAGE_AC_HOME, ButtonState::Down)
                            .await
                        {
                            Ok(()) => {
                                tokio::time::sleep(Duration::from_millis(40)).await;
                                indigo
                                    .send_button(
                                        HID_PAGE_CONSUMER,
                                        HID_USAGE_AC_HOME,
                                        ButtonState::Up,
                                    )
                                    .await
                                    .is_ok()
                            }
                            Err(_) => false,
                        };
                        if btn_ok {
                            tokio::time::sleep(Duration::from_millis(220)).await;
                            return Ok(());
                        }

                        // 2. Fallback: Cmd+H via Indigo keyboard.
                        let cmd_h_ok = hid_text::command(indigo, KEY_H).await.is_ok();
                        if cmd_h_ok {
                            tokio::time::sleep(Duration::from_millis(220)).await;
                            return Ok(());
                        }
                    }

                    // 3. Last resort: bottom-edge upward drag.
                    gate.universal
                        .drag(32768, 65530, 32768, 30000, 10, 12)
                        .await
                        .map_err(|e| classify_idevice_err("home_swipe", &e))?;
                    tokio::time::sleep(Duration::from_millis(220)).await;
                    Ok(())
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::PasteText { text, reply } => {
                let res: Result<(), SessionErr> = async {
                    let mut pb = tokio::time::timeout(
                        Duration::from_secs(4),
                        PasteboardServiceClient::connect_rsd(&mut adapter, &mut handshake),
                    )
                    .await
                    .map_err(|_| SessionErr::Transport("pb_connect_timeout".to_string()))?
                    .map_err(|e| classify_idevice_err("pb_connect", &e))?;

                    // 1. Best-effort backup of existing general pasteboard text (short 1.5s timeout).
                    let mut prev_text: Option<String> = None;
                    match tokio::time::timeout(
                        Duration::from_millis(1500),
                        pb.get(GENERAL_PASTEBOARD),
                    )
                    .await
                    {
                        Ok(Ok(snap)) => {
                            if let Some(existing) = snap.text() {
                                if existing != text {
                                    prev_text = Some(existing);
                                }
                            }
                        }
                        Ok(Err(_)) | Err(_) => {
                            // Reconnect fresh pasteboard client so an aborted PULL cannot desync SET.
                            pb = tokio::time::timeout(
                                Duration::from_secs(4),
                                PasteboardServiceClient::connect_rsd(&mut adapter, &mut handshake),
                            )
                            .await
                            .map_err(|_| SessionErr::Transport("pb_reconnect_timeout".to_string()))?
                            .map_err(|e| classify_idevice_err("pb_reconnect", &e))?;
                        }
                    }

                    // Confirm HID availability before changing the pasteboard.
                    let gate = ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await.map_err(SessionErr::Transport)?;
                    let indigo = gate.indigo.as_mut()
                        .ok_or_else(|| SessionErr::Refusal("no_indigo_hid".to_string()))?;
                    // 2. Write new text and send Cmd+V via hardware Indigo HID.
                    tokio::time::timeout(
                        Duration::from_secs(4),
                        pb.set_text(&text, GENERAL_PASTEBOARD),
                    )
                    .await
                    .map_err(|_| SessionErr::Transport("pb_set_timeout".to_string()))?
                    .map_err(|e| classify_idevice_err("pb_set", &e))?;

                    let sent = hid_text::command(indigo, KEY_V).await;

                    // 3. Wait 260ms and non-intrusively check for iOS "允许粘贴" / "Allow Paste"
                    // alert via DevicesApp ONLY (never axAuditDaemon!).
                    tokio::time::sleep(Duration::from_millis(260)).await;
                    let mut auto_allowed = false;
                    if sent.is_ok() && handshake.services.contains_key(REMOTE_AX_SERVICE) {
                        let probe_res = tokio::time::timeout(Duration::from_millis(2500), async {
                            let rax =
                                ensure_remote_ax(&mut remote_ax, &mut adapter, &mut handshake)
                                    .await?;
                            Box::pin(rax.snapshot(48, &pid_app_cache)).await?;
                            let found = find_allow_paste_button(&rax.cached, rax.root_w, rax.root_h)
                                .and_then(|el| rax.validate_and_map_hid(&el).ok());
                            rax.clear_cache();
                            Ok::<Option<(u16, u16, i64, i64)>, String>(found)
                        })
                        .await;
                        match probe_res {
                            Ok(Ok(Some((hid_x, hid_y, _, _)))) => {
                                if let Some(gate) = hid_gate.as_mut() {
                                    let tap_ok = async {
                                        gate.universal
                                            .send_touchscreen(
                                                TOUCHSCREEN_STATE_CONTACT,
                                                hid_x,
                                                hid_y,
                                                None,
                                            )
                                            .await?;
                                        tokio::time::sleep(Duration::from_millis(24)).await;
                                        gate.universal
                                            .send_touchscreen(
                                                TOUCHSCREEN_STATE_RELEASE,
                                                hid_x,
                                                hid_y,
                                                None,
                                            )
                                            .await?;
                                        Ok::<(), IdeviceError>(())
                                    }
                                    .await
                                    .is_ok();
                                    if tap_ok {
                                        auto_allowed = true;
                                        tokio::time::sleep(Duration::from_millis(220)).await;
                                    }
                                }
                            }
                            Ok(Ok(None)) => {}
                            Ok(Err(_)) | Err(_) => {
                                remote_ax = None;
                            }
                        }
                    }

                    // 4. ONLY AFTER Cmd+V (and auto-allow tap if popup appeared) restore previous
                    // clipboard text on a best-effort basis.
                    let mut restored = false;
                    if let Some(prev) = prev_text {
                        let ok_existing = matches!(
                            tokio::time::timeout(
                                Duration::from_millis(1500),
                                pb.set_text(&prev, GENERAL_PASTEBOARD),
                            )
                            .await,
                            Ok(Ok(()))
                        );
                        if ok_existing {
                            restored = true;
                        } else if let Ok(Ok(mut fresh_pb)) = tokio::time::timeout(
                            Duration::from_millis(1000),
                            PasteboardServiceClient::connect_rsd(&mut adapter, &mut handshake),
                        )
                        .await
                        {
                            if matches!(
                                tokio::time::timeout(
                                    Duration::from_millis(1000),
                                    fresh_pb.set_text(&prev, GENERAL_PASTEBOARD),
                                )
                                .await,
                                Ok(Ok(()))
                            ) {
                                restored = true;
                            }
                        }
                    }

                    println!(
                        "IUA_CD_PASTE auto_allow={} restored={}",
                        if auto_allowed { 1 } else { 0 },
                        if restored { 1 } else { 0 }
                    );
                    sent.map_err(|e| classify_idevice_err("paste_dispatch_unconfirmed", &e))
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::ClearText(reply) => {
                let res: Result<(), SessionErr> = async {
                    ensure_hid(&mut hid_gate, &mut adapter, &mut handshake, &video_state)
                        .await
                        .map_err(SessionErr::Transport)?;
                    if hid_gate.as_ref().is_some_and(|g| g.indigo.is_none()) {
                        if let Ok(ind) =
                            IndigoHidClient::connect_rsd(&mut adapter, &mut handshake).await
                        {
                            if let Some(g) = hid_gate.as_mut() {
                                g.indigo = Some(ind);
                            }
                        }
                    }
                    let gate = hid_gate.as_mut().unwrap();
                    let indigo = gate
                        .indigo
                        .as_mut()
                        .ok_or_else(|| SessionErr::Refusal("no_indigo_hid".to_string()))?;

                    let before = focused_text(&mut remote_ax, &mut adapter, &mut handshake)
                        .await.ok_or_else(|| SessionErr::Refusal(
                            "无法确认当前输入框和原文，已停止清空。请使用输入框自带的清除按钮。".into()
                        ))?;
                    if before.value.is_empty() {
                        return Ok(());
                    }
                    hid_text::command(indigo, KEY_A).await
                        .map_err(|e| classify_idevice_err("clear_select_all", &e))?;
                    tokio::time::sleep(Duration::from_millis(40)).await;

                    // Delete / Backspace (0x2A)
                    indigo
                        .send_keyboard(KEY_BACKSPACE, ButtonState::Down)
                        .await
                        .map_err(|e| classify_idevice_err("clear_bs_down", &e))?;
                    tokio::time::sleep(Duration::from_millis(20)).await;
                    indigo
                        .send_keyboard(KEY_BACKSPACE, ButtonState::Up)
                        .await
                        .map_err(|e| classify_idevice_err("clear_bs_up", &e))?;
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    before.verify_clear(focused_text(&mut remote_ax, &mut adapter, &mut handshake).await)
                }
                .await;
                let _ = reply.send(res);
            }
            SessionCmd::AxTree {
                max_elements,
                show_visuals,
                allow_legacy_fallback,
                reply,
            } => {
                let res: Result<String, SessionErr> = async {
                    let t_cmd0 = std::time::Instant::now();
                    let mut fallback_hit_pid: i64 = 0;
                    let mut fallback_pid_candidates: Vec<i64> = Vec::new();
                    let mut remote_ax_err: Option<String> = None;

                    if !show_visuals
                        && !allow_legacy_fallback
                        && handshake.services.contains_key(REMOTE_AX_SERVICE)
                    {
                        for attempt in 0..2 {
                            if attempt == 1 {
                                tokio::time::sleep(Duration::from_millis(300)).await;
                            }
                            let try_res = async {
                                let rax = ensure_remote_ax(
                                    &mut remote_ax,
                                    &mut adapter,
                                    &mut handshake,
                                )
                                .await?;
                                Box::pin(rax.snapshot(max_elements, &pid_app_cache)).await
                            }
                            .await;

                            if let Some(rax) = remote_ax.as_ref() {
                                if rax.last_hit_pid > 0 {
                                    fallback_hit_pid = rax.last_hit_pid;
                                }
                                if !rax.last_pid_candidates.is_empty() {
                                    fallback_pid_candidates = rax.last_pid_candidates.clone();
                                }
                            }

                            match try_res {
                                Ok(mut v)
                                    if v.get("count").and_then(|c| c.as_u64()).unwrap_or(0) > 0 =>
                                {
                                    if let Some(ax) = ax_client.as_mut() {
                                        ax.cached.clear();
                                    }
                                    let remote_pids = remote_ax
                                        .as_ref()
                                        .map(|r| r.last_pid_candidates.clone())
                                        .unwrap_or_default();
                                    enrich_ax_foreground_meta(
                                        &mut v,
                                        fallback_hit_pid,
                                        &remote_pids,
                                        "",
                                        None,
                                        &mut app_service,
                                        &mut adapter,
                                        &mut handshake,
                                        &mut pid_app_cache,
                                        &app_entries_by_bundle,
                                        &app_entries_by_path,
                                    )
                                    .await;
                                    return Ok(v.to_string());
                                }
                                Ok(_) => {
                                    remote_ax_err = Some(if attempt == 0 {
                                        "remote_ax_zero_elements".to_string()
                                    } else {
                                        "remote_ax_retry_zero_elements".to_string()
                                    });
                                    if attempt == 0 {
                                        remote_ax = None;
                                    }
                                }
                                Err(e) => {
                                    remote_ax_err = Some(e);
                                    remote_ax = None;
                                }
                            }
                        }

                        // Both DevicesApp attempts failed or returned 0 elements.
                        // NEVER silently fall back to PersistentAxClient::walk_tree() (which sweeps focus!).
                        if let Some(ax) = ax_client.as_mut() {
                            ax.cached.clear();
                        }
                        let err_msg = remote_ax_err
                            .clone()
                            .unwrap_or_else(|| "remote_ax_unavailable".to_string());
                        let mut v = build_devicesapp_unavailable_snapshot(
                            t_cmd0.elapsed().as_millis() as u64,
                            &err_msg,
                        );
                        enrich_ax_foreground_meta(
                            &mut v,
                            fallback_hit_pid,
                            &fallback_pid_candidates,
                            "",
                            Some(&err_msg),
                            &mut app_service,
                            &mut adapter,
                            &mut handshake,
                            &mut pid_app_cache,
                            &app_entries_by_bundle,
                            &app_entries_by_path,
                        )
                        .await;
                        let resolved_pid = v.get("app_pid").and_then(|x| x.as_i64()).unwrap_or(0);
                        let resolved_bid = v
                            .get("app_bundle_id")
                            .and_then(|x| x.as_str())
                            .filter(|s| !s.is_empty())
                            .unwrap_or("empty");
                        println!(
                            "IUA_CD_AX_DEVICESAPP_FAIL err={} pid={} bid={}",
                            err_msg.replace(' ', "_"),
                            resolved_pid,
                            resolved_bid
                        );
                        return Ok(v.to_string());
                    }

                    // Explicit legacyFallback == true, show_visuals == true, or REMOTE_AX_SERVICE unavailable:
                    // run PersistentAxClient::walk_tree (resetting visuals immediately when !show_visuals).
                    if let Some(rax) = remote_ax.as_mut() {
                        rax.clear_cache();
                    }
                    if fallback_hit_pid <= 0 && handshake.services.contains_key(REMOTE_AX_SERVICE) {
                        if let Ok(rax) =
                            ensure_remote_ax(&mut remote_ax, &mut adapter, &mut handshake).await
                        {
                            if let Ok(pid) = Box::pin(rax.hit_test_pid(&pid_app_cache)).await {
                                fallback_hit_pid = pid;
                            } else {
                                remote_ax = None;
                            }
                        }
                    }
                    ax_visuals_dirty = true;
                    let ax = ensure_ax(&mut ax_client, &mut adapter, &mut handshake)
                        .await
                        .map_err(SessionErr::Transport)?;
                    let mut v = Box::pin(ax.walk_tree(max_elements, show_visuals))
                        .await
                        .map_err(SessionErr::Transport)?;
                    if v.get("count").and_then(|c| c.as_u64()).unwrap_or(0) == 0 {
                        if let Some(old) = ax_client.take() {
                            old.close().await;
                        }
                        tokio::time::sleep(Duration::from_millis(200)).await;
                        let fresh = ensure_ax(&mut ax_client, &mut adapter, &mut handshake)
                            .await
                            .map_err(SessionErr::Transport)?;
                        v = Box::pin(fresh.walk_tree(max_elements, show_visuals))
                            .await
                            .map_err(SessionErr::Transport)?;
                    }
                    if !show_visuals {
                        ax_visuals_dirty = false;
                    }
                    let (ax_pid_cands, platform_hex) = ax_client
                        .as_ref()
                        .map(|a| a.extract_pid_candidates())
                        .unwrap_or_default();
                    let remote_pids = remote_ax
                        .as_ref()
                        .map(|r| r.last_pid_candidates.as_slice())
                        .unwrap_or(&[]);
                    let pid_cands = select_fallback_pid_candidates(
                        &ax_pid_cands,
                        remote_pids,
                        remote_ax_err.is_some(),
                    );
                    let effective_fallback_pid = if remote_ax_err.is_some() && !pid_cands.is_empty()
                    {
                        0
                    } else {
                        fallback_hit_pid
                    };
                    enrich_ax_foreground_meta(
                        &mut v,
                        effective_fallback_pid,
                        &pid_cands,
                        &platform_hex,
                        remote_ax_err.as_deref(),
                        &mut app_service,
                        &mut adapter,
                        &mut handshake,
                        &mut pid_app_cache,
                        &app_entries_by_bundle,
                        &app_entries_by_path,
                    )
                    .await;
                    Ok(v.to_string())
                }
                .await;
                if res.is_err() {
                    ax_client = None;
                }
                let _ = reply.send(res);
            }
            SessionCmd::AxFocus {
                index,
                query,
                show_visuals,
                reply,
            } => {
                let res: Result<String, SessionErr> = async {
                    if !show_visuals
                        && remote_ax.as_ref().is_some_and(|r| !r.cached.is_empty())
                    {
                        let rax = remote_ax.as_ref().unwrap();
                        let el = rax
                            .resolve_cached(index, query.as_deref())
                            .map_err(classify_ax_err)?;
                        return Ok(json!({
                            "focused": el.to_json(),
                            "visuals_on": false,
                            "source": "native_ios_devicesapp",
                        })
                        .to_string());
                    }
                    ax_visuals_dirty = true;
                    let ax = ensure_ax(&mut ax_client, &mut adapter, &mut handshake)
                        .await
                        .map_err(SessionErr::Transport)?;
                    let v = Box::pin(ax.focus_element(index, query.as_deref(), show_visuals))
                        .await
                        .map_err(classify_ax_err)?;
                    Ok(v.to_string())
                }
                .await;
                if let Err(SessionErr::Transport(ref e)) = res {
                    if e.contains("socket") || e.contains("io") || e.contains("closed") {
                        ax_client = None;
                    }
                }
                let _ = reply.send(res);
            }
            SessionCmd::AxActivate {
                index,
                query,
                reply,
            } => {
                let res: Result<String, SessionErr> = async {
                    let has_query = query.as_deref().is_some_and(|s| !s.trim().is_empty());
                    if index.is_none() && !has_query {
                        return Err(SessionErr::AxMiss("ax_target_missing".to_string()));
                    }

                    let remote_has_cache =
                        remote_ax.as_ref().is_some_and(|r| !r.cached.is_empty());
                    let fallback_has_cache =
                        ax_client.as_ref().is_some_and(|a| !a.cached.is_empty());

                    // Auto-snapshot once via DevicesApp if query is provided and cache is empty
                    let mut use_remote = remote_has_cache;
                    if !remote_has_cache
                        && !fallback_has_cache
                        && has_query
                        && handshake.services.contains_key(REMOTE_AX_SERVICE)
                    {
                        let snap_res = async {
                            let rax =
                                ensure_remote_ax(&mut remote_ax, &mut adapter, &mut handshake)
                                    .await?;
                            Box::pin(rax.snapshot(120, &pid_app_cache)).await
                        }
                        .await;
                        match snap_res {
                            Ok(_) if remote_ax.as_ref().is_some_and(|r| !r.cached.is_empty()) => {
                                use_remote = true;
                            }
                            Err(_) => {
                                remote_ax = None;
                            }
                            _ => {}
                        }
                    }

                    if use_remote {
                        let rax = remote_ax.as_ref().unwrap();
                        let el = rax
                            .resolve_cached(index, query.as_deref())
                            .map_err(classify_ax_err)?;
                        let (hid_x, hid_y, norm_x, norm_y) =
                            rax.validate_and_map_hid(&el).map_err(classify_ax_err)?;
                        let gate = ensure_hid(
                            &mut hid_gate,
                            &mut adapter,
                            &mut handshake,
                            &video_state,
                        )
                        .await
                        .map_err(SessionErr::Transport)?;
                        gate.universal
                            .send_touchscreen(TOUCHSCREEN_STATE_CONTACT, hid_x, hid_y, None)
                            .await
                            .map_err(|e| classify_idevice_err("ax_hid_down", &e))?;
                        tokio::time::sleep(Duration::from_millis(24)).await;
                        gate.universal
                            .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, hid_x, hid_y, None)
                            .await
                            .map_err(|e| classify_idevice_err("ax_hid_up", &e))?;
                        tokio::time::sleep(Duration::from_millis(110)).await;
                        return Ok(json!({
                            "activated": el.to_json(),
                            "visuals_on": false,
                            "tapped_point": { "x": norm_x, "y": norm_y },
                            "source": "devicesapp_frame_hid",
                        })
                        .to_string());
                    }

                    if !fallback_has_cache {
                        if let Some(i) = index {
                            return Err(SessionErr::AxMiss(format!(
                                "ax_index_out_of_range(index={i}, count=0)"
                            )));
                        }
                        if let Some(q) = query.as_deref().map(|s| s.trim()).filter(|s| !s.is_empty())
                        {
                            return Err(SessionErr::AxMiss(format!("ax_element_not_found({q})")));
                        }
                        return Err(SessionErr::AxMiss("ax_target_missing".to_string()));
                    }

                    ax_visuals_dirty = true;
                    let ax = ensure_ax(&mut ax_client, &mut adapter, &mut handshake)
                        .await
                        .map_err(SessionErr::Transport)?;
                    let v = Box::pin(ax.activate_element(index, query.as_deref()))
                        .await
                        .map_err(classify_ax_err)?;
                    ax_visuals_dirty = false;
                    Ok(v.to_string())
                }
                .await;
                if let Err(SessionErr::Transport(ref e)) = res {
                    if e.contains("socket") || e.contains("io") || e.contains("closed") {
                        ax_client = None;
                    }
                }
                let _ = reply.send(res);
            }
            SessionCmd::AxVisuals { enabled, reply } => {
                if !enabled {
                    let res: Result<(), SessionErr> = if let Some(mut ax) = ax_client.take() {
                        let r = ax.reset_visuals().await;
                        drop(ax);
                        match r {
                            Ok(()) => {
                                ax_visuals_dirty = false;
                                println!("IUA_CD_AX_VISUALS_RESET ok=1 path=existing");
                                Ok(())
                            }
                            Err(existing_err) => {
                                let fallback = PersistentAxClient::force_reset_visuals_ephemeral(
                                    &mut adapter,
                                    &mut handshake,
                                )
                                .await;
                                let classified = classify_ax_visuals_reset_result(fallback);
                                if classified.is_ok() {
                                    ax_visuals_dirty = false;
                                    println!("IUA_CD_AX_VISUALS_RESET ok=1 path=ephemeral_fallback");
                                } else {
                                    println!(
                                        "IUA_CD_AX_VISUALS_RESET ok=0 path=ephemeral_fallback existingErr={existing_err} err={:?}",
                                        classified
                                    );
                                }
                                classified
                            }
                        }
                    } else {
                        let raw = PersistentAxClient::force_reset_visuals_ephemeral(
                            &mut adapter,
                            &mut handshake,
                        )
                        .await;
                        let service_absent =
                            matches!(&raw, Err(e) if e == "ax_service_not_found");
                        let classified = classify_ax_visuals_reset_result(raw);
                        if classified.is_ok() {
                            ax_visuals_dirty = false;
                            println!(
                                "IUA_CD_AX_VISUALS_RESET ok=1 path={}",
                                if service_absent {
                                    "service_absent"
                                } else {
                                    "ephemeral"
                                }
                            );
                        } else {
                            println!(
                                "IUA_CD_AX_VISUALS_RESET ok=0 path=ephemeral err={:?}",
                                classified
                            );
                        }
                        classified
                    };
                    let _ = reply.send(res);
                } else {
                    ax_visuals_dirty = true;
                    let res: Result<(), SessionErr> = async {
                        let ax = ensure_ax(&mut ax_client, &mut adapter, &mut handshake)
                            .await
                            .map_err(SessionErr::Transport)?;
                        ax.ensure_enabled()
                            .await
                            .map_err(SessionErr::Transport)?;
                        ax.set_visuals(true)
                            .await
                            .map_err(SessionErr::Transport)
                    }
                    .await;
                    if res.is_err() {
                        ax_client = None;
                    }
                    let _ = reply.send(res);
                }
            }
            SessionCmd::ReleaseControl { reply } => {
                video_state.has_param_sets.store(0, Ordering::Relaxed);
                let (ax_reset, ax_res): (bool, Result<(), SessionErr>) =
                    if let Some(mut ax) = ax_client.take() {
                        let first = tokio::time::timeout(
                            Duration::from_secs(3),
                            ax.reset_visuals(),
                        )
                        .await
                        .unwrap_or_else(|_| Err("ax_reset_timeout".to_string()));
                        drop(ax);
                        match first {
                            Ok(()) => {
                                ax_visuals_dirty = false;
                                (true, Ok(()))
                            }
                            Err(_) => {
                                let fallback = tokio::time::timeout(
                                    Duration::from_secs(3),
                                    PersistentAxClient::force_reset_visuals_ephemeral(
                                        &mut adapter,
                                        &mut handshake,
                                    ),
                                )
                                .await
                                .unwrap_or_else(|_| Err("ax_reset_timeout".to_string()));
                                let classified = classify_ax_visuals_reset_result(fallback);
                                ax_visuals_dirty = false;
                                (classified.is_ok(), classified)
                            }
                        }
                    } else if ax_visuals_dirty {
                        let raw = tokio::time::timeout(
                            Duration::from_secs(3),
                            PersistentAxClient::force_reset_visuals_ephemeral(
                                &mut adapter,
                                &mut handshake,
                            ),
                        )
                        .await
                        .unwrap_or_else(|_| Err("ax_reset_timeout".to_string()));
                        let classified = classify_ax_visuals_reset_result(raw);
                        ax_visuals_dirty = false;
                        (classified.is_ok(), classified)
                    } else {
                        (false, Ok(()))
                    };

                println!(
                    "IUA_CD_RELEASE_CONTROL hid_closed={} ax_reset={}",
                    if hid_closed { 1 } else { 0 },
                    if ax_reset { 1 } else { 0 }
                );
                if video_state.startup_uncertain.swap(false, Ordering::Relaxed) {
                    stop_error.get_or_insert_with(|| "media_start_cleanup_unconfirmed".into());
                }
                let result = match stop_error.take() {
                    Some(reason) => Err(SessionErr::Refusal(reason)),
                    None => ax_res,
                };
                let _ = reply.send(result);
            }
            SessionCmd::Close(done) => {
                if let Some(rax) = remote_ax.take() {
                    let _ = tokio::time::timeout(Duration::from_millis(1000), rax.close()).await;
                }
                if let Some(ax) = ax_client.take() {
                    let _ = tokio::time::timeout(Duration::from_millis(1500), ax.close()).await;
                } else if ax_visuals_dirty {
                    let _ = tokio::time::timeout(
                        Duration::from_millis(1500),
                        PersistentAxClient::force_reset_visuals_ephemeral(
                            &mut adapter,
                            &mut handshake,
                        ),
                    )
                    .await;
                }
                drop(screen_capture.take());
                drop(app_service.take());
                close_done = Some(done);
                break;
            }
        }
    }
    drop(adapter);
    close_done
}

// MARK: - Persistent Session C-ABI

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_last_error(
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if out_ptr.is_null() || out_len.is_null() {
        return -1;
    }
    let msg = last_error();
    if msg.is_empty() {
        unsafe {
            *out_ptr = std::ptr::null_mut();
            *out_len = 0;
        }
        return 0;
    }
    write_owned_bytes(msg.into_bytes(), out_ptr, out_len);
    1
}

fn open_session_with_target(
    path_owned: String,
    target: TransportTarget,
) -> *mut CoreDeviceSessionHandle {
    let (tx, rx) = mpsc::unbounded_channel::<SessionCmd>();
    let (ready_tx, ready_rx) = std_mpsc::channel::<Result<(usize, u16), String>>();
    let video_state = Arc::new(SharedVideoState::new());
    let video_for_thread = Arc::clone(&video_state);

    let thread = match std::thread::Builder::new()
        .name("iua-cd-session".into())
        .stack_size(8 * 1024 * 1024)
        .spawn(move || {
            let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            else {
                let _ = ready_tx.send(Err("runtime_init".into()));
                return;
            };
            let close_done = rt.block_on(async move {
                // Bound the entire handshake, including any dynamic port callback.
                let open = Box::pin(establish_rsd_session(&path_owned, target));
                let result = tokio::time::timeout(Duration::from_secs(29), open)
                    .await
                    .unwrap_or_else(|_| Err("session_open_timeout".into()));
                match result {
                    Ok((adapter, handshake, tunnel_port, rsd_port)) => {
                        let services_count = handshake.services.len();
                        if ready_tx.send(Ok((services_count, tunnel_port))).is_ok() {
                            return run_session_loop(
                                adapter,
                                handshake,
                                rsd_port,
                                video_for_thread,
                                rx,
                            )
                            .await;
                        }
                        None
                    }
                    Err(e) => {
                        println!("IUA_CD_RESULT status=openErr detail={}", e.replace(' ', "_"));
                        let _ = ready_tx.send(Err(e));
                        None
                    }
                }
            });
            rt.shutdown_timeout(Duration::from_millis(500));
            if let Some(done) = close_done {
                println!("IUA_CD_CLOSE status=ok");
                let _ = done.send(());
            }
        }) {
        Ok(h) => h,
        Err(e) => {
            set_last_error(format!("spawn_thread({e})"));
            return std::ptr::null_mut();
        }
    };

    match ready_rx.recv_timeout(Duration::from_secs(30)) {
        Ok(Ok((services_count, tunnel_port))) => Box::into_raw(Box::new(CoreDeviceSessionHandle {
            tx,
            thread: Some(thread),
            services_count,
            tunnel_port,
            video_state,
        })),
        Ok(Err(e)) => {
            set_last_error(e);
            std::ptr::null_mut()
        }
        // Joining here can deadlock: the worker may be waiting for this sender.
        Err(_) => {
            set_last_error("session_open_recv_timeout");
            std::ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_open(
    pairing_path: *const c_char,
    rp_local_port: u16,
    forward_fn: ForwardPortFn,
) -> *mut CoreDeviceSessionHandle {
    clear_last_error();
    if pairing_path.is_null() {
        set_last_error("pairing_path_null");
        return std::ptr::null_mut();
    }
    let Ok(path_str) = unsafe { CStr::from_ptr(pairing_path) }.to_str() else {
        set_last_error("pairing_path_invalid_utf8");
        return std::ptr::null_mut();
    };
    open_session_with_target(
        path_str.to_string(),
        TransportTarget::Bridge {
            rp_local_port,
            forward_fn,
        },
    )
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_open_direct(
    pairing_path: *const c_char,
    target_ip: *const c_char,
    rp_port: u16,
) -> *mut CoreDeviceSessionHandle {
    clear_last_error();
    if pairing_path.is_null() {
        set_last_error("pairing_path_null");
        return std::ptr::null_mut();
    }
    if target_ip.is_null() {
        set_last_error("target_ip_null");
        return std::ptr::null_mut();
    }
    if rp_port < 1024 {
        set_last_error("invalid_rp_port");
        return std::ptr::null_mut();
    }
    let Ok(path_str) = unsafe { CStr::from_ptr(pairing_path) }.to_str() else {
        set_last_error("pairing_path_invalid_utf8");
        return std::ptr::null_mut();
    };
    let Ok(ip_str) = unsafe { CStr::from_ptr(target_ip) }.to_str() else {
        set_last_error("target_ip_invalid_utf8");
        return std::ptr::null_mut();
    };
    let ip = match validate_direct_loopback_ip(ip_str) {
        Ok(ip) => ip,
        Err(err) => {
            set_last_error(err);
            return std::ptr::null_mut();
        }
    };
    open_session_with_target(path_str.to_string(), TransportTarget::Direct { ip, rp_port })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_set_video_callback(
    handle: *mut CoreDeviceSessionHandle,
    cb: Option<VideoNaluCallbackFn>,
) {
    if handle.is_null() {
        return;
    }
    let h = unsafe { &*handle };
    if let Ok(mut guard) = h.video_state.callback.lock() {
        *guard = cb;
    }
}

fn finish_unit_reply(
    op: &str,
    reply_rx: std_mpsc::Receiver<Result<(), SessionErr>>,
    timeout: Duration,
) -> i32 {
    match reply_rx.recv_timeout(timeout) {
        Ok(Ok(())) => {
            clear_last_error();
            1
        }
        Ok(Err(err)) => {
            let code = err.code();
            let detail = err.into_message();
            println!(
                "IUA_CD_SESSION status={}Err code={} detail={}",
                op,
                code,
                detail.replace(' ', "_")
            );
            set_last_error(detail);
            code
        }
        Err(_) => {
            let detail = format!("{op}_recv_timeout");
            println!("IUA_CD_SESSION status={}Timeout detail={}", op, detail);
            set_last_error(detail);
            -4
        }
    }
}

fn finish_json_reply(
    op: &str,
    reply_rx: std_mpsc::Receiver<Result<String, SessionErr>>,
    timeout: Duration,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    match reply_rx.recv_timeout(timeout) {
        Ok(Ok(json_str)) => {
            clear_last_error();
            write_owned_bytes(json_str.into_bytes(), out_ptr, out_len);
            1
        }
        Ok(Err(err)) => {
            let code = err.code();
            let detail = err.into_message();
            if code != -5 {
                println!(
                    "IUA_CD_SESSION status={}Err code={} detail={}",
                    op,
                    code,
                    detail.replace(' ', "_")
                );
            }
            set_last_error(detail);
            code
        }
        Err(_) => {
            let detail = format!("{op}_recv_timeout");
            println!("IUA_CD_SESSION status={}Timeout detail={}", op, detail);
            set_last_error(detail);
            -4
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_warmup_stream(handle: *mut CoreDeviceSessionHandle) -> i32 {
    if handle.is_null() {
        set_last_error("warmup_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx.send(SessionCmd::WarmupStream(reply_tx)).is_err() {
        set_last_error("warmup_worker_closed");
        return -2;
    }
    finish_unit_reply("warmup", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_video_stats(
    handle: *mut CoreDeviceSessionHandle,
    out_rtp_packets: *mut u64,
    out_annexb_bytes: *mut u64,
    out_has_params: *mut u32,
) {
    if handle.is_null() {
        return;
    }
    let h = unsafe { &*handle };
    unsafe {
        if !out_rtp_packets.is_null() {
            *out_rtp_packets = h.video_state.rtp_packets.load(Ordering::Relaxed);
        }
        if !out_annexb_bytes.is_null() {
            *out_annexb_bytes = h.video_state.annexb_bytes.load(Ordering::Relaxed);
        }
        if !out_has_params.is_null() {
            *out_has_params = h.video_state.has_param_sets.load(Ordering::Relaxed) as u32;
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_services_count(handle: *mut CoreDeviceSessionHandle) -> i32 {
    if handle.is_null() {
        return 0;
    }
    unsafe { (*handle).services_count as i32 }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_tunnel_port(handle: *mut CoreDeviceSessionHandle) -> u16 {
    if handle.is_null() {
        return 0;
    }
    unsafe { (*handle).tunnel_port }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_screenshot(
    handle: *mut CoreDeviceSessionHandle,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
    out_w: *mut u32,
    out_h: *mut u32,
) -> i32 {
    if handle.is_null() || out_ptr.is_null() || out_len.is_null() {
        set_last_error("screenshot_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx.send(SessionCmd::Screenshot(reply_tx)).is_err() {
        set_last_error("screenshot_worker_closed");
        return -2;
    }
    match reply_rx.recv_timeout(Duration::from_secs(15)) {
        Ok(Ok((mut png, w, h_px))) => {
            clear_last_error();
            png.shrink_to_fit();
            let ptr = png.as_mut_ptr();
            let len = png.len();
            std::mem::forget(png);
            unsafe {
                *out_ptr = ptr;
                *out_len = len;
                if !out_w.is_null() {
                    *out_w = w;
                }
                if !out_h.is_null() {
                    *out_h = h_px;
                }
            }
            1
        }
        Ok(Err(err)) => {
            let code = err.code();
            let detail = err.into_message();
            println!(
                "IUA_CD_RESULT status=scErr code={} detail={}",
                code,
                detail.replace(' ', "_")
            );
            set_last_error(detail);
            code
        }
        Err(_) => {
            set_last_error("screenshot_recv_timeout");
            -4
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_free_bytes(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        unsafe {
            let _ = Vec::from_raw_parts(ptr, len, len);
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_tap(
    handle: *mut CoreDeviceSessionHandle,
    x: u16,
    y: u16,
) -> i32 {
    unsafe { iua_cd_session_fast_tap(handle, x, y, 24, 24) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_fast_tap(
    handle: *mut CoreDeviceSessionHandle,
    x: u16,
    y: u16,
    hold_ms: u32,
    settle_ms: u32,
) -> i32 {
    if handle.is_null() {
        set_last_error("tap_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::Tap {
            x,
            y,
            hold_ms,
            settle_ms,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("tap_worker_closed");
        return -2;
    }
    finish_unit_reply("tap", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_tap_batch(
    handle: *mut CoreDeviceSessionHandle,
    xs: *const u16,
    ys: *const u16,
    count: usize,
    hold_ms: u32,
    gap_ms: u32,
) -> i32 {
    if handle.is_null() || xs.is_null() || ys.is_null() || count == 0 || count > 64 {
        set_last_error("tap_batch_invalid_args");
        return -1;
    }
    let x_slice = unsafe { std::slice::from_raw_parts(xs, count) };
    let y_slice = unsafe { std::slice::from_raw_parts(ys, count) };
    let points: Vec<(u16, u16)> = x_slice.iter().copied().zip(y_slice.iter().copied()).collect();
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::TapBatch {
            points,
            hold_ms,
            gap_ms,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("tap_batch_worker_closed");
        return -2;
    }
    match reply_rx.recv_timeout(Duration::from_secs(20)) {
        Ok(Ok(done)) => {
            clear_last_error();
            done as i32
        }
        Ok(Err(err)) => {
            let code = err.code();
            let detail = err.into_message();
            println!(
                "IUA_CD_SESSION status=tapBatchErr code={} detail={}",
                code,
                detail.replace(' ', "_")
            );
            set_last_error(detail);
            code
        }
        Err(_) => {
            set_last_error("tap_batch_recv_timeout");
            -4
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_pointer_glide_tap(
    handle: *mut CoreDeviceSessionHandle,
    x1: u16,
    y1: u16,
    x2: u16,
    y2: u16,
    steps: u32,
) -> i32 {
    if handle.is_null() {
        set_last_error("glide_tap_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::PointerGlideTap {
            x1,
            y1,
            x2,
            y2,
            steps,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("glide_tap_worker_closed");
        return -2;
    }
    finish_unit_reply("glideTap", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_long_press(
    handle: *mut CoreDeviceSessionHandle,
    x: u16,
    y: u16,
    duration_ms: u32,
) -> i32 {
    if handle.is_null() {
        set_last_error("long_press_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::LongPress {
            x,
            y,
            duration_ms,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("long_press_worker_closed");
        return -2;
    }
    finish_unit_reply("longPress", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_drag(
    handle: *mut CoreDeviceSessionHandle,
    x1: u16,
    y1: u16,
    x2: u16,
    y2: u16,
    steps: u32,
    delay_ms: u32,
) -> i32 {
    if handle.is_null() {
        set_last_error("drag_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::Drag {
            x1,
            y1,
            x2,
            y2,
            steps,
            delay_ms: delay_ms as u64,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("drag_worker_closed");
        return -2;
    }
    finish_unit_reply("drag", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_type_text(
    handle: *mut CoreDeviceSessionHandle,
    text: *const c_char,
) -> i32 {
    if handle.is_null() || text.is_null() {
        set_last_error("type_text_invalid_args");
        return -1;
    }
    let Ok(s) = unsafe { CStr::from_ptr(text) }.to_str() else {
        set_last_error("type_text_invalid_utf8");
        return -1;
    };
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::TypeText {
            text: s.to_string(),
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("type_text_worker_closed");
        return -2;
    }
    finish_unit_reply("type", reply_rx, Duration::from_secs(20))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_press_key(
    handle: *mut CoreDeviceSessionHandle,
    usage: u64,
) -> i32 {
    if handle.is_null() {
        set_last_error("press_key_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::PressKey {
            usage,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("press_key_worker_closed");
        return -2;
    }
    finish_unit_reply("pressKey", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_launch_app(
    handle: *mut CoreDeviceSessionHandle,
    bundle_id: *const c_char,
) -> i32 {
    if handle.is_null() || bundle_id.is_null() {
        set_last_error("launch_app_invalid_args");
        return -1;
    }
    let Ok(s) = unsafe { CStr::from_ptr(bundle_id) }.to_str() else {
        set_last_error("launch_app_invalid_utf8");
        return -1;
    };
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::LaunchApp {
            bundle_id: s.to_string(),
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("launch_app_worker_closed");
        return -2;
    }
    finish_unit_reply("launch", reply_rx, Duration::from_secs(25))
}

fn write_owned_bytes(mut bytes: Vec<u8>, out_ptr: *mut *mut u8, out_len: *mut usize) {
    bytes.shrink_to_fit();
    let ptr = bytes.as_mut_ptr();
    let len = bytes.len();
    std::mem::forget(bytes);
    unsafe {
        *out_ptr = ptr;
        *out_len = len;
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_list_apps(
    handle: *mut CoreDeviceSessionHandle,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if handle.is_null() || out_ptr.is_null() || out_len.is_null() {
        set_last_error("list_apps_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx.send(SessionCmd::ListApps(reply_tx)).is_err() {
        set_last_error("list_apps_worker_closed");
        return -2;
    }
    finish_json_reply("listApps", reply_rx, Duration::from_secs(20), out_ptr, out_len)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_home(handle: *mut CoreDeviceSessionHandle) -> i32 {
    if handle.is_null() {
        set_last_error("home_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx.send(SessionCmd::Home(reply_tx)).is_err() {
        set_last_error("home_worker_closed");
        return -2;
    }
    finish_unit_reply("home", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_paste_text(
    handle: *mut CoreDeviceSessionHandle,
    text: *const c_char,
) -> i32 {
    if handle.is_null() || text.is_null() {
        set_last_error("paste_text_invalid_args");
        return -1;
    }
    let Ok(s) = unsafe { CStr::from_ptr(text) }.to_str() else {
        set_last_error("paste_text_invalid_utf8");
        return -1;
    };
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::PasteText {
            text: s.to_string(),
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("paste_text_worker_closed");
        return -2;
    }
    finish_unit_reply("paste", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_clear_text(
    handle: *mut CoreDeviceSessionHandle,
) -> i32 {
    if handle.is_null() {
        set_last_error("clear_text_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx.send(SessionCmd::ClearText(reply_tx)).is_err() {
        set_last_error("clear_text_worker_closed");
        return -2;
    }
    finish_unit_reply("clearText", reply_rx, Duration::from_secs(20))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_ax_tree(
    handle: *mut CoreDeviceSessionHandle,
    max_elements: u32,
    ax_flags: i32,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if handle.is_null() || out_ptr.is_null() || out_len.is_null() {
        set_last_error("ax_tree_invalid_args");
        return -1;
    }
    let (show_visuals, allow_legacy_fallback) = decode_ax_tree_flags(ax_flags);
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::AxTree {
            max_elements: max_elements as usize,
            show_visuals,
            allow_legacy_fallback,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("ax_tree_worker_closed");
        return -2;
    }
    finish_json_reply("axTree", reply_rx, Duration::from_secs(40), out_ptr, out_len)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_ax_focus(
    handle: *mut CoreDeviceSessionHandle,
    index: i32,
    query: *const c_char,
    show_visuals: i32,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if handle.is_null() || out_ptr.is_null() || out_len.is_null() {
        set_last_error("ax_focus_invalid_args");
        return -1;
    }
    let idx = if index >= 0 { Some(index as usize) } else { None };
    let q = if query.is_null() {
        None
    } else {
        unsafe { CStr::from_ptr(query) }
            .to_str()
            .ok()
            .map(|s| s.to_string())
            .filter(|s| !s.is_empty())
    };
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::AxFocus {
            index: idx,
            query: q,
            show_visuals: show_visuals != 0,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("ax_focus_worker_closed");
        return -2;
    }
    finish_json_reply("axFocus", reply_rx, Duration::from_secs(15), out_ptr, out_len)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_ax_activate(
    handle: *mut CoreDeviceSessionHandle,
    index: i32,
    query: *const c_char,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
) -> i32 {
    if handle.is_null() || out_ptr.is_null() || out_len.is_null() {
        set_last_error("ax_activate_invalid_args");
        return -1;
    }
    let idx = if index >= 0 { Some(index as usize) } else { None };
    let q = if query.is_null() {
        None
    } else {
        unsafe { CStr::from_ptr(query) }
            .to_str()
            .ok()
            .map(|s| s.to_string())
            .filter(|s| !s.is_empty())
    };
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::AxActivate {
            index: idx,
            query: q,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("ax_activate_worker_closed");
        return -2;
    }
    finish_json_reply("axAct", reply_rx, Duration::from_secs(15), out_ptr, out_len)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_ax_visuals(
    handle: *mut CoreDeviceSessionHandle,
    enabled: i32,
) -> i32 {
    if handle.is_null() {
        set_last_error("ax_visuals_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::AxVisuals {
            enabled: enabled != 0,
            reply: reply_tx,
        })
        .is_err()
    {
        set_last_error("ax_visuals_worker_closed");
        return -2;
    }
    finish_unit_reply("axVisuals", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_release_control(
    handle: *mut CoreDeviceSessionHandle,
) -> i32 {
    if handle.is_null() {
        set_last_error("release_control_invalid_args");
        return -1;
    }
    let h = unsafe { &*handle };
    let (reply_tx, reply_rx) = std_mpsc::channel();
    if h.tx
        .send(SessionCmd::ReleaseControl { reply: reply_tx })
        .is_err()
    {
        set_last_error("release_control_worker_closed");
        return -2;
    }
    finish_unit_reply("releaseControl", reply_rx, Duration::from_secs(15))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_session_close(handle: *mut CoreDeviceSessionHandle) {
    if handle.is_null() {
        return;
    }
    let mut boxed = unsafe { Box::from_raw(handle) };
    if let Ok(mut guard) = boxed.video_state.callback.lock() {
        *guard = None;
    }
    let (done_tx, done_rx) = std_mpsc::channel();
    let _ = boxed.tx.send(SessionCmd::Close(done_tx));
    if done_rx.recv_timeout(Duration::from_secs(6)).is_ok() {
        if let Some(t) = boxed.thread.take() {
            let _ = t.join();
        }
    } else {
        println!("IUA_CD_CLOSE status=timeout_detach");
        let _ = boxed.thread.take();
    }
}

// MARK: - Legacy One-Shot Probe

#[unsafe(no_mangle)]
pub unsafe extern "C" fn iua_cd_probe(
    pairing_path: *const c_char,
    rp_local_port: u16,
    forward_fn: ForwardPortFn,
    do_tap: i32,
    tap_x: u16,
    tap_y: u16,
) -> i32 {
    let handle = unsafe { iua_cd_session_open(pairing_path, rp_local_port, forward_fn) };
    if handle.is_null() {
        println!("IUA_CD_RESULT status=tunnelErr");
        return -3;
    }
    let services = unsafe { iua_cd_session_services_count(handle) };
    let tunnel_port = unsafe { iua_cd_session_tunnel_port(handle) };

    let mut ptr: *mut u8 = std::ptr::null_mut();
    let mut len: usize = 0;
    let mut w: u32 = 0;
    let mut h: u32 = 0;
    let sc_res = unsafe { iua_cd_session_screenshot(handle, &mut ptr, &mut len, &mut w, &mut h) };
    if sc_res != 1 {
        unsafe { iua_cd_session_close(handle) };
        return -5;
    }
    unsafe { iua_cd_free_bytes(ptr, len) };

    let tap_status = if do_tap != 0 {
        let tr = unsafe { iua_cd_session_fast_tap(handle, tap_x, tap_y, 30, 250) };
        if tr == 1 { "ok" } else { "err" }
    } else {
        "skipped"
    };

    unsafe { iua_cd_session_close(handle) };
    println!(
        "IUA_CD_RESULT status=ok services={services} tunnelPort={tunnel_port} pngBytes={len} width={w} height={h} tap={tap_status}"
    );
    if do_tap == 0 || tap_status == "ok" { 1 } else { 2 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_cgrect_and_overlap() {
        let r = parse_cgrect(&json!({"rect": "{{12.5, 340}, {88, 88}}"})).unwrap();
        assert_eq!((r.x, r.y, r.w, r.h), (12.5, 340.0, 88.0, 88.0));
        assert!(r.overlaps_screen(430.0, 932.0));

        let direct = parse_cgrect(&json!("{{-10, 0}, {50, 40}}")).unwrap();
        assert!(direct.overlaps_screen(430.0, 932.0));

        let off_right = parse_cgrect(&json!("{{430, 100}, {80, 40}}")).unwrap();
        assert!(!off_right.overlaps_screen(430.0, 932.0));

        let zero = parse_cgrect(&json!("{{10, 10}, {0, 40}}")).unwrap();
        assert!(!zero.overlaps_screen(430.0, 932.0));
    }

    #[test]
    fn axp_builders_roundtrip() {
        let hit = decode_nskeyed(&build_axp_hit_test(215.0, 466.0).unwrap()).unwrap();
        assert_eq!(hit.get("requestType").and_then(|v| v.as_i64()), Some(6));

        let app = decode_nskeyed(&build_axp_app(1234).unwrap()).unwrap();
        assert_eq!(app.get("requestType").and_then(|v| v.as_i64()), Some(1));
        assert_eq!(
            app.get("parameters")
                .and_then(|p| p.get("pid"))
                .and_then(|v| v.as_i64()),
            Some(1234)
        );

        let snap =
            decode_nskeyed(&build_axp_snapshot(1234, 42, true, false, None, None, SnapshotKind::Page).unwrap())
                .unwrap();
        assert_eq!(snap.get("requestType").and_then(|v| v.as_i64()), Some(2));
        assert_eq!(snap.get("attributeType").and_then(|v| v.as_i64()), Some(52));
    }

    #[test]
    fn focus_check_is_shallow_and_does_not_treat_missing_values_as_empty() {
        let snap = decode_nskeyed(&build_axp_snapshot(1234, 42, true, false, None, None, SnapshotKind::Focus).unwrap()).unwrap();
        let params = &snap["parameters"]["parameter"];
        assert_eq!(params["maxDepth"], 1);
        assert_eq!(params["maxChildren"], 8);
        assert!(params["attributes"].as_array().unwrap().contains(&json!(3002)));
        let field = |id: u64, value: Value, class: &str| FocusedText::parse(&json!({
            "UIAccessibilitySnapshotKeyAttributes": {"3002": {
                "UIAccessibilitySnapshotKeyElement": {"pid": 1234, "objectID": id},
                "UIAccessibilitySnapshotKeyAttributes": {"5003": class, "2006": value},
            }}
        }), 1234);
        let text = |id, value| field(id, value, "UISearchBarTextField");
        let original = text(42, json!("AppleIntelligence")).unwrap();
        assert!(original.missing_spaces("Apple Intelligence"));
        assert!(!text(42, json!("Apple Intelligence")).unwrap().missing_spaces("Apple Intelligence"));
        assert!(field(42, json!(""), "UISecureTextField").is_none());
        assert!(text(42, Value::Null).is_none());
        assert!(FocusedText::parse(&json!({}), 1234).is_none());
        for after in [None, text(43, json!("")), text(42, json!(" ")), text(42, json!("AppleIntelligenc"))] {
            assert_eq!(original.verify_clear(after).unwrap_err().code(), -7);
        }
        original.verify_clear(text(42, json!({"NS.string": ""}))).unwrap();
    }

    #[test]
    fn collapsed_address_is_prioritized_only_when_visible() {
        let cls = "SFUnifiedTabBarItemTitleContainerView";
        let node = |visible| json!({"UIAccessibilitySnapshotKeyAttributes": {"5003":cls,"2025":visible}});
        assert_eq!(classify_ax_role(cls, "", 0), ("searchfield", true));
        assert!(safari_address_node(&node(false)).is_none());
        let page = json!({"UIAccessibilitySnapshotKeyChildren":[node(false), node(true)]});
        assert_eq!(safari_address_node(&page), Some(&node(true)));
    }

    #[test]
    fn observations_and_shutdown_end_a_control_burst() {
        assert!(SessionCmd::ClearText(std_mpsc::channel().0).reuses_control());
        assert!(!SessionCmd::Screenshot(std_mpsc::channel().0).reuses_control());
        assert!(!SessionCmd::Close(std_mpsc::channel().0).reuses_control());
        assert!(!SessionCmd::ReleaseControl {reply: std_mpsc::channel().0}.reuses_control());
    }

    #[test]
    fn format_text_line_and_hid_mapping() {
        let el = RemoteAxElement {
            index: 0,
            role: "button".into(),
            label: "7".into(),
            value: String::new(),
            hint: String::new(),
            caption: "7".into(),
            identifier: "Seven".into(),
            actions: vec!["Activate".into()],
            class_name: String::new(),
            frame: AxRect {
                x: 21.36,
                y: 526.384,
                w: 88.0,
                h: 88.0,
            },
            visible: true,
            visible_known: true,
            depth: 4,
            interactive: true,
        };
        let line = el.format_text_line(430.0, 932.0);
        assert_eq!(line, "[0] button \"7\" id=\"Seven\" @(152,612)");

        let hidden_val = RemoteAxElement {
            index: 3,
            role: "text".into(),
            label: "结果".into(),
            value: "12".into(),
            hint: String::new(),
            caption: "结果: 12".into(),
            identifier: String::new(),
            actions: vec![],
            class_name: String::new(),
            frame: AxRect {
                x: 0.0,
                y: 100.0,
                w: 430.0,
                h: 80.0,
            },
            visible: false,
            visible_known: true,
            depth: 2,
            interactive: false,
        };
        assert_eq!(
            hidden_val.format_text_line(430.0, 932.0),
            "[3] text \"结果\" val=\"12\" hidden @(500,150)"
        );
    }

    #[test]
    fn classify_idevice_errors_semantically() {
        let dev_err: IdeviceError =
            CoreDeviceError::DeviceError("FBSOpenApplicationServiceErrorDomain".into()).into();
        assert!(is_idevice_semantic_error(&dev_err));
        assert!(!is_idevice_broken_stream_error(&dev_err));
        assert_eq!(classify_idevice_err("launch_err", &dev_err).code(), -6);

        let svc_missing = IdeviceError::ServiceNotFound;
        assert!(is_idevice_semantic_error(&svc_missing));
        assert_eq!(classify_idevice_err("app_svc_connect", &svc_missing).code(), -6);
        assert_eq!(
            format_ddi_missing_error(&["appservice", "screencapture"]),
            "ddi_not_mounted(missing=appservice,screencapture)"
        );

        let eof_err = IdeviceError::UnexpectedResponse("HTTP/2 connection closed by peer".into());
        assert!(!is_idevice_semantic_error(&eof_err));
        assert!(is_idevice_broken_stream_error(&eof_err));
        assert_eq!(classify_idevice_err("launch_err", &eof_err).code(), -3);

        let reset_err: IdeviceError = idevice::xpc::errors::XpcError::HttpStreamReset.into();
        assert!(!is_idevice_semantic_error(&reset_err));
        assert!(is_idevice_broken_stream_error(&reset_err));
        assert_eq!(classify_idevice_err("launch_err", &reset_err).code(), -3);

        let io_err: IdeviceError = std::io::Error::new(
            std::io::ErrorKind::BrokenPipe,
            "broken pipe",
        )
        .into();
        assert!(!is_idevice_semantic_error(&io_err));
        assert!(is_idevice_broken_stream_error(&io_err));
        assert_eq!(classify_idevice_err("launch_err", &io_err).code(), -3);

        assert_eq!(classify_ax_err("ax_target_missing".into()).code(), -5);
        assert_eq!(
            classify_ax_err("ax_element_offscreen(index=1)".into()).code(),
            -5
        );
        assert_eq!(classify_ax_err("remote_ax_read_timeout".into()).code(), -3);
        assert_eq!(SessionErr::Refusal("no_indigo_hid".into()).code(), -7);
    }

    #[test]
    fn extract_foreground_app_info_root_and_fallback() {
        let root_snap = json!({
            "UIAccessibilitySnapshotKeyAttributes": {
                "3003": "com.apple.calculator",
                "2001": "计算器"
            }
        });
        assert_eq!(
            extract_foreground_app_info(&root_snap),
            ("com.apple.calculator".into(), "计算器".into())
        );

        let descendant_snap = json!({
            "UIAccessibilitySnapshotKeyAttributes": {
                "2001": "Safari"
            },
            "UIAccessibilitySnapshotKeyChildren": [
                {
                    "UIAccessibilitySnapshotKeyAttributes": {
                        "3003": ["Activate"]
                    }
                },
                {
                    "UIAccessibilitySnapshotKeyAttributes": {
                        "3003": "com.apple.mobilesafari",
                        "2001": "地址栏"
                    }
                }
            ]
        });
        assert_eq!(
            extract_foreground_app_info(&descendant_snap),
            ("com.apple.mobilesafari".into(), "Safari".into())
        );

        let empty_snap = json!({
            "UIAccessibilitySnapshotKeyAttributes": {}
        });
        assert_eq!(
            extract_foreground_app_info(&empty_snap),
            (String::new(), String::new())
        );
    }

    #[test]
    fn handshake_stream_apps_feature_detection() {
        let mut services = std::collections::HashMap::new();
        services.insert(
            "com.apple.coredevice.appservice".to_string(),
            idevice::rsd::RsdService {
                entitlement: "com.apple.coredevice".into(),
                port: 50000,
                uses_remote_xpc: true,
                features: Some(vec![
                    "com.apple.coredevice.feature.launchapplication".into(),
                    "com.apple.coredevice.feature.streamapplist".into(),
                ]),
                service_version: Some(1),
            },
        );
        let hs = RsdHandshake {
            services,
            protocol_version: 7,
            properties: std::collections::HashMap::new(),
            uuid: "test-uuid".into(),
        };
        assert!(handshake_supports_stream_apps(&hs));

        let mut legacy_services = std::collections::HashMap::new();
        legacy_services.insert(
            "com.apple.coredevice.appservice".to_string(),
            idevice::rsd::RsdService {
                entitlement: "com.apple.coredevice".into(),
                port: 50000,
                uses_remote_xpc: true,
                features: Some(vec!["com.apple.coredevice.feature.listapps".into()]),
                service_version: Some(1),
            },
        );
        let legacy_hs = RsdHandshake {
            services: legacy_services,
            protocol_version: 7,
            properties: std::collections::HashMap::new(),
            uuid: "test-uuid".into(),
        };
        assert!(!handshake_supports_stream_apps(&legacy_hs));
    }

    #[test]
    fn ffi_error_is_isolated_from_other_callers() {
        set_last_error("pending_action");
        std::thread::spawn(|| {
            assert!(last_error().is_empty());
            set_last_error("other_action");
            assert_eq!(last_error(), "other_action");
            clear_last_error();
        }).join().unwrap();
        assert_eq!(last_error(), "pending_action");
        clear_last_error();
    }

    #[test]
    fn finish_unit_reply_sets_last_error_on_all_errors() {
        let (tx, rx) = std_mpsc::channel();
        tx.send(Err(SessionErr::Semantic("launch_err(not found)".into())))
            .unwrap();
        let rc = finish_unit_reply("launch", rx, Duration::from_secs(1));
        assert_eq!(rc, -6);
        let err_msg = last_error();
        assert_eq!(err_msg, "launch_err(not found)");

        let (_tx2, rx2) = std_mpsc::channel::<Result<(), SessionErr>>();
        let rc2 = finish_unit_reply("launch", rx2, Duration::from_millis(5));
        assert_eq!(rc2, -4);
        let err_msg2 = last_error();
        assert_eq!(err_msg2, "launch_recv_timeout");

        let (tx3, rx3) = std_mpsc::channel();
        tx3.send(Ok(())).unwrap();
        let rc3 = finish_unit_reply("launch", rx3, Duration::from_secs(1));
        assert_eq!(rc3, 1);
        let err_msg3 = last_error();
        assert!(err_msg3.is_empty());
    }

    #[test]
    fn summarize_coredevice_error_trims_secure_coding_bytes() {
        let huge = format!(
            "Dictionary({{\"code\": Integer(10002), \"domain\": String(\"com.apple.dt.CoreDeviceError\"), \"userInfo\": Dictionary({{\"NSLocalizedDescription\": String(\"The application could not be launched.\"), \"NSLocalizedFailureReason\": String(\"Bundle ID com.invalid.foo not found.\"), \"userInfoWithNSSecureCoding\": Data([{}])}})}})",
            "1, ".repeat(1500)
        );
        let summary = summarize_coredevice_error(&huge);
        assert!(summary.contains("domain=com.apple.dt.CoreDeviceError"));
        assert!(summary.contains("code=10002"));
        assert!(summary.contains("Bundle ID com.invalid.foo not found."));
        assert!(!summary.contains("userInfoWithNSSecureCoding"));
        assert!(summary.len() < 340);
    }

    #[test]
    fn match_executable_to_app_resolves_safari_and_cached_paths() {
        assert_eq!(
            normalize_ios_app_path("/private/var/containers/Bundle/Application/ABC/Demo.app/Demo"),
            "/var/containers/Bundle/Application/ABC/Demo.app"
        );
        assert_eq!(
            normalize_ios_app_path("file:///Applications/MobileSafari.app/MobileSafari"),
            "/Applications/MobileSafari.app"
        );

        let entries = vec![(
            "/var/containers/Bundle/Application/ABC/Demo.app".to_string(),
            "com.example.demo".to_string(),
            "Demo".to_string(),
        )];
        assert_eq!(
            match_executable_to_app(
                "/private/var/containers/Bundle/Application/ABC/Demo.app/Demo",
                &entries
            ),
            Some(("com.example.demo".into(), "Demo".into()))
        );
        assert_eq!(
            match_executable_to_app("/Applications/MobileSafari.app/MobileSafari", &entries),
            Some(("com.apple.mobilesafari".into(), "Safari".into()))
        );
        assert_eq!(
            match_executable_to_app(
                "/System/Library/CoreServices/SpringBoard.app/SpringBoard",
                &[]
            ),
            Some(("com.apple.springboard".into(), "SpringBoard".into()))
        );
    }

    #[test]
    fn extract_platform_pid_candidates_from_raw_tokens_and_bplist() {
        // Layout: [uid_hi(8B)][uid_lo(8B)][pid(4B)] with different UIDs, same pid=4321
        let mut t1 = Vec::new();
        t1.extend_from_slice(&1001u64.to_le_bytes());
        t1.extend_from_slice(&2002u64.to_le_bytes());
        t1.extend_from_slice(&4321i32.to_le_bytes());

        let mut t2 = Vec::new();
        t2.extend_from_slice(&3003u64.to_le_bytes());
        t2.extend_from_slice(&4004u64.to_le_bytes());
        t2.extend_from_slice(&4321i32.to_le_bytes());

        let (cands, hex) = extract_platform_pid_candidates(&[&t1, &t2]);
        assert_eq!(cands.first().copied(), Some(4321));
        assert!(!hex.is_empty());

        // Layout: bplist containing `pid`
        let mut d = plist::Dictionary::new();
        d.insert("pid".into(), plist::Value::Integer(8765.into()));
        let mut bplist_buf = Vec::new();
        plist::to_writer_binary(&mut bplist_buf, &plist::Value::Dictionary(d)).unwrap();
        let (b_cands, _) = extract_platform_pid_candidates(&[&bplist_buf]);
        assert_eq!(b_cands, vec![8765]);
    }

    #[test]
    fn ax_remoteserver_port_lookup_and_reset_classification() {
        let mut shim_services = std::collections::HashMap::new();
        shim_services.insert(
            AX_AUDIT_REMOTESERVER_SHIM_SERVICE.to_string(),
            idevice::rsd::RsdService {
                entitlement: "com.apple.accessibility".into(),
                port: 51111,
                uses_remote_xpc: false,
                features: None,
                service_version: None,
            },
        );
        let shim_hs = RsdHandshake {
            services: shim_services,
            protocol_version: 7,
            properties: std::collections::HashMap::new(),
            uuid: "shim".into(),
        };
        assert_eq!(find_ax_remoteserver_port(&shim_hs), Some(51111));

        let mut direct_services = std::collections::HashMap::new();
        direct_services.insert(
            AX_AUDIT_REMOTESERVER_SERVICE.to_string(),
            idevice::rsd::RsdService {
                entitlement: "com.apple.accessibility".into(),
                port: 52222,
                uses_remote_xpc: false,
                features: None,
                service_version: None,
            },
        );
        let direct_hs = RsdHandshake {
            services: direct_services,
            protocol_version: 7,
            properties: std::collections::HashMap::new(),
            uuid: "direct".into(),
        };
        assert_eq!(find_ax_remoteserver_port(&direct_hs), Some(52222));

        let empty_hs = RsdHandshake {
            services: std::collections::HashMap::new(),
            protocol_version: 7,
            properties: std::collections::HashMap::new(),
            uuid: "empty".into(),
        };
        assert_eq!(find_ax_remoteserver_port(&empty_hs), None);

        assert_eq!(classify_ax_visuals_reset_result(Ok(())), Ok(()));
        assert_eq!(
            classify_ax_visuals_reset_result(Err("ax_service_not_found".into())),
            Ok(())
        );
        let err = classify_ax_visuals_reset_result(Err("ax_connect_timeout".into())).unwrap_err();
        assert_eq!(err.code(), -6);
    }

    #[test]
    fn release_control_resets_video_state_preserving_callback_and_validates_ffi() {
        extern "C" fn dummy_cb(_: *const u8, _: usize) {}

        let vs = SharedVideoState::new();
        *vs.callback.lock().unwrap() = Some(dummy_cb);
        vs.rtp_packets.store(42, Ordering::Relaxed);
        vs.annexb_bytes.store(8192, Ordering::Relaxed);
        vs.has_param_sets.store(1, Ordering::Relaxed);

        vs.reset_stream_state();

        assert_eq!(vs.rtp_packets.load(Ordering::Relaxed), 0);
        assert_eq!(vs.annexb_bytes.load(Ordering::Relaxed), 0);
        assert_eq!(vs.has_param_sets.load(Ordering::Relaxed), 0);
        assert!(vs.callback.lock().unwrap().is_some());

        let rc_null = unsafe { iua_cd_session_release_control(std::ptr::null_mut()) };
        assert_eq!(rc_null, -1);
        assert_eq!(
            last_error(),
            "release_control_invalid_args"
        );

        let (tx, rx) = mpsc::unbounded_channel();
        drop(rx);
        let mut handle = CoreDeviceSessionHandle {
            tx,
            thread: None,
            services_count: 10,
            tunnel_port: 50000,
            video_state: Arc::new(SharedVideoState::new()),
        };
        let rc_closed = unsafe { iua_cd_session_release_control(&mut handle) };
        assert_eq!(rc_closed, -2);
        assert_eq!(
            last_error(),
            "release_control_worker_closed"
        );
    }

    #[test]
    fn resolve_app_identity_prefers_host_app_over_webcontent_appex_and_springboard() {
        let mut cache = std::collections::HashMap::new();
        let procs = vec![
            (
                3360,
                "/System/Library/ExtensionKit/Extensions/WebContentExtension.appex/com.apple.WebKit.WebContent",
            ),
            (50, "/System/Library/CoreServices/SpringBoard.app/SpringBoard"),
            (3317, "/Applications/MobileSafari.app/MobileSafari"),
        ];
        // Center hit WebContent (3360), top hit SpringBoard (50), bottom toolbar hit Safari (3317)
        let resolved = resolve_app_identity_from_procs(&[3360, 50, 3317], &procs, &[], &mut cache);
        assert_eq!(
            resolved,
            Some((3317, "com.apple.mobilesafari".into(), "Safari".into()))
        );
        // Home Screen only -> falls back to SpringBoard
        let sb_only = resolve_app_identity_from_procs(&[50], &procs, &[], &mut cache);
        assert_eq!(
            sb_only,
            Some((50, "com.apple.springboard".into(), "SpringBoard".into()))
        );

        let mut extracted = vec![3360];
        let snap = json!({
            "pid": 3360,
            "UIAccessibilitySnapshotKeyChildren": [
                {"pid": 3317, "label": "Address"}
            ]
        });
        collect_pids_from_json(&snap, &mut extracted);
        assert_eq!(extracted, vec![3360, 3317]);
    }

    #[test]
    fn session_close_shuts_down_runtime_with_lingering_task_without_hanging() {
        let (tx, mut rx) = mpsc::unbounded_channel::<SessionCmd>();
        let thread = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            let close_done = rt.block_on(async move {
                // Spawn a task that never completes on its own (simulates wedged background I/O)
                tokio::spawn(async {
                    std::future::pending::<()>().await;
                });
                match rx.recv().await {
                    Some(SessionCmd::Close(done)) => Some(done),
                    _ => None,
                }
            });
            rt.shutdown_timeout(Duration::from_millis(500));
            if let Some(done) = close_done {
                let _ = done.send(());
            }
        });

        let handle = Box::into_raw(Box::new(CoreDeviceSessionHandle {
            tx,
            thread: Some(thread),
            services_count: 10,
            tunnel_port: 50000,
            video_state: Arc::new(SharedVideoState::new()),
        }));
        let t0 = std::time::Instant::now();
        unsafe { iua_cd_session_close(handle) };
        assert!(t0.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn failed_remote_ax_never_leaks_previous_app_pids_into_springboard_fallback() {
        let mut cache = std::collections::HashMap::new();
        cache.insert(3368, ("com.apple.calculator".into(), "计算器".into()));
        let procs = vec![
            (37, "/System/Library/CoreServices/SpringBoard.app/SpringBoard"),
            (3368, "/Applications/Calculator.app/Calculator"),
        ];
        // When RemoteAx failed/timed out after home(), stale [3368] must NOT merge into [37]
        let cands_on_err = select_fallback_pid_candidates(&[37], &[3368], true);
        assert_eq!(cands_on_err, vec![37]);
        let resolved = resolve_app_identity_from_procs(&cands_on_err, &procs, &[], &mut cache);
        assert_eq!(
            resolved,
            Some((37, "com.apple.springboard".into(), "SpringBoard".into()))
        );

        // When RemoteAx succeeded (no error, e.g. show_visuals=true fresh probe), merge is allowed
        let cands_fresh = select_fallback_pid_candidates(&[37], &[3368], false);
        assert_eq!(cands_fresh, vec![37, 3368]);
    }

    #[test]
    fn parse_ax_query_handles_role_prefix_brackets_coords_and_quotes() {
        assert_eq!(
            parse_ax_query(r#"searchfield "搜索""#),
            ParsedAxQuery {
                role: Some("searchfield".into()),
                text: "搜索".into(),
                index_only: None,
            }
        );
        assert_eq!(
            parse_ax_query(r#"[4] button "返回" @(51,82)"#),
            ParsedAxQuery {
                role: Some("button".into()),
                text: "返回".into(),
                index_only: None,
            }
        );
        assert_eq!(
            parse_ax_query(r#"statictext "微信" hidden"#),
            ParsedAxQuery {
                role: Some("statictext".into()),
                text: "微信".into(),
                index_only: None,
            }
        );
        assert_eq!(
            parse_ax_query(r#""搜索""#),
            ParsedAxQuery {
                role: None,
                text: "搜索".into(),
                index_only: None,
            }
        );
        assert_eq!(
            parse_ax_query("「搜索」"),
            ParsedAxQuery {
                role: None,
                text: "搜索".into(),
                index_only: None,
            }
        );
        assert_eq!(
            parse_ax_query("[4]"),
            ParsedAxQuery {
                role: None,
                text: String::new(),
                index_only: Some(4),
            }
        );
        assert_eq!(
            parse_ax_query(r#"[0] button "7" id="Seven" @(152,612)"#),
            ParsedAxQuery {
                role: Some("button".into()),
                text: "7".into(),
                index_only: None,
            }
        );
    }

    #[test]
    fn resolve_ax_elements_disambiguates_role_and_falls_back_gracefully() {
        let mk_remote = |index: usize, role: &str, label: &str, visible: bool| RemoteAxElement {
            index,
            role: role.into(),
            label: label.into(),
            value: String::new(),
            hint: String::new(),
            caption: label.into(),
            identifier: String::new(),
            actions: vec!["Activate".into()],
            class_name: String::new(),
            frame: AxRect {
                x: 20.0,
                y: 80.0 + (index as f64) * 50.0,
                w: 200.0,
                h: 44.0,
            },
            visible,
            visible_known: true,
            depth: 2,
            interactive: role != "text",
        };
        let remote_cached = vec![
            mk_remote(0, "button", "搜索", true),
            mk_remote(1, "searchfield", "搜索", true),
            mk_remote(2, "button", "返回", true),
            mk_remote(3, "text", "微信", false),
        ];

        // Role-disambiguated: `searchfield "搜索"` must pick index 1 over `button "搜索"` at index 0!
        let sf = resolve_remote_ax_elements(
            &remote_cached,
            430.0,
            932.0,
            None,
            Some(r#"searchfield "搜索""#),
        )
        .unwrap();
        assert_eq!(sf.index, 1);
        assert_eq!(sf.role, "searchfield");

        // Annotated full line with stale bracket index & coords resolves to `button "返回"` at index 2
        let back = resolve_remote_ax_elements(
            &remote_cached,
            430.0,
            932.0,
            None,
            Some(r#"[4] button "返回" @(51,82)"#),
        )
        .unwrap();
        assert_eq!(back.index, 2);

        // Quoted plain text resolves cleanly
        let quoted =
            resolve_remote_ax_elements(&remote_cached, 430.0, 932.0, None, Some(r#""返回""#))
                .unwrap();
        assert_eq!(quoted.index, 2);

        // Role-agnostic fallback: `textfield "搜索"` still matches `searchfield`/`button` rather than false-missing
        let fallback = resolve_remote_ax_elements(
            &remote_cached,
            430.0,
            932.0,
            None,
            Some(r#"textfield "搜索""#),
        )
        .unwrap();
        assert_eq!(fallback.label, "搜索");

        // `statictext "微信" hidden` matches `text "微信"`
        let wx = resolve_remote_ax_elements(
            &remote_cached,
            430.0,
            932.0,
            None,
            Some(r#"statictext "微信" hidden"#),
        )
        .unwrap();
        assert_eq!(wx.index, 3);

        // Bracket-only `[2]` resolves by index
        let by_idx =
            resolve_remote_ax_elements(&remote_cached, 430.0, 932.0, None, Some("[2]")).unwrap();
        assert_eq!(by_idx.index, 2);

        // PersistentAxClient::resolve_cached parity check
        let persistent_cached = vec![
            AxCachedElement {
                index: 0,
                role: "button".into(),
                label: "搜索".into(),
                caption: "搜索, 按钮".into(),
                identifier: String::new(),
                actions: vec!["Activate".into()],
                activate_attr_name: "AXAction-2010".into(),
                platform_bytes: vec![],
            },
            AxCachedElement {
                index: 1,
                role: "searchfield".into(),
                label: "搜索".into(),
                caption: "搜索, 搜索栏".into(),
                identifier: String::new(),
                actions: vec!["Activate".into()],
                activate_attr_name: "AXAction-2010".into(),
                platform_bytes: vec![],
            },
        ];
        let p_sf = resolve_persistent_ax_elements(
            &persistent_cached,
            None,
            Some(r#"searchfield "搜索""#),
        )
        .unwrap();
        assert_eq!(p_sf.index, 1);
        assert_eq!(p_sf.role, "searchfield");
    }

    #[test]
    fn decode_ax_tree_flags_preserves_binary_compatibility_and_legacy_bit() {
        assert_eq!(decode_ax_tree_flags(0), (false, false));
        assert_eq!(decode_ax_tree_flags(1), (true, false));
        assert_eq!(decode_ax_tree_flags(2), (false, true));
        assert_eq!(decode_ax_tree_flags(3), (true, true));
    }

    #[test]
    fn should_probe_toolbar_pids_skips_known_real_apps_and_probes_unknown_or_appex() {
        let mut cache: std::collections::HashMap<i64, (String, String)> =
            std::collections::HashMap::new();
        cache.insert(101, ("com.tencent.xin".into(), "WeChat".into()));
        cache.insert(102, ("com.apple.calculator".into(), "计算器".into()));
        cache.insert(103, ("com.apple.mobilecal".into(), "日历".into()));
        cache.insert(104, ("com.apple.Preferences".into(), "设置".into()));
        cache.insert(105, ("com.apple.mobilesafari".into(), "Safari".into()));
        cache.insert(106, ("com.apple.springboard".into(), "SpringBoard".into()));
        cache.insert(
            201,
            ("com.apple.Safari.WebContentExtension.appex".into(), "".into()),
        );
        cache.insert(202, ("com.apple.WebKit.WebContent".into(), "".into()));
        cache.insert(203, ("".into(), "".into()));

        for known_pid in [101, 102, 103, 104, 105, 106] {
            assert!(
                !should_probe_toolbar_pids(known_pid, &cache),
                "known real app pid {known_pid} should skip extra toolbar probes"
            );
        }
        // Uncached PID (e.g. first hit on Safari WebContentExtension.appex) must probe toolbar
        assert!(should_probe_toolbar_pids(999, &cache));
        // Cached .appex / WebContent / empty bundle IDs must still probe toolbar
        assert!(should_probe_toolbar_pids(201, &cache));
        assert!(should_probe_toolbar_pids(202, &cache));
        assert!(should_probe_toolbar_pids(203, &cache));
    }

    #[test]
    fn find_allow_paste_button_matches_allow_and_rejects_deny_or_non_interactive() {
        let mk = |index: usize, role: &str, label: &str, interactive: bool, visible: bool| {
            RemoteAxElement {
                index,
                role: role.into(),
                label: label.into(),
                value: String::new(),
                hint: String::new(),
                caption: label.into(),
                identifier: String::new(),
                actions: vec!["Activate".into()],
                class_name: String::new(),
                frame: AxRect {
                    x: 120.0,
                    y: 440.0,
                    w: 180.0,
                    h: 44.0,
                },
                visible,
                visible_known: true,
                depth: 2,
                interactive,
            }
        };

        // Must never confuse "不允许粘贴" or non-interactive title with "允许粘贴"
        let zh_alert = vec![
            mk(0, "text", "允许粘贴", false, true),
            mk(1, "button", "不允许粘贴", true, true),
            mk(2, "button", "允许粘贴", true, true),
        ];
        let found_zh = find_allow_paste_button(&zh_alert, 430.0, 932.0).unwrap();
        assert_eq!(found_zh.index, 2);
        assert_eq!(found_zh.label, "允许粘贴");

        // Must never confuse "Don't Allow Paste" with "Allow Paste"
        let en_alert = vec![
            mk(0, "button", "Don't Allow Paste", true, true),
            mk(1, "button", "Allow Paste", true, true),
        ];
        let found_en = find_allow_paste_button(&en_alert, 430.0, 932.0).unwrap();
        assert_eq!(found_en.index, 1);

        // Only deny button or hidden allow button -> must return None
        let deny_only = vec![
            mk(0, "button", "不允许粘贴", true, true),
            mk(1, "button", "允许粘贴", true, false),
        ];
        assert!(find_allow_paste_button(&deny_only, 430.0, 932.0).is_none());
    }

    #[test]
    fn devicesapp_unavailable_snapshot_and_ffi_safety() {
        let snap = build_devicesapp_unavailable_snapshot(345, "remote_ax_read_timeout");
        assert_eq!(snap["source"], "native_ios_devicesapp");
        assert_eq!(snap["count"], 0);
        assert_eq!(snap["elapsed_ms"], 345);
        assert_eq!(snap["visuals_on"], false);
        assert_eq!(snap["text_tree"], "");
        assert_eq!(snap["elements"], json!([]));
        assert_eq!(snap["devicesapp_error"], "remote_ax_read_timeout");

        // Null handle safety for new C-ABI symbol
        let rc = unsafe { iua_cd_session_clear_text(std::ptr::null_mut()) };
        assert_eq!(rc, -1);

        // Verify iua_cd_session_ax_tree decodes ax_flags bit 0 & bit 1 into SessionCmd::AxTree
        let (tx, mut rx) = mpsc::unbounded_channel::<SessionCmd>();
        let handle = Box::into_raw(Box::new(CoreDeviceSessionHandle {
            tx,
            thread: None,
            services_count: 1,
            tunnel_port: 50000,
            video_state: Arc::new(SharedVideoState::new()),
        }));
        let worker = std::thread::spawn(move || {
            let mut seen = Vec::new();
            while let Some(cmd) = rx.blocking_recv() {
                match cmd {
                    SessionCmd::AxTree {
                        show_visuals,
                        allow_legacy_fallback,
                        reply,
                        ..
                    } => {
                        seen.push((show_visuals, allow_legacy_fallback));
                        let _ = reply.send(Ok("{}".to_string()));
                    }
                    SessionCmd::ClearText(reply) => {
                        let _ = reply.send(Ok(()));
                    }
                    SessionCmd::Close(done) => {
                        let _ = done.send(());
                        break;
                    }
                    _ => {}
                }
            }
            seen
        });
        for flags in [0i32, 1, 2, 3] {
            let mut ptr: *mut u8 = std::ptr::null_mut();
            let mut len: usize = 0;
            let rc = unsafe { iua_cd_session_ax_tree(handle, 60, flags, &mut ptr, &mut len) };
            assert_eq!(rc, 1);
            unsafe { iua_cd_free_bytes(ptr, len) };
        }
        assert_eq!(unsafe { iua_cd_session_clear_text(handle) }, 1);
        unsafe { iua_cd_session_close(handle) };
        let seen = worker.join().unwrap();
        assert_eq!(
            seen,
            vec![(false, false), (true, false), (false, true), (true, true)]
        );
    }

    #[test]
    fn hit_test_pids_tolerates_timeouts_skips_known_app_toolbars_and_ignores_toolbar_errors() {
        fn build_mock_hit_reply(pid: Option<i64>) -> Vec<u8> {
            let mut a = KeyedArchiver::new();
            let mut rd_entries = Vec::new();
            if let Some(p) = pid {
                let k = a.add(plist::Value::String("pid".into()));
                let v = a.add(plist::Value::Integer(p.into()));
                rd_entries.push((k, v));
            }
            let rd = a.add_dict(rd_entries);
            let mut resp = plist::Dictionary::new();
            resp.insert("associatedRequestType".into(), plist::Value::Integer(6.into()));
            resp.insert("resultData".into(), plist::Value::Uid(rd));
            let root = a.add(plist::Value::Dictionary(resp));
            a.finish(root).unwrap()
        }

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();

        rt.block_on(async {
            // Case 1: Known real app PID in cache -> skips toolbar probes completely (only 1 DTX msg).
            let (client_io, mut server_io) = tokio::io::duplex(64 * 1024);
            let server = tokio::spawn(async move {
                let mut count = 0usize;
                if Message::from_reader(&mut server_io).await.is_ok() {
                    count += 1;
                    let mut mid = 0u32;
                    let payload = build_mock_hit_reply(Some(4242));
                    let _ = send_dtx_invoke(
                        &mut server_io,
                        &mut mid,
                        "processDataFromRemoteDevice:",
                        Some(vec![AuxValue::archived_value(plist::Value::Data(payload))]),
                        false,
                    )
                    .await;
                }
                // Wait briefly to confirm no extra toolbar requests arrive
                let extra = tokio::time::timeout(
                    Duration::from_millis(60),
                    Message::from_reader(&mut server_io),
                )
                .await;
                if matches!(extra, Ok(Ok(_))) {
                    count += 1;
                }
                count
            });
            let mut rax = RemoteAxClient {
                stream: Box::new(client_io),
                msg_id: 0,
                cached: Vec::new(),
                root_w: 430.0,
                root_h: 932.0,
                last_hit_pid: 0,
                last_pid_candidates: Vec::new(),
            };
            let mut cache = std::collections::HashMap::new();
            cache.insert(4242, ("com.tencent.xin".into(), "WeChat".into()));
            let (pid, cands) = rax
                .hit_test_pids_with_timeouts(
                    &cache,
                    Duration::from_millis(80),
                    Duration::from_millis(60),
                )
                .await
                .unwrap();
            assert_eq!(pid, 4242);
            assert_eq!(cands, vec![4242]);
            drop(rax);
            assert_eq!(server.await.unwrap(), 1);

            // Case 2: Center primary probe times out -> next primary succeeds with uncached WebContent PID ->
            // toolbar probe 1 times out (ignored!), toolbar probe 2 returns host Safari PID (3317) -> succeeds!
            let (client_io2, mut server_io2) = tokio::io::duplex(64 * 1024);
            let server2 = tokio::spawn(async move {
                let mut mid = 0u32;
                // Req 1: center (0.50, 0.50) -> no reply (timeout)
                let _ = Message::from_reader(&mut server_io2).await;
                // Req 2: (0.50, 0.92) -> returns WebContent PID 3360
                let _ = Message::from_reader(&mut server_io2).await;
                let p1 = build_mock_hit_reply(Some(3360));
                let _ = send_dtx_invoke(
                    &mut server_io2,
                    &mut mid,
                    "processDataFromRemoteDevice:",
                    Some(vec![AuxValue::archived_value(plist::Value::Data(p1))]),
                    false,
                )
                .await;
                // Req 3: toolbar (0.50, 0.08) -> no reply (timeout, must NOT abort!)
                let _ = Message::from_reader(&mut server_io2).await;
                tokio::time::sleep(Duration::from_millis(120)).await;
            });
            let mut rax2 = RemoteAxClient {
                stream: Box::new(client_io2),
                msg_id: 0,
                cached: Vec::new(),
                root_w: 430.0,
                root_h: 932.0,
                last_hit_pid: 0,
                last_pid_candidates: Vec::new(),
            };
            let empty_cache = std::collections::HashMap::new();
            let (pid2, cands2) = rax2
                .hit_test_pids_with_timeouts(
                    &empty_cache,
                    Duration::from_millis(50),
                    Duration::from_millis(40),
                )
                .await
                .unwrap();
            assert_eq!(pid2, 3360);
            assert_eq!(cands2, vec![3360]);
            drop(rax2);
            let _ = server2.await;

            // Case 3: Uncached center hit (3360) -> toolbar bottom returns Safari (3317), toolbar top times out -> keeps both [3360, 3317]
            let (client_io3, mut server_io3) = tokio::io::duplex(64 * 1024);
            let server3 = tokio::spawn(async move {
                let mut mid = 0u32;
                // Req 1: center -> 3360
                let _ = Message::from_reader(&mut server_io3).await;
                let p1 = build_mock_hit_reply(Some(3360));
                let _ = send_dtx_invoke(
                    &mut server_io3,
                    &mut mid,
                    "processDataFromRemoteDevice:",
                    Some(vec![AuxValue::archived_value(plist::Value::Data(p1))]),
                    false,
                )
                .await;
                // Req 2: toolbar bottom (0.50, 0.92) -> 3317 (Safari)
                let _ = Message::from_reader(&mut server_io3).await;
                let p2 = build_mock_hit_reply(Some(3317));
                let _ = send_dtx_invoke(
                    &mut server_io3,
                    &mut mid,
                    "processDataFromRemoteDevice:",
                    Some(vec![AuxValue::archived_value(plist::Value::Data(p2))]),
                    false,
                )
                .await;
                // Req 3: toolbar top (0.50, 0.08) -> silent timeout (ignored!)
                let _ = Message::from_reader(&mut server_io3).await;
                tokio::time::sleep(Duration::from_millis(120)).await;
            });
            let mut rax3 = RemoteAxClient {
                stream: Box::new(client_io3),
                msg_id: 0,
                cached: Vec::new(),
                root_w: 430.0,
                root_h: 932.0,
                last_hit_pid: 0,
                last_pid_candidates: Vec::new(),
            };
            let (pid3, cands3) = rax3
                .hit_test_pids_with_timeouts(
                    &empty_cache,
                    Duration::from_millis(60),
                    Duration::from_millis(40),
                )
                .await
                .unwrap();
            assert_eq!(pid3, 3360);
            assert_eq!(cands3, vec![3360, 3317]);
            drop(rax3);
            let _ = server3.await;

            // Case 4: Sparse top-left screen (AXStressVerifyView): center returns None,
            // probe #2 (w*0.20, h*0.10) returns IUA PID 5555!
            let (client_io4, mut server_io4) = tokio::io::duplex(64 * 1024);
            let server4 = tokio::spawn(async move {
                let mut mid = 0u32;
                // Req 1: center (0.50, 0.50) -> empty (no pid)
                let _ = Message::from_reader(&mut server_io4).await;
                let p_none = build_mock_hit_reply(None);
                let _ = send_dtx_invoke(
                    &mut server_io4,
                    &mut mid,
                    "processDataFromRemoteDevice:",
                    Some(vec![AuxValue::archived_value(plist::Value::Data(p_none))]),
                    false,
                )
                .await;
                // Req 2: top-left header (0.20, 0.10) -> IUA PID 5555
                let _ = Message::from_reader(&mut server_io4).await;
                let p_iua = build_mock_hit_reply(Some(5555));
                let _ = send_dtx_invoke(
                    &mut server_io4,
                    &mut mid,
                    "processDataFromRemoteDevice:",
                    Some(vec![AuxValue::archived_value(plist::Value::Data(p_iua))]),
                    false,
                )
                .await;
            });
            let mut rax4 = RemoteAxClient {
                stream: Box::new(client_io4),
                msg_id: 0,
                cached: Vec::new(),
                root_w: 430.0,
                root_h: 932.0,
                last_hit_pid: 0,
                last_pid_candidates: Vec::new(),
            };
            let mut iua_cache = std::collections::HashMap::new();
            iua_cache.insert(5555, ("site.izumedonabe.IUA.dev".into(), "IUA".into()));
            let (pid4, cands4) = rax4
                .hit_test_pids_with_timeouts(
                    &iua_cache,
                    Duration::from_millis(60),
                    Duration::from_millis(40),
                )
                .await
                .unwrap();
            assert_eq!(pid4, 5555);
            assert_eq!(cands4, vec![5555]);
            drop(rax4);
            let _ = server4.await;

            // Case 5: Blank screen where ALL 13 hit-test points return Ok(None) ->
            // falls back to DevicesApp requestType=4 (frontmostApplication) and resolves PID 7777!
            let frontmost_decoded = decode_nskeyed(&build_axp_frontmost().unwrap()).unwrap();
            assert_eq!(
                frontmost_decoded.get("requestType").and_then(|v| v.as_i64()),
                Some(4)
            );
            let (client_io5, mut server_io5) = tokio::io::duplex(64 * 1024);
            let server5 = tokio::spawn(async move {
                let mut mid = 0u32;
                // 13 empty hit-test replies (associatedRequestType = 6)
                for _ in 0..13 {
                    let _ = Message::from_reader(&mut server_io5).await;
                    let p_none = build_mock_hit_reply(None);
                    let _ = send_dtx_invoke(
                        &mut server_io5,
                        &mut mid,
                        "processDataFromRemoteDevice:",
                        Some(vec![AuxValue::archived_value(plist::Value::Data(p_none))]),
                        false,
                    )
                    .await;
                }
                // Req 14: frontmostApplication (associatedRequestType = 4) -> PID 7777
                let _ = Message::from_reader(&mut server_io5).await;
                let mut a = KeyedArchiver::new();
                let k = a.add(plist::Value::String("pid".into()));
                let v = a.add(plist::Value::Integer(7777.into()));
                let rd = a.add_dict(vec![(k, v)]);
                let mut resp = plist::Dictionary::new();
                resp.insert("associatedRequestType".into(), plist::Value::Integer(4.into()));
                resp.insert("resultData".into(), plist::Value::Uid(rd));
                let root = a.add(plist::Value::Dictionary(resp));
                let payload = a.finish(root).unwrap();
                let _ = send_dtx_invoke(
                    &mut server_io5,
                    &mut mid,
                    "processDataFromRemoteDevice:",
                    Some(vec![AuxValue::archived_value(plist::Value::Data(payload))]),
                    false,
                )
                .await;
            });
            let mut rax5 = RemoteAxClient {
                stream: Box::new(client_io5),
                msg_id: 0,
                cached: Vec::new(),
                root_w: 430.0,
                root_h: 932.0,
                last_hit_pid: 0,
                last_pid_candidates: Vec::new(),
            };
            let mut blank_cache = std::collections::HashMap::new();
            blank_cache.insert(7777, ("site.izumedonabe.IUA.dev".into(), "IUA".into()));
            let (pid5, cands5) = rax5
                .hit_test_pids_with_timeouts(
                    &blank_cache,
                    Duration::from_millis(80),
                    Duration::from_millis(40),
                )
                .await
                .unwrap();
            assert_eq!(pid5, 7777);
            assert_eq!(cands5, vec![7777]);
            drop(rax5);
            let _ = server5.await;
        });
    }

    #[test]
    fn direct_loopback_ip_validation() {
        assert!(validate_direct_loopback_ip("10.7.0.1").is_ok());
        assert!(validate_direct_loopback_ip("10.7.0.2").is_ok());
        assert!(validate_direct_loopback_ip("192.168.1.5").is_ok());
        assert!(validate_direct_loopback_ip("172.16.0.1").is_ok());
        assert!(validate_direct_loopback_ip("127.0.0.1").is_ok());
        assert!(validate_direct_loopback_ip("fd00::1").is_ok());
        assert!(validate_direct_loopback_ip("fe80::1").is_ok());

        assert!(validate_direct_loopback_ip("8.8.8.8").is_err());
        assert!(validate_direct_loopback_ip("1.1.1.1").is_err());
        assert!(validate_direct_loopback_ip("0.0.0.0").is_err());
        assert!(validate_direct_loopback_ip("255.255.255.255").is_err());
        assert!(validate_direct_loopback_ip("2001:4860:4860::8888").is_err());
        assert!(validate_direct_loopback_ip("example.com").is_err());
        assert!(validate_direct_loopback_ip("").is_err());
    }
}
