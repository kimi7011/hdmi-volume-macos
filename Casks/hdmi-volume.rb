cask "hdmi-volume" do
  version "0.3.3"
  sha256 "2c70e68dcf2c81e0b7ae1ac4997ff61058759edf54cdf412aab851dfbd5a81ff"

  revision = "b983d51823e49fa3119336f9d65749ba86e64efd"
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
