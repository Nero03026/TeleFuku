# TeleFuku

Your Windows desktop, native on Mac.

TeleFuku 是一款以 Swift 6 / SwiftUI 打造的原生 macOS 遠端桌面（RDP 10.x）用戶端。介面使用 SwiftUI / AppKit，畫面由 Metal 渲染並以 VideoToolbox 硬體解碼，協定核心則透過 Objective-C++ 橋接層呼叫靜態連結的 FreeRDP 3。它的設計原則很簡單：連線要順、畫面要省電，而且密碼絕不以明文落地。

- 系統需求：macOS 14 Sonoma 以上
- 架構：Apple Silicon（arm64）
- 協定核心：FreeRDP 3.34 + OpenSSL 3.5（皆為靜態連結，不相依 Homebrew 或外部 dylib）
- 介面語言：繁體中文

## 功能一覽

### 連線管理員

- 以網格或清單檢視所有連線設定檔，側邊欄依群組分類。
- 可依名稱、IP、帳號或群組即時搜尋。
- `⌘K` 快速連線，輸入主機位址即可直接連線；`⌘N` 新增設定檔。
- 可匯入 `.rdp` 或 `.json` 設定檔。匯入時一律忽略檔案中的密碼欄位。

### 設定檔編輯器

設定檔分為 6 個分頁：

- **一般連線**：主機、連接埠、網域、帳號，以及 NLA 與憑證驗證。
- **顯示器**：解析度、色彩深度（32／24／16 位元）、動態解析度、Retina 最佳化、桌面縮放比例、使用所有螢幕。
- **音訊**：在本機播放、留在遠端或關閉，並可開啟麥克風輸入。
- **鍵盤**：Mac 智慧對應或原始 scancode 直通，以及是否攔截 Windows 系統組合鍵。
- **本機資源**：雙向剪貼簿與共享資料夾（可設為唯讀）。
- **效能體驗**：連線速度預設（自動偵測／區域網路／寬頻／廣域網路／低頻寬）、圖形編碼（AVC420／AVC444／Progressive）、硬體解碼、桌布、字型平滑、拖曳時顯示視窗內容、選單動畫、持續性點陣圖快取。

### 遠端工作階段

- 支援多視窗與多分頁工作區，每個工作階段各自獨立。
- 頂部浮動工具列會自動隱藏，滑鼠移到視窗上緣即會出現，也可以固定顯示。
- 支援全螢幕。
- 斷線後自動重新連線，每 5 秒嘗試一次，最多 5 次，並顯示倒數。
- 同步遠端游標形狀。

### 鍵盤與滑鼠

- **Mac 智慧對應**：`⌘C/V/X/Z/A/F/S` 自動轉成 `Ctrl+…`，用 Mac 的習慣操作 Windows。
- **原始 scancode 直通**：按鍵原封不動送到遠端。
- **系統組合鍵攔截**：`Option+Tab`（Alt+Tab）以及 `⌘D`／`⌘E`／`⌘L`／`⌘R`（Win+D／E／L／R）會送到遠端，不由 macOS 處理。
- 「工作階段」選單可一鍵送出 `Ctrl+Alt+Del`、`Win`、`Alt+F4`、`PrtScn`。
- 可一鍵重設卡住的修飾鍵。

### 剪貼簿與檔案傳輸

- 雙向同步文字、RTF、HTML 與點陣圖。
- 檔案與資料夾可雙向傳輸：從 Finder 拖進遠端畫面，或在遠端複製後於 Mac 貼上，並顯示傳輸進度。
- 從遠端收到的檔案會放進暫存區並同時寫入 Mac 剪貼簿，可直接 `⌘V`、拖到 Finder，或另存到指定資料夾。

### 共享資料夾、音訊與麥克風

- 將本機資料夾掛載為遠端的網路磁碟機（`rdpdr`），可設為唯讀。
- 遠端音訊輸出（`rdpsnd`）與麥克風輸入（`audin`），適合遠端開會。

### 顯示與效能

- Metal（`CAMetalLayer`）只上傳有變動的區域（髒矩形），而且只在畫面有變化時才重繪，閒置時幾乎不耗 CPU。
- VideoToolbox H.264（AVC420／AVC444）硬體解碼。
- `DISP` 動態解析度：調整視窗大小時，遠端桌面解析度會跟著改變。

## 安全設計

