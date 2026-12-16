use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

pub const AGENT_LABEL: &str = "io.nolive.agent";

fn home_dir() -> Result<PathBuf, String> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or_else(|| "HOME environment variable is not set".to_owned())
}

pub fn plist_path() -> Result<PathBuf, String> {
    Ok(home_dir()?
        .join("Library/LaunchAgents")
        .join(format!("{AGENT_LABEL}.plist")))
}

pub fn log_path() -> Result<PathBuf, String> {
    Ok(home_dir()?.join("Library/Logs/NoLive.log"))
}

pub fn cache_dir() -> Result<PathBuf, String> {
    Ok(home_dir()?.join("Library/Caches/io.nolive.app"))
}

pub fn is_installed() -> bool {
    plist_path().map(|p| p.exists()).unwrap_or(false)
}

fn current_uid() -> u32 {
    unsafe { libc::getuid() }
}

fn service_target() -> String {
    format!("gui/{}/{AGENT_LABEL}", current_uid())
}

pub fn is_loaded() -> bool {
    let target = service_target();
    Command::new("/bin/launchctl")
        .args(["print", &target])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

pub fn kickstart_if_loaded() -> bool {
    if !is_loaded() {
        return false;
    }
    let target = service_target();
    Command::new("/bin/launchctl")
        .args(["kickstart", "-k", &target])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

pub fn xml_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    out
}

fn xml_unescape(input: &str) -> String {
    input
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}

/// Extracts any `--exclude <BUNDLE_ID>` arguments recorded in a LaunchAgent plist.
pub fn extract_excluded_bundles_from_plist(xml: &str) -> Vec<String> {
    let Some(key_pos) = xml.find("<key>ProgramArguments</key>") else {
        return Vec::new();
    };
    let after_key = &xml[key_pos..];
    let Some(arr_start) = after_key.find("<array>") else {
        return Vec::new();
    };
    let after_arr = &after_key[arr_start + "<array>".len()..];
    let Some(arr_end) = after_arr.find("</array>") else {
        return Vec::new();
    };
    let body = &after_arr[..arr_end];

    let mut args = Vec::new();
    let mut rest = body;
    while let Some(start) = rest.find("<string>") {
        let content = &rest[start + "<string>".len()..];
        let Some(end) = content.find("</string>") else {
            break;
        };
        args.push(xml_unescape(&content[..end]));
        rest = &content[end + "</string>".len()..];
    }

    let mut excluded = Vec::new();
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--exclude"
            && let Some(bundle_id) = args.get(i + 1)
        {
            if !bundle_id.is_empty() && !excluded.iter().any(|b| b == bundle_id) {
                excluded.push(bundle_id.clone());
            }
            i += 2;
            continue;
        }
        i += 1;
    }
    excluded
}

pub fn read_installed_excluded_bundles() -> Vec<String> {
    plist_path()
        .ok()
        .and_then(|p| fs::read_to_string(p).ok())
        .map(|xml| extract_excluded_bundles_from_plist(&xml))
        .unwrap_or_default()
}

fn wait_until_unloaded() {
    for _ in 0..20 {
        if !is_loaded() {
            return;
        }
        thread::sleep(Duration::from_millis(50));
    }
}

pub fn render_plist(exec_path: &Path, daemon_args: &[String], log_file: &Path) -> String {
    let mut program_args = String::new();
    program_args.push_str(&format!(
        "        <string>{}</string>\n",
        xml_escape(&exec_path.to_string_lossy())
    ));
    program_args.push_str("        <string>daemon</string>\n");
    for arg in daemon_args {
        program_args.push_str(&format!("        <string>{}</string>\n", xml_escape(arg)));
    }

    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>{label}</string>
    <key>ProgramArguments</key>
    <array>
{program_args}    </array>
    <key>LimitLoadToSessionType</key>
    <array>
        <string>Aqua</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>StandardErrorPath</key>
    <string>{log}</string>
    <key>StandardOutPath</key>
    <string>{log}</string>
</dict>
</plist>
"#,
        label = AGENT_LABEL,
        program_args = program_args,
        log = xml_escape(&log_file.to_string_lossy()),
    )
}

