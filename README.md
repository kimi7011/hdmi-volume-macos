# HDMI 音量控制

在 Mac 選單列啟用後，可以用控制中心或鍵盤調整 HDMI 音量，也能分別調整各 App 的音量。適用於 macOS 辨識為 HDMI 音訊輸出的電視、螢幕或擴大機。支援 Apple 晶片 Mac，需 macOS 14.2 以上。

**[下載最新版 DMG](https://github.com/kimi7011/hdmi-volume-macos/releases/latest/download/HDMIVolume.dmg)** · [SHA-256](https://github.com/kimi7011/hdmi-volume-macos/releases/latest/download/SHA256SUMS.txt)

## 第一次安裝

1. 打開 DMG，把「HDMI Volume」拖到「應用程式」，再從「應用程式」開啟。若已有舊版，先從選單列結束，再拖入取代。原本的音量設定會保留。
2. 目前版本未經 Apple 公證。若 macOS 無法驗證開發者，請先確認下載來源，再依 [Apple 說明](https://support.apple.com/zh-tw/102445)到「系統設定 → 隱私權與安全性」選「強制打開」。
3. 第一次安裝音訊驅動程式需要管理員授權，會短暫中斷系統音訊。已有驅動程式可直接沿用。
4. 從選單列的喇叭圖示選「開始控制 HDMI 音量」。依提示允許系統音訊擷取，開啟鍵盤細調時也要允許輔助使用。必要權限通過驗證後才會切換音訊輸出。

## 使用

選「各 App 音量⋯」可調整或靜音個別 App，並設定下次開啟時的預設音量。用「隱藏」整理清單，從「已隱藏的 App」恢復顯示。從「設定⋯」調整音量級數及登入時啟用。

連接多個 HDMI 輸出時，先在「系統設定 → 聲音 → 輸出」選取要控制的裝置。選「停止並恢復音訊」可切回原本的輸出。

## 自動更新

從 0.4.0 起，開啟時及執行期間每小時會自動檢查 GitHub 正式版。有新版會在背景下載 DMG 並核對 SHA-256。看完更新內容後，選「立即更新」會替換 App 並重新開啟，也可以選「稍後」或「略過此版本」。從選單列選「檢查更新⋯」可重新檢查略過的版本。

更新前已啟用音量控制的話，重開後會再次檢查權限並恢復控制。若 macOS 要求重新授權，請依畫面提示完成。

## Homebrew

```sh
brew tap kimi7011/hdmi-volume-macos https://github.com/kimi7011/hdmi-volume-macos.git
brew install --cask kimi7011/hdmi-volume-macos/hdmi-volume
```

安裝後從「應用程式」開啟 HDMI Volume，照上面的步驟完成設定。移除時執行 `brew uninstall --cask kimi7011/hdmi-volume-macos/hdmi-volume`。用 DMG 安裝的話，請執行 DMG 裡的「移除.command」。

## 自行建置

使用含 macOS 26 或更新 SDK 的 Xcode Command Line Tools 執行 `./build.sh`，會在 `dist/` 產生 `HDMIVolume.dmg` 和 `SHA256SUMS.txt`。發行時用對應版本的標籤（例如 `v0.4.0`）將兩個檔案上傳到 GitHub Releases，並同步更新 Cask 的版本與 SHA-256。

[Apache License 2.0](LICENSE) · [驅動程式來源與修改](Driver/NOTICE.md)
