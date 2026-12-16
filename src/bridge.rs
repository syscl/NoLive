use std::ffi::{CStr, CString, c_char, c_void};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

pub const DEFAULT_EXCLUDED_BUNDLE_ID: &str = "com.apple.accessibility.AXVisualSupportAgent";

static MR_HELPER_DYLIB: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/libnolive_mr.dylib"));

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DetectedClient {
    pub id: String,
    pub display_name: String,
    pub is_hidden: bool,
}

#[derive(Debug, Clone)]
pub struct DaemonConfig {
    pub hide_menubar: bool,
    pub auto_hide_live_activity: bool,
    pub clock_passthrough: bool,
    pub now_playing_proxy: bool,
    pub focus_proxy: bool,
    pub verbose: bool,
    pub excluded_bundles: Vec<String>,
    pub allowed_bundles: Vec<String>,
}

impl Default for DaemonConfig {
    fn default() -> Self {
        Self {
            hide_menubar: true,
            auto_hide_live_activity: true,
            clock_passthrough: true,
            now_playing_proxy: false,
            focus_proxy: false,
            verbose: false,
            excluded_bundles: vec![DEFAULT_EXCLUDED_BUNDLE_ID.to_owned()],
            allowed_bundles: Vec::new(),
        }
    }
}

#[repr(C)]
struct RawDaemonConfig {
    hide_menubar: bool,
    auto_hide_live_activity: bool,
    clock_passthrough: bool,
    now_playing_proxy: bool,
    focus_proxy: bool,
    verbose: bool,
    mr_helper_dylib_path: *const c_char,
    excluded_bundles: *const *const c_char,
    excluded_bundles_len: usize,
    allowed_bundles: *const *const c_char,
    allowed_bundles_len: usize,
}

type ClientCallback = extern "C" fn(*const c_char, *const c_char, bool, *mut c_void);

unsafe extern "C" {
    fn nolive_live_activity_api_available() -> bool;
    fn nolive_menubar_api_available() -> bool;
    fn nolive_is_ax_trusted() -> bool;
    fn nolive_request_ax_access() -> bool;
    fn nolive_focus_db_readable() -> bool;
    fn nolive_request_focus_db_access() -> bool;
    #[cfg(test)]
    fn nolive_parse_focus_json_for_test(
        config_json: *const c_char,
        config_len: usize,
        assertions_json: *const c_char,
        assertions_len: usize,
        name_buf: *mut c_char,
        name_cap: usize,
        symbol_buf: *mut c_char,
        symbol_cap: usize,
    ) -> i32;
    fn nolive_macos_version(buf: *mut c_char, cap: usize);
    fn nolive_bundle_identifier(buf: *mut c_char, cap: usize);
    fn nolive_live_activity_is_hidden(client_id: *const c_char) -> bool;
    fn nolive_live_activity_set_hidden(client_id: *const c_char, hidden: bool) -> bool;
    fn nolive_enumerate_clients(cb: ClientCallback, ctx: *mut c_void);
    fn nolive_daemon_run(cfg: *const RawDaemonConfig) -> i32;
}

pub fn live_activity_api_available() -> bool {
    unsafe { nolive_live_activity_api_available() }
}

pub fn menubar_api_available() -> bool {
    unsafe { nolive_menubar_api_available() }
}

pub fn is_ax_trusted() -> bool {
    unsafe { nolive_is_ax_trusted() }
}

pub fn request_ax_access() -> bool {
    unsafe { nolive_request_ax_access() }
}

pub fn is_focus_db_readable() -> bool {
    unsafe { nolive_focus_db_readable() }
}

pub fn request_focus_db_access() -> bool {
    unsafe { nolive_request_focus_db_access() }
}

#[cfg(test)]
#[derive(Debug, PartialEq, Eq)]
pub enum FocusParseResult {
    Unavailable,
    Inactive,
    Active { name: String, symbol: String },
}

#[cfg(test)]
pub fn parse_focus_json_for_test(config_json: &str, assertions_json: &str) -> FocusParseResult {
    let mut name_buf = [0u8; 256];
    let mut sym_buf = [0u8; 256];
    let code = unsafe {
        nolive_parse_focus_json_for_test(
            config_json.as_ptr().cast::<c_char>(),
            config_json.len(),
            assertions_json.as_ptr().cast::<c_char>(),
            assertions_json.len(),
            name_buf.as_mut_ptr().cast::<c_char>(),
            name_buf.len(),
            sym_buf.as_mut_ptr().cast::<c_char>(),
            sym_buf.len(),
        )
    };
    match code {
        1 => FocusParseResult::Inactive,
        2 => {
            let name = unsafe {
                CStr::from_ptr(name_buf.as_ptr().cast::<c_char>())
                    .to_string_lossy()
                    .into_owned()
            };
            let symbol = unsafe {
                CStr::from_ptr(sym_buf.as_ptr().cast::<c_char>())
                    .to_string_lossy()
                    .into_owned()
            };
            FocusParseResult::Active { name, symbol }
        }
        _ => FocusParseResult::Unavailable,
    }
}

