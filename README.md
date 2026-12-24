<p align="center">
  <img src="assets/icon.png" alt="NoLive App Icon" width="112">
</p>

<h1 align="center">NoLive</h1>

<p align="center">
  <strong>Hide macOS Protection Override Live Activities and their persistent menu bar icon natively.</strong>
  <br>
  <sub>macOS 27.3/27.4+ · Rootless · No Full Disk Access · No Accessibility · No SIP changes · Fast · Lightweight · Secure</sub>
</p>

<table>
  <tr>
    <td align="center" width="50%">
      <strong>Before</strong><br>
      <img src="assets/liveactivities_icons.png" alt="macOS 27.3 Now Playing pill next to the persistent Protection Override pill" width="380"><br>
      <sub>Protection Override pill</sub>
    </td>
    <td align="center" width="50%">
      <strong>After</strong><br>
      <img src="assets/now_playing.png" alt="Native macOS 27 Now Playing popover with Protection Override icon hidden" width="380"><br>
      <sub>Indicator hidden, Now Playing intact</sub>
    </td>
  </tr>
</table>

- **Native menu bar:** Updates Control Center's built-in allowlist via `CFPreferences` with no overlays or UI hacks.
- **Scoped permissions:** `nolive grant` requests single-file/folder access only: no `sudo`, no Full Disk Access, survives rebuilds.
- **Tiny & event-driven:** Single 0.4MB Rust + Objective-C binary; zero polling subprocesses, zero wakeups while locked.
- **Cleanly reversible:** Pause anytime with `nolive stop`, or restore macOS defaults with `nolive uninstall`.

---

## Install

```bash
curl -fsSL https://github.com/syscl/NoLive/releases/latest/download/install.sh | sh
nolive grant
```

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

## How It Works (macOS 27.3 / 27.4 Internals)

On macOS 27.3+ (verified through 27.4 beta), apps granted **System & App Protection Override** (formerly *Accessibility*) trigger a two-part persistent indicator. `nolive grant` requests scoped access to just `com.apple.universalaccess.plist` (to opt apps out of Live Activities) and Control Center's preferences with **no Full Disk Access** required—and immediately applies both:

### 1. Hiding the Live Activity (`libAccessibility.dylib` + `AXVisualSupportAgent`)

Inspecting `/System/Library/LaunchAgents/com.apple.accessibility.AXVisualSupportAgent.plist` and disassembling `/usr/lib/libAccessibility.dylib` (`_AXAPIUsageSetLiveActivityHiddenForClient` → `_AXAPIUsageUpdateLiveActivityHiddenClients`) showed that Apple's opt-out API reads/writes `APIUsageLiveActivityHiddenClients` in `com.apple.universalaccess` via `CFPreferences` and posts `com.apple.accessibility.api-usage.live-activity-hidden-clients.changed`.

`NoLive` watches `com.apple.coregraphics.eventTapAdded`, cross-process `NSUserDefaults` KVO on `DisplayInUseState` (paused while locked), and `NSWorkspaceDidLaunchApplicationNotification` (with a low-power 20s unlocked fallback) to auto-hide newly active Protection Override apps, and verifies persistence in a fresh child process to catch silent `cfprefsd` rejections when run from an unprivileged terminal/IDE.

Because `AXVisualSupportAgent` debounces `DisplayInUseState` writes for 10s while showing the Live Activity immediately, `NoLive` also queries `CGGetEventTapList` on `eventTapAdded` (metadata only—no tap installed, no input read) to opt out enabled, modifying non-self third-party event tap owners right away; any such apps appear in `nolive status` and can be restored with `nolive show` or `nolive uninstall`.

### 2. Hiding the Permanent Fallback Menu Bar Icon (Control Center `trackedApplications`)

Even after opting out of Live Activities, `AXVisualSupportAgent` leaves a permanent fallback menu bar icon and holds `com.apple.private.menubar.disable-user-hiding` so System Settings hides its toggle.

- `MenuBarAgent` reads per-app menu bar visibility from `trackedApplications` inside `~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist` via `MenuBarClientCore.TrackedApplicationsPreferences`.
- Querying the macOS 27.3+ kernel (`sandbox_check_and_query_approval_category`) shows that path is governed by **`kTCCServiceSystemPolicyAppData`**—**not** Full Disk Access (`kTCCServiceSystemPolicyPrivateFolders`).
- Once granted via `nolive grant`, `NoLive` reads and updates `trackedApplications` **in-process via `CFPreferences`** (zero `/usr/bin/defaults` subprocesses), watches the preferences directory via `DISPATCH_SOURCE_TYPE_VNODE`, and performs a live `isAllowed: true → false` transition so `MenuBarAgent` unregisters `AXVisualSupportAgent`'s icon cleanly without restarting the menu bar or touching any other system item.

---

## License

GNU General Public License v3.0 only (`GPL-3.0-only`). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
