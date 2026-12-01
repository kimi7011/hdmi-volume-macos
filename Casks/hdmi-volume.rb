cask "hdmi-volume" do
  version "0.3.0"
  sha256 "533c73436526ff793dccd9dd5d9b849d2798fbdb0ff1fe6d7906d4b6e5005fed"

  revision = "759163437c594f07fa20eed38020eaf11e6f1bfd"
  source = "hdmi-volume-macos-#{revision}"

  url "https://github.com/kimi7011/hdmi-volume-macos/archive/#{revision}.tar.gz"
  name "HDMI Volume"
  desc "Menu bar volume control for Sony HDMI TVs"
  homepage "https://github.com/kimi7011/hdmi-volume-macos"

  depends_on arch: :arm64
  depends_on macos: :sequoia

  installer script: "#{source}/Packaging/install-homebrew.sh"

  uninstall script: "#{source}/Packaging/移除.command"

  caveats <<~EOS
    Open HDMI Volume from Applications and select「開始控制 Sony HDMI 音量」in the menu bar.
  EOS
end
