import Foundation
import PDFKit
import AppKit

/// 10.15 分流的 Stage 1 OCR 實作——呼叫 App 內嵌的 Tesseract 執行檔
/// （`Resources/tesseract/`，由 packaging/build_tesseract_10_15.sh 編譯），
/// 不透過 zh-cn-to-tw-ocr-service 那支 Python service。
///
/// 為什麼不是 11+ 用的 RapidOCR：它底層的 onnxruntime 編譯二進位檔
/// `minos` 寫死 11.0（`otool -l` 查證過），10.15 上跑不動。
///
/// 為什麼不再用 Apple Vision framework（2.0（含）以前的做法）：10.15 的 Vision
/// 只有 `VNRecognizeTextRequestRevision1`，SDK 標頭寫明「only supports
/// English」，支援中文的 Revision2 要 macOS 11。設
/// `recognitionLanguages = ["zh-Hans", "zh-Hant"]` 不會報錯，Vision 會默默
/// 改用英文模型，中文字全部被辨識成英文字母（2026-11 實機回報的「亂碼」）。
/// 當初在新系統上測試時看起來完全正常，是因為新系統的 Vision 預設用
/// Revision3，有中文——部署目標壓低只保證 API 存在，不保證 API 的能力
/// 一樣。
///
/// 跟 OCRServiceManager（11+ 那包用的、管 Python HTTP service 的那個
/// 類別）不共用程式碼：這裡每一頁直接跑一次 tesseract 命令列、讀
/// stdout，沒有 port、沒有 token 交握、沒有常駐行程。
///
/// 進度回報的欄位形狀（phase/currentPage/totalPages/logs/status/pages/
/// layout/error）刻意跟 zh-cn-to-tw-ocr-service 的 job 狀態對齊——前端
/// （zh-cn-to-tw-web 的 js/stages/ocr.js）用同一套 UI 邏輯顯示進度，只有
/// 「資料從哪裡來」不同（HTTP 輪詢 vs. message channel 推播）。訊息通道
/// 的名字 `visionOcr`、`__visionOcrProgress` 是 Vision 時代留下的名稱，
/// 前端跟殼一起打包發布，改名不會有新舊版相容問題，但要兩個 repo 同時
/// 改，這次沒有動。
final class TesseractOCRManager {
    /// 跟 ocr_utils/cover_detect.py 的門檻值對齊（zh-cn-to-tw-ocr-service
    /// 的 configs/config.py 預設值），不要自己另外訂一套，不然同一份
    /// PDF 在兩個分流上可能得出不一致的封面判定。
    private static let coverDarkRatioThreshold = 0.35
    private static let coverSaturationThreshold = 20.0
    private static let coverRelativeMargin = 1.5

    /// 一頁最多畫成幾個像素，超過就降低那一頁的解析度。只限制 dpi 不夠：頁面的
    /// 尺寸是 PDF 自己寫的，幾百 bytes 的檔案就能宣告一頁好幾公尺見方，用 200 dpi
    /// 畫要十幾 GB 記憶體。4,000 萬像素大於 A3 用 400 dpi（約 3,100 萬），正常的
    /// 頁面不受影響。跟 zh-cn-to-tw-ocr-service 的 PDF_RENDER_MAX_PAGE_PIXELS 一致。
    static let maxPagePixels: CGFloat = 40_000_000

    /// 這一頁實際要用的解析度，見 maxPagePixels。pageSize 的單位是 1/72 英寸。
    static func pageDPI(_ pageSize: CGSize, wanted: Int) -> Int {
        let scale = CGFloat(wanted) / 72
        let pixels = pageSize.width * pageSize.height * scale * scale
        guard pixels > maxPagePixels else { return wanted }
        return max(1, Int((CGFloat(wanted) * (maxPagePixels / pixels).squareRoot()).rounded(.down)))
    }

    private let workQueue = DispatchQueue(label: "com.beethoreven.zh-cn-to-tw.tesseract-ocr", qos: .userInitiated)

