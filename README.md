# TeleFuku

macOS 原生 RDP 10.x 遠端桌面用戶端。以 SwiftUI / AppKit 打造介面，Metal 與 VideoToolbox 負責渲染與硬體解碼，透過 Objective-C++ 橋接層呼叫靜態連結的 FreeRDP 3。

- 系統需求：macOS 14.0 以上（Apple Silicon / arm64）
- 協定核心：FreeRDP 3.34 + OpenSSL 3.5（皆為靜態連結，不依賴 Homebrew 或外部 dylib）

## 功能特色

### 連線管理
- 書籤管理員：網格／清單檢視、側邊欄群組分類、依名稱／IP／帳號／群組即時搜尋
- 快速連線 `⌘K`、新增設定檔 `⌘N`，可匯入 `.rdp` 或 `.json` 設定檔
- 6 分頁設定檔編輯器：一般連線、顯示器、音訊、鍵盤、本機資源、效能體驗
- 多視窗與多分頁工作區，可同時開啟多個彼此隔離的工作階段

### 顯示與效能
- Metal（`CAMetalLayer`）髒矩形局部上傳與按需重繪，閒置時幾乎不耗 CPU
- VideoToolbox H.264／AVC420／AVC444 硬體解碼，亦可選擇 Progressive 編碼
- `DISP` 動態解析度、Retina 最佳化、多螢幕支援
- 連線速度預設（區域網路／寬頻／廣域網路／低頻寬）與完整體驗效能旗標調校

### 鍵盤與滑鼠
- Mac 智慧映射：`⌘C/V/X/Z/A/F/S` → `Ctrl+…`，或切換為原始 scancode 直通模式
- 系統組合鍵攔截（`Alt+Tab`、`Win+D`、`Win+E` 等）
- 「工作階段」選單一鍵送出 `Ctrl+Alt+Del`、`Win`、`Alt+F4`、`PrtScn`
- 同步遠端游標形狀

### 本機資源重新導向
- 雙向剪貼簿（`cliprdr`）：文字、RTF、HTML、點陣圖，以及檔案／資料夾傳輸（支援拖放與進度顯示）
- 本機資料夾掛載為遠端網路磁碟機（`rdpdr`），可設為唯讀
- 音訊輸出（`rdpsnd`）與麥克風輸入（`audin`）

### 安全性
- 支援 NLA 與 TLS；首次連線或憑證變更時顯示指紋驗證對話框，可選擇永久或暫時信任
- 密碼只存放於 macOS Keychain（以設定檔 UUID 為鍵），絕不寫入明文檔案
- 斷線後以 `memset_s` 清除記憶體中的密碼緩衝區
- Release 版本在嚴格的 App Sandbox 下執行，共享資料夾授權以 Security-Scoped Bookmarks 保存

設定檔儲存於 `~/Library/Application Support/TeleFuku/profiles.json`。

## 建置

### 前置需求
- Xcode 16 以上
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（修改 `project.yml` 後重新產生專案）
- CMake（僅編譯 FreeRDP 靜態庫時需要）

### 1. 編譯 FreeRDP 靜態庫

App 會連結 `Vendor/freerdp/` 中的靜態庫。如果該目錄不存在，或要更新版本，請執行：

```bash
./Scripts/build-freerdp-static.sh            # 預設 FreeRDP 3.34.2、OpenSSL 3.5.10
./Scripts/build-freerdp-static.sh 3.34.2 3.5.10
```

腳本會下載並編譯 OpenSSL 與 FreeRDP（無 X11、無 FFmpeg，啟用 VideoToolbox），產物輸出至 `Vendor/freerdp/`，中間檔放在 `.build-freerdp/`。

### 2. 使用 Xcode

```bash
xcodegen generate     # 修改 project.yml 或新增／刪除原始檔後執行
open TeleFuku.xcodeproj
```

選擇 `TeleFuku` Scheme，`⌘R` 執行、`⌘U` 執行測試。

### 3. 使用命令列

```bash
# 編譯 Debug 版本
xcodebuild -project TeleFuku.xcodeproj -scheme TeleFuku -configuration Debug -derivedDataPath build build

# 執行全部測試
xcodebuild -project TeleFuku.xcodeproj -scheme TeleFuku -configuration Debug -derivedDataPath build test

# 只執行單一測試類別
xcodebuild -project TeleFuku.xcodeproj -scheme TeleFuku -configuration Debug -derivedDataPath build test \
  -only-testing:TeleFukuTests/KeyboardMapperTests
```

測試涵蓋設定檔編解碼、主機位址解析、`.rdp` 檔解析、鍵盤映射，以及 FreeRDP／OpenSSL MD4／Metal 著色器的執行期整合檢查。

### 4. 打包發布

```bash
./Scripts/package-dmg.sh 1.0.0
```

以 Release 組態編譯（套用 App Sandbox 權限 `TeleFuku/Resources/TeleFuku.entitlements`），並產生：

- `dist/TeleFuku-<版本>-<架構>.dmg`：拖曳安裝的磁碟映像
- `dist/TeleFuku-<版本>-<架構>.pkg`：macOS 安裝程式套件

## 專案結構

```
TeleFuku/
├── App/         App 進入點、全域狀態、Swift 橋接標頭
├── Views/       SwiftUI 介面（連線管理員、設定檔編輯器、遠端工作階段、偏好設定）
├── Models/      連線設定檔、工作階段狀態、憑證資訊、位址解析
├── Services/    設定檔儲存、Keychain、信任憑證、.rdp 編解碼、Security-Scoped Bookmarks
├── Session/     RDP 工作階段生命週期與多工作階段管理
├── Rendering/   Metal 渲染器、遠端畫面 NSView、鍵盤映射、著色器
├── Bridge/      Objective-C++ ↔ libfreerdp3 橋接（連線、虛擬通道、剪貼簿）
└── Resources/   Info.plist、entitlements、App 圖示、DMG 素材
TeleFukuTests/   XCTest 單元與整合測試
Scripts/         FreeRDP 靜態庫編譯、DMG／PKG 打包
Vendor/freerdp/  預先編譯的 FreeRDP／OpenSSL 標頭與靜態庫
project.yml      XcodeGen 專案定義
```

## 架構

```
SwiftUI / AppKit 介面
        │
RDPSession（@MainActor，每個連線一個）
        │                      ╲
TeleFukuClientBridge (ObjC++)   MetalFrameRenderer
        │                      ↗ 畫面更新直接從 FreeRDP 執行緒送入
libfreerdp3（專屬背景執行緒事件迴圈）
```

- FreeRDP 事件迴圈在專屬的背景序列佇列上執行；鍵盤與滑鼠輸入先排入佇列，再於同一條執行緒上送出。
- 畫面更新不經過主執行緒，直接寫入 `MetalFrameRenderer`，以降低延遲。
- 憑證確認與帳密輸入的請求由 FreeRDP 執行緒發出，等待使用者在 UI 上回應後才繼續連線。