pub fn install(exec_path: &Path, daemon_args: &[String]) -> Result<PathBuf, String> {
    let plist = plist_path()?;
    let log = log_path()?;

    if let Some(parent) = plist.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create {}: {e}", parent.display()))?;
    }
    if let Some(parent) = log.parent() {
        let _ = fs::create_dir_all(parent);
    }

    let content = render_plist(exec_path, daemon_args, &log);
    let tmp = plist.with_extension("plist.tmp");
    fs::write(&tmp, content).map_err(|e| format!("failed to write {}: {e}", tmp.display()))?;
    fs::rename(&tmp, &plist)
        .map_err(|e| format!("failed to install {}: {e}", plist.display()))?;

    let uid = current_uid();
    let domain = format!("gui/{uid}");
    let service = format!("{domain}/{AGENT_LABEL}");

    // Ensure service is enabled (in case `nolive stop` previously disabled it)
    // and stop any previous instance cleanly before bootstrapping the updated plist.
    let _ = Command::new("/bin/launchctl")
        .args(["enable", &service])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &service])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    let status = Command::new("/bin/launchctl")
        .args(["bootstrap", &domain, &plist.to_string_lossy()])
        .status()
        .map_err(|e| format!("failed to run launchctl bootstrap: {e}"))?;

    if !status.success() {
        return Err(format!(
            "launchctl bootstrap failed with status {status} (plist written to {})",
            plist.display()
        ));
    }

    Ok(plist)
}

/// Stops and disables the LaunchAgent without removing its plist or restoring defaults.
/// Returns `Ok(true)` if the daemon was running, `Ok(false)` if already stopped.
pub fn stop() -> Result<bool, String> {
    let was_running = is_loaded();
    let service = service_target();

    let _ = Command::new("/bin/launchctl")
        .args(["disable", &service])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &service])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    wait_until_unloaded();

    Ok(was_running)
}

pub fn uninstall() -> Result<Option<PathBuf>, String> {
    let plist = plist_path()?;
    let service = service_target();

    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &service])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    wait_until_unloaded();

    if let Ok(cache) = cache_dir()
        && cache.exists()
    {
        let _ = fs::remove_dir_all(&cache);
    }

    if plist.exists() {
        fs::remove_file(&plist)
            .map_err(|e| format!("failed to remove {}: {e}", plist.display()))?;
        Ok(Some(plist))
    } else {
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escapes_xml_special_chars() {
        assert_eq!(
            xml_escape(r#"a&b<c>"d"'e'"#),
            "a&amp;b&lt;c&gt;&quot;d&quot;&apos;e&apos;"
        );
    }

    #[test]
    fn renders_valid_launchagent_plist() {
        let plist = render_plist(
            Path::new("/Applications/NoLive.app/Contents/MacOS/nolive"),
            &["--exclude".to_owned(), "com.example.foo".to_owned()],
            Path::new("/Users/test/Library/Logs/NoLive.log"),
        );
        assert!(plist.contains("<string>io.nolive.agent</string>"));
        assert!(plist.contains("<string>/Applications/NoLive.app/Contents/MacOS/nolive</string>"));
        assert!(plist.contains("<string>daemon</string>"));
        assert!(plist.contains("<string>--exclude</string>"));
        assert!(plist.contains("<string>com.example.foo</string>"));
        assert!(plist.contains("<key>SuccessfulExit</key>"));
    }

    #[test]
    fn extracts_excluded_bundles_from_rendered_plist() {
        let plist = render_plist(
            Path::new("/Applications/NoLive.app/Contents/MacOS/nolive"),
            &[
                "--exclude".to_owned(),
                "com.example.foo".to_owned(),
                "--verbose".to_owned(),
                "--exclude".to_owned(),
                "com.example.bar&baz".to_owned(),
                "--exclude".to_owned(),
                "com.example.foo".to_owned(),
            ],
            Path::new("/Users/test/Library/Logs/NoLive.log"),
        );
        assert_eq!(
            extract_excluded_bundles_from_plist(&plist),
            vec!["com.example.foo", "com.example.bar&baz"]
        );

        let plain = render_plist(
            Path::new("/Applications/NoLive.app/Contents/MacOS/nolive"),
            &[],
            Path::new("/Users/test/Library/Logs/NoLive.log"),
        );
        assert!(extract_excluded_bundles_from_plist(&plain).is_empty());
    }
}
