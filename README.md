<p align="center">
  <img src="assets/icon.png" alt="NoLive App Icon" width="112">
</p>

# NoLive

**Hide macOS 27.3+ Live Activities and the persistent fallback menu bar icon—natively, in Rust + Objective-C++.**

Self-contained, rootless, no SIP changes. No screen capture overlays.

<p align="center">
  <img src="assets/liveactivities_icons.png" alt="macOS 27.3 Protection Override Live Activity pill (left) and Now Playing pill (right)" width="320">
  <br>
  <sub>Hides the persistent Protection Override Live Activity pill (left) and its fallback menu bar icon—while keeping Focus / Do Not Disturb (<code>--focus</code>) and Now Playing (<code>--now-playing</code>) right where you expect them.</sub>
</p>

- **Native hiding, zero overlays:** Removes both the Protection Override Live Activity pill and its permanent fallback icon with clean menu bar reflow. No Screen Recording, no `sudo`(rootless), no SIP changes.
- **Focus & Do Not Disturb stay visible (`--focus`):** Standard macOS 27 menu bar hiding quietly strips Focus / Do Not Disturb from the bar; NoLive brings your active Focus icon back automatically (and hides it when off) using single-folder read access to `~/Library/DoNotDisturb/DB`, no Full Disk Access required.
- **Native Now Playing progress popover (`--now-playing`):** Auto-shows a clean play icon while media is playing and opens a built-in native popover with album artwork, track title/artist, play/pause/skip controls, and a scrubbable progress bar—zero permissions and zero menu bar flicker.
- **Tiny & self-contained:** Single ~530 KB Rust + Objective-C++ binary (zero Xcode), automatic suppression for newly launched apps, and Clock → Notification Center passthrough.

<p align="center">
  <img src="assets/now_playing.png" alt="NoLive native macOS 27 Now Playing popover" width="420">
  <br>
  <sub>Built-in native Liquid Glass Now Playing popover (<code>--now-playing</code>) — artwork, scrubbable progress bar, and transport controls with zero extra permissions.</sub>
</p>

---

## Install

```bash
curl -fsSL https://github.com/syscl/NoLive/releases/latest/download/install.sh | sh
```

Installs `/Applications/NoLive.app`, links the `nolive` CLI, and starts a background LaunchAgent so your menu bar stays clean across reboots.

### Required for Clock → Notification Center (and Optional Focus)

1. **Allow clicking the menu bar clock to open Notification Center & Widgets:**
   - Run `nolive grant` (or open **System Settings → Privacy & Security → System & App Protection Override**).
   - Click **`+`** at the bottom-left and choose **`/Applications/NoLive.app`** (enable it if prompted).
   - *(Tip: after upgrading an ad-hoc build, remove **`-`** and re-add **`+`** `/Applications/NoLive.app` once so macOS refreshes the permission.)*
2. *(Optional)* **Keep Focus / Do Not Disturb visible in the menu bar:**
   ```bash
   nolive grant-focus          # pick the "DB" folder in ~/Library/DoNotDisturb (no Full Disk Access)
   nolive install --focus
   ```

<details>
<summary>Build from source</summary>

```bash
git clone https://github.com/syscl/NoLive.git
cd NoLive
bash scripts/install-macos.sh install
```

Requires Rust (`cargo`) and Apple Command Line Tools (`xcode-select --install`)—no Xcode needed.

</details>

---

## Usage

```bash
nolive status                 # Check API availability, LaunchAgent, and detected apps
nolive grant                  # Optional: enable Clock → Notification Center & 1-click Now Playing
nolive grant-focus            # Optional: grant folder-only Focus DB access for --focus (no FDA)
nolive install --focus        # Optional: show active Focus Mode / Do Not Disturb icon
nolive install --now-playing  # Optional: keep a Now Playing play icon in the menu bar
nolive hide [CLIENT_ID...]    # Hide Live Activity for all detected apps (or specific IDs)
nolive show [CLIENT_ID...]    # Restore Live Activity for all detected apps (or specific IDs)
```

Uninstall cleanly anytime:

```bash
bash scripts/install-macos.sh uninstall
```

<details>
<summary>Advanced daemon options</summary>

Pass extra flags to `nolive daemon` or `nolive install`:

- `--focus` — Show the active Focus Mode / Do Not Disturb icon in the menu bar (auto-hides when Focus is off; uses folder-only read access to `~/Library/DoNotDisturb/DB` via `nolive grant-focus`, no Full Disk Access required)
- `--now-playing` — Show a native play icon (`play.circle`) only while media is playing (auto-hides when idle) and open NoLive's built-in progress bar popover (artwork, title/artist, scrubbable slider, play/pause/skip) with zero permissions and zero Live Activity flash
- `--live-only` — Only auto-hide Live Activities (do not hide the fallback menu bar icon)
- `--menubar-only` — Only hide the fallback menu bar icon (do not auto-hide new Live Activities)
- `--exclude <BUNDLE_ID>` — Hide an additional app's menu bar icon (repeatable)
- `--allow <BUNDLE_ID>` — Force-keep a background helper's menu bar icon (repeatable)
- `--no-clock-passthrough` — Disable clock click → Notification Center replay
- `--verbose` — Log daemon events to stderr

</details>

---

## How We Figured It Out (macOS 27.3 Internals)

