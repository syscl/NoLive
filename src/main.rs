//! NoLive — Hide macOS 27.3+ Protection Override Live Activities and fallback
//! menu bar indicator natively in Rust + Objective-C++, with zero Xcode required.

#[cfg(not(target_os = "macos"))]
fn main() {
    eprintln!("nolive is macOS 27.3+ only.");
    std::process::exit(1);
}

#[cfg(target_os = "macos")]
mod bridge;
#[cfg(target_os = "macos")]
mod launchagent;

#[cfg(target_os = "macos")]
fn main() {
    std::process::exit(cli::run());
}

#[cfg(target_os = "macos")]
mod cli {
    use std::path::PathBuf;

    use crate::bridge::{self, DEFAULT_EXCLUDED_BUNDLE_ID, DaemonConfig};
    use crate::launchagent;

    const VERSION: &str = env!("CARGO_PKG_VERSION");

    #[derive(Debug, PartialEq, Eq)]
    enum Command {
        Status {
            json: bool,
        },
        Hide {
            clients: Vec<String>,
        },
        Show {
            clients: Vec<String>,
        },
        Daemon {
            hide_menubar: bool,
            auto_hide_live_activity: bool,
            clock_passthrough: bool,
            now_playing_proxy: bool,
            focus_proxy: bool,
            verbose: bool,
            excluded_bundles: Vec<String>,
            allowed_bundles: Vec<String>,
        },
        Grant,
        GrantFocus {
            direct_ui: bool,
        },
        Install {
            daemon_args: Vec<String>,
        },
        Uninstall,
        VerifyHidden {
            client_id: String,
        },
        Help,
        Version,
    }

    fn print_usage() {
        println!(
            "\
NoLive {VERSION} — Hide macOS 27.3+ Live Activities and fallback menu bar icon

USAGE:
    nolive <COMMAND> [OPTIONS]

COMMANDS:
    status [--json]           Show macOS API status, LaunchAgent state, and detected apps
    hide [CLIENT_ID ...]      Hide Live Activity for all detected apps (or specified IDs)
    show [CLIENT_ID ...]      Restore Live Activity for all detected apps (or specified IDs)
    daemon [OPTIONS]          Run invisible background agent (auto-hide + menu bar hider)
    grant                     Prompt & open System Settings for clock-click passthrough
    grant-focus               Grant folder-only access to ~/Library/DoNotDisturb/DB for --focus
    install [DAEMON_OPTS]     Install and start LaunchAgent (~/Library/LaunchAgents/io.nolive.agent.plist)
    uninstall                 Stop and remove LaunchAgent

DAEMON OPTIONS:
    --focus                   Show active Focus Mode / Do Not Disturb icon (auto-hides when off)
    --now-playing             Show a Now Playing icon with built-in scrubbable progress popover
    --live-only               Only auto-hide Live Activities (do not hide menu bar icon)
    --menubar-only            Only hide fallback menu bar icon (do not auto-hide new Live Activities)
    --exclude <BUNDLE_ID>     Hide an additional menu bar bundle ID (repeatable)
    --allow <BUNDLE_ID>       Force-keep a background helper's menu bar icon (repeatable)
    --no-clock-passthrough    Do not replay clock clicks to Notification Center
    --verbose                 Print daemon events to stderr

EXAMPLES:
    nolive status
    nolive hide
    nolive show com.example.app
    nolive install --focus --now-playing
    nolive daemon --focus --verbose
"
        );
    }

    struct ParsedDaemonFlags {
        hide_menubar: bool,
        auto_hide_live_activity: bool,
        clock_passthrough: bool,
        now_playing_proxy: bool,
        focus_proxy: bool,
        verbose: bool,
        excluded_bundles: Vec<String>,
        allowed_bundles: Vec<String>,
    }

