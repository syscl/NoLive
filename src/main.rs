//! NoLive — Hide macOS 27.3+ Protection Override Live Activities and fallback
//! menu bar indicator natively in Rust with a minimal Objective-C shim (zero Xcode).

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
mod allowlist_fsm;
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
mod live_sweep_fsm;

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

    const VERSION: &str = match option_env!("NOLIVE_VERSION") {
        Some(v) if !v.is_empty() => v,
        _ => env!("CARGO_PKG_VERSION"),
    };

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
            verbose: bool,
            excluded_bundles: Vec<String>,
        },
        Grant {
            direct_ui: bool,
        },
        Install {
            daemon_args: Vec<String>,
        },
        Stop,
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
NoLive {VERSION} — Hide macOS 27.3+ Protection Override Live Activities and fallback menu bar icon

USAGE:
    nolive <COMMAND> [OPTIONS]

COMMANDS:
    install [OPTIONS]         Install and start background LaunchAgent
    grant                     Grant App Data access to Control Center prefs (no Full Disk Access)
    status [--json]           Show macOS API, Control Center allowlist, LaunchAgent, and app status
    stop                      Stop the background LaunchAgent daemon
    uninstall                 Stop LaunchAgent and restore Control Center allowlist default
    hide [CLIENT_ID ...]      Hide Live Activity for all detected apps (or specified IDs)
    show [CLIENT_ID ...]      Restore Live Activity for all detected apps (or specified IDs)
    daemon [OPTIONS]          Run background agent in the foreground

DAEMON OPTIONS:
    --exclude <ID|PATH>       Hide an additional menu bar bundle ID or binary path (repeatable)
    --verbose                 Print daemon events to stderr

EXAMPLES:
    nolive install
    nolive grant
    nolive status
    nolive stop
    nolive uninstall
