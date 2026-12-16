<p align="center">
  <img src="assets/icon.png" alt="NoLive App Icon" width="112">
</p>

# NoLive

**Hide macOS 27.3+ Protection Override Live Activities and the persistent fallback menu bar icon natively in Rust + Objective-C++.**

Self-contained, **rootless**, NO **Full Disk Access**, NO **SIP** changes, no screen-capture overlays!

<p align="center">
  <img src="assets/liveactivities_icons.png" alt="macOS 27.3 native Now Playing pill (left) and Protection Override Live Activity pill (right)" width="420">
  <br>
  <sub>Hides the persistent Protection Override Live Activity pill (right) and its fallback menu bar icon—while keeping native Now Playing (left), Focus / Do Not Disturb, Spotlight, Clock → Notification Center, and all other Live Activities completely untouched.</sub>
</p>

- **Minimal intrusion, native everything:** Updates macOS's built-in Control Center allowlist via `CFPreferences` instead of locking down the menu bar or faking system UI keeping Now Playing, Focus, Spotlight, VPN, Time Machine, Clock → Notification Center, and other Live Activities **100% native** and resilient across macOS updates.
- **No Full Disk Access & no Accessibility:** `nolive grant` uses scoped single-file/folder access (`com.apple.universalaccess.plist` + Control Center preferences) so no Full Disk Access, no Protection Override permission, no `sudo`, no SIP changes, and survives rebuilds cleanly.
- **Tiny & event-driven:** Single ~420 KB Rust + (Objective-)C++ binary (zero Xcode); reacts via Darwin notifications and `VNODE` watchers with zero polling subprocesses.
- **Clean stop & uninstall:** Stop anytime with `nolive stop`, or restore macOS defaults cleanly with `nolive uninstall`.

<p align="center">
  <img src="assets/now_playing.png" alt="Native macOS 27 Now Playing Live Activity popover with Protection Override icon hidden" width="420">
  <br>
  <sub>Native macOS 27 Now Playing Live Activity & popover — stays 100% native with the Protection Override pill and fallback menu bar icon gone.</sub>
</p>

---

## Install

```bash
curl -fsSL https://github.com/syscl/NoLive/releases/latest/download/install.sh | sh
nolive grant
```

1. The installer places `/Applications/NoLive.app`, links the `nolive` CLI, and starts a background LaunchAgent so your menu bar stays clean across reboots.
2. `nolive grant` requests scoped access to `com.apple.universalaccess.plist` (to opt apps out of Live Activities) and Control Center's preferences (to hide the fallback icon)—**no Full Disk Access** required—and immediately applies both.

<details>
<summary>Install with Homebrew</summary>

```bash
brew trust syscl/tap
brew install --cask syscl/tap/nolive
nolive install
nolive grant
```

</details>

<details>
<summary>Build from source</summary>

```bash
git clone https://github.com/syscl/NoLive.git
cd NoLive
bash scripts/install-macos.sh install
nolive grant
```

Requires Rust (`cargo`) and Apple Command Line Tools (`xcode-select --install`)—no Xcode needed.

</details>

---

## Usage

```bash
nolive install                # Install and start the background LaunchAgent
nolive grant                  # Grant App Data access (no Full Disk Access) and apply immediately
nolive status                 # Check API, Control Center allowlist, LaunchAgent, and detected apps
nolive stop                   # Stop the background LaunchAgent without uninstalling
nolive uninstall              # Stop LaunchAgent and restore Control Center allowlist default
nolive hide [CLIENT_ID...]    # Hide Live Activity for all detected apps (or specific IDs)
nolive show [CLIENT_ID...]    # Restore Live Activity for all detected apps (or specific IDs)
```

Remove the app and CLI completely:

```bash
bash scripts/install-macos.sh uninstall
```

<details>
<summary>Optional daemon flags</summary>

Pass extra flags to `nolive install` or `nolive daemon`:

- `--exclude <ID|PATH>` — Hide an additional menu bar icon via Control Center's allowlist by bundle ID (e.g. `com.example.app`) or executable path for ad-hoc binaries (e.g. `--exclude /usr/libexec/GamePolicyAgent` to hide the Game Mode rocket icon) (repeatable)
- `--verbose` — Log daemon events to stderr

</details>

---

## How It Works (macOS 27.3 Internals)

On macOS 27.3, apps granted **System & App Protection Override** (formerly *Accessibility*) trigger a two-part persistent indicator:

### 1. Hiding the Live Activity (`libAccessibility.dylib` + `AXVisualSupportAgent`)

Inspecting `/System/Library/LaunchAgents/com.apple.accessibility.AXVisualSupportAgent.plist` and disassembling `/usr/lib/libAccessibility.dylib` (`_AXAPIUsageSetLiveActivityHiddenForClient` → `_AXAPIUsageUpdateLiveActivityHiddenClients`) showed that Apple's opt-out API reads/writes `APIUsageLiveActivityHiddenClients` in `com.apple.universalaccess` via `CFPreferences` and posts `com.apple.accessibility.api-usage.live-activity-hidden-clients.changed`.

`NoLive` watches `com.apple.coregraphics.eventTapAdded` + `NSWorkspaceDidLaunchApplicationNotification` (with a low-power 10s fallback) to auto-hide newly active Protection Override apps, and verifies persistence in a fresh child process to catch silent `cfprefsd` rejections when run from an unprivileged terminal/IDE.

### 2. Hiding the Permanent Fallback Menu Bar Icon (Control Center `trackedApplications`)

Even after opting out of Live Activities, `AXVisualSupportAgent` leaves a permanent fallback menu bar icon and holds `com.apple.private.menubar.disable-user-hiding` so System Settings hides its toggle.

- `MenuBarAgent` reads per-app menu bar visibility from `trackedApplications` inside `~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist` via `MenuBarClientCore.TrackedApplicationsPreferences`.
- Querying the macOS 27.3 kernel (`sandbox_check_and_query_approval_category`) shows that path is governed by **`kTCCServiceSystemPolicyAppData`**—**not** Full Disk Access (`kTCCServiceSystemPolicyPrivateFolders`).
- Once granted via `nolive grant`, `NoLive` reads and updates `trackedApplications` **in-process via `CFPreferences`** (zero `/usr/bin/defaults` subprocesses), watches the preferences directory via `DISPATCH_SOURCE_TYPE_VNODE`, and performs a live `isAllowed: true → false` transition so `MenuBarAgent` unregisters `AXVisualSupportAgent`'s icon cleanly without restarting the menu bar or touching any other system item.

---

## License

GNU General Public License v3.0 only (`GPL-3.0-only`). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
