use std::env;
use std::fs;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::path::PathBuf;
use std::process::Command;
use std::time::{Duration, Instant};

use tauri::image::Image;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::webview::WebviewWindowBuilder;
use tauri::{AppHandle, Manager, WebviewUrl};

const DEFAULT_RELAY_PORT: u16 = 17321;
const RELAY_UNIT: &str = "vidyut-relay.service";
const TRAY_ID: &str = "vidyut-tray";
const HEALTH_POLL_MS: u64 = 4_000;
/// The Relay holds a health read open for 15 s while nothing changes
/// (`stateHoldMs` in src/relay/control-plane.ts). Past this it is stuck.
const HEALTH_READ_TIMEOUT: Duration = Duration::from_secs(20);
const READ_TIMEOUT: Duration = Duration::from_secs(8);
/// The Relay hashes every file before it answers, and several GB take minutes.
const ENQUEUE_TIMEOUT: Duration = Duration::from_secs(600);

// Tray marks, pre-tinted from src-tauri/icons/icon.png with the state colours in
// design/tokens.css. The tray is the only surface left visible all day, so it
// has to say whether the Relay is alive without being clicked.
const ICON_READY: &[u8] = include_bytes!("../icons/tray/ready.png");
const ICON_ATTENTION: &[u8] = include_bytes!("../icons/tray/attention.png");
const ICON_DOWN: &[u8] = include_bytes!("../icons/tray/down.png");
const ICON_STOPPED: &[u8] = include_bytes!("../icons/tray/stopped.png");

/// The disabled first menu row, kept so the health watch can relabel it.
static STATUS_ITEM: OnceLock<MenuItem<tauri::Wry>> = OnceLock::new();
/// Pause or resume clipboard sync, relabelled with the state it would change.
static PAUSE_ITEM: OnceLock<MenuItem<tauri::Wry>> = OnceLock::new();
/// What the last health read said, so the pause item knows which way to flip.
static CLIPBOARD_PAUSED: AtomicBool = AtomicBool::new(false);

const PAUSE_LABEL: &str = "Pause clipboard for 1 hour";
const RESUME_LABEL: &str = "Resume clipboard sync";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Health {
    Ready,
    Paused,
    Attention,
    Down,
    Stopped,
}

impl Health {
    fn icon(self) -> &'static [u8] {
        match self {
            Health::Ready => ICON_READY,
            // Paused is the user's choice, but it still means copies are not
            // moving, so it wears the same mark as the shell's warning dot.
            Health::Paused | Health::Attention => ICON_ATTENTION,
            Health::Down => ICON_DOWN,
            Health::Stopped => ICON_STOPPED,
        }
    }

    fn label(self) -> &'static str {
        match self {
            Health::Ready => "Ready",
            Health::Paused => "Clipboard sync paused",
            Health::Attention => "Sync needs attention",
            Health::Down => "Relay down",
            Health::Stopped => "Relay stopped",
        }
    }
}

// Commands without `(async)` run on the event loop. These three wait on
// systemd, a file dialog or the Relay, which froze the window and the tray.
#[tauri::command(async)]
fn start_relay(app: AppHandle) -> Result<(), String> {
    ensure_relay()?;
    navigate_to_ui(&app);
    Ok(())
}

#[tauri::command(async)]
fn stop_relay() -> Result<(), String> {
    systemctl("stop")?;
    Ok(())
}

/// Quit the desktop shell. ADR 0018 keeps the Relay alive, so this exits only
/// this process and deliberately does not touch the systemd unit.
#[tauri::command]
fn quit_shell(app: AppHandle) {
    app.exit(0);
}

#[tauri::command(async)]
fn pick_and_send_files(app: AppHandle) -> Result<usize, String> {
    send_files_from_dialog(&app)
}

#[tauri::command]
fn open_releases() -> Result<(), String> {
    Command::new("xdg-open")
        .arg("https://github.com/Snehit70/vidyut/releases")
        .spawn()
        .map_err(|error| error.to_string())?;
    Ok(())
}

#[tauri::command]
fn relay_ui() -> String {
    relay_ui_url()
}

pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .invoke_handler(tauri::generate_handler![
            start_relay,
            stop_relay,
            pick_and_send_files,
            open_releases,
            relay_ui,
            quit_shell
        ])
        .setup(|app| {
            setup_window(app.handle())?;
            setup_tray(app.handle())?;
            spawn_health_watch(app.handle());
            let handle = app.handle().clone();
            std::thread::spawn(move || {
                if ensure_relay().is_ok() {
                    navigate_to_ui(&handle);
                }
            });
            Ok(())
        })
        .on_window_event(|window, event| {
            if let tauri::WindowEvent::CloseRequested { api, .. } = event {
                api.prevent_close();
                let _ = window.hide();
            }
        })
        .build(tauri::generate_context!())
        .expect("error while building the Vidyut desktop shell")
        .run(|_app, event| {
            if let tauri::RunEvent::ExitRequested { api, code, .. } = event {
                if code.is_none() {
                    api.prevent_exit();
                }
            }
        });
}

/// The window is built here rather than in tauri.conf.json so it can carry a
/// navigation allow-list.
///
/// The window starts on the bundled page and then navigates to the Relay's
/// loopback control plane. Because that origin is plain HTTP on localhost, any
/// process that answers on the port would be handed the shell's Tauri commands
/// (start_relay shells out to systemctl, pick_and_send_files takes arbitrary
/// paths). Allowing exactly one origin closes that off: the window can reach
/// the configured Relay and nothing else, and a stray link cannot walk it away.
fn setup_window(app: &AppHandle) -> Result<(), Box<dyn std::error::Error>> {
    let relay_origin = format!("http://127.0.0.1:{}", configured_relay_port());
    let allowed = relay_origin.clone();
    WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
        .title("Vidyut")
        .inner_size(900.0, 620.0)
        .min_inner_size(560.0, 440.0)
        .center()
        .visible(true)
        .on_navigation(move |url| {
            let href = url.as_str();
            href.starts_with("tauri://localhost")
                || href == allowed
                || href.starts_with(&format!("{allowed}/"))
        })
        .build()?;
    Ok(())
}

fn setup_tray(app: &AppHandle) -> Result<(), Box<dyn std::error::Error>> {
    let status = MenuItem::with_id(app, "status", "Checking…", false, None::<&str>)?;
    let show = MenuItem::with_id(app, "show", "Show Vidyut", true, None::<&str>)?;
    let send = MenuItem::with_id(app, "send", "Send files", true, None::<&str>)?;
    let pause = MenuItem::with_id(app, "pause", PAUSE_LABEL, false, None::<&str>)?;
    let quit = MenuItem::with_id(app, "quit", "Quit", true, None::<&str>)?;
    let _ = STATUS_ITEM.set(status.clone());
    let _ = PAUSE_ITEM.set(pause.clone());
    let menu = Menu::with_items(app, &[&status, &show, &send, &pause, &quit])?;
    let icon = Image::from_bytes(Health::Attention.icon())
        .map_err(|error| format!("tray icon is unreadable: {error}"))?;

    TrayIconBuilder::with_id(TRAY_ID)
        .icon(icon)
        .tooltip("Vidyut — checking the Relay")
        .menu(&menu)
        // Right click opens the menu; left click is the gesture people expect
        // to bring a window back, so it must not be swallowed by the menu.
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| match event.id.as_ref() {
            "show" => show_window(app),
            "send" => {
                // Waits for the dialog and then the Relay, like "pause" below.
                let app = app.clone();
                std::thread::spawn(move || {
                    let _ = send_files_from_dialog(&app);
                });
            }
            "pause" => {
                // A blocking HTTP round trip; keep it off the event loop.
                let app = app.clone();
                std::thread::spawn(move || {
                    if let Some(current) = toggle_clipboard_pause() {
                        apply_tray_status(&app, current.0, current.1);
                    }
                });
            }
            "quit" => {
                app.exit(0);
            }
            _ => {}
        })
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button,
                button_state,
                ..
            } = event
            {
                if button == MouseButton::Left && button_state == MouseButtonState::Up {
                    show_window(tray.app_handle());
                }
            }
        })
        .build(app)?;
    Ok(())
}