pub fn macos_version() -> String {
    let mut buf = [0u8; 256];
    unsafe {
        nolive_macos_version(buf.as_mut_ptr().cast::<c_char>(), buf.len());
        CStr::from_ptr(buf.as_ptr().cast::<c_char>())
            .to_string_lossy()
            .into_owned()
    }
}

pub fn bundle_identifier() -> String {
    let mut buf = [0u8; 256];
    unsafe {
        nolive_bundle_identifier(buf.as_mut_ptr().cast::<c_char>(), buf.len());
        CStr::from_ptr(buf.as_ptr().cast::<c_char>())
            .to_string_lossy()
            .into_owned()
    }
}

pub fn is_live_activity_hidden(client_id: &str) -> bool {
    let Ok(c_id) = CString::new(client_id) else {
        return false;
    };
    unsafe { nolive_live_activity_is_hidden(c_id.as_ptr()) }
}

pub fn set_live_activity_hidden(client_id: &str, hidden: bool) -> bool {
    let Ok(c_id) = CString::new(client_id) else {
        return false;
    };
    unsafe { nolive_live_activity_set_hidden(c_id.as_ptr(), hidden) }
}

extern "C" fn collect_client_cb(
    client_id: *const c_char,
    display_name: *const c_char,
    hidden: bool,
    ctx: *mut c_void,
) {
    if client_id.is_null() || display_name.is_null() || ctx.is_null() {
        return;
    }
    unsafe {
        let out = &mut *(ctx.cast::<Vec<DetectedClient>>());
        let id = CStr::from_ptr(client_id).to_string_lossy().into_owned();
        let name = CStr::from_ptr(display_name).to_string_lossy().into_owned();
        out.push(DetectedClient {
            id,
            display_name: name,
            is_hidden: hidden,
        });
    }
}

pub fn enumerate_clients() -> Vec<DetectedClient> {
    let mut out = Vec::new();
    unsafe {
        nolive_enumerate_clients(collect_client_cb, (&raw mut out).cast::<c_void>());
    }
    out
}

fn ensure_mr_helper_dylib() -> Option<PathBuf> {
    let home = std::env::var_os("HOME").map(PathBuf::from)?;
    let dir = home.join("Library/Caches/io.nolive.app");
    fs::create_dir_all(&dir).ok()?;
    let target = dir.join("libnolive_mr.dylib");

    if let Ok(existing) = fs::read(&target)
        && existing == MR_HELPER_DYLIB
    {
        return Some(target);
    }

    let tmp = dir.join(format!("libnolive_mr.{}.tmp", std::process::id()));
    fs::write(&tmp, MR_HELPER_DYLIB).ok()?;
    let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o755));
    fs::rename(&tmp, &target).ok()?;
    Some(target)
}

pub fn run_daemon(cfg: &DaemonConfig) -> i32 {
    let excluded_c: Vec<CString> = cfg
        .excluded_bundles
        .iter()
        .filter_map(|s| CString::new(s.as_str()).ok())
        .collect();
    let excluded_ptrs: Vec<*const c_char> = excluded_c.iter().map(|s| s.as_ptr()).collect();

    let allowed_c: Vec<CString> = cfg
        .allowed_bundles
        .iter()
        .filter_map(|s| CString::new(s.as_str()).ok())
        .collect();
    let allowed_ptrs: Vec<*const c_char> = allowed_c.iter().map(|s| s.as_ptr()).collect();

    let mr_dylib_c = if cfg.now_playing_proxy {
        ensure_mr_helper_dylib().and_then(|p| CString::new(p.to_string_lossy().as_bytes()).ok())
    } else {
        None
    };

    let raw = RawDaemonConfig {
        hide_menubar: cfg.hide_menubar,
        auto_hide_live_activity: cfg.auto_hide_live_activity,
        clock_passthrough: cfg.clock_passthrough,
        now_playing_proxy: cfg.now_playing_proxy,
        focus_proxy: cfg.focus_proxy,
        verbose: cfg.verbose,
        mr_helper_dylib_path: mr_dylib_c
            .as_ref()
            .map_or(std::ptr::null(), |s| s.as_ptr()),
        excluded_bundles: excluded_ptrs.as_ptr(),
        excluded_bundles_len: excluded_ptrs.len(),
        allowed_bundles: allowed_ptrs.as_ptr(),
        allowed_bundles_len: allowed_ptrs.len(),
    };

    unsafe { nolive_daemon_run(&raw) }
}