    /// 開始一份 OCR 工作。整段跑在背景 queue，`onUpdate` 每個階段/每頁
    /// 都會呼叫一次（背景 thread 呼叫，呼叫端自己決定要不要跳回主
    /// thread——這裡呼叫端是 WebView.Coordinator，會在裡面跳回主 thread
    /// 才動 WKWebView）。
    ///
    /// 回傳的 dict 形狀直接對應 zh-cn-to-tw-ocr-service 的 job 狀態欄位：
    /// `phase`（"preparing"/"ocr"）、`currentPage`、`totalPages`、`logs`
    /// （目前累積的完整陣列，不是只有新增的那幾行——跟 Python 那邊
    /// `_update_job(job_id, logs=list(logs))` 的做法一致）、`status`
    /// （"running"/"done"/"failed"）、`pages` 與 `layout`（完成時才有）、
    /// `error`（失敗時才有）。
    func startJob(
        pdfData: Data,
        dpi: Int,
        detectCover: Bool,
        splitLeftRight: Bool,
        onUpdate: @escaping ([String: Any]) -> Void
    ) {
        workQueue.async {
            var logs: [String] = []
            func log(_ message: String) {
                logs.append(message)
                onUpdate(["phase": "preparing", "status": "running", "logs": logs])
            }

            // 先確認引擎在，再開始轉圖片：缺檔時直接明確失敗，不要跑完一長串
            // 前置步驟才發現，更不能產出一份空白或亂碼的結果。
            let engine: Engine
            do {
                engine = try Engine.locate()
            } catch {
                print("[tesseract-ocr] 找不到 OCR 引擎：\(error)")
                onUpdate(["status": "failed", "error": "\(error)"])
                return
            }
            print("[tesseract-ocr] 引擎：\(engine.executable.path)")
            log("OCR 引擎：Tesseract（簡體中文模型）")

            guard let document = PDFDocument(data: pdfData) else {
                onUpdate(["status": "failed", "error": "無法讀取 PDF 檔案"])
                return
            }

            // 只先記下有哪些頁，要辨識到哪一頁才畫哪一頁：一頁 A4 用 200 dpi 就要
            // 十幾 MB，整本書幾百頁同時留在記憶體裡，舊機器撐不住。
            let pageIndexes = (0..<document.pageCount).filter { index in
                guard let size = document.page(at: index)?.bounds(for: .mediaBox).size else { return false }
                return size.width > 0 && size.height > 0
            }
            func render(_ position: Int) -> CGImage? {
                guard let page = document.page(at: pageIndexes[position]) else { return nil }
                let size = page.bounds(for: .mediaBox).size
                let actual = Self.pageDPI(size, wanted: dpi)
                if actual != dpi {
                    let note = "PDF 第 \(pageIndexes[position] + 1) 頁的尺寸太大，解析度從 \(dpi) 降到 \(actual)，這一頁請對照原檔確認"
                    // 封面偵測與辨識各畫一次，同一句只記一次
                    if !logs.contains(note) { logs.append(note) }
                }
                // PDF 預設 72 DPI，換算縮放倍率，跟
                // zh-cn-to-tw-ocr-service/ocr_utils/pdf_to_images.py 的 zoom 邏輯一致。
                let scale = CGFloat(actual) / 72
                let target = CGSize(width: size.width * scale, height: size.height * scale)
                return page.thumbnail(of: target, for: .mediaBox)
                    .cgImage(forProposedRect: nil, context: nil, hints: nil)
            }

            var totalPages = pageIndexes.count
            var startIndex = 0

            if !detectCover {
                log("「偵測首頁是否為封面」已關閉，略過封面偵測")
            } else if totalPages < 2 {
                log("PDF 只有 \(totalPages) 頁，略過封面偵測")
            } else if let result = autoreleasepool(invoking: { () -> CoverResult? in
                guard let first = render(0), let reference = render(1) else { return nil }
                return Self.evaluateCoverPage(first: first, reference: reference)
            }) {
                log(
                    "封面偵測：首頁墨水覆蓋率=\(String(format: "%.2f", result.darkRatio))、"
                        + "飽和度=\(String(format: "%.1f", result.saturation))"
                        + "（門檻分別為 \(Self.coverDarkRatioThreshold)、\(Self.coverSaturationThreshold)）；"
                        + "參考頁（第 2 頁）墨水覆蓋率=\(String(format: "%.2f", result.referenceDarkRatio))、"
                        + "飽和度=\(String(format: "%.1f", result.referenceSaturation))"
                        + "（相對倍數門檻 \(Self.coverRelativeMargin)）"
                        + " → 判定\(result.isCover ? "為封面" : "不是封面")"
                )
                if result.isCover {
                    startIndex = 1
                    totalPages -= 1
                    log("首頁已自動移除，不列入 OCR 範圍；如果判斷錯誤，請關閉「偵測首頁是否為封面」開關重新處理")
                }
            }

            // 刻意排在封面偵測之後：封面偵測比對的是原始的第 1、2 張，要先決定
            // 整張封面拿不拿掉，剩下的才切成左右兩頁。跟
            // zh-cn-to-tw-ocr-service/app.py 的 _run_local_ocr_job 順序一致。
            let sheetCount = totalPages
            if splitLeftRight {
                log("「切割左右頁格式」已開啟，\(totalPages) 張將切割成 \(totalPages * 2) 頁")
                totalPages *= 2
            }

            onUpdate(["phase": "ocr", "status": "running", "logs": logs, "totalPages": totalPages, "currentPage": 0])

            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("zhcntotw-ocr-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            } catch {
                onUpdate(["status": "failed", "error": "無法建立 OCR 暫存資料夾：\(error)"])
                return
            }
            defer { try? FileManager.default.removeItem(at: workDir) }

            var pages: [String] = []
            // 每一頁的版面（每一行在頁面上的位置），後端 Stage 1 靠它用程式判斷
            // 頁首頁碼、接行與分段（見 zh-cn-to-tw-backend 的
            // pipeline/layout_join.py），跟 pages 一頁對一頁。欄位跟
            // zh-cn-to-tw-ocr-service 的 job 回傳的 layout 一樣。
            var layout: [[String: Any]] = []
            for sheet in 0..<sheetCount {
                // 這個 queue 上沒有人會清 autorelease 的物件，不自己包一層的話，每一頁的
                // 圖都要等整份做完才釋放。
                let failure: Error? = autoreleasepool {
                    do {
                        guard let image = render(startIndex + sheet) else {
                            // 少一頁不該讓整本書都沒有結果，但也不能默默跳過：留一頁空白，
                            // 並告訴使用者是哪一頁
                            logs.append("PDF 第 \(pageIndexes[startIndex + sheet] + 1) 頁畫不出來，這一頁沒有內容，請對照原檔確認")
                            for side in 0..<(splitLeftRight ? 2 : 1) {
                                pages.append("")
                                layout.append([
                                    "w": 1, "h": 1, "pdf_page": pageIndexes[startIndex + sheet] + 1,
                                    "half": splitLeftRight ? (side == 0 ? "left" : "right") : NSNull(), "lines": [],
                                ] as [String: Any])
                            }
                            return nil
                        }
                        for (side, part) in (splitLeftRight ? Self.splitLeftRight(image) : [image]).enumerated() {
                            let started = Date()
                            let result = try engine.recognize(part, workDir: workDir)
                            pages.append(result.text)
                            // PDF 的頁碼：封面被拿掉時差一頁，切割左右頁時兩頁對應同一張
                            // （跟 zh-cn-to-tw-ocr-service/app.py 的算法一致）
                            var half: Any = NSNull()
                            if splitLeftRight { half = side == 0 ? "left" : "right" }
                            layout.append([
                                "w": part.width, "h": part.height, "pdf_page": pageIndexes[startIndex + sheet] + 1,
                                "half": half, "lines": result.lines,
                            ])
                            print("[tesseract-ocr] 第 \(pages.count)/\(totalPages) 頁完成，\(String(format: "%.1f", Date().timeIntervalSince(started))) 秒，\(result.text.count) 字")
                            onUpdate([
                                "phase": "ocr", "status": "running", "logs": logs,
                                "totalPages": totalPages, "currentPage": pages.count,
                            ])
                        }
                        return nil
                    } catch {
                        return error
                    }
                }
                if let failure {
                    print("[tesseract-ocr] 第 \(pages.count + 1) 頁失敗：\(failure)")
                    onUpdate(["status": "failed", "error": "OCR 處理失敗（第 \(pages.count + 1) 頁）：\(failure)"])
                    return
                }
            }

            // 結果幾乎沒有中文字，多半是引擎或模型出了問題（或 PDF 本身就不是
            // 中文），不擋下結果，但要讓使用者在畫面上看得到，不要再出現
            // 「看起來成功、其實整份亂碼」的情況。
            let joined = pages.joined()
            let visible = joined.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
            let han = visible.filter { Self.isHan($0) }
            if visible.count >= 50, Double(han.count) / Double(visible.count) < 0.2 {
                logs.append("⚠️ 辨識結果幾乎沒有中文字（中文 \(han.count) 字／全部 \(visible.count) 字），請確認 PDF 內容，或把結果檔與原始 PDF 回報給開發者")
            }
            print("[tesseract-ocr] 完成：\(pages.count) 頁，中文 \(han.count) 字／全部 \(visible.count) 字")

            onUpdate(["status": "done", "logs": logs, "pages": pages, "layout": layout])
        }
    }