/// Watches the Relay and keeps the tray honest. Hiding the window to the tray
/// is the shell's normal state, so this is where health has to be legible: the
/// window is usually closed.
///
/// Each read names the state it already has, and the Relay answers when that
/// moves, so an idle laptop is not woken every few seconds. A Relay that dies
/// drops the connection, which ends the read at once. A Relay too old to hold
/// the read sends no `stateKey` and is polled.
fn spawn_health_watch(app: &AppHandle) {
    let handle = app.clone();
    std::thread::spawn(move || {
        let mut last: Option<(Health, usize)> = None;
        let mut seen: Option<String> = None;
        loop {
            let asked = Instant::now();
            let mut reading = read_state(seen.as_deref());
            if reading.is_none() && seen.is_some() && asked.elapsed() < HEALTH_READ_TIMEOUT {
                // It hung up on us, so this may only be a restart.
                std::thread::sleep(Duration::from_secs(1));
                reading = read_state(None);
            }
            let (current, key) = match reading {
                Some((health, devices, key)) => ((health, devices), key),
                None => (unreachable_health(), None),
            };
            if last != Some(current) {
                last = Some(current);
                apply_tray_status(&handle, current.0, current.1);
            }
            let held = key.is_some() && (key != seen || asked.elapsed() > Duration::from_secs(1));
            std::thread::sleep(Duration::from_millis(if held { 200 } else { HEALTH_POLL_MS }));
            seen = key;
        }
    });
}

/// Distinguishes "the user stopped it" from "it is not answering": they need
/// different actions, and a stopped unit is not a fault.
fn unreachable_health() -> (Health, usize) {
    if relay_unit_is_active() {
        (Health::Down, 0)
    } else {
        (Health::Stopped, 0)
    }
}

/// One health read, with the key to pass as `seen` next time.
fn read_state(seen: Option<&str>) -> Option<(Health, usize, Option<String>)> {
    let response = http_exchange("GET", &state_path(seen), None, HEALTH_READ_TIMEOUT).ok()?;
    let body = response_body(&response)?;
    let (health, devices) = health_from_state(body)?;
    Some((health, devices, state_key(body)))
}

fn state_path(seen: Option<&str>) -> String {
    match seen {
        Some(key) => format!("/control/v1/state?seen={key}"),
        None => "/control/v1/state".into(),
    }
}

/// None from a Relay that cannot hold a read, or when the key is not one that
/// can go into a request line as it is.
fn state_key(body: &str) -> Option<String> {
    let value = serde_json::from_str::<serde_json::Value>(body).ok()?;
    let key = value.get("stateKey")?.as_str()?;
    let plain = !key.is_empty()
        && key
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b':');
    plain.then(|| key.to_owned())
}

/// Reads a `/control/v1/state` body. None when it is not JSON at all.
fn health_from_state(body: &str) -> Option<(Health, usize)> {
    let value = serde_json::from_str::<serde_json::Value>(body).ok()?;
    let devices = value
        .get("authenticatedDeviceCount")
        .and_then(serde_json::Value::as_u64)
        .unwrap_or(0) as usize;
    let health = match value.get("syncState").and_then(serde_json::Value::as_str) {
        Some("ready") => Health::Ready,
        Some("sync_paused") => Health::Paused,
        // Anything the shell does not recognise is reported as needing
        // attention rather than as fine.
        _ => Health::Attention,
    };
    Some((health, devices))
}

/// Pauses for an hour, or resumes if the last read said paused. An hour
/// rather than indefinitely: the tray is the easiest place to forget a pause.
fn toggle_clipboard_pause() -> Option<(Health, usize)> {
    let (path, body) = if CLIPBOARD_PAUSED.load(Ordering::Relaxed) {
        ("/control/v1/clipboard/resume", "{}")
    } else {
        ("/control/v1/clipboard/pause", r#"{"minutes":60}"#)
    };
    let response = http_exchange("POST", path, Some(body.as_bytes()), READ_TIMEOUT).ok()?;
    health_from_state(response_body(&response)?)
}

fn relay_unit_is_active() -> bool {
    Command::new("systemctl")
        .args(["--user", "is-active", RELAY_UNIT])
        .output()
        .map(|out| String::from_utf8_lossy(&out.stdout).trim() == "active")
        .unwrap_or(false)
}

/// Pull the JSON body out of a raw HTTP/1.1 response.
fn response_body(response: &str) -> Option<&str> {
    let (head, body) = response.split_once("\r\n\r\n")?;
    if !head.starts_with("HTTP/1.1 200") && !head.starts_with("HTTP/1.0 200") {
        return None;
    }
    Some(body.trim())
}

fn apply_tray_status(app: &AppHandle, health: Health, devices: usize) {
    let Some(tray) = app.tray_by_id(TRAY_ID) else {
        return;
    };
    if let Ok(icon) = Image::from_bytes(health.icon()) {
        let _ = tray.set_icon(Some(icon));
    }
    let device_word = if devices == 1 { "device" } else { "devices" };
    let _ = tray.set_tooltip(Some(format!(
        "Vidyut — {} · {devices} {device_word} paired",
        health.label()
    )));
    if let Some(item) = STATUS_ITEM.get() {
        let _ = item.set_text(health.label());
    }
    let paused = health == Health::Paused;
    CLIPBOARD_PAUSED.store(paused, Ordering::Relaxed);
    if let Some(item) = PAUSE_ITEM.get() {
        let _ = item.set_text(if paused { RESUME_LABEL } else { PAUSE_LABEL });
        let _ = item.set_enabled(!matches!(health, Health::Down | Health::Stopped));
    }
}

fn show_window(app: &AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
    }
}

