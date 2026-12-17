# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 專案概述

TeleFuku 是 macOS 原生（14.0+、arm64）RDP 10.x 遠端桌面用戶端：SwiftUI / AppKit 介面 + Metal / VideoToolbox 渲染，底層透過 Objective-C++ 橋接層呼叫靜態連結的 `libfreerdp3`（FreeRDP 3.34 + OpenSSL 3.5）。介面字串與 README 皆為繁體中文，新增的使用者可見文字請保持一致。

## 建置與測試

Xcode 專案由 **XcodeGen** 依 `project.yml` 產生。修改 target、建置設定、連結旗標或排除的資源時，請編輯 `project.yml` 後重新產生，**不要**手動修改 `TeleFuku.xcodeproj/project.pbxproj`。

```bash
xcodegen generate                      # 修改 project.yml 或新增／刪除檔案後執行

xcodebuild -project TeleFuku.xcodeproj -scheme TeleFuku -configuration Debug -derivedDataPath build build
xcodebuild -project TeleFuku.xcodeproj -scheme TeleFuku -configuration Debug -derivedDataPath build test

# 只執行單一測試類別／方法
xcodebuild ... test -only-testing:TeleFukuTests/KeyboardMapperTests
xcodebuild ... test -only-testing:TeleFukuTests/RDPFileCodecTests/<測試方法名稱>
```

測試使用 XCTest，並以 App 作為宿主（`TEST_HOST`），因此會連結真正的 FreeRDP 靜態函式庫。`RuntimeIntegrationTests` 會驗證 FreeRDP 版本、OpenSSL 內建 MD4 自我測試（在 App Sandbox 中不依賴 legacy provider 模組進行 NTLMv2 所必需），以及 `Shaders.msl` 能否成功編譯。

### 原生相依套件

- `Scripts/build-freerdp-static.sh [freerdp_tag] [openssl_ver]`：編譯靜態 OpenSSL（`no-shared no-module`，因此 MD4/RC4 為內建）與支援 VideoToolbox 的 FreeRDP（無 X11／FFmpeg），輸出至 `Vendor/freerdp/{include,lib}`，工作目錄為 `.build-freerdp/`。`project.yml` 的標頭與函式庫搜尋路徑即指向此處。建置過程不得引用 Homebrew 的 dylib（腳本已固定 `PKG_CONFIG_LIBDIR`）。
- `Scripts/package-dmg.sh [version]`：將 Release 版本編譯至 `build-release/`，並產生 `dist/TeleFuku-<版本>-<架構>.{dmg,pkg}`；需先備妥上述靜態函式庫。`Scripts/generate-dmg-bg.swift` 負責繪製 DMG 背景圖。
- Debug 使用 `TeleFuku-Debug.entitlements`；Release 使用嚴格 App Sandbox 的 `TeleFuku.entitlements`。涉及檔案、網路、麥克風或 Keychain 的功能都必須能在 Release 沙盒下運作（例如共享資料夾仰賴 `BookmarkManager` 的 Security-Scoped Bookmarks）。

## 架構

由上而下分為四層：

1. **介面層（`Views/`、`App/`）**：`TeleFukuApp` 宣告三個 `WindowGroup`——連線管理員（`main`）、多分頁工作區（`workspace`）、獨立工作階段視窗（`session`，以工作階段 `UUID` 為鍵），另有 Settings 場景。`AppState`（`@MainActor @Observable`）持有 `ProfileStore`、`SessionManager`、`TrustedCertificateStore`。
2. **模型與服務層（`Models/`、`Services/`）**：`ConnectionProfile`（Codable，依編輯器分頁拆成巢狀設定結構）由 `ProfileStore` 以 JSON 儲存於 `~/Library/Application Support/TeleFuku/profiles.json`。密碼**絕不**存入設定檔，而是由 `KeychainService` 以 Profile UUID 為鍵存放於 Keychain。`RDPFileCodec` 負責匯入／匯出 `.rdp` 檔；`HostAddressParser` 解析 host[:port] 輸入；`TrustedCertificateStore` 保存已信任的憑證指紋。
3. **工作階段層（`Session/`）**：`SessionManager` 管理所有進行中的 `RDPSession`。每個 `RDPSession`（`@MainActor`）各自擁有一個 `TeleFukuClientBridge` 與一個 `MetalFrameRenderer`，負責將 `ConnectionProfile` 轉換為 `TeleFukuConnectionConfig`（`buildBridgeConfig`）、自動重新連線、憑證／帳密提示、檔案拖放，並同時實作 `TeleFukuClientBridgeDelegate` 與 `RDPCanvasInputHandler`。暫存密碼放在 `SecurePasswordBox` 中，斷線時清除。
4. **橋接層（`Bridge/*.mm`，經 `App/TeleFuku-Bridging-Header.h` 暴露給 Swift）**：`TeleFukuClientBridge` 在專屬的序列佇列（`QOS_CLASS_USER_INTERACTIVE`）上執行 FreeRDP 事件迴圈。Swift 端的輸入呼叫會先排入佇列，再**於 FreeRDP 工作階段執行緒上**消化（`drainPendingInputsOnSessionThread`），絕不從主執行緒直接送進 FreeRDP。`TeleFukuClipboardBridge` 實作 `cliprdr`（文字／RTF／HTML／點陣圖，以及透過 `FileGroupDescriptorW` / `FileContents` 串流傳輸檔案）。共用的 ObjC 型別、列舉與 delegate 協定定義於 `TeleFukuBridgeTypes.h`。新增設定選項時，需依序串接：`ConnectionProfile` → `buildBridgeConfig` → `TeleFukuConnectionConfig` → `.mm` 中的 `applyConfig:toSettings:`。

### 執行緒規範（重要）

- 文件註明「在主執行緒呼叫」的 delegate 回呼，橋接層會派送至主執行緒；`RDPSession` 仍將其標為 `nonisolated`，再以 `Task { @MainActor ... }` 切換。
- `rdpBridgeDidUpdateFramebuffer` / `rdpBridgeCommitFramebuffer` **直接在 FreeRDP 執行緒上**呼叫，並直接進入 `MetalFrameRenderer`（`@unchecked Sendable`，以 `os_unfair_lock` 保護）。不要讓畫面資料經過 main actor。
- `rdpBridgeVerifyCertificate` / `rdpBridgeRequestCredentials` 在 FreeRDP 執行緒上呼叫，該執行緒會以 semaphore 阻塞（逾時 120 秒），直到 UI 端呼叫 `completion`。
- 已啟用 Swift 6 嚴格並行檢查（`SWIFT_VERSION 6.0`）。

### 渲染與輸入

`MetalFrameRenderer` 只將合併後的髒矩形複製到紋理，並按需重繪至 `RDPCanvasView` 承載的 `CAMetalLayer`（為維持低閒置 CPU，不使用持續渲染迴圈）。著色器位於 `Rendering/Shaders.msl`，以資源形式複製（不經建置時的 Metal 編譯步驟），於執行時透過 `makeLibrary(source:)` 編譯；`MetalFrameRenderer.fallbackShaderSource` 是資源遺失時使用的內嵌備份，兩者需保持同步。`KeyboardMapper` 將 macOS 按鍵事件轉換為 RDP scancode，支援「Mac 智慧對應」模式（`⌘C/V/X/Z/A/F/S` → `Ctrl+…`）與原始 scancode 直通模式。