    fn parse_daemon_flags(args: &[String]) -> Result<ParsedDaemonFlags, String> {
        let mut hide_menubar = true;
        let mut auto_hide_live_activity = true;
        let mut clock_passthrough = true;
        let mut now_playing_proxy = false;
        let mut focus_proxy = false;
        let mut verbose = false;
        let mut excluded_bundles = vec![DEFAULT_EXCLUDED_BUNDLE_ID.to_owned()];
        let mut allowed_bundles = Vec::new();

        let mut i = 0;
        while i < args.len() {
            match args[i].as_str() {
                "--focus" => {
                    focus_proxy = true;
                }
                "--now-playing" => {
                    now_playing_proxy = true;
                }
                "--live-only" => {
                    hide_menubar = false;
                    auto_hide_live_activity = true;
                }
                "--menubar-only" => {
                    hide_menubar = true;
                    auto_hide_live_activity = false;
                }
                "--no-clock-passthrough" => {
                    clock_passthrough = false;
                }
                "--verbose" | "-v" => {
                    verbose = true;
                }
                "--exclude" => {
                    i += 1;
                    let val = args
                        .get(i)
                        .ok_or_else(|| "--exclude requires a bundle identifier".to_owned())?;
                    if !excluded_bundles.iter().any(|b| b == val) {
                        excluded_bundles.push(val.clone());
                    }
                }
                "--allow" => {
                    i += 1;
                    let val = args
                        .get(i)
                        .ok_or_else(|| "--allow requires a bundle identifier".to_owned())?;
                    if !allowed_bundles.iter().any(|b| b == val) {
                        allowed_bundles.push(val.clone());
                    }
                }
                other => {
                    return Err(format!("unknown daemon option: {other}"));
                }
            }
            i += 1;
        }

        Ok(ParsedDaemonFlags {
            hide_menubar,
            auto_hide_live_activity,
            clock_passthrough,
            now_playing_proxy,
            focus_proxy,
            verbose,
            excluded_bundles,
            allowed_bundles,
        })
    }

    fn parse_args(args: &[String]) -> Result<Command, String> {
        let Some(first) = args.first().map(String::as_str) else {
            return Ok(Command::Help);
        };
        let rest = &args[1..];

        match first {
            "-h" | "--help" | "help" => Ok(Command::Help),
            "-V" | "--version" | "version" => Ok(Command::Version),
            "status" => {
                let mut json = false;
                for arg in rest {
                    match arg.as_str() {
                        "--json" => json = true,
                        other => return Err(format!("unknown status option: {other}")),
                    }
                }
                Ok(Command::Status { json })
            }
            "hide" => Ok(Command::Hide {
                clients: rest.to_vec(),
            }),
            "show" => Ok(Command::Show {
                clients: rest.to_vec(),
            }),
            "daemon" => {
                let f = parse_daemon_flags(rest)?;
                Ok(Command::Daemon {
                    hide_menubar: f.hide_menubar,
                    auto_hide_live_activity: f.auto_hide_live_activity,
                    clock_passthrough: f.clock_passthrough,
                    now_playing_proxy: f.now_playing_proxy,
                    focus_proxy: f.focus_proxy,
                    verbose: f.verbose,
                    excluded_bundles: f.excluded_bundles,
                    allowed_bundles: f.allowed_bundles,
                })
            }
            "grant" => {
                if !rest.is_empty() {
                    return Err(format!("unexpected arguments for grant: {}", rest.join(" ")));
                }
                Ok(Command::Grant)
            }
            "grant-focus" => {
                if !rest.is_empty() {
                    return Err(format!(
                        "unexpected arguments for grant-focus: {}",
                        rest.join(" ")
                    ));
                }
                Ok(Command::GrantFocus { direct_ui: false })
            }
            "--_grant-focus-ui" => Ok(Command::GrantFocus { direct_ui: true }),
            "install" => {
                // Validate forwarded daemon options up front.
                let _ = parse_daemon_flags(rest)?;
                Ok(Command::Install {
                    daemon_args: rest.to_vec(),
                })
            }
            "uninstall" => {
                if !rest.is_empty() {
                    return Err(format!(
                        "unexpected arguments for uninstall: {}",
                        rest.join(" ")
                    ));
                }
                Ok(Command::Uninstall)
            }
            "--_verify-hidden" => {
                let client_id = rest
                    .first()
                    .ok_or_else(|| "--_verify-hidden requires a client ID".to_owned())?
                    .clone();
                Ok(Command::VerifyHidden { client_id })
            }
            other => Err(format!("unknown command: {other} (run `nolive --help`)")),
        }
    }