    // MARK: - 切割左右頁

    /// 從正中間切開，回傳 [左半, 右半]——左頁是前一頁、右頁是後一頁。跟
    /// zh-cn-to-tw-ocr-service/ocr_utils/pdf_to_images.py 的
    /// split_left_right_pages 切法一致（奇數寬度時多出來那一欄歸右半）。
    /// cropping(to:) 跟原圖共用底層像素資料，不會多複製一份記憶體。
    private static func splitLeftRight(_ image: CGImage) -> [CGImage] {
        let mid = image.width / 2
        let left = CGRect(x: 0, y: 0, width: mid, height: image.height)
        let right = CGRect(x: mid, y: 0, width: image.width - mid, height: image.height)
        return [left, right].compactMap { image.cropping(to: $0) }
    }

    // MARK: - 封面偵測

    private struct CoverResult {
        let isCover: Bool
        let darkRatio: Double
        let saturation: Double
        let referenceDarkRatio: Double
        let referenceSaturation: Double
    }

    /// 複刻 zh-cn-to-tw-ocr-service/ocr_utils/cover_detect.py 的算法：
    /// 墨水覆蓋率（灰階值 < 200 的像素比例）+ 平均飽和度（HSV 的 S
    /// 通道，0-255 尺度，對齊 PIL 的 "HSV" mode），任一訊號超過絕對
    /// 門檻、或明顯高於參考頁（乘上 relative margin）就判定為封面。
    /// 不強求兩個訊號同時出現——封面可能是彩色插畫（飽和度訊號強）
    /// 也可能是黑白照片/滿版圖（墨水覆蓋率訊號強）。
    private static func evaluateCoverPage(first: CGImage, reference: CGImage) -> CoverResult {
        let firstStats = pixelStats(of: first)
        let refStats = pixelStats(of: reference)

        var isCover = firstStats.darkRatio >= coverDarkRatioThreshold || firstStats.saturation >= coverSaturationThreshold
        if !isCover {
            if refStats.darkRatio > 0, firstStats.darkRatio >= refStats.darkRatio * coverRelativeMargin {
                isCover = true
            } else if refStats.saturation > 0, firstStats.saturation >= refStats.saturation * coverRelativeMargin {
                isCover = true
            }
        }

        return CoverResult(
            isCover: isCover,
            darkRatio: firstStats.darkRatio,
            saturation: firstStats.saturation,
            referenceDarkRatio: refStats.darkRatio,
            referenceSaturation: refStats.saturation
        )
    }