TeleFuku 把「密碼不落地」放在第一位：

- **密碼只存在 Keychain**：設定檔 JSON 中絕不包含密碼。密碼以設定檔 UUID 為鍵，存放於 macOS Keychain（`kSecAttrAccessibleWhenUnlocked`）。
- **匯入匯出不帶密碼**：`.rdp` 與 `.json` 的編解碼都會刻意略過 `password` / `password 51` 欄位。
- **記憶體即時清除**：斷線後以 `memset_s` 將 FreeRDP 設定中的密碼緩衝區清為零；Swift 端的暫存密碼也會在斷線或重連失敗時清除。
- **憑證指紋驗證**：首次連線或伺服器憑證變更時，會顯示主體、簽發者與指紋，由你決定拒絕、暫時信任或永久信任。已信任的指紋可在偏好設定中管理。
- **檔案路徑淨化**：從遠端收到的檔名會經過淨化處理，阻擋 `..` 路徑穿越與 NUL 字元，避免檔案被寫到暫存區以外。
- **App Sandbox**：Release 版本在嚴格的 App Sandbox 下執行，只開放網路連線、麥克風、使用者選取的檔案，以及 Security-Scoped Bookmarks。
- **以測試驗證**：路徑淨化、`.rdp` 編解碼不洩漏密碼、主機位址解析、座標轉換與鍵盤修飾鍵平衡等規則，都有屬性測試（property-based test）把關。這些測試使用固定亂數種子，結果可以重現。

## 安裝與建置

### 前置需求

- Xcode 16 以上
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- CMake（只有編譯 FreeRDP 靜態函式庫時需要）

repo 已附上預先編譯好的 `Vendor/freerdp/`，一般情況下不需要自行編譯 FreeRDP。

### 方式一：打包成 .dmg 與 .pkg（建議）

```bash
# 以 Release 組態建置並打包（版本號預設 1.1.0）
./Scripts/package-dmg.sh 1.1.0
open dist/TeleFuku-1.1.0-arm64.dmg
```

會在 `dist/` 產生：

- `TeleFuku-<版本>-<架構>.dmg`：拖曳安裝的磁碟映像（含 Applications 捷徑）
- `TeleFuku-<版本>-<架構>.pkg`：一鍵安裝至 `/Applications` 的安裝程式套件

打包時可以設定以下環境變數：

| 變數 | 說明 |
| --- | --- |
| `TELEFUKU_SIGN_IDENTITY` | App 的簽章身分。未設定時自動尋找 Keychain 中的「Developer ID Application」憑證，找不到則使用 ad-hoc 簽章 |
| `TELEFUKU_PKG_SIGN_IDENTITY` | `.pkg` 的簽章身分。未設定時自動尋找「Developer ID Installer」憑證，找不到則不簽章 |

使用 Developer ID 簽章時會一併啟用 Hardened Runtime 與時間戳記。

### 方式二：使用 Xcode

```bash
xcodegen generate     # 修改 project.yml 或新增／刪除原始檔後執行
open TeleFuku.xcodeproj
```

選擇 `TeleFuku` Scheme，`⌘R` 執行、`⌘U` 執行測試。

### 方式三：使用命令列

```bash
# 建置 Debug 版本
xcodebuild -project TeleFuku.xcodeproj -scheme TeleFuku -configuration Debug -derivedDataPath build build

# 執行全部測試
xcodebuild -project TeleFuku.xcodeproj -scheme TeleFuku -configuration Debug -derivedDataPath build test

# 只執行單一測試類別
xcodebuild -project TeleFuku.xcodeproj -scheme TeleFuku -configuration Debug -derivedDataPath build test \
  -only-testing:TeleFukuTests/KeyboardMapperTests
```

### 重新編譯 FreeRDP 靜態函式庫

如果要更新 FreeRDP 或 OpenSSL 版本：

```bash
./Scripts/build-freerdp-static.sh                 # 預設 FreeRDP 3.34.2、OpenSSL 3.5.10
./Scripts/build-freerdp-static.sh 3.34.2 3.5.10   # 指定版本
```

腳本會下載並編譯 OpenSSL（內建 MD4／RC4，NTLMv2 在沙盒中才能運作）與 FreeRDP（無 X11、無 FFmpeg，啟用 VideoToolbox），輸出至 `Vendor/freerdp/`，中間檔放在 `.build-freerdp/`。