    fn json_escape(s: &str) -> String {
        let mut out = String::with_capacity(s.len() + 2);
        out.push('"');
        for ch in s.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                c if (c as u32) < 0x20 => {
                    out.push_str(&format!("\\u{:04x}", c as u32));
                }
                c => out.push(c),
            }
        }
        out.push('"');
        out
    }

    fn cmd_status(json: bool) -> i32 {
        let macos = bridge::macos_version();
        let bundle_id = bridge::bundle_identifier();
        let live_api = bridge::live_activity_api_available();
        let menubar_api = bridge::menubar_api_available();
        let ax_trusted = bridge::is_ax_trusted();
        let focus_readable = bridge::is_focus_db_readable();
        let agent_installed = launchagent::is_installed();
        let agent_loaded = launchagent::is_loaded();
        let clients = bridge::enumerate_clients();

        if json {
            let mut items = Vec::with_capacity(clients.len());
            for c in &clients {
                items.push(format!(
                    r#"{{"id":{},"display_name":{},"hidden":{}}}"#,
                    json_escape(&c.id),
                    json_escape(&c.display_name),
                    c.is_hidden
                ));
            }
            println!(
                r#"{{"version":{},"macos":{},"bundle_id":{},"live_activity_api":{},"menubar_api":{},"ax_trusted":{},"focus_db_readable":{},"launchagent_installed":{},"launchagent_running":{},"clients":[{}]}}"#,
                json_escape(VERSION),
                json_escape(&macos),
                json_escape(&bundle_id),
                live_api,
                menubar_api,
                ax_trusted,
                focus_readable,
                agent_installed,
                agent_loaded,
                items.join(",")
            );
            return 0;
        }

        println!("NoLive {VERSION}");
        println!("  macOS:                {macos}");
        println!(
            "  Bundle ID:            {}",
            if bundle_id.is_empty() {
                "(none)"
            } else {
                &bundle_id
            }
        );
        println!(
            "  Live Activity API:    {}",
            if live_api { "available" } else { "unavailable" }
        );
        println!(
            "  MenuBarClientCore:    {}",
            if menubar_api { "available" } else { "unavailable" }
        );
        println!(
            "  AX Clock Passthrough: {}",
            if ax_trusted {
                "granted"
            } else {
                "not granted (optional; run `nolive grant`)"
            }
        );
        println!(
            "  Focus DB Access:      {}",
            if focus_readable {
                "granted"
            } else {
                "not granted (optional; run `nolive grant-focus`)"
            }
        );
        println!(
            "  LaunchAgent:          {} ({})",
            if agent_installed {
                "installed"
            } else {
                "not installed"
            },
            if agent_loaded { "running" } else { "stopped" }
        );
        println!();

        if clients.is_empty() {
            println!("Detected Protection Override clients: none");
        } else {
            let hidden_count = clients.iter().filter(|c| c.is_hidden).count();
            println!(
                "Detected Protection Override clients ({hidden_count}/{} hidden):",
                clients.len()
            );
            for c in &clients {
                let state = if c.is_hidden { "HIDDEN " } else { "VISIBLE" };
                println!("  [{state}] {:<24} ({})", c.display_name, c.id);
            }
        }
        0
    }

    /// Verify persisted state in a fresh child process so we aren't fooled by
    /// `CFPreferences`'s dirty in-process cache when `cfprefsd` rejects a write
    /// under macOS System Policy (`kTCCServiceSystemPolicyPrivateFolders`).
    fn verify_persisted_hidden(client_id: &str) -> Option<bool> {
        let exe = std::env::current_exe().ok()?;
        let status = std::process::Command::new(exe)
            .args(["--_verify-hidden", client_id])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .ok()?;
        match status.code() {
            Some(0) => Some(true),
            Some(10) => Some(false),
            _ => None,
        }
    }

    fn print_cfprefsd_denied_hint() {
        eprintln!(
            "error: macOS System Policy (cfprefsd) rejected writing com.apple.universalaccess."
        );
        eprintln!(
            "  This usually happens when running inside an IDE/terminal without App Data / Full Disk Access."
        );
        eprintln!(
            "  Fix: run from Terminal.app, or install `/Applications/NoLive.app` via `scripts/install-macos.sh`."
        );
    }

    fn cmd_set_live_activity(clients: &[String], hidden: bool) -> i32 {
        if !bridge::live_activity_api_available() {
            eprintln!("error: libAccessibility private Live Activity API is unavailable on this macOS version.");
            return 1;
        }

        let verb = if hidden { "Hidden" } else { "Shown" };
        let mut had_failure = false;
        let mut mutated: Vec<(String, Option<String>)> = Vec::new();

        if clients.is_empty() {
            let detected = bridge::enumerate_clients();
            if detected.is_empty() {
                println!("No Protection Override clients detected.");
                return 0;
            }
            for client in &detected {
                if client.is_hidden == hidden {
                    continue;
                }
                if bridge::set_live_activity_hidden(&client.id, hidden) {
                    mutated.push((client.id.clone(), Some(client.display_name.clone())));
                } else {
                    had_failure = true;
                    eprintln!(
                        "  error: failed to update {} ({})",
                        client.display_name, client.id
                    );
                }
            }
            if mutated.is_empty() && !had_failure {
                println!(
                    "All {} detected client(s) already {}.",
                    detected.len(),
                    if hidden { "hidden" } else { "visible" }
                );
                return 0;
            }
        } else {
            for id in clients {
                let current = bridge::is_live_activity_hidden(id);
                if current == hidden {
                    println!(
                        "  Unchanged: {id} (already {})",
                        if hidden { "hidden" } else { "visible" }
                    );
                    continue;
                }
                if bridge::set_live_activity_hidden(id, hidden) {
                    mutated.push((id.clone(), None));
                } else {
                    had_failure = true;
                    eprintln!("  error: failed to update {id}");
                }
            }
        }

        if let Some((sample_id, _)) = mutated.first()
            && verify_persisted_hidden(sample_id) == Some(!hidden)
        {
            print_cfprefsd_denied_hint();
            return 1;
        }

        for (id, name) in &mutated {
            match name {
                Some(display_name) => println!("  {verb}: {display_name} ({id})"),
                None => println!("  {verb}: {id}"),
            }
        }

        if had_failure { 1 } else { 0 }
    }

    fn resolve_install_executable() -> Result<PathBuf, String> {
        let app_bin = PathBuf::from("/Applications/NoLive.app/Contents/MacOS/nolive");
        if app_bin.exists() {
            return Ok(app_bin);
        }
        std::env::current_exe()
            .and_then(|p| p.canonicalize().or(Ok(p)))
            .map_err(|e| format!("failed to resolve current executable path: {e}"))
    }

    pub fn run() -> i32 {
        let raw_args: Vec<String> = std::env::args().skip(1).collect();
        let cmd = match parse_args(&raw_args) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("error: {e}");
                return 2;
            }
        };

        match cmd {
            Command::Help => {
                print_usage();
                0
            }
            Command::Version => {
                println!("nolive {VERSION}");
                0
            }
            Command::Status { json } => cmd_status(json),
            Command::Hide { clients } => cmd_set_live_activity(&clients, true),
            Command::Show { clients } => cmd_set_live_activity(&clients, false),
            Command::Daemon {
                hide_menubar,
                auto_hide_live_activity,
                clock_passthrough,
                now_playing_proxy,
                focus_proxy,
                verbose,
                excluded_bundles,
                allowed_bundles,
            } => {
                let cfg = DaemonConfig {
                    hide_menubar,
                    auto_hide_live_activity,
                    clock_passthrough,
                    now_playing_proxy,
                    focus_proxy,
                    verbose,
                    excluded_bundles,
                    allowed_bundles,
                };
                bridge::run_daemon(&cfg)
            }
            Command::Grant => {
                let trusted = bridge::request_ax_access();
                if trusted {
                    println!("Accessibility / System & App Protection Override is already granted.");
                } else {
                    println!("Opened System Settings → Privacy & Security → System & App Protection Override.");
                    println!("Click '+' at the bottom-left and choose /Applications/NoLive.app (then toggle it on)");
                    println!("so 1-click Now Playing and Clock → Notification Center work seamlessly.");
                }
                0
            }
            Command::GrantFocus { direct_ui } => {
                let installed_bundle = ["/Applications/NoLive.app".to_owned()]
                    .into_iter()
                    .chain(
                        std::env::var("HOME")
                            .ok()
                            .map(|h| format!("{h}/Applications/NoLive.app")),
                    )
                    .map(PathBuf::from)
                    .find(|p| p.exists());

                if !direct_ui
                    && let Some(app_bundle) = installed_bundle
                {
                    // Launch via LaunchServices so macOS attributes the NSOpenPanel
                    // folder grant directly to NoLive.app (io.nolive.app)
                    // rather than the calling terminal/IDE.
                    println!("Opening folder picker via {}…", app_bundle.display());
                    println!("Select the 'DB' folder inside ~/Library/DoNotDisturb to grant read-only Focus access.");
                    match std::process::Command::new("/usr/bin/open")
                        .args([
                            "-n",
                            "-W",
                            "-a",
                            &app_bundle.to_string_lossy(),
                            "--args",
                            "--_grant-focus-ui",
                        ])
                        .status()
                    {
                        Ok(st) if st.success() => {
                            println!("Focus folder grant completed. Enable with `nolive install --focus`.");
                            return 0;
                        }
                        Ok(_) => {
                            eprintln!("Focus folder grant was cancelled or did not select ~/Library/DoNotDisturb/DB.");
                            return 1;
                        }
                        Err(e) => {
                            eprintln!("error: failed to launch NoLive.app for Focus grant: {e}");
                            return 1;
                        }
                    }
                }
                if bridge::request_focus_db_access() {
                    println!("Granted read-only access to ~/Library/DoNotDisturb/DB.");
                    0
                } else {
                    eprintln!("Focus folder grant was cancelled or could not read ~/Library/DoNotDisturb/DB/Assertions.json.");
                    1
                }
            }
            Command::Install { daemon_args } => match resolve_install_executable() {
                Ok(exec_path) => match launchagent::install(&exec_path, &daemon_args) {
                    Ok(plist) => {
                        println!("Installed and started LaunchAgent: {}", plist.display());
                        println!("  Executable: {}", exec_path.display());
                        0
                    }
                    Err(e) => {
                        eprintln!("error: {e}");
                        1
                    }
                },
                Err(e) => {
                    eprintln!("error: {e}");
                    1
                }
            },
            Command::Uninstall => match launchagent::uninstall() {
                Ok(Some(plist)) => {
                    println!("Stopped and removed LaunchAgent: {}", plist.display());
                    0
                }
                Ok(None) => {
                    println!("LaunchAgent was not installed.");
                    0
                }
                Err(e) => {
                    eprintln!("error: {e}");
                    1
                }
            },
            Command::VerifyHidden { client_id } => {
                if bridge::is_live_activity_hidden(&client_id) {
                    0
                } else {
                    10
                }
            }
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn s(items: &[&str]) -> Vec<String> {
            items.iter().map(|x| (*x).to_owned()).collect()
        }

        #[test]
        fn parses_basic_commands() {
            assert_eq!(parse_args(&[]).unwrap(), Command::Help);
            assert_eq!(parse_args(&s(&["status"])).unwrap(), Command::Status { json: false });
            assert_eq!(
                parse_args(&s(&["status", "--json"])).unwrap(),
                Command::Status { json: true }
            );
            assert_eq!(
                parse_args(&s(&["hide", "com.foo.bar"])).unwrap(),
                Command::Hide {
                    clients: s(&["com.foo.bar"])
                }
            );
        }

        #[test]
        fn parses_daemon_flags_and_excludes() {
            let cmd = parse_args(&s(&[
                "daemon",
                "--focus",
                "--now-playing",
                "--exclude",
                "com.example.extra",
                "--allow",
                "com.example.helper",
                "--no-clock-passthrough",
                "--verbose",
            ]))
            .unwrap();
            assert_eq!(
                cmd,
                Command::Daemon {
                    hide_menubar: true,
                    auto_hide_live_activity: true,
                    clock_passthrough: false,
                    now_playing_proxy: true,
                    focus_proxy: true,
                    verbose: true,
                    excluded_bundles: s(&[DEFAULT_EXCLUDED_BUNDLE_ID, "com.example.extra"]),
                    allowed_bundles: s(&["com.example.helper"]),
                }
            );
            assert_eq!(
                parse_args(&s(&["grant-focus"])).unwrap(),
                Command::GrantFocus { direct_ui: false }
            );
        }

        #[test]
        fn parses_focus_json_active_and_inactive() {
            use crate::bridge::FocusParseResult;

            let cfg = r#"{
                "header": {"version": 3},
                "data": [{
                    "modeConfigurations": {
                        "com.apple.donotdisturb.mode.default": {
                            "mode": {
                                "modeIdentifier": "com.apple.donotdisturb.mode.default",
                                "name": "Do Not Disturb",
                                "symbolImageName": "moon.fill"
                            }
                        },
                        "com.apple.sleep.sleep-mode": {
                            "mode": {
                                "modeIdentifier": "com.apple.sleep.sleep-mode",
                                "name": "Sleep",
                                "symbolImageName": "bed.double.fill"
                            }
                        }
                    }
                }]
            }"#;

            let active_dnd = r#"{
                "header": {"version": 8},
                "data": [{
                    "storeAssertionRecords": [{
                        "assertionDetails": {
                            "assertionDetailsModeIdentifier": "com.apple.donotdisturb.mode.default"
                        }
                    }]
                }]
            }"#;
            assert_eq!(
                bridge::parse_focus_json_for_test(cfg, active_dnd),
                FocusParseResult::Active {
                    name: "Do Not Disturb".to_owned(),
                    symbol: "moon.fill".to_owned(),
                }
            );

            let wrapped_sleep = r#"{
                "header": {"version": 8},
                "data": [{
                    "storeAssertionRecords": [{
                        "assertion": {
                            "assertionDetails": {
                                "assertionDetailsModeIdentifier": "com.apple.sleep.sleep-mode"
                            }
                        }
                    }]
                }]
            }"#;
            assert_eq!(
                bridge::parse_focus_json_for_test(cfg, wrapped_sleep),
                FocusParseResult::Active {
                    name: "Sleep".to_owned(),
                    symbol: "bed.double.fill".to_owned(),
                }
            );

            // Ended sessions only appear under storeInvalidationRecords and must report Inactive.
            let inactive_only_invalidations = r#"{
                "header": {"version": 8},
                "data": [{
                    "storeInvalidationRecords": [{
                        "assertion": {
                            "assertionDetails": {
                                "assertionDetailsModeIdentifier": "com.apple.donotdisturb.mode.default"
                            }
                        }
                    }]
                }]
            }"#;
            assert_eq!(
                bridge::parse_focus_json_for_test(cfg, inactive_only_invalidations),
                FocusParseResult::Inactive
            );

            assert_eq!(
                bridge::parse_focus_json_for_test("not json", active_dnd),
                FocusParseResult::Unavailable
            );
        }

        #[test]
        fn escapes_json_strings() {
            assert_eq!(json_escape("a\"b\\c\n"), "\"a\\\"b\\\\c\\n\"");
        }
    }
}
