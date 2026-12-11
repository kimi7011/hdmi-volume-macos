cask "hdmi-volume" do
  version "0.4.0"
  sha256 "8707a887d008d6253e96ab3f3ca42713638e0e63ef976afb2eaf111fe4c64abd"

  url "https://github.com/kimi7011/hdmi-volume-macos/releases/download/v#{version}/HDMIVolume.dmg"
  name "HDMI Volume"
  desc "Menu bar volume control for HDMI audio"
  homepage "https://github.com/kimi7011/hdmi-volume-macos"

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "HDMI Volume.app"

  uninstall quit:   "local.hdmivolume.app",
            script: {
              executable: "移除.command",
              args:       ["--keep-app"],
            }

  caveats <<~EOS
    Requires macOS 14.2 or later. Open HDMI Volume from Applications to install the audio driver.
  EOS
end