    private struct PixelStats {
        let darkRatio: Double
        let saturation: Double
    }

    /// 一次掃過所有像素同時算出墨水覆蓋率跟平均飽和度，不像 Python 那邊
    /// 分兩次轉色彩空間（先轉 "L" 算墨水覆蓋率、再轉 "HSV" 算飽和度）——
    /// 這裡是原生記憶體操作，一次到位比較划算，數學上是等價的。
    private static func pixelStats(of image: CGImage) -> PixelStats {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return PixelStats(darkRatio: 0, saturation: 0) }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerPixel = 4
        let bytesPerRow = bytesPerPixel * width
        var rawData = [UInt8](repeating: 0, count: height * bytesPerRow)
        guard let context = CGContext(
            data: &rawData, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return PixelStats(darkRatio: 0, saturation: 0)
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var darkPixels = 0
        var saturationSum: Double = 0
        let totalPixels = width * height

        for pixelIndex in 0..<totalPixels {
            let offset = pixelIndex * bytesPerPixel
            let r = Double(rawData[offset])
            let g = Double(rawData[offset + 1])
            let b = Double(rawData[offset + 2])

            // 灰階值用標準亮度加權公式（跟 PIL 的 "L" 轉換係數一致）。
            let gray = 0.299 * r + 0.587 * g + 0.114 * b
            if gray < 200 { darkPixels += 1 }

            // HSV 的 S 通道，0-255 尺度：(max-min)/max * 255，跟 PIL 的
            // "HSV" mode 換算方式一致。
            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let saturation = maxC > 0 ? (maxC - minC) / maxC * 255 : 0
            saturationSum += saturation
        }

        return PixelStats(
            darkRatio: Double(darkPixels) / Double(totalPixels),
            saturation: saturationSum / Double(totalPixels)
        )
    }