fn navigate_to_ui(app: &AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        if let Ok(url) = relay_ui_url().parse() {
            let _ = window.navigate(url);
        }
    }
}

fn send_files_from_dialog(app: &AppHandle) -> Result<usize, String> {
    use tauri_plugin_dialog::DialogExt;

    let picked = app.dialog().file().blocking_pick_files();
    let Some(files) = picked else {
        return Ok(0);
    };
    let mut paths = Vec::new();
    for file in files {
        match file.into_path() {
            Ok(path) if path.is_file() => paths.push(path.to_string_lossy().into_owned()),
            _ => {}
        }
    }
    if paths.is_empty() {
        return Ok(0);
    }
    ensure_relay()?;
    enqueue_paths(&paths)?;
    Ok(paths.len())
}

fn ensure_relay() -> Result<(), String> {
    if relay_is_up() {
        return Ok(());
    }
    systemctl("start")?;
    for _ in 0..40 {
        if relay_is_up() {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    Err(format!(
        "The Relay did not answer on {}.",
        relay_addr()
    ))
}

fn systemctl(action: &str) -> Result<(), String> {
    let status = Command::new("systemctl")
        .args(["--user", action, RELAY_UNIT])
        .status()
        .map_err(|error| error.to_string())?;
    if status.success() {
        Ok(())
    } else {
        Err(format!(
            "systemctl --user {action} {RELAY_UNIT} failed with {status}"
        ))
    }
}

fn relay_is_up() -> bool {
    http_exchange("GET", "/health", None, READ_TIMEOUT)
        .ok()
        .is_some_and(|body| body.starts_with("HTTP/1.1 200") || body.starts_with("HTTP/1.0 200"))
}

fn enqueue_paths(paths: &[String]) -> Result<(), String> {
    let body = serde_json::json!({ "paths": paths }).to_string();
    let response = http_exchange(
        "POST",
        "/control/v1/transfers/enqueue",
        Some(body.as_bytes()),
        ENQUEUE_TIMEOUT,
    )?;
    if response.contains("HTTP/1.1 202") || response.contains("HTTP/1.0 202") {
        return Ok(());
    }
    if response.contains("HTTP/1.1 200") || response.contains("HTTP/1.0 200") {
        return Ok(());
    }
    Err("The Relay did not accept that batch.".into())
}

fn http_exchange(
    method: &str,
    path: &str,
    body: Option<&[u8]>,
    read_timeout: Duration,
) -> Result<String, String> {
    let addr = resolve_relay_addr()?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(800))
        .map_err(|error| error.to_string())?;
    stream
        .set_read_timeout(Some(read_timeout))
        .map_err(|error| error.to_string())?;
    stream
        .set_write_timeout(Some(Duration::from_secs(8)))
        .map_err(|error| error.to_string())?;

    let length = body.map(|bytes| bytes.len()).unwrap_or(0);
    let host = relay_addr();
    let header = format!(
        "{method} {path} HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nContent-Length: {length}\r\nConnection: close\r\n\r\n"
    );
    stream
        .write_all(header.as_bytes())
        .map_err(|error| error.to_string())?;
    if let Some(bytes) = body {
        stream
            .write_all(bytes)
            .map_err(|error| error.to_string())?;
    }

    let mut buf = Vec::new();
    stream
        .read_to_end(&mut buf)
        .map_err(|error| error.to_string())?;
    String::from_utf8(buf).map_err(|error| error.to_string())
}

fn resolve_relay_addr() -> Result<SocketAddr, String> {
    let host = relay_addr();
    host.to_socket_addrs()
        .map_err(|error| error.to_string())?
        .next()
        .ok_or_else(|| format!("{host} did not resolve"))
}

fn relay_ui_url() -> String {
    format!("http://{}/", relay_addr())
}

fn relay_addr() -> String {
    format!("127.0.0.1:{}", configured_relay_port())
}

fn configured_relay_port() -> u16 {
    fs::read_to_string(relay_config_path())
        .map(|text| parse_relay_port(&text))
        .unwrap_or(DEFAULT_RELAY_PORT)
}

fn relay_config_path() -> PathBuf {
    if let Ok(xdg) = env::var("XDG_CONFIG_HOME") {
        if !xdg.is_empty() {
            return PathBuf::from(xdg).join("vidyut").join("relay.json");
        }
    }
    let home = env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home)
        .join(".config")
        .join("vidyut")
        .join("relay.json")
}

