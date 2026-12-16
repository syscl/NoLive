cask "nolive" do
  version "26.12.14"
  sha256 :no_check

  url "https://github.com/syscl/NoLive/releases/download/v#{version}/NoLive-v#{version}-macos-arm64.zip"
  name "NoLive"
  desc "Hide Protection Override Live Activities and fallback menu bar icon"
  homepage "https://github.com/syscl/NoLive"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on :macos

  app "NoLive.app"
  binary "#{appdir}/NoLive.app/Contents/MacOS/nolive"

  postflight_steps do
    run "/usr/bin/xattr",
        args:         ["-dr", "com.apple.quarantine", "{{appdir}}/NoLive.app"],
        must_succeed: false,
        print_stderr: false
  end

  uninstall quit: "io.nolive.app"

  zap trash: [
    "~/Library/Caches/io.nolive.app",
    "~/Library/LaunchAgents/io.nolive.agent.plist",
    "~/Library/Logs/NoLive.log",
    "~/Library/Preferences/io.nolive.app.plist",
  ]

  caveats <<~EOS
    Start NoLive and grant scoped preferences access (no Full Disk Access):
      nolive install
      nolive grant
  EOS
end
