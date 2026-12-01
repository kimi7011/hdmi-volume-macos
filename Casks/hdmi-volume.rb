cask "hdmi-volume" do
  version "0.3.1"
  sha256 "77fbf87bccc7e4adc76e72432932e51a8b5ebe3b53fbf93030278e1edae7cd0a"

  revision = "c8a7ab636c562f806184ef89489e8845761d0e36"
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