pub(crate) fn parse_relay_port(json: &str) -> u16 {
    let Ok(value) = serde_json::from_str::<serde_json::Value>(json) else {
        return DEFAULT_RELAY_PORT;
    };
    match value.get("port") {
        Some(serde_json::Value::Number(number)) => number
            .as_u64()
            .and_then(|port| u16::try_from(port).ok())
            .filter(|port| *port > 0)
            .unwrap_or(DEFAULT_RELAY_PORT),
        _ => DEFAULT_RELAY_PORT,
    }
}

#[cfg(test)]
mod tests {
    use super::{
        health_from_state, parse_relay_port, response_body, state_key, state_path, Health,
        DEFAULT_RELAY_PORT,
    };

    #[test]
    fn names_the_state_it_has_seen() {
        let key = state_key(r#"{"syncState":"ready","stateKey":"ready:1"}"#);
        assert_eq!(key.as_deref(), Some("ready:1"));
        assert_eq!(
            state_path(key.as_deref()),
            "/control/v1/state?seen=ready:1"
        );
        assert_eq!(state_path(None), "/control/v1/state");
    }

    #[test]
    fn an_older_relay_or_an_odd_key_is_polled() {
        assert_eq!(state_key(r#"{"syncState":"ready"}"#), None);
        assert_eq!(state_key(r#"{"stateKey":""}"#), None);
        assert_eq!(state_key("{\"stateKey\":\"a HTTP/1.1\\r\\nX: y\"}"), None);
    }

    #[test]
    fn reads_a_paused_relay_as_paused() {
        assert_eq!(
            health_from_state(r#"{"syncState":"sync_paused","authenticatedDeviceCount":1}"#),
            Some((Health::Paused, 1))
        );
        assert_eq!(
            health_from_state(r#"{"syncState":"ready"}"#),
            Some((Health::Ready, 0))
        );
        assert_eq!(
            health_from_state(r#"{"syncState":"later_state"}"#),
            Some((Health::Attention, 0))
        );
        assert_eq!(health_from_state("not json"), None);
    }

    #[test]
    fn default_port_when_json_is_junk() {
        assert_eq!(parse_relay_port("nope"), DEFAULT_RELAY_PORT);
    }

    #[test]
    fn reads_configured_port() {
        assert_eq!(
            parse_relay_port(r#"{"pairingSecret":"x","port":18000}"#),
            18000
        );
    }

    #[test]
    fn rejects_out_of_range_port() {
        assert_eq!(
            parse_relay_port(r#"{"port":70000}"#),
            DEFAULT_RELAY_PORT
        );
        assert_eq!(parse_relay_port(r#"{"port":0}"#), DEFAULT_RELAY_PORT);
    }

    #[test]
    fn reads_the_body_of_a_200_response() {
        let raw = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"syncState\":\"ready\"}";
        assert_eq!(response_body(raw), Some("{\"syncState\":\"ready\"}"));
    }

    #[test]
    fn refuses_a_non_200_response() {
        let raw = "HTTP/1.1 404 Not Found\r\n\r\n{\"syncState\":\"ready\"}";
        assert_eq!(response_body(raw), None);
    }

    #[test]
    fn refuses_a_truncated_response() {
        assert_eq!(response_body("HTTP/1.1 200 OK\r\n"), None);
    }
}
