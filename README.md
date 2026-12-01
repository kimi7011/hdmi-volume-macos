# HDMI 音量控制

在 macOS 選單列啟用後，可以用控制中心調整 HDMI 音量，也能分別調整各 App 的音量。適用於 macOS 辨識為 HDMI 音訊輸出的電視、螢幕或擴大機。支援 Apple 晶片 Mac，需 macOS 14.2 以上。

## Homebrew 安裝

Homebrew 會在本機建置，需安裝含 macOS 26 或更新 SDK 的 Xcode Command Line Tools。若先前使用手動安裝，請先執行原安裝資料夾內的「移除.command」。

```sh
brew tap kimi7011/hdmi-volume-macos https://github.com/kimi7011/hdmi-volume-macos.git
brew install --cask kimi7011/hdmi-volume-macos/hdmi-volume
```

安裝需要管理員授權，並會短暫重新啟動 macOS 音訊服務。安裝後從「應用程式」打開 HDMI Volume。移除指令如下。

```sh
brew uninstall --cask kimi7011/hdmi-volume-macos/hdmi-volume
```

## 使用

從選單列的喇叭圖示選「開始控制 HDMI 音量」。連接多個 HDMI 輸出時，先在「系統設定 → 聲音 → 輸出」選擇要控制的裝置。選「停止並恢復音訊」可切回原本的輸出。

手動啟用與登入自動啟用都會先檢查系統音訊擷取。若已開啟「鍵盤音量鍵細調」，也會檢查鍵盤授權。缺少授權時會提示並保留目前的音訊輸出。等必要權限都通過驗證後，才會自動啟用。

選「各 App 音量⋯」可調整或靜音個別 App，並設定下次開啟時的預設音量。用「隱藏」整理清單，從「已隱藏的 App」恢復顯示。控制中心與鍵盤仍調整總音量。若某個 App 仍直接輸出到 HDMI 裝置，可在 HDMI 音量控制啟用後重新開啟該 App。

## 手動建置與安裝

使用含 macOS 26 或更新 SDK 的 Xcode Command Line Tools，在專案目錄執行：

```sh
./build.sh
./dist/安裝.command
```

更新或移除時先執行 `./dist/移除.command`。

## 授權

[Apache License 2.0](LICENSE)。驅動程式來源與修改見 [Driver/NOTICE.md](Driver/NOTICE.md)。