"
        );
    }

    struct ParsedDaemonFlags {
        verbose: bool,
        excluded_bundles: Vec<String>,
    }

    fn parse_daemon_flags(args: &[String]) -> Result<ParsedDaemonFlags, String> {
        let mut verbose = false;
        let mut excluded_bundles = vec![DEFAULT_EXCLUDED_BUNDLE_ID.to_owned()];

        let mut i = 0;
        while i < args.len() {
            match args[i].as_str() {
                "--verbose" | "-v" => {
                    verbose = true;
                }
                "--exclude" => {
                    i += 1;
                    let val = args
                        .get(i)
                        .ok_or_else(|| {
                            "--exclude requires a bundle identifier or executable path".to_owned()
                        })?;
                    if !excluded_bundles.iter().any(|b| b == val) {
                        excluded_bundles.push(val.clone());
                    }
                }
                other => {
                    return Err(format!("unknown daemon option: {other}"));
                }
            }
            i += 1;
        }

        Ok(ParsedDaemonFlags {
            verbose,
            excluded_bundles,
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
                    verbose: f.verbose,
                    excluded_bundles: f.excluded_bundles,
                })
            }
            "grant" => {
                if !rest.is_empty() {
                    return Err(format!("unexpected arguments for grant: {}", rest.join(" ")));
                }
                Ok(Command::Grant { direct_ui: false })
            }
            "--_grant-ui" => Ok(Command::Grant { direct_ui: true }),
            "install" => {
                let _ = parse_daemon_flags(rest)?;
                Ok(Command::Install {
                    daemon_args: rest.to_vec(),
                })
            }
            "stop" => {
                if !rest.is_empty() {
                    return Err(format!("unexpected arguments for stop: {}", rest.join(" ")));
                }
                Ok(Command::Stop)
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
        let ua_writable = bridge::is_universalaccess_writable();
        let cc_access = bridge::is_controlcenter_access_granted();
        let allowlist_applied = if cc_access {
            bridge::is_allowlist_disallowed(DEFAULT_EXCLUDED_BUNDLE_ID).unwrap_or(false)
        } else {
            false
        };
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
                r#"{{"version":{},"macos":{},"bundle_id":{},"live_activity_api":{},"live_activity_writable":{},"controlcenter_access":{},"allowlist_applied":{},"launchagent_installed":{},"launchagent_running":{},"clients":[{}]}}"#,
                json_escape(VERSION),
                json_escape(&macos),
                json_escape(&bundle_id),
                live_api,
                ua_writable,
                cc_access,
                allowlist_applied,
                agent_installed,
                agent_loaded,
                items.join(",")
            );
            return 0;
        }

        println!("NoLive {VERSION}");
        println!("  macOS:           {macos}");
        println!(
            "  Bundle ID:       {}",
            if bundle_id.is_empty() {
                "(none)"
            } else {
                &bundle_id
            }
        );
        println!(
            "  Live Activity:   {}",
            if !live_api {
                "unavailable"
            } else if ua_writable {
                "available (granted)"
            } else {
                "available (not granted — run `nolive grant`)"
            }
        );
        println!(
            "  Control Center:  {}",
            if cc_access {
                if allowlist_applied {
                    "granted (allowlist applied)"
                } else {
                    "granted (not yet applied)"
                }
            } else {
                "not granted (run `nolive grant`)"
            }
        );
        println!(
            "  LaunchAgent:     {} ({})",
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
        let ua_scope = bridge::UniversalAccessScope::enter();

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
                if ua_scope.set_live_activity_hidden(&client.id, hidden) {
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
                if ua_scope.set_live_activity_hidden(id, hidden) {
                    mutated.push((id.clone(), None));
                } else {
                    had_failure = true;
                    eprintln!("  error: failed to update {id}");
                }
            }
        }
        drop(ua_scope);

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

        if !hidden && !mutated.is_empty() && launchagent::is_loaded() {
            println!("Note: LaunchAgent is running and will re-hide Live Activities automatically. Run `nolive stop` first to keep them visible.");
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

    fn find_installed_app_bundle() -> Option<PathBuf> {
        ["/Applications/NoLive.app".to_owned()]
            .into_iter()
            .chain(
                std::env::var("HOME")
                    .ok()
                    .map(|h| format!("{h}/Applications/NoLive.app")),
            )
            .map(PathBuf::from)
            .find(|p| p.exists())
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
                verbose,
                excluded_bundles,
            } => {
                let cfg = DaemonConfig {
                    verbose,
                    excluded_bundles,
                };
                bridge::run_daemon(&cfg)
            }
            Command::Grant { direct_ui } => {
                if !direct_ui
                    && let Some(app_bundle) = find_installed_app_bundle()
                {
                    println!(
                        "Checking & requesting permissions via {}…",
                        app_bundle.display()
                    );
                    println!(
                        "If prompted, approve the single-file/folder dialog(s) (no Full Disk Access required)."
                    );
                    match std::process::Command::new("/usr/bin/open")
                        .args([
                            "-n",
                            "-W",
                            "-a",
                            &app_bundle.to_string_lossy(),
                            "--args",
                            "--_grant-ui",
                        ])
                        .status()
                    {
                        Ok(st) if st.success() => {
                            if launchagent::kickstart_if_loaded() {
                                println!("Done. Applied to running LaunchAgent (run `nolive status` to verify).");
                            } else {
                                println!("Done. Start the background agent with `nolive install`.");
                            }
                            return 0;
                        }
                        Ok(_) => {
                            eprintln!("Required preferences access was not fully granted.");
                            return 1;
                        }
                        Err(e) => {
                            eprintln!("error: failed to launch NoLive.app for grant: {e}");
                            return 1;
                        }
                    }
                }
                if bridge::request_required_access() {
                    println!("Granted required preferences access.");
                    0
                } else {
                    eprintln!("Required preferences access was not fully granted.");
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
            Command::Stop => match launchagent::stop() {
                Ok(true) => {
                    println!("Stopped LaunchAgent (run `nolive install` to start again).");
                    0
                }
                Ok(false) => {
                    println!("LaunchAgent is already stopped.");
                    0
                }
                Err(e) => {
                    eprintln!("error: {e}");
                    1
                }
            },
            Command::Uninstall => {
                // Collect any custom `--exclude` bundle IDs from the LaunchAgent plist
                // before removing it, then stop & wait for the daemon to exit FIRST so
                // its VNODE watcher cannot race and re-apply the allowlist while restoring.
                let mut bundles_to_restore = vec![DEFAULT_EXCLUDED_BUNDLE_ID.to_owned()];
                for extra in launchagent::read_installed_excluded_bundles() {
                    if !bundles_to_restore.iter().any(|b| b == &extra) {
                        bundles_to_restore.push(extra);
                    }
                }

                let removed_plist = match launchagent::uninstall() {
                    Ok(plist) => plist,
                    Err(e) => {
                        eprintln!("error: {e}");
                        return 1;
                    }
                };
                if let Some(ref plist) = removed_plist {
                    println!("Stopped and removed LaunchAgent: {}", plist.display());
                }

                // Restore Control Center menu bar allowlist entries in a single pass.
                let mut restored_allowlist = false;
                if bridge::is_controlcenter_access_granted() {
                    let restored_count = bridge::restore_allowlist_entries(&bundles_to_restore);
                    if restored_count > 0 {
                        restored_allowlist = true;
                        println!(
                            "Restored Control Center menu bar allowlist ({restored_count} bundle(s))."
                        );
                    }
                } else if removed_plist.is_some() {
                    println!(
                        "Note: Control Center access not granted; skipped checking menu bar allowlist."
                    );
                }

                // Restore hidden Protection Override Live Activities.
                let mut restored_live = 0usize;
                if bridge::live_activity_api_available() {
                    let hidden_clients: Vec<_> = bridge::enumerate_clients()
                        .into_iter()
                        .filter(|c| c.is_hidden)
                        .collect();
                    if !hidden_clients.is_empty() {
                        if bridge::is_universalaccess_writable() {
                            let ua_scope = bridge::UniversalAccessScope::enter();
                            for client in &hidden_clients {
                                if ua_scope.set_live_activity_hidden(&client.id, false) {
                                    restored_live += 1;
                                }
                            }
                            if restored_live > 0 {
                                println!("Restored {restored_live} hidden Live Activity client(s).");
                            }
                        } else {
                            println!(
                                "Note: Universal Access write not granted; {} hidden Live Activity client(s) can be re-enabled in System Settings → Privacy & Security → System & App Protection Override.",
                                hidden_clients.len()
                            );
                        }
                    }
                }

                if removed_plist.is_none() && !restored_allowlist && restored_live == 0 {
                    println!("LaunchAgent was not installed.");
                }
                0
            }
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
            assert_eq!(
                parse_args(&s(&["status"])).unwrap(),
                Command::Status { json: false }
            );
            assert_eq!(
                parse_args(&s(&["status", "--json"])).unwrap(),
                Command::Status { json: true }
            );
            assert_eq!(
                parse_args(&s(&["grant"])).unwrap(),
                Command::Grant { direct_ui: false }
            );
            assert_eq!(parse_args(&s(&["stop"])).unwrap(), Command::Stop);
            assert_eq!(parse_args(&s(&["uninstall"])).unwrap(), Command::Uninstall);
            assert_eq!(
                parse_args(&s(&["hide", "com.foo.bar"])).unwrap(),
                Command::Hide {
                    clients: s(&["com.foo.bar"])
                }
            );
        }

        #[test]
        fn parses_daemon_flags_and_excludes() {
            assert_eq!(
                parse_args(&s(&["daemon"])).unwrap(),
                Command::Daemon {
                    verbose: false,
                    excluded_bundles: s(&[DEFAULT_EXCLUDED_BUNDLE_ID]),
                }
            );

            assert_eq!(
                parse_args(&s(&[
                    "daemon",
                    "--exclude",
                    "com.example.extra",
                    "--verbose",
                ]))
                .unwrap(),
                Command::Daemon {
                    verbose: true,
                    excluded_bundles: s(&[DEFAULT_EXCLUDED_BUNDLE_ID, "com.example.extra"]),
                }
            );

            assert!(parse_args(&s(&["daemon", "--live-only"])).is_err());
            assert!(parse_args(&s(&["daemon", "--menubar-only"])).is_err());
            assert!(parse_args(&s(&["daemon", "--unknown"])).is_err());
        }

        #[test]
        fn mutates_tracked_applications_binary_plist() {
            use crate::bridge::TrackedAppsOp;

            // Insert into empty plist.
            let (data1, changed1) = bridge::mutate_tracked_apps_for_test(
                None,
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(changed1);
            assert!(data1.starts_with(b"bplist00"));

            // Idempotent when already disallowed.
            let (data2, changed2) = bridge::mutate_tracked_apps_for_test(
                Some(&data1),
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(!changed2);
            assert_eq!(data1, data2);

            // Add a second app and flip the first to allowed, then back to disallowed.
            let (data3, changed3) = bridge::mutate_tracked_apps_for_test(
                Some(&data1),
                "com.example.other",
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(changed3);

            let (data4, changed4) = bridge::mutate_tracked_apps_for_test(
                Some(&data3),
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Allow,
            )
            .unwrap();
            assert!(changed4);

            let (data5, changed5) = bridge::mutate_tracked_apps_for_test(
                Some(&data4),
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(changed5);

            // Remove the first entry; second entry stays and removing again is a no-op.
            let (data6, changed6) = bridge::mutate_tracked_apps_for_test(
                Some(&data5),
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Remove,
            )
            .unwrap();
            assert!(changed6);

            let (_, changed7) = bridge::mutate_tracked_apps_for_test(
                Some(&data6),
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Remove,
            )
            .unwrap();
            assert!(!changed7);

            // Corrupted plist returns error instead of clobbering.
            assert!(
                bridge::mutate_tracked_apps_for_test(
                    Some(b"not-a-plist"),
                    DEFAULT_EXCLUDED_BUNDLE_ID,
                    TrackedAppsOp::Disallow
                )
                .is_err()
            );

            // RemoveIfDisallowed leaves isAllowed=true entries intact and only removes isAllowed=false.
            let (allowed_only, _) = bridge::mutate_tracked_apps_for_test(
                None,
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Allow,
            )
            .unwrap();
            let (still_allowed, changed_allowed) = bridge::mutate_tracked_apps_for_test(
                Some(&allowed_only),
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::RemoveIfDisallowed,
            )
            .unwrap();
            assert!(!changed_allowed);
            assert_eq!(allowed_only, still_allowed);

            let (disallowed_only, _) = bridge::mutate_tracked_apps_for_test(
                Some(&allowed_only),
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            let (_, removed_disallowed) = bridge::mutate_tracked_apps_for_test(
                Some(&disallowed_only),
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::RemoveIfDisallowed,
            )
            .unwrap();
            assert!(removed_disallowed);
        }

        #[test]
        fn mutates_tracked_applications_adhoc_binary_entries() {
            use crate::bridge::TrackedAppsOp;

            // Start with a bundle entry, then add an ad-hoc binary path (e.g. Game Mode).
            let (base, _) = bridge::mutate_tracked_apps_for_test(
                None,
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Disallow,
            )
            .unwrap();

            let (with_game_mode, changed1) = bridge::mutate_tracked_apps_for_test(
                Some(&base),
                "/usr/libexec/GamePolicyAgent",
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(changed1);
            assert!(
                with_game_mode
                    .windows(b"adhocBinary".len())
                    .any(|w| w == b"adhocBinary")
            );
            assert!(
                with_game_mode
                    .windows(b"file:///usr/libexec/GamePolicyAgent".len())
                    .any(|w| w == b"file:///usr/libexec/GamePolicyAgent")
            );

            // Idempotent when referenced by file:// URL or non-standardized path.
            let (_, changed_url) = bridge::mutate_tracked_apps_for_test(
                Some(&with_game_mode),
                "file:///usr/libexec/GamePolicyAgent",
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(!changed_url);

            let (_, changed_dot) = bridge::mutate_tracked_apps_for_test(
                Some(&with_game_mode),
                "/usr/libexec/./GamePolicyAgent",
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(!changed_dot);

            // Spaces are percent-encoded as file:// URLs and match back cleanly.
            let (with_spaces, changed_spaces) = bridge::mutate_tracked_apps_for_test(
                Some(&with_game_mode),
                "/Applications/My App/helper",
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(changed_spaces);
            assert!(
                with_spaces
                    .windows(b"file:///Applications/My%20App/helper".len())
                    .any(|w| w == b"file:///Applications/My%20App/helper")
            );
            let (_, changed_spaces_again) = bridge::mutate_tracked_apps_for_test(
                Some(&with_spaces),
                "/Applications/My App/helper",
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(!changed_spaces_again);

            // Flip to Allow and back to Disallow, then Remove cleanly while keeping bundle entry.
            let (allowed, changed_allow) = bridge::mutate_tracked_apps_for_test(
                Some(&with_game_mode),
                "/usr/libexec/GamePolicyAgent",
                TrackedAppsOp::Allow,
            )
            .unwrap();
            assert!(changed_allow);

            let (removed, changed_rm) = bridge::mutate_tracked_apps_for_test(
                Some(&allowed),
                "/usr/libexec/GamePolicyAgent",
                TrackedAppsOp::Remove,
            )
            .unwrap();
            assert!(changed_rm);
            assert!(
                !removed
                    .windows(b"GamePolicyAgent".len())
                    .any(|w| w == b"GamePolicyAgent")
            );
            // Bundle sibling entry is still present and disallowed.
            let (_, bundle_unchanged) = bridge::mutate_tracked_apps_for_test(
                Some(&removed),
                DEFAULT_EXCLUDED_BUNDLE_ID,
                TrackedAppsOp::Disallow,
            )
            .unwrap();
            assert!(!bundle_unchanged);
        }

        #[test]
        fn escapes_json_strings() {
            assert_eq!(json_escape("a\"b\\c\n"), "\"a\\\"b\\\\c\\n\"");
        }
    }
}