On macOS 27.3 (`Build 26C62`), apps granted **System & App Protection Override** (formerly *Accessibility*) trigger a two-part persistent indicator. Here is what local binary/runtime inspection revealed and how `NoLive` handles each piece:

### 1. Tracing the Live Activity Opt-Out (`libAccessibility.dylib` + `AXVisualSupportAgent`)

Inspecting `/System/Library/LaunchAgents/com.apple.accessibility.AXVisualSupportAgent.plist` and running `strings` on `AXVisualSupportAgent` showed that it tracks active Protection Override clients in `DisplayInUseState` (`com.apple.universalaccess`) and watches the Darwin notification `com.apple.accessibility.api-usage.live-activity-hidden-clients.changed`.

Disassembling `/usr/lib/libAccessibility.dylib` in `lldb` (`_AXAPIUsageSetLiveActivityHiddenForClient` → `_AXAPIUsageUpdateLiveActivityHiddenClients`) revealed that Apple's opt-out API is not backed by XPC or Touch ID at all—the admin prompt only lives in the System Settings UI. Under the hood, `_AXAPIUsageSetLiveActivityHiddenForClient` simply:
1. Reads `APIUsageLiveActivityHiddenClients` from `com.apple.universalaccess` into an `NSMutableOrderedSet`.
2. Adds or removes the client identifier (bundle ID or executable path).
3. Writes it back via `CFPreferencesSetValue` + `CFPreferencesSynchronize`.
4. Calls `notify_post("com.apple.accessibility.api-usage.live-activity-hidden-clients.changed")`.

**A subtle `cfprefsd` trap we caught live:** Checking unified logs (`log show`) for `cfprefsd` / `sandboxd` revealed that macOS 27.3 gates writes to `com.apple.universalaccess` via `kTCCServiceSystemPolicyPrivateFolders` against the *responsible process*. If you run a CLI inside an editor/terminal without App Data access, `cfprefsd` rejects the write—yet Apple's `_AXAPIUsageUpdateLiveActivityHiddenClients` reads back its own dirty in-process `CFPreferences` cache and still logs `"stored N Live Activity opt-outs"` and returns `true`. `NoLive` detects this by verifying persistence in a fresh child process and runs as its own `.app` LaunchAgent (`io.nolive.app`) so macOS attributes permissions directly to `NoLive`.

### 2. Hiding the Permanent Fallback Menu Bar Icon (`MenuBarClientCore` + `MenuBarAgent`)

Even after opting an app out of Live Activities, `AXVisualSupportAgent` leaves a permanent fallback icon in the menu bar.

Inspecting `/System/Library/LaunchAgents/com.apple.MenuBarAgent.plist` (`MenuBar/MenuBarQFA`), dumping Objective-C metadata from `/System/Library/PrivateFrameworks/MenuBarClientCore.framework`, and scanning `MenuBarAgent` strings showed:
- `MBAssessmentModeConfiguration` and `MBAssessmentModeAssertion` wrap `MenuBarClientCore.VisibilityRestrictionAssertion`, which connects over XPC to `com.apple.MenuBarAgent.VisibilityRestrictionServer`.
- On macOS 27.3, `VisibilityRestrictionServer` accepts unentitled clients and takes an allowlist of `(allowedSystemItems, allowedBundleIdentifiers)`.
- `NoLive` passes system items `0..63` plus every running app's bundle ID **except** `com.apple.accessibility.AXVisualSupportAgent`, swaps assertions with zero flicker whenever apps launch/quit/wake, and releases the assertion cleanly on exit. Because this is a live XPC assertion tied to the process lifetime, `NoLive` runs as an invisible `LaunchAgent`.

### 3. Restoring Clock → Notification Center Clicks

Holding an `MBAssessmentModeAssertion` sets `isInAssessmentMode` in `MenuBarAgent`, which causes macOS to ignore clicks on the menu bar clock (`com.apple.menuextra.clock`). When optionally granted Protection Override access (`nolive grant`), `NoLive` watches for clicks on the clock's AX frame, checks whether Notification Center (`com.apple.notificationcenterui` / `widget-editor-button`) is already open, briefly invalidates the assertion for 35 ms, posts a synthetic `CGEvent` click, and re-applies the assertion 45 ms later.

### Known Limitations (macOS 27.3 `MenuBarAgent`)

When hiding `AXVisualSupportAgent`'s fallback icon via `MBAssessmentModeAssertion`, `MenuBarAgent` only permits **9 hardcoded system items** (`battery`, `bluetooth`, `clock`, `displays`, `keyboard`, `volume`, `wifi`, `screenMirroring`, and Control Center) and suppresses other standalone Control Center extras and Live Activities—including **Focus / Do Not Disturb**, **Now Playing**, **Spotlight**, **AirDrop**, **Time Machine**, **VPN**, and **Weather**.

- If you rely on those standalone icons (like **Do Not Disturb** / **Focus**), either enable NoLive's built-in stand-in (`nolive grant-focus && nolive install --focus`, which needs only read access to `~/Library/DoNotDisturb/DB`—no Full Disk Access), or run `nolive install --live-only` to hide only the persistent Protection Override Live Activity pill while keeping all Control Center items and other Live Activities native.
- Otherwise, Focus and Now Playing remain accessible inside **Control Center** (which stays visible), or via `--focus` / `--now-playing`.

---

## License

GNU General Public License v3.0 only (`GPL-3.0-only`). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
