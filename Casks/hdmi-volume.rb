cask "hdmi-volume" do
  version "0.3.2"
  sha256 "437cda213b21c2a91f8af6d6d2a497a2033cfec9767ba4fcfcfb6802e729b8e0"

  revision = "c3f7b2548b1cb3070fc7f0b71bc1cf65514ee8ad"
  source = "hdmi-volume-macos-#{revision}"

  url "https://github.com/kimi7011/hdmi-volume-macos/archive/#{revision}.tar.gz"
  name "HDMI Volume"
  desc "Menu bar volume control for HDMI audio"
  homepage "https://github.com/kimi7011/hdmi-volume-macos"

  depends_on arch: :arm64
  depends_on macos: :sequoia

  installer script: "#{source}/Packaging/install-homebrew.sh"

  uninstall script: "#{source}/Packaging/移除.command"

  caveats <<~EOS
    Open HDMI Volume from Applications and select "開始控制 HDMI 音量" in the menu bar.
  EOS
end
