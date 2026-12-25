# 中文

## 劇本殺繁化助手 — macOS 桌面殼

用 Swift/SwiftUI + WKWebView 包裝 [`zh-cn-to-tw-web`](https://github.com/beethoreven/zh-cn-to-tw-web) 前端、內嵌 [`zh-cn-to-tw-ocr-service`](https://github.com/beethoreven/zh-cn-to-tw-ocr-service) 當本機 OCR 引擎的 macOS 桌面 App。這份文件分成兩個獨立的部分，請依需求閱讀:

- **[專案報告](#專案報告)**：這個殼負責什麼、為什麼這樣設計、為什麼分成 11+ 與 10.15 兩包。
- **[架設 SOP](#架設-sop)**：從原始碼打包出 .app 與 .dmg 的步驟。

這兩部分刻意分開，不要交叉閱讀；報告是背景知識，SOP 是操作手冊。

---

## 專案報告

### 這是什麼

OCR 一定要在使用者自己的電腦上跑（後端所在的 Render 免費方案扛不住 PaddleOCR，見 `zh-cn-to-tw-backend` 的 README），所以需要一個能雙擊開啟、把本機 OCR 服務跟網頁前端包在一起的 App。這個殼幾乎不含業務邏輯，只做三件事：載入網頁前端、在需要時啟動與關閉本機 OCR 子行程、處理 Google 登入這種需要系統協助的事。

### 系統架構

```
zh-cn-to-tw/                     ← meta-repo，本機開發統一入口，本身不部署
├── zh-cn-to-tw-backend/         ← 後端 API，部署到 Render（Flask）
├── zh-cn-to-tw-web/             ← 前端，打包時複製進 App
├── zh-cn-to-tw-mac/             ← 本 repo：macOS 桌面殼
├── zh-cn-to-tw-windows/         ← Windows 桌面殼（WPF + WebView2）
└── zh-cn-to-tw-ocr-service/     ← 本機 OCR 服務，打包時複製進 11+ 那包
```

打包出來的 App：

```
繁化助手.app/
├── Contents/MacOS/ZhCnToTw          ← 這個 repo 編譯出來的執行檔
└── Contents/Resources/
    ├── web/                          ← zh-cn-to-tw-web 的靜態檔案
    ├── ocr-service/                  ← zh-cn-to-tw-ocr-service 的 PyInstaller 產出（11+）
    └── tesseract/                    ← 內嵌的 Tesseract 與中文模型（10.15）
```

App 啟動時只載入網頁、準備好 OCR 服務管理器待命，不會主動啟動 OCR 服務。

### 網頁用固定來源載入

`localStorage`（登入狀態存在這裡）照來源分開存。如果用本機 HTTP 伺服器供應網頁，port 每次啟動都不同，等於每次都是新的來源，使用者每次開 App 都要重新登入。所以殼用自訂 scheme `zhcntotw://app` 載入網頁，由 `WebView.swift` 的 `WebAssetSchemeHandler` 從 `Resources/web/` 供應檔案，來源永遠相同。不用 `file://` 是因為它的來源是 `"null"`，網頁的 ES module 會被 CORS 擋下。

這樣桌面殼完全不需要本機後端，App 裡也不含任何資料庫或 LLM 的憑證。

### WKWebView 的幾個陷阱

- **導覽失敗沒有任何跡象**：`WKNavigationDelegate` 不實作 `didFail*`／`didFinish` 的話，載入失敗只會是一片空白，沒有例外也沒有 log。這幾個方法永久保留，用來印診斷訊息。
- **stdout 不是終端機時是全緩衝**：導到檔案或 pipe 時，`print()` 的內容可能一直看不到。`applicationDidFinishLaunching` 一開始就用 `setvbuf` 關掉緩衝。
- **網頁程序會被系統單獨砍掉**：真正跑網頁的是獨立的 Web Content process，系統記憶體吃緊或閒置太久時可能把它砍掉，App 沒有 crash，只是那塊區域變空白，按重新整理也救不回來。所以分三層處理：
  1. 有工作在跑時，`SystemActivityGuard`（`ProcessInfo.beginActivity` 搭配 `.idleSystemSleepDisabled`）請系統別睡著。
  2. 系統即將睡眠時（`NSWorkspace.willSleepNotification`），呼叫網頁的 `window.__attemptAutoSaveBeforeSleep()` 把還沒下載的結果先存起來。這是 best-effort，這個通知沒辦法真的延後睡眠。
  3. `webViewWebContentProcessDidTerminate` 觸發時，不在可能已經不穩定的 WKWebView 上重試，而是整個拆掉、換成原生的提示文字，使用者按重新整理才建立一個全新的 WKWebView。

### OCR 服務的生命週期

OCR 服務載入模型後常駐要約 400 MB 記憶體，卻只有 Stage 1 的 OCR 那一步用得到，所以完全交給網頁控制：`WebView.swift` 註冊 `ocrService` channel，網頁在真的要送 PDF 之前發 `{action: "start"}`，OCR 結束就發 `{action: "stop"}`。

- 服務的 port 是系統每次分配的。服務起來或關掉時，`OCRServiceManager` 把最新的 port（或 `null`）直接寫進網頁的 `window.__OCR_PORT__`，刻意不改網址重新載入頁面（那樣會清掉使用者做到一半的狀態）。
- 讀子行程 stdout 的 `readabilityHandler` 在子行程結束（EOF）後一定要解除，否則會被無限次重複呼叫、把 CPU 吃滿。
- 子行程結束的回呼要先確認是不是目前這一個行程，舊行程晚到的回呼不能蓋掉新行程的狀態。
- 第一次啟動時，macOS 會先檢查服務裡上百個執行檔，可能要一兩分鐘；殼每次最多等 180 秒、最多試兩次。

### Google 登入

用系統瀏覽器完成 OAuth（不在 WKWebView 裡開彈窗），完成後把 Google 的 ID Token 交給網頁，由網頁向後端換成 session token（`GoogleDesktopSignIn.swift`）。

- Google 的回呼送到本機固定的 `127.0.0.1:53682`。這個 port 同一台電腦上的其他程式都連得到，所以登入網址帶一個這次專屬的隨機 `state`，殼只採用 `state` 相符、而且 `id_token` 是 JWT 形狀的請求，其他的略過並繼續等，直到 300 秒逾時；`state` 相符但沒有 token（使用者取消、Google 回報錯誤）就立即回報登入失敗。
- 登入網址另外帶 nonce：殼每次登入產生一個隨機原值，只留在 App 裡，網址帶的是它的 SHA-256。登入成功後殼把 token 連同原值交給網頁，後端確認雜湊對得上才換發 session，只拿到 token 的人換不到 session。雜湊算法要跟後端一字不差（`GoogleDesktopSignIn.hashedNonce` 對應後端 `auth_utils/auth.py` 的 `hashed_nonce`）。

### 殼只收自己頁面送來的訊息

網頁透過 `window.webkit.messageHandlers.<channel>` 請殼做事。這些 channel 掛在 `WKUserContentController` 上，每個 frame、每個彈出視窗都呼叫得到，所以 `WebView.swift` 處理每一則訊息前先確認三件事：是殼自己的那個 `WKWebView`、是最外層的 frame、來源跟殼載入的網址相同，不成立就略過。舊版 WebKit 回報的來源如果沒有主機名稱，退回比對 frame 自己的網址（`ShellSafety.isOwnPage`）。

反方向也一樣：殼交給網頁的字串（token、檔名、錯誤訊息）一律先用 JSON 編碼成 JavaScript 字串字面值再放進要執行的程式，自己跳脫字元只要漏一種，字串就會在預期之外的地方結束。

### 正式版收起開發用入口，只打開自己的頁面

- **開發用入口只在開發版生效**：`WEB_BASE_URL_OVERRIDE`、`WEB_API_BASE_OVERRIDE`、`OCR_SERVICE_DEV_PATH`、10.15 那包的 `ZHCNTOTW_TESSERACT_DIR`，以及 Safari 的網頁檢查器，只在 debug 編譯、而且不是打包好的 .app 時（例如 `swift run`）才有作用（`ShellSafety.developmentEntriesEnabled`）。這些入口能讓 App 連到別的後端、載入別的網頁、執行別的程式，檢查器還讀得到登入 session。打包腳本預設用 release 編譯，release 版裡根本沒有打開它們的程式路徑；萬一用 debug 打包，「是不是 .app」的判斷照樣把它們關掉。
- **只打開自己的頁面**：導覽只放行殼載入的來源、`about:`，以及自己頁面產生的 `blob:` 網址（`ShellSafety.isAllowedInAppNavigation`）。使用者自己點的 http(s) 連結交給系統瀏覽器，其他導覽直接擋下。這個殼沒有網址列，任何網站在這裡打開，使用者都分不出那是不是這個 App 的畫面。
- **不開新視窗**：`window.open()` 與 `target="_blank"` 一律不在 App 裡開。
- 網頁本身另外有 CSP。WebKit 的 `'self'` 不認自訂 scheme，CSP 裡要明寫 `zhcntotw:`。

### 版本號與強制更新

版本號只看 `Info.plist` 的 `CFBundleShortVersionString` 前兩碼（major/minor）。`ContentView.desktopURL()` 載入網頁時用 `appMajor`／`appMinor` 帶給網頁，網頁在開始每個 Stage 前問後端這個版本夠不夠新，過舊就擋下操作並導去下載頁。因為只比兩碼，每次發版都要升 minor（例如 2.4 → 2.5），不能用 2.4.1。

### 版本分流：11+ 與 10.15

分兩包，是因為 11+ 用的 OCR 服務依賴的推論引擎 onnxruntime，編譯出來的二進位檔最低就要 macOS 11.0，10.15 上跑不動任何 Python 寫的 OCR 引擎，這是硬限制。

- **11+**（根目錄 `Package.swift`，`platforms .v11`）：Stage 1 用內嵌的 `zh-cn-to-tw-ocr-service`（RapidOCR）。
- **10.15**（`Legacy/Package.swift`，`platforms .v10_15`）：Stage 1 改用內嵌的 Tesseract，不需要 OCR 服務，DMG 也小很多。

兩包是**兩個獨立的 SwiftPM package**，因為 SwiftPM 的 `platforms` 是整個 package 共用一份，沒辦法替單一 target 設部署目標。`Legacy/Sources/ZhCnToTwLegacy/` 底下大部分檔案是**符號連結**，指回 `Sources/ZhCnToTw/` 的同一份，只有兩個檔案是 10.15 專屬的：

- `App.swift`：SwiftUI 的 `App`／`Scene`／`WindowGroup` 要 macOS 11 才有，10.15 改用傳統的 `NSApplicationDelegate` + 手動建立 `NSWindow`，選單也手動組（含 Edit 選單，不然輸入框連 Cmd+C/V 都用不了）。
- `TesseractOCRManager.swift`：呼叫內嵌 Tesseract 的 OCR 實作。

共用的程式裡也有幾處要分開處理：

- `WKDownload` 要 macOS 11.3，相關方法放在 `@available(macOS 11.3, *)` 的 extension 裡，10.15 那包不會編到。10.15 改用只在這包註冊的 `legacyDownload` channel：網頁把檔案轉成 base64 送來，殼解碼寫進下載資料夾。
- 存檔前，檔名只取最後一段、只收 `.txt`／`.docx`，並確認目的地真的在下載資料夾這一層；`WKDownload` 的建議檔名也做同樣處理（`ShellSafety.downloadDestination`）。檔名最源頭是伺服器的回應，這個 App 只會產生這兩種檔案。
- `Image(systemName:)`、`.help(_:)` 要 11.0，用 `#available` 分兩支。
- `ContentView.swift` 用 `#if LEGACY_BUILD`（只有 `Legacy/Package.swift` 定義）算出 `osTier`（`"11+"` 或 `"10.15"`）帶給網頁，網頁據此決定強制更新查哪個分流、OCR 與下載走哪條路。

兩包用同一個 `CFBundleIdentifier`：使用者只會依自己的系統裝其中一包，對使用者來說就是同一個 App。代價是同一台機器上兩包會共用資料、後裝的會蓋掉先裝的，不能並排比較。

#### 10.15 的 OCR 為什麼是 Tesseract

10.15 的 Apple Vision framework 只有第一版辨識模型，只認得英文。指定中文不會報錯，會默默把中文辨識成英文字母；在新系統上測試完全看不出來，因為新系統的 Vision 支援中文。部署目標壓低只保證 API 存在，不保證 API 的能力一樣，所以 10.15 改用內嵌的 Tesseract，辨識能力不再依賴系統版本。

- Tesseract 與 Leptonica 由 `packaging/build_tesseract_10_15.sh` 從原始碼編譯（版本與 SHA-256 釘在腳本裡），都編成靜態、關掉外部影像格式與網路功能，成品只依賴系統的 `libSystem`、`libc++`，最低系統 10.15，腳本最後會自動檢查。只編 x86_64：跑 10.15 的 Mac 一定是 Intel。
- 模型用 `tessdata_fast` 的 `chi_sim`。`tessdata_best` 品質幾乎一樣但慢兩三倍。辨識品質比 11+ 的 RapidOCR 差，乾淨的掃描接近，手機拍的歪斜頁面差比較多。
- Tesseract 會在中文字之間插入空格，`TesseractOCRManager.cleanUp` 會拿掉中文字之間的空格，英文單字之間的不動。辨識結果中文少於兩成時，在進度紀錄裡顯示警告。
- 網頁送來的 dpi 先夾在 100–400 之間再交給 PDFKit 畫圖：值是網頁給的，太大會畫出一張巨大的點陣圖、吃掉好幾 GB 記憶體。
- 10.15 那包自己畫 PDF（`TesseractOCRManager.swift`），一頁最多 4,000 萬像素，超過就降低那一頁的解析度並寫進紀錄；而且辨識到哪一頁才畫哪一頁，整本書的圖不會同時留在記憶體裡。

#### 10.15 那包的日誌檔

從 Finder 打開的 App，`print()` 的內容不會出現在任何地方。10.15 那包啟動時如果 stdout 不是終端機，會把 stdout、stderr 接到 `~/Library/Logs/ZhCnToTw/app.log`（超過 5 MB 換成 `app.log.1`），內容包括網頁載入狀態、網頁 console 轉送、每一頁 OCR 的耗時與錯誤。11+ 那包還沒有這個機制。

### 已知限制

- **刻意不做程式碼簽章與公證**：需要付費的 Apple Developer 帳號。使用者第一次打開會被 Gatekeeper 擋下，DMG 裡附的 `dmg-readme.txt` 說明怎麼在系統設定裡允許。
- 沒有自動化 CI，打包與發布都在本機手動進行。
- 10.15 那包沒有在真正的 macOS 10.15 上完整驗證過：開發用的 Apple Silicon Mac 跑不了 10.15 的虛擬機，只確認過在新系統上能裝、能開、能跑 OCR。
- 11+ 那包沒有日誌檔。

---

# 架設 SOP / Setup Guide

## 需求

- 一台 macOS 11.3 以上的 Mac，裝好 Xcode（含 Swift 5.9 以上的工具鏈）。
- 打包 11+ 那包：先照 `zh-cn-to-tw-ocr-service` 的 README 打包出 `dist/zh-cn-to-tw-ocr-service/`。沒有的話 App 還是能開，只是 Stage 1 會顯示 OCR 服務啟動失敗。
- 打包 10.15 那包：要有 `cmake`、`ninja`：

  ```bash
  brew install cmake ninja
  ```

  第一次打包時會下載原始碼、編譯 Tesseract（約 3 分鐘），成品快取在 `Legacy/.build/tesseract/`，之後不重編。
- 這個 repo 要放在 meta-repo `zh-cn-to-tw` 底下，打包腳本會從旁邊的 `../zh-cn-to-tw-web/`、`../zh-cn-to-tw-ocr-service/` 複製檔案。

## 打包成 .app

兩包是兩個獨立的 SwiftPM package，各自一支腳本：

```bash
cd zh-cn-to-tw-mac
bash packaging/build_app_11_plus.sh release
```

```bash
bash packaging/build_app_10_15.sh release
```

各自會：

1. `swift build` 編出執行檔（10.15 用 `--package-path Legacy`）。
2. 組出 `.app` 結構（對應的 `Info.plist`／`Info-10-15.plist`、圖示）。
3. 11+ 那包把 `../zh-cn-to-tw-ocr-service/dist/zh-cn-to-tw-ocr-service/` 複製進 `Resources/ocr-service/`（可用 `OCR_SERVICE_DIST_DIR` 改路徑）；10.15 那包改放 Tesseract。
4. 把 `../zh-cn-to-tw-web/` 的 `index.html` 與 `assets/`、`css/`、`js/` 複製進 `Resources/web/`（可用 `WEB_SRC_DIR` 改路徑）。缺任何一個就中止，少了 App 會整頁空白。

完成後打開來試：

```bash
open .build/繁化助手.app
```

```bash
open Legacy/.build/繁化助手.app
```

## 打包成 .dmg

一次從原始碼重新編譯、組裝兩包 `.app`，再封成兩個 DMG：

```bash
bash packaging/build_dmg_all.sh release
```

只想把已經存在的 `.app` 封成 DMG（原始碼沒變，只是重測安裝流程）時，用單包的腳本，它們**不會**重新編譯，也不會重新複製網頁：

```bash
bash packaging/build_dmg_11_plus.sh release
```

```bash
bash packaging/build_dmg_10_15.sh release
```

DMG 的檔名由 `.app` 裡 `Info.plist` 的版本號決定，放在 `dist/繁化助手-<版本>-11+.dmg`／`dist/繁化助手-<版本>-10.15.dmg`。DMG 裡有 `.app`、指向 `/Applications` 的捷徑、`dmg-readme.txt`（Gatekeeper 擋下時怎麼允許）、`解除安裝.command`。打開 DMG 會看到跟使用者一樣的安裝畫面。

要連同 OCR 服務一起從頭重建，用 meta-repo 根目錄的 `build_mac_dmg.sh`：它會清掉兩包的 `.build/`、同步 OCR 服務的 venv、重新打包 OCR 服務並實際啟動一次確認 `/health` 正常、逐檔檢查最低系統版本，再呼叫 `build_dmg_all.sh`。

## 開發版

開發時可以不打包，直接用 `swift run` 執行。開發版沒有內嵌網頁與 OCR 服務，通常把下面三個變數一起設（只在 `swift run` 這種開發版有作用，打包好的 .app 一律忽略）：

| 變數 | 說明 |
|---|---|
| `WEB_BASE_URL_OVERRIDE` | 不載入內嵌的網頁，改載入這個網址（例如 `python3 -m http.server` 開的本機網址），前端改完不用重新打包 |
| `WEB_API_BASE_OVERRIDE` | 預設一律連正式的後端，這個變數可以改連本機後端 |
| `OCR_SERVICE_DEV_PATH` | 指到本機打包好的 `zh-cn-to-tw-ocr-service` 執行檔 |
| `ZHCNTOTW_TESSERACT_DIR` | 只有 10.15 那包：指到 `Legacy/.build/tesseract/current` |

```bash
WEB_BASE_URL_OVERRIDE=http://localhost:8123/index.html WEB_API_BASE_OVERRIDE=http://localhost:5001 OCR_SERVICE_DEV_PATH=../zh-cn-to-tw-ocr-service/dist/zh-cn-to-tw-ocr-service/zh-cn-to-tw-ocr-service swift run
```

開發版會打開網頁檢查器（macOS 13.3 以上），可以用 Safari 的「開發」選單看網路請求、DOM、在主控台下指令。要看殼的診斷訊息，把 stdout 導到檔案：

```bash
.build/繁化助手.app/Contents/MacOS/ZhCnToTw > app.log 2>&1 &
tail -f app.log
```

---

# English

## Script Murder Mystery Traditionalization Assistant — macOS Desktop Shell

A macOS desktop app built with Swift/SwiftUI + WKWebView that wraps the [`zh-cn-to-tw-web`](https://github.com/beethoreven/zh-cn-to-tw-web) frontend and embeds [`zh-cn-to-tw-ocr-service`](https://github.com/beethoreven/zh-cn-to-tw-ocr-service) as its local OCR engine. This document has two independent parts:

- **[Project Report](#project-report)**: what the shell is responsible for, why it is designed this way, and why there are separate 11+ and 10.15 builds.
- **[Setup Guide](#setup-guide)**: steps to build the .app and .dmg from source.

The two parts are deliberately separate; the report is background, the guide is the manual.

---

## Project Report

### What This Is

OCR must run on the user's own computer (Render's free tier, where the backend lives, cannot handle PaddleOCR; see the `zh-cn-to-tw-backend` README), so the tool needs a double-clickable app bundling the local OCR service with the web frontend. The shell contains almost no business logic and does three things: load the web frontend, start and stop the local OCR subprocess when needed, and handle things like Google sign-in that need help from the system.

### System Architecture

```
zh-cn-to-tw/                     ← meta-repo, local development entry point, not deployed
├── zh-cn-to-tw-backend/         ← backend API, deployed to Render (Flask)
├── zh-cn-to-tw-web/             ← frontend, copied into the app when packaging
├── zh-cn-to-tw-mac/             ← this repo: macOS shell
├── zh-cn-to-tw-windows/         ← Windows shell (WPF + WebView2)
└── zh-cn-to-tw-ocr-service/     ← local OCR service, copied into the 11+ build when packaging
```

The packaged app:

```
繁化助手.app/
├── Contents/MacOS/ZhCnToTw          ← the executable built from this repo
└── Contents/Resources/
    ├── web/                          ← zh-cn-to-tw-web static files
    ├── ocr-service/                  ← zh-cn-to-tw-ocr-service PyInstaller output (11+)
    └── tesseract/                    ← bundled Tesseract and Chinese model (10.15)
```

At launch the app only loads the page and gets the OCR service manager ready; it does not start the OCR service.

### The Page Loads from a Fixed Origin

`localStorage` (where sign-in state lives) is separated by origin. Serving the page from a local HTTP server would give a different port on every launch, so every launch would be a new origin and users would have to sign in each time. The shell therefore loads the page from the custom scheme `zhcntotw://app`, with `WebAssetSchemeHandler` in `WebView.swift` serving files from `Resources/web/`, so the origin never changes. `file://` is not used because its origin is `"null"` and the page's ES modules would be blocked by CORS.

This way the shell needs no local backend at all, and the app contains no database or LLM credentials.

### A Few WKWebView Traps

- **Navigation failures leave no trace**: without `didFail*` / `didFinish` in the `WKNavigationDelegate`, a failed load is just a blank area with no exception or log. These methods stay permanently to print diagnostics.
- **stdout is fully buffered when it is not a terminal**: redirected to a file or pipe, `print()` output may never appear. `applicationDidFinishLaunching` turns buffering off with `setvbuf` first thing.
- **The page process can be killed on its own**: pages actually run in a separate Web Content process, which the system may kill under memory pressure or after long idleness; the app does not crash, the area just goes blank and reload cannot recover it. So there are three layers:
  1. While work runs, `SystemActivityGuard` (`ProcessInfo.beginActivity` with `.idleSystemSleepDisabled`) asks the system not to sleep.
  2. When the system is about to sleep (`NSWorkspace.willSleepNotification`), the shell calls the page's `window.__attemptAutoSaveBeforeSleep()` to save results not yet downloaded. This is best-effort; the notification cannot really delay sleep.
  3. When `webViewWebContentProcessDidTerminate` fires, the shell does not retry on a WKWebView that may be unstable; it tears it down and shows a native message, and only when the user reloads is a brand-new WKWebView created.

### OCR Service Lifecycle

With its models loaded the OCR service holds about 400 MB, yet only Stage 1's OCR step needs it, so control is left entirely to the page: `WebView.swift` registers an `ocrService` channel, the page sends `{action: "start"}` right before sending a PDF and `{action: "stop"}` once OCR ends.

- The service's port is assigned by the system each time. When the service starts or stops, `OCRServiceManager` writes the latest port (or `null`) straight into the page's `window.__OCR_PORT__`, deliberately without changing the URL and reloading (which would lose work in progress).
- The `readabilityHandler` reading the subprocess's stdout must be removed once the subprocess ends (EOF); otherwise it is called endlessly and maxes out the CPU.
- A subprocess-exit callback must first check that it belongs to the current process, so a late callback from an old process cannot overwrite the new one's state.
- On first launch macOS checks the hundreds of executables inside the service, which can take a minute or two; the shell waits up to 180 seconds per attempt, for at most two attempts.

### Google Sign-in

OAuth is completed in the system browser (no pop-up inside WKWebView), and Google's ID Token is then handed to the page, which exchanges it with the backend for a session token (`GoogleDesktopSignIn.swift`).

- Google's callback goes to the fixed local address `127.0.0.1:53682`. Any program on the same computer can connect to that port, so the sign-in URL carries a random `state` unique to this sign-in, and the shell only accepts a request whose `state` matches and whose `id_token` is JWT-shaped; others are skipped while it keeps waiting, up to a 300-second timeout. A matching `state` without a token (the user cancelled, or Google reported an error) fails the sign-in immediately.
- The sign-in URL also carries a nonce: the shell generates a random raw value for each sign-in and keeps it inside the app, while the URL carries its SHA-256. After sign-in the shell hands the token and the raw value to the page, and the backend issues a session only if the hash matches, so someone who only obtains the token cannot get a session. The hashing must match the backend exactly (`GoogleDesktopSignIn.hashedNonce` corresponds to `hashed_nonce` in the backend's `auth_utils/auth.py`).

### The Shell Only Accepts Messages from Its Own Page

The page asks the shell to do things through `window.webkit.messageHandlers.<channel>`. These channels hang off the `WKUserContentController`, reachable from every frame and every pop-up, so before handling any message `WebView.swift` checks three things: it comes from the shell's own `WKWebView`, from the top frame, and from the same origin the shell loaded; otherwise it is ignored. If an older WebKit reports an origin without a host, it falls back to comparing the frame's own URL (`ShellSafety.isOwnPage`).

The other direction is just as careful: strings the shell hands the page (tokens, file names, error messages) are always JSON-encoded into JavaScript string literals before being placed in the code to run; escaping by hand, missing a single character would end the string in an unexpected place.

### Release Builds Close Developer Entry Points and Open Only Their Own Page

- **Developer entry points work only in development builds**: `WEB_BASE_URL_OVERRIDE`, `WEB_API_BASE_OVERRIDE`, `OCR_SERVICE_DEV_PATH`, the 10.15 build's `ZHCNTOTW_TESSERACT_DIR`, and Safari's Web Inspector take effect only in a debug build that is not a packaged .app (e.g. `swift run`) (`ShellSafety.developmentEntriesEnabled`). These entry points can make the app connect to another backend, load another page or run another program, and the inspector can read the sign-in session. The packaging scripts build in release by default, and release builds contain no code path that opens them; even if someone packages a debug build, the "is this a .app" check still closes them.
- **Only its own page opens**: navigation is allowed only to the origin the shell loaded, `about:`, and `blob:` URLs created by its own page (`ShellSafety.isAllowedInAppNavigation`). http(s) links the user clicks go to the system browser; any other navigation is blocked. The shell has no address bar, so if any website opened inside it, users could not tell whether it was this app's screen.
- **No new windows**: `window.open()` and `target="_blank"` never open inside the app.
- The page also has its own CSP. WebKit's `'self'` does not cover custom schemes, so the CSP must list `zhcntotw:` explicitly.

### Version Numbers and Forced Updates

Only the first two parts (major/minor) of `CFBundleShortVersionString` in `Info.plist` count. `ContentView.desktopURL()` passes them to the page as `appMajor` / `appMinor`, and before each stage the page asks the backend whether this version is new enough, blocking the action and pointing to the download page if not. Because only two parts are compared, every release must bump the minor (e.g. 2.4 → 2.5); 2.4.1 cannot be used.

### Version Tiers: 11+ and 10.15

There are two builds because onnxruntime, the inference engine behind the 11+ OCR service, ships binaries requiring at least macOS 11.0, so no Python OCR engine can run on 10.15 — a hard limit.

- **11+** (root `Package.swift`, `platforms .v11`): Stage 1 uses the bundled `zh-cn-to-tw-ocr-service` (RapidOCR).
- **10.15** (`Legacy/Package.swift`, `platforms .v10_15`): Stage 1 uses a bundled Tesseract instead, needs no OCR service, and has a much smaller DMG.

They are **two separate SwiftPM packages**, because SwiftPM's `platforms` applies to a whole package and a single target cannot have its own deployment target. Most files under `Legacy/Sources/ZhCnToTwLegacy/` are **symlinks** to the same files in `Sources/ZhCnToTw/`; only two are specific to 10.15:

- `App.swift`: SwiftUI's `App` / `Scene` / `WindowGroup` require macOS 11, so 10.15 uses a classic `NSApplicationDelegate` with a manually created `NSWindow` and a hand-built menu (including an Edit menu, or text fields would not even get Cmd+C/V).
- `TesseractOCRManager.swift`: the OCR implementation that calls the bundled Tesseract.

The shared code also handles a few differences:

- `WKDownload` requires macOS 11.3, so its methods sit in an `@available(macOS 11.3, *)` extension the 10.15 build never compiles. 10.15 uses a `legacyDownload` channel registered only in that build: the page sends the file as base64 and the shell decodes and writes it to the Downloads folder.
- Before saving, only the last segment of the file name is kept, only `.txt` / `.docx` are accepted, and the destination is confirmed to be directly in the Downloads folder; `WKDownload`'s suggested names get the same treatment (`ShellSafety.downloadDestination`). The name ultimately comes from the server's response, and this app only ever produces those two types.
- `Image(systemName:)` and `.help(_:)` require 11.0 and are split with `#available`.
- `ContentView.swift` uses `#if LEGACY_BUILD` (defined only by `Legacy/Package.swift`) to compute `osTier` (`"11+"` or `"10.15"`) and passes it to the page, which uses it to pick the forced-update build and the OCR and download paths.

Both builds share one `CFBundleIdentifier`: users install only the one for their system, so to them it is the same app. The cost is that on one machine the two builds share data and the later install replaces the earlier one, so they cannot be compared side by side.

#### Why 10.15 OCR Uses Tesseract

On 10.15, Apple's Vision framework has only its first recognition model, which reads English only. Asking for Chinese does not fail; it silently recognises Chinese as English letters, and testing on a newer system shows nothing wrong, because newer Vision supports Chinese. Lowering the deployment target only guarantees an API exists, not that it is equally capable, so 10.15 uses a bundled Tesseract whose ability does not depend on the OS version.

- Tesseract and Leptonica are built from source by `packaging/build_tesseract_10_15.sh` (versions and SHA-256 pinned in the script), both static with external image formats and networking turned off; the result depends only on the system's `libSystem` and `libc++` with a minimum OS of 10.15, which the script checks at the end. Only x86_64 is built: a Mac running 10.15 is always Intel.
- The model is `chi_sim` from `tessdata_fast`; `tessdata_best` is almost the same quality but two to three times slower. Recognition is worse than RapidOCR on 11+: close on clean scans, noticeably worse on skewed phone photos.
- Tesseract inserts spaces between Chinese characters; `TesseractOCRManager.cleanUp` removes spaces between Chinese characters and leaves spaces between English words. If less than 20% of the result is Chinese, a warning appears in the progress log.
- The dpi the page sends is clamped to 100–400 before PDFKit renders: the value comes from the page, and a huge one would render a giant bitmap eating several GB of memory.
- The 10.15 build renders PDFs itself (`TesseractOCRManager.swift`): at most 40 million pixels per page, lowering that page's resolution beyond it and noting it in the log. Pages are rendered one at a time, so a whole book is never held in memory at once.

#### The 10.15 Build's Log File

For an app opened from Finder, `print()` output goes nowhere. At launch, if stdout is not a terminal, the 10.15 build sends stdout and stderr to `~/Library/Logs/ZhCnToTw/app.log` (rotated to `app.log.1` above 5 MB), including page load status, forwarded page console messages, and each page's OCR time and errors. The 11+ build does not have this yet.

### Known Limitations

- **Code signing and notarisation are deliberately skipped**: they require a paid Apple Developer account. Gatekeeper blocks the app on first launch; the `dmg-readme.txt` inside the DMG explains how to allow it in System Settings.
- There is no automated CI; building and releasing are done by hand on a local machine.
- The 10.15 build has not been fully verified on a real macOS 10.15: the Apple Silicon development Mac cannot run a 10.15 virtual machine, so it has only been confirmed to install, open and run OCR on a newer system.
- The 11+ build has no log file.

---

# Setup Guide

## Requirements

- A Mac on macOS 11.3 or later with Xcode (Swift 5.9 or later toolchain).
- For the 11+ build: first package `dist/zh-cn-to-tw-ocr-service/` as described in the `zh-cn-to-tw-ocr-service` README. Without it the app still opens, but Stage 1 reports that the OCR service failed to start.
- For the 10.15 build: `cmake` and `ninja`:

  ```bash
  brew install cmake ninja
  ```

  The first build downloads the sources and compiles Tesseract (about 3 minutes); the result is cached in `Legacy/.build/tesseract/` and not rebuilt afterwards.
- This repo must sit inside the meta-repo `zh-cn-to-tw`; the packaging scripts copy files from the neighbouring `../zh-cn-to-tw-web/` and `../zh-cn-to-tw-ocr-service/`.

## Building the .app

The two builds are separate SwiftPM packages, each with its own script:

```bash
cd zh-cn-to-tw-mac
bash packaging/build_app_11_plus.sh release
```

```bash
bash packaging/build_app_10_15.sh release
```

Each one:

1. Runs `swift build` (10.15 uses `--package-path Legacy`).
2. Assembles the `.app` (the matching `Info.plist` / `Info-10-15.plist`, icon).
3. For 11+, copies `../zh-cn-to-tw-ocr-service/dist/zh-cn-to-tw-ocr-service/` into `Resources/ocr-service/` (override with `OCR_SERVICE_DIST_DIR`); the 10.15 build adds Tesseract instead.
4. Copies `index.html` and `assets/`, `css/`, `js/` from `../zh-cn-to-tw-web/` into `Resources/web/` (override with `WEB_SRC_DIR`). If any is missing it stops, since the app would show a blank page.

Then open it to try:

```bash
open .build/繁化助手.app
```

```bash
open Legacy/.build/繁化助手.app
```

## Building the .dmg

To rebuild and assemble both `.app`s from source and wrap them into two DMGs in one go:

```bash
bash packaging/build_dmg_all.sh release
```

To wrap an existing `.app` into a DMG (source unchanged, just retesting installation), use the single-build scripts; they do **not** recompile or recopy the frontend:

```bash
bash packaging/build_dmg_11_plus.sh release
```

```bash
bash packaging/build_dmg_10_15.sh release
```

The DMG name comes from the version in the `.app`'s `Info.plist`, at `dist/繁化助手-<version>-11+.dmg` / `dist/繁化助手-<version>-10.15.dmg`. Each DMG contains the `.app`, a shortcut to `/Applications`, `dmg-readme.txt` (how to allow the app when Gatekeeper blocks it) and `解除安裝.command`. Opening the DMG shows the same install window users see.

To rebuild everything including the OCR service, use `build_mac_dmg.sh` at the meta-repo root: it clears both builds' `.build/`, syncs the OCR service's venv, repackages the OCR service and starts it once to confirm `/health`, checks every file's minimum OS version, then calls `build_dmg_all.sh`.

## Development Build

During development you can skip packaging and run with `swift run`. A development build has no embedded page or OCR service, so the three variables below are usually set together (they only work in a development build such as `swift run`; packaged .apps always ignore them):

| Variable | Description |
|---|---|
| `WEB_BASE_URL_OVERRIDE` | load this address instead of the embedded page (e.g. a local `python3 -m http.server`), so frontend changes need no repackaging |
| `WEB_API_BASE_OVERRIDE` | the production backend is used by default; this switches to a local backend |
| `OCR_SERVICE_DEV_PATH` | points at a locally packaged `zh-cn-to-tw-ocr-service` executable |
| `ZHCNTOTW_TESSERACT_DIR` | 10.15 build only: points at `Legacy/.build/tesseract/current` |

```bash
WEB_BASE_URL_OVERRIDE=http://localhost:8123/index.html WEB_API_BASE_OVERRIDE=http://localhost:5001 OCR_SERVICE_DEV_PATH=../zh-cn-to-tw-ocr-service/dist/zh-cn-to-tw-ocr-service/zh-cn-to-tw-ocr-service swift run
```

Development builds enable the Web Inspector (macOS 13.3 and later); use Safari's Develop menu to inspect network requests and the DOM and run commands in the console. To see the shell's diagnostics, redirect stdout to a file:

```bash
.build/繁化助手.app/Contents/MacOS/ZhCnToTw > app.log 2>&1 &
tail -f app.log
```