    // MARK: - OCR

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true
        default: return false
        }
    }

    enum OCRError: Error, CustomStringConvertible {
        case engineMissing(String)
        case imageConversionFailed
        case processFailed(status: Int32, stderr: String)
        case unexpectedOutput(String)

        var description: String {
            switch self {
            case .engineMissing(let path):
                return "找不到內嵌的 OCR 引擎（\(path)），App 可能沒有完整安裝，請重新下載安裝"
            case .imageConversionFailed:
                return "頁面圖片轉換失敗"
            case .processFailed(let status, let stderr):
                return "Tesseract 結束代碼 \(status)：\(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
            case .unexpectedOutput(let detail):
                return "Tesseract 的輸出格式不對（\(detail)）"
            }
        }
    }

    /// 內嵌的 tesseract 執行檔 + 模型資料夾。
    struct Engine {
        let executable: URL
        let tessdata: URL

        /// 正式打包的 .app 從 Resources/tesseract/ 找；`swift run` 開發模式
        /// 沒有 bundle，改用環境變數 ZHCNTOTW_TESSERACT_DIR 指到
        /// build_tesseract_10_15.sh 的成品（Legacy/.build/tesseract/current）。
        /// 打包好的 App 不讀這個變數（見 ShellSafety.developmentOverride）：
        /// 它能讓 App 去執行任何一個資料夾裡的 bin/tesseract。
        static func locate() throws -> Engine {
            let base: URL
            if let override = ShellSafety.developmentOverride("ZHCNTOTW_TESSERACT_DIR") {
                base = URL(fileURLWithPath: override, isDirectory: true)
            } else if let resources = Bundle.main.resourceURL {
                base = resources.appendingPathComponent("tesseract", isDirectory: true)
            } else {
                throw OCRError.engineMissing("Bundle.main.resourceURL 為 nil")
            }
            let executable = base.appendingPathComponent("bin/tesseract")
            let tessdata = base.appendingPathComponent("tessdata", isDirectory: true)
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw OCRError.engineMissing(executable.path)
            }
            let model = tessdata.appendingPathComponent("chi_sim.traineddata")
            guard FileManager.default.fileExists(atPath: model.path) else {
                throw OCRError.engineMissing(model.path)
            }
            return Engine(executable: executable, tessdata: tessdata)
        }

        /// 辨識單一頁面：存成 PNM 灰階圖（Leptonica 不需要任何外部影像
        /// 函式庫就能讀），跑一次 tesseract，讀 stdout 的 TSV（見 parseTSV）。
        ///
        /// `--psm 3`（全自動版面分析）：評估時跟 `--psm 6`（當成單一文字
        /// 區塊）品質差不多，但 3 對雙欄、標題置中這類版面比較穩。
        /// 行的順序照 Tesseract 給的；翻拍歪斜的頁面它會把一行切成兩段、右半段
        /// 排在前面，後端接行前會照位置重排（zh-cn-to-tw-backend 的
        /// pipeline/layout_join.py reading_order），這裡不另外排。
        ///
        /// TSV 用 `-c tessedit_create_tsv=1` 開，不能寫成命令列最後的 `tsv`：
        /// 那是 tessdata/configs/ 裡的設定檔名，App 只帶了模型、沒帶
        /// configs/，找不到時 tesseract 只印一行「Can't open tsv」、照樣
        /// 結束代碼 0，改輸出純文字（在只放模型的 tessdata 上實測過）。
        func recognize(_ image: CGImage, workDir: URL) throws -> PageResult {
            let input = workDir.appendingPathComponent("page.pnm")
            let stderrFile = workDir.appendingPathComponent("stderr.txt")
            try TesseractOCRManager.writeGrayPNM(image, to: input)
            FileManager.default.createFile(atPath: stderrFile.path, contents: nil)

            let process = Process()
            process.executableURL = executable
            process.arguments = [
                input.path, "stdout",
                "--tessdata-dir", tessdata.path,
                "-l", "chi_sim",
                "--psm", "3",
                "-c", "tessedit_create_tsv=1",
            ]
            let stdout = Pipe()
            process.standardOutput = stdout
            // stderr 寫到檔案、不用第二個 Pipe：同時讀兩個 Pipe 時，如果其中
            // 一個的緩衝區滿了而我們正卡在讀另一個，雙方會互等。
            let stderrHandle = try FileHandle(forWritingTo: stderrFile)
            process.standardError = stderrHandle
            try process.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try? stderrHandle.close()

            guard process.terminationStatus == 0 else {
                let err = (try? String(contentsOf: stderrFile, encoding: .utf8)) ?? ""
                throw OCRError.processFailed(status: process.terminationStatus, stderr: err)
            }
            return try TesseractOCRManager.parseTSV(String(decoding: data, as: UTF8.self))
        }
    }

    /// 一頁的辨識結果：頁面文字（一行一行，用換行接起來），以及每一行在頁面
    /// 上的位置（text/left/right/y/height，單位是這張圖的像素；y 是行的
    /// 垂直中心），兩者是同一份行、同樣的順序。
    struct PageResult {
        let text: String
        let lines: [[String: Any]]
    }

    /// 讀 tesseract 的 TSV 輸出。第 4 層（level 4）是一行的框，第 5 層是這一行
    /// 裡的字詞：一行的文字是把字詞用空格接起來、再用 cleanLine 整理，跟原本
    /// 讀純文字輸出得到的一樣（純文字輸出也是字詞之間空一格、一行一行排，
    /// 段落之間的空行跟空白的行本來就會被拿掉）。行的順序照 TSV 裡的順序
    /// （tesseract 的閱讀順序），後端會再照位置重排。
    ///
    /// 表頭不對就丟錯，不要退回當純文字讀：那樣會得到一份沒有位置的結果，
    /// 後端就判斷不了分段。
    static func parseTSV(_ raw: String) throws -> PageResult {
        let rows = raw.components(separatedBy: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\r")) }
        guard let headerRow = rows.first else { throw OCRError.unexpectedOutput("沒有輸出") }
        let header = headerRow.components(separatedBy: "\t")
        let names = ["level", "block_num", "par_num", "line_num", "left", "top", "width", "height", "text"]
        var column: [String: Int] = [:]
        for name in names {
            guard let index = header.firstIndex(of: name) else {
                throw OCRError.unexpectedOutput("表頭缺 \(name)：\(headerRow.prefix(80))")
            }
            column[name] = index
        }

        struct Box { let left: Int; let top: Int; let width: Int; let height: Int }
        var order: [String] = []
        var boxes: [String: Box] = [:]
        var words: [String: [String]] = [:]
        for row in rows.dropFirst() where !row.isEmpty {
            let fields = row.components(separatedBy: "\t")
            func field(_ name: String) -> String {
                let index = column[name]!
                return index < fields.count ? fields[index] : ""
            }
            let key = "\(field("block_num"))-\(field("par_num"))-\(field("line_num"))"
            switch field("level") {
            case "4":
                guard let left = Int(field("left")), let top = Int(field("top")),
                      let width = Int(field("width")), let height = Int(field("height"))
                else { throw OCRError.unexpectedOutput("行的位置不是整數：\(row.prefix(80))") }
                if boxes[key] == nil { order.append(key) }
                boxes[key] = Box(left: left, top: top, width: width, height: height)
            case "5":
                let word = field("text").trimmingCharacters(in: .whitespaces)
                if !word.isEmpty { words[key, default: []].append(word) }
            default:
                break
            }
        }

        var texts: [String] = []
        var lines: [[String: Any]] = []
        for key in order {
            guard let box = boxes[key] else { continue }
            let text = cleanLine((words[key] ?? []).joined(separator: " "))
            if text.isEmpty { continue }
            texts.append(text)
            lines.append([
                "text": text,
                "left": Double(box.left),
                "right": Double(box.left + box.width),
                "y": Double(box.top) + Double(box.height) / 2,
                "height": Double(box.height),
            ])
        }
        return PageResult(text: texts.joined(separator: "\n"), lines: lines)
    }

    /// CGImage 轉 8-bit 灰階、寫成二進位 PNM（P5）。先鋪白底：PDF 頁面
    /// 沒有背景時透明區域在灰階 context 裡會變黑，整頁黑底會讓辨識全毀。
    static func writeGrayPNM(_ image: CGImage, to url: URL) throws {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue
              )
        else { throw OCRError.imageConversionFailed }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
        guard let pixels = context.data else { throw OCRError.imageConversionFailed }
        let bytesPerRow = context.bytesPerRow

        var data = Data("P5\n\(width) \(height)\n255\n".utf8)
        data.reserveCapacity(data.count + width * height)
        let base = pixels.assumingMemoryBound(to: UInt8.self)
        for row in 0..<height {
            data.append(base + row * bytesPerRow, count: width)
        }
        try data.write(to: url)
    }

    private static let cjkGap = try! NSRegularExpression(
        pattern: "(?<=[\\p{Han}\\u3000-\\u303F\\uFF00-\\uFFEF“”‘’])[ \\t]+(?=[\\p{Han}\\u3000-\\u303F\\uFF00-\\uFFEF“”‘’])"
    )
    private static let gapAroundHalfWidthPunct = try! NSRegularExpression(
        pattern: "(?<=\\p{Han}[,.:;!?])[ \\t]+(?=\\p{Han})|(?<=\\p{Han})[ \\t]+(?=[,.:;!?])"
    )

    /// 整理 Tesseract 辨識出來的一行，讓格式接近 ocr-service（RapidOCR）的
    /// 結果：拿掉中文字之間多出來的空格——chi_sim 模型常在字與字、字與標點
    /// 之間插入空格（例如「上可爱且 温柔」「室息, 那一刻」）。英文單字
    /// 之間的空格不動，劇本裡常有英文。
    /// 半形標點不在這裡轉全形，後端 Stage 1 整理標點時會做。
    static func cleanLine(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        for regex in [cjkGap, gapAroundHalfWidthPunct] {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        }
        return text
    }
}