## 權限說明

### 麥克風

在設定檔開啟「麥克風輸入」後，第一次連線時系統會詢問是否允許 TeleFuku 使用麥克風。如果拒絕，連線仍會繼續，只是不會傳送聲音。

### 區域網路

連線到區域網路中的主機時，macOS 可能會詢問是否允許 TeleFuku 存取區域網路，請選擇允許。

### 共享資料夾

共享資料夾必須透過檔案選擇視窗加入。TeleFuku 會以 Security-Scoped Bookmarks 記住授權，之後連線不需要重新選擇。

## 資料儲存位置

| 資料 | 位置 |
| --- | --- |
| 連線設定檔（不含密碼） | `~/Library/Application Support/TeleFuku/profiles.json` |
| 已信任的憑證指紋 | `~/Library/Application Support/TeleFuku/trusted_certs.json` |
| 密碼 | macOS Keychain（服務名稱 `com.telefuku.client.credentials`） |

## 架構

```
┌──────────────────────────────────────────────┐
│ 介面層  SwiftUI / AppKit                      │
│ 連線管理員 · 設定檔編輯器 · 工作階段視窗       │
└──────────────────────┬───────────────────────┘
                       │
┌──────────────────────▼───────────────────────┐
│ 工作階段層  RDPSession（每個連線一個）         │
│ 設定轉換 · 自動重連 · 憑證／帳密提示 · 拖放    │
└───────────┬──────────────────────┬───────────┘
            │ 輸入、設定            │
┌───────────▼───────────┐  ┌───────▼───────────┐
│ 橋接層  Objective-C++  │  │ MetalFrameRenderer│
│ TeleFukuClientBridge  │  │ 髒矩形上傳·按需重繪│
│ TeleFukuClipboardBridge│ └───────▲───────────┘
└───────────┬───────────┘          │ 畫面更新直接送入
            │                      │（不經過主執行緒）
┌───────────▼──────────────────────┴───────────┐
│ libfreerdp3（專屬背景執行緒事件迴圈）          │
│ NLA/TLS · DISP · rdpsnd · audin · cliprdr · rdpdr │
└──────────────────────────────────────────────┘
```

- FreeRDP 的事件迴圈在專屬的背景序列佇列上執行。鍵盤與滑鼠輸入先排入佇列，再於同一條執行緒上送出，不會從主執行緒直接呼叫 FreeRDP。
- 畫面更新直接從 FreeRDP 執行緒寫入 `MetalFrameRenderer`，不經過主執行緒，以降低延遲。
- 憑證確認與帳密輸入的請求由 FreeRDP 執行緒發出，該執行緒會等待使用者在介面上回應（最多 120 秒）後才繼續連線。

## 專案結構

```
TeleFuku/
├── App/          # App 進入點、全域狀態（AppState）、Swift 橋接標頭
├── Views/        # SwiftUI 介面：連線管理員、設定檔編輯器、遠端工作階段、偏好設定
├── Models/       # 連線設定檔、工作階段狀態、憑證資訊、主機位址解析
├── Services/     # 設定檔儲存、Keychain、信任憑證、.rdp 編解碼、Security-Scoped Bookmarks
├── Session/      # RDP 工作階段生命週期與多工作階段管理
├── Rendering/    # Metal 渲染器、遠端畫面 NSView、鍵盤對應、著色器
├── Bridge/       # Objective-C++ ↔ libfreerdp3 橋接（連線、虛擬通道、剪貼簿）
└── Resources/    # Info.plist、entitlements、App 圖示、DMG 背景素材
TeleFukuTests/    # XCTest 單元、屬性與整合測試
Scripts/          # FreeRDP 靜態函式庫編譯、DMG／PKG 打包
Vendor/freerdp/   # 預先編譯的 FreeRDP／OpenSSL 標頭與靜態函式庫
project.yml       # XcodeGen 專案定義
```

## 授權

TeleFuku 採用 [MIT 授權](LICENSE)。

安裝檔內含以靜態連結方式編譯的 FreeRDP 3.34.2 與 OpenSSL 3.5.10，兩者皆依 Apache License 2.0 散布，詳見 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) 與 [`ThirdPartyLicenses/Apache-2.0.txt`](ThirdPartyLicenses/Apache-2.0.txt)。這些授權文件也會一併打包進 `TeleFuku.app/Contents/Resources/`。
