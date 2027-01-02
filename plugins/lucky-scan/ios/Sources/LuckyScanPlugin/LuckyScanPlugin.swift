import Foundation
import UIKit
import AVFoundation
import Vision
import VisionKit
import QuartzCore
import CoreImage
import ImageIO
import Capacitor

// 6.15-scan：彩票票面号码扫描（实时预览 + 引导框 + 自动抓一帧识别，不落盘）
// 只在实验线（lucky-pro-scan）里存在；网页层用能力检测决定是否显示菜单项
@objc(LuckyScanPlugin)
public class LuckyScanPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "LuckyScanPlugin"
    public let jsName = "LuckyScan"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "startScan", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "closeScan", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "confirmScanAttempt", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openDiagnostics", returnType: CAPPluginReturnPromise)
    ]

    private var scanner: LuckyScanViewController?
    private var pendingAttemptCheckId: String?

    @objc func startScan(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            if self.scanner != nil {
                call.reject("扫描界面已在运行")
                return
            }
            guard let host = self.bridge?.viewController else {
                call.reject("找不到宿主视图")
                return
            }
            let vc = LuckyScanViewController()
            let validateAttempts = call.getBool("validateAttempts") ?? false
            if validateAttempts {
                // 6.40：抓帧识别后先不关扫描页，把 lines 交给网页 scnProbe 确认；
                // 网页回调 confirmScanAttempt，超时未回调按旧逻辑直接通过，避免卡死
                vc.onValidateAttempt = { [weak self] lines in
                    guard let self = self else { return }
                    let id = UUID().uuidString
                    self.pendingAttemptCheckId = id
                    let payload: [String: Any] = ["id": id, "lines": lines]
                    self.notifyListeners("scanAttempt", data: payload)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        guard let self = self, self.pendingAttemptCheckId == id else { return }
                        self.pendingAttemptCheckId = nil
                        self.scanner?.completeValidation(accept: true, timedOut: true)
                    }
                }
            }
            vc.onFinish = { [weak self] lines, err in
                self?.pendingAttemptCheckId = nil
                self?.scanner = nil
                if let e = err {
                    call.reject(e)
                } else {
                    call.resolve(["lines": lines])
                }
            }
            self.scanner = vc
            vc.modalPresentationStyle = .fullScreen
            host.present(vc, animated: true, completion: nil)
        }
    }

    @objc func closeScan(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            self.pendingAttemptCheckId = nil
            self.scanner?.cancelAndDismiss()
            self.scanner = nil
            call.resolve()
        }
    }

    @objc func confirmScanAttempt(_ call: CAPPluginCall) {
        guard let id = call.getString("id") else {
            call.reject("缺少 id")
            return
        }
        let accept = call.getBool("accept") ?? false
        DispatchQueue.main.async {
            guard self.pendingAttemptCheckId == id else {
                call.resolve(["matched": false])
                return
            }
            self.pendingAttemptCheckId = nil
            self.scanner?.completeValidation(accept: accept)
            call.resolve(["matched": true])
        }
    }

    // 6.39：网页标题菜单的「诊断记录」入口，不经过扫描页，直接以全屏 modal 打开诊断列表
    @objc func openDiagnostics(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            if self.scanner != nil {
                call.reject("扫描界面运行中，稍后再看诊断记录")
                return
            }
            guard let host = self.bridge?.viewController else {
                call.reject("找不到宿主视图")
                return
            }
            var top = host
            while let p = top.presentedViewController, !p.isBeingDismissed {
                top = p
            }
            if top is ScanDiagListViewController {
                call.resolve()
                return
            }
            if let nav = top as? UINavigationController, let cur = nav.topViewController, cur is ScanDiagListViewController {
                call.resolve()
                return
            }
            let list = ScanDiagListViewController()
            let nav = UINavigationController(rootViewController: list)
            nav.overrideUserInterfaceStyle = .dark
            nav.modalPresentationStyle = .fullScreen
            list.onClose = { [weak nav] in nav?.dismiss(animated: true) }
            top.present(nav, animated: true) {
                call.resolve()
            }
        }
    }
}

// 6.15-scan：彩票票面号码扫描（抓帧 12MP 照片识别 + 实时 VisionKit DataScanner，不落盘）

/// 合并后的一个视觉行：文本 + 在画面里的纵向位置（Vision 归一化，原点左下）
private struct VisualLine {
    let text: String
    let midY: CGFloat
    let height: CGFloat
}

/// 一次诊断记录：抓帧存原图 + 元数据，实时只存文本和过程数据
private struct ScanDiagRecord: Codable {
    var id: String
    var time: String
    var ts: Double
    var mode: String            // "grab" / "live"
    var ok: Bool
    var status: String
    var lines: [String]
    var ocrText: [String]
    var durationMs: Int
    var recognizeMs: Int?
    var rotationDeg: Double
    var hasBetLine: Bool
    var path: String?
    var imageFile: String?
    var imageW: Int?
    var imageH: Int?
    var endedBy: String?
    var callbacks: Int?
    var maxLines: Int?
    var collected: [String]?
}

private func diagTimeString(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.string(from: date)
}

private func diagPrettyJSON(_ record: ScanDiagRecord) -> String {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(record), let s = String(data: data, encoding: .utf8) { return s }
    return ""
}

private func diagReadableText(_ r: ScanDiagRecord) -> String {
    var out: [String] = []
    out.append("时间: \(r.time)")
    out.append("模式: \(r.mode == "grab" ? "抓帧" : "实时")")
    out.append("结果: \(r.status)（ok=\(r.ok)）")
    out.append("耗时: \(r.durationMs) ms")
    if let ms = r.recognizeMs { out.append("识别耗时: \(ms) ms") }
    out.append("旋转角度: \(r.rotationDeg)°")
    out.append("hasBetLine: \(r.hasBetLine)")
    if let e = r.endedBy { out.append("结束方式: \(e)") }
    if let c = r.callbacks { out.append("回调次数: \(c) · 最大行数: \(r.maxLines ?? 0)") }
    if let p = r.path, !p.isEmpty { out.append("路径: \(p)") }
    out.append("最终号码行 lines:")
    out.append(r.lines.isEmpty ? "（空）" : r.lines.joined(separator: "\n"))
    out.append("OCR 原始文本:")
    out.append(r.ocrText.isEmpty ? "（无）" : r.ocrText.joined(separator: "\n"))
    if let c = r.collected, !c.isEmpty {
        out.append("累积到的行:")
        out.append(c.joined(separator: "\n"))
    }
    return out.joined(separator: "\n")
}

/// 诊断记录落盘：Caches/ScanDiag/index.json + 每条抓帧的原始照片文件
private final class ScanDiagStore {
    static let shared = ScanDiagStore()
    private let fm = FileManager.default
    private let queue = DispatchQueue(label: "lucky.scan.diag.store", qos: .utility)
    let dir: URL
    let indexURL: URL
    private var records: [ScanDiagRecord] = []

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        dir = base.appendingPathComponent("ScanDiag", isDirectory: true)
        indexURL = dir.appendingPathComponent("index.json")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let arr = try? JSONDecoder().decode([ScanDiagRecord].self, from: data) {
            records = arr
        }
    }

    private func saveIndexLocked() {
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(records) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    func add(_ record: ScanDiagRecord, imageData: Data?) {
        queue.async { [weak self] in
            guard let self = self else { return }
            var rec = record
            if let data = imageData, let name = rec.imageFile {
                let url = self.dir.appendingPathComponent(name)
                do {
                    try data.write(to: url, options: .atomic)
                } catch {
                    rec.imageFile = nil
                }
            }
            self.records.insert(rec, at: 0)
            self.saveIndexLocked()
        }
    }

    func all() -> [ScanDiagRecord] {
        queue.sync { records }
    }

    func imageURL(for r: ScanDiagRecord) -> URL? {
        guard let f = r.imageFile else { return nil }
        let url = dir.appendingPathComponent(f)
        return fm.fileExists(atPath: url.path) ? url : nil
    }

    func delete(id: String) {
        queue.sync {
            if let r = records.first(where: { $0.id == id }), let f = r.imageFile {
                try? fm.removeItem(at: dir.appendingPathComponent(f))
            }
            records.removeAll { $0.id == id }
            saveIndexLocked()
        }
    }

    func clear() {
        queue.sync {
            for r in records {
                if let f = r.imageFile { try? fm.removeItem(at: dir.appendingPathComponent(f)) }
            }
            records = []
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for u in items where u.lastPathComponent != "index.json" {
                    try? fm.removeItem(at: u)
                }
            }
            saveIndexLocked()
        }
    }

    func exportURLs() -> [URL] {
        queue.sync {
            var urls: [URL] = []
            if fm.fileExists(atPath: indexURL.path) { urls.append(indexURL) }
            for r in records {
                if let f = r.imageFile {
                    let u = dir.appendingPathComponent(f)
                    if fm.fileExists(atPath: u.path) { urls.append(u) }
                }
            }
            return urls
        }
    }
}

private func diagLoadThumbnail(_ url: URL, maxPixel: CGFloat) -> UIImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel
    ]
    if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
        return UIImage(cgImage: cg)
    }
    return UIImage(contentsOfFile: url.path)
}

final class LuckyScanViewController: UIViewController, AVCapturePhotoCaptureDelegate {

    var onFinish: (([String], String?) -> Void)?
    /// 6.40：设置后，抓帧出字先交给网页确认；网页判定失败才自动补拍一张
    var onValidateAttempt: (([String]) -> Void)?
    private var validationCompletion: ((Bool, Bool) -> Void)?
    private var validationPending = false
    private var shotAttempt = 0
    private var retryTimer: Timer?
    /// 抓帧序号：切模式时自增，作废还在路上的旧照片回调和后台 OCR 结果
    private var activeScanSeq = 0
    private var captureSeq = 0

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "lucky.scan.session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var liveScanner: UIViewController?
    private var liveTimer: Timer?

    private let dimLayer = CAShapeLayer()
    private let boxLayer = CAShapeLayer()
    private let cornerLayer = CAShapeLayer()
    private let scanLayer = CAGradientLayer()
    private let tipLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let modeButton = UIButton(type: .system)
    private let shotButton = UIButton(type: .system)
    private let gearButton = UIButton(type: .system)
    private var tunePanel: UIView?
    private let tuneBackdrop = UIControl()
    private var tuneSwitches: [UISwitch] = []
    private var okFxControl: UISegmentedControl?

    private let photoOutput = AVCapturePhotoOutput()
    private var photoReady = false
    /// true = 实时（VisionKit DataScannerViewController 实时文本）；false = 抓帧（12MP 照片，有快门声）。记住上次切换结果
    private var liveMode = false
    private var diagNav: UINavigationController?
    private var shotStartAt: CFTimeInterval = 0
    private var liveStartAt: CFTimeInterval = 0
    private var liveCallbacks = 0
    private var liveMaxLines = 0
    private var liveLastOcrText: [String] = []
    private var liveActive = false
    private var liveEndNote = ""

    private var busy = false
    private var done = false
    /// 多帧累积的行：按画面里的纵向位置归并，同一位置只留一条（数字更多的），避免同一注反复出现
    private var collected: [(sig: String, text: String, midY: CGFloat, height: CGFloat)] = []
    /// 连续多少帧行数没增长且本帧覆盖全部累积行
    private var noGrowStreak = 0
    private let maxScanTime: CFTimeInterval = 6.0
    /// 引导框换算出的 Vision 归一化识别区域（原点左下），由主线程算、取帧线程读
    private var roiRect: CGRect?
    private var cameraDevice: AVCaptureDevice?
    /// 抓帧进场自动拍一次的定时器（老版本是 1.3s，这里用 1.5s）
    private var autoTimer: Timer?
    /// 本轮已经自动拍过（或用户手动拍过），就不再自动拍
    private var autoShotDone = false

    private let tint = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 1)
    private let okTint = UIColor(red: 0.24, green: 0.86, blue: 0.62, alpha: 1)

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        // 恢复上次选择的模式；没切过默认抓帧
        liveMode = UserDefaults.standard.bool(forKey: Self.liveModeKey)
        // 调参开关的默认值（register 不落盘，只是补默认）
        for it in Self.tuneItems {
            UserDefaults.standard.register(defaults: [it.key: it.def])
        }
        UserDefaults.standard.register(defaults: [Self.okFxKey: Self.okFxDefault])
        // 旧版存的 0（无）或非法值 → 迁移到默认档「填充放大」
        if !(1...3).contains(UserDefaults.standard.integer(forKey: Self.okFxKey)) {
            UserDefaults.standard.set(Self.okFxDefault, forKey: Self.okFxKey)
        }
        buildUI()
        applyModeUI()
        requestPermission()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        layoutOverlay()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        cancelAutoShot()
        cancelAutoRetry()
        validationPending = false
        validationCompletion = nil
        cancelLiveTimer()
        recordLiveDiag(status: "页面关闭", lines: [])
        stopLiveScanner()
        scanLayer.removeAllAnimations()
        stopSessionIfNeeded()
    }

    // MARK: - UI

    private func buildUI() {
        dimLayer.fillColor = UIColor(white: 0, alpha: 0.55).cgColor
        dimLayer.fillRule = .evenOdd
        view.layer.addSublayer(dimLayer)

        boxLayer.fillColor = UIColor.clear.cgColor
        boxLayer.strokeColor = tint.withAlphaComponent(0.6).cgColor
        boxLayer.lineWidth = 1.5
        view.layer.addSublayer(boxLayer)

        cornerLayer.fillColor = UIColor.clear.cgColor
        cornerLayer.strokeColor = tint.cgColor
        cornerLayer.lineWidth = 3
        cornerLayer.lineCap = .round
        view.layer.addSublayer(cornerLayer)

        scanLayer.colors = [
            UIColor.clear.cgColor,
            tint.withAlphaComponent(0.85).cgColor,
            UIColor.clear.cgColor
        ]
        scanLayer.locations = [0, 0.5, 1]
        scanLayer.startPoint = CGPoint(x: 0, y: 0.5)
        scanLayer.endPoint = CGPoint(x: 1, y: 0.5)
        view.layer.addSublayer(scanLayer)

        tipLabel.text = "对准票面的号码区，正在识别…"
        tipLabel.textColor = .white
        tipLabel.font = .systemFont(ofSize: 13, weight: .medium)
        tipLabel.textAlignment = .center
        tipLabel.numberOfLines = 2
        tipLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tipLabel)

        closeButton.setTitle("取消", for: .normal)
        closeButton.setTitleColor(.white, for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 14)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addTarget(self, action: #selector(tapClose), for: .touchUpInside)
        view.addSubview(closeButton)

        modeButton.setTitle("实时", for: .normal)
        modeButton.setTitleColor(tint, for: .normal)
        modeButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        modeButton.backgroundColor = UIColor(white: 0, alpha: 0.45)
        modeButton.layer.cornerRadius = 16
        modeButton.layer.borderWidth = 1
        modeButton.layer.borderColor = tint.withAlphaComponent(0.7).cgColor
        modeButton.translatesAutoresizingMaskIntoConstraints = false
        modeButton.addTarget(self, action: #selector(tapMode), for: .touchUpInside)
        view.addSubview(modeButton)

        shotButton.setTitle("抓一帧", for: .normal)
        shotButton.setTitleColor(.white, for: .normal)
        shotButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        shotButton.backgroundColor = tint
        shotButton.layer.cornerRadius = 22
        shotButton.translatesAutoresizingMaskIntoConstraints = false
        shotButton.addTarget(self, action: #selector(tapShot), for: .touchUpInside)
        shotButton.isHidden = true
        view.addSubview(shotButton)

        gearButton.setTitle("⚙", for: .normal)
        gearButton.setTitleColor(.white, for: .normal)
        gearButton.titleLabel?.font = .systemFont(ofSize: 16)
        gearButton.backgroundColor = UIColor(white: 0, alpha: 0.45)
        gearButton.layer.cornerRadius = 16
        gearButton.layer.borderWidth = 1
        gearButton.layer.borderColor = tint.withAlphaComponent(0.7).cgColor
        gearButton.translatesAutoresizingMaskIntoConstraints = false
        gearButton.addTarget(self, action: #selector(tapGear), for: .touchUpInside)
        gearButton.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPressGear(_:))))
        view.addSubview(gearButton)

        NSLayoutConstraint.activate([
            tipLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            tipLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            tipLabel.bottomAnchor.constraint(equalTo: shotButton.topAnchor, constant: -14),

            closeButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            closeButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            closeButton.widthAnchor.constraint(equalToConstant: 64),
            closeButton.heightAnchor.constraint(equalToConstant: 32),

            modeButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            modeButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            modeButton.widthAnchor.constraint(equalToConstant: 68),
            modeButton.heightAnchor.constraint(equalToConstant: 32),

            shotButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            shotButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -30),
            shotButton.widthAnchor.constraint(equalToConstant: 120),
            shotButton.heightAnchor.constraint(equalToConstant: 44),

            gearButton.trailingAnchor.constraint(equalTo: modeButton.leadingAnchor, constant: -8),
            gearButton.centerYAnchor.constraint(equalTo: modeButton.centerYAnchor),
            gearButton.widthAnchor.constraint(equalToConstant: 32),
            gearButton.heightAnchor.constraint(equalToConstant: 32)
        ])
        buildTunePanel()
    }

    // MARK: - 调参面板（测试期）

    private struct TuneItem {
        let tag: Int
        let key: String
        let title: String
        let def: Bool
    }
    private static let tuneItems: [TuneItem] = [
        TuneItem(tag: 1, key: "luckyscan.tune.persp", title: "透视校正", def: false),
        TuneItem(tag: 2, key: "luckyscan.tune.roiOnly", title: "只识别框内", def: false),
        TuneItem(tag: 3, key: "luckyscan.tune.smallText", title: "小字灵敏度（0.004）", def: false),
        TuneItem(tag: 4, key: "luckyscan.tune.scaleUp", title: "展开 1.5×", def: false),
        TuneItem(tag: 5, key: "luckyscan.tune.docSeg", title: "文档分割找边", def: false),
        TuneItem(tag: 6, key: "luckyscan.tune.multiAngle", title: "无票边多角度兜底", def: false),
        TuneItem(tag: 7, key: "luckyscan.tune.showDiag", title: "显示耗时信息", def: true),
        TuneItem(tag: 13, key: "luckyscan.tune.autoShot", title: "自动抓帧", def: true)
    ]
    private static let autoShotKey = "luckyscan.tune.autoShot"
    private static func autoShotOn() -> Bool { tuneFlag(13) }
    /// 成功动效：1=填充 2=放大 3=填充放大（3 档单选，跨启动保留；旧值 0/未设置 → 默认 3=填充放大）
    private static let okFxKey = "luckyscan.tune.okFx"
    private static let liveModeKey = "luckyscan.mode.live"
    private static let okFxDefault = 3
    private static let okFxTitles = ["填充", "放大", "填充放大"]

    private static func tuneFlag(_ tag: Int) -> Bool {
        guard let it = tuneItems.first(where: { $0.tag == tag }) else { return false }
        return UserDefaults.standard.bool(forKey: it.key)
    }

    private static func okFx() -> Int {
        let v = UserDefaults.standard.integer(forKey: okFxKey)
        return (1...3).contains(v) ? v : okFxDefault
    }

    private static var okFxSuffix: String {
        switch okFx() {
        case 1: return " · 填充"
        case 2: return " · 放大"
        case 3: return " · 填充放大"
        default: return ""
        }
    }

    /// 是否至少识别到 1 注「号码样子」的行（原生只按形状粗判，不做彩种/模式/查重）：
    /// 6.33：改为按「数字段」判断（旧版先删空格再看 \d{8,}，号码行 03 07 08… 删空格后变成一长串数字被当长编号整行剔掉，
    /// 导致所有票都误报「没识别到号码」）。现在：
    /// ① 先剔掉明显票面信息行（期号、金额、日期、电话、流水等）；
    /// ② 按非数字切数字段（不先删空格），有一段 ≥4 位（日期/流水/校验码/特征码）整行跳过；
    /// ③ 剩余 1–2 位数字段 ≥3 个即算号码行（双色球 6+1、大乐透 5+2、七星彩 7 个 1 位、复式更多都满足）；
    /// ④ 兜底：整行只有一个数字段、长度 12–14 且除数字外无其他字符（OCR 漏空格的号码行）也算号码。
    private static func hasBetLine(_ lines: [String]) -> Bool {
        let noiseKeys = ["期", "元", "合计", "日期", "开奖", "销售", "截止", "地址", "电话", "终端", "流水", "编号", "票号", "密码", "金额", "门店", "站点"]
        let dateRe = #"\d{4}\s*[-./年]\s*\d{1,2}\s*[-./月]\s*\d{1,2}"#
        let isD: (Character) -> Bool = { $0.isASCII && $0.isNumber }
        for raw in lines {
            let half = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
            if noiseKeys.contains(where: { half.contains($0) }) { continue }
            if half.range(of: dateRe, options: .regularExpression) != nil { continue }
            // 6.38：先去掉行尾倍数尾巴（12[5倍] 的 '[' 被认成 1 → 1215倍]），避免 1215 被当作 4 位长编号整行跳过
            let body = half.replacingOccurrences(of: #"\d+\s*倍.*$"#, with: " ", options: .regularExpression)
            // 按非数字切数字段（保留原始空格，不先删空格）
            let segs = body.split(whereSeparator: { !isD($0) })
            // 兜底：整行只有一个数字段、长度 12–14 且不含其它字符（OCR 漏空格的号码行）
            if segs.count == 1, let only = segs.first, (12...14).contains(only.count) {
                let rest = body.filter { !isD($0) }.trimmingCharacters(in: .whitespacesAndNewlines)
                if rest.isEmpty { return true }
            }
            if segs.contains(where: { $0.count >= 4 }) { continue }
            let short = segs.filter { $0.count >= 1 && $0.count <= 2 }.count
            if short >= 3 { return true }
        }
        return false
    }

    private func buildTunePanel() {
        tuneBackdrop.frame = view.bounds
        tuneBackdrop.backgroundColor = .clear
        tuneBackdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tuneBackdrop.isHidden = true
        tuneBackdrop.addTarget(self, action: #selector(tapBackdrop), for: .touchUpInside)
        view.addSubview(tuneBackdrop)

        let p = UIView()
        p.backgroundColor = UIColor(white: 0.08, alpha: 0.94)
        p.layer.cornerRadius = 12
        p.layer.borderWidth = 1
        p.layer.borderColor = UIColor(white: 1, alpha: 0.18).cgColor
        p.translatesAutoresizingMaskIntoConstraints = false
        p.isHidden = true
        view.addSubview(p)
        tunePanel = p

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        p.addSubview(stack)

        for it in Self.tuneItems {
            let row = UIStackView()
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 8
            let lbl = UILabel()
            lbl.text = it.title
            lbl.textColor = .white
            lbl.font = .systemFont(ofSize: 13, weight: .medium)
            lbl.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let sw = UISwitch()
            sw.tag = it.tag
            sw.isOn = UserDefaults.standard.bool(forKey: it.key)
            sw.onTintColor = tint
            sw.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
            sw.setContentHuggingPriority(.required, for: .horizontal)
            sw.addTarget(self, action: #selector(tuneSwitchChanged(_:)), for: .valueChanged)
            row.addArrangedSubview(lbl)
            row.addArrangedSubview(sw)
            stack.addArrangedSubview(row)
            tuneSwitches.append(sw)
        }
        // 原第 8 个开关「成功时闪一下」换成「成功动效」四档分段：无 / 填充 / 放大 / 填充放大
        if let lastRow = tuneSwitches.last?.superview, lastRow.superview === stack {
            stack.setCustomSpacing(8, after: lastRow)
        }
        let sep = UIView()
        sep.backgroundColor = UIColor(white: 1, alpha: 0.10)
        sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
        stack.addArrangedSubview(sep)
        stack.setCustomSpacing(8, after: sep)

        let fxTitle = UILabel()
        fxTitle.text = "成功动效"
        fxTitle.textColor = .white
        fxTitle.font = .systemFont(ofSize: 13, weight: .medium)
        stack.addArrangedSubview(fxTitle)
        stack.setCustomSpacing(6, after: fxTitle)

        let seg = UISegmentedControl(items: Self.okFxTitles)
        seg.selectedSegmentIndex = Self.okFx() - 1
        seg.selectedSegmentTintColor = tint      // 选中段青绿底 + 白字（反色，修掉选中段白底白字看不见）
        seg.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let normalAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 9, weight: .regular),
            .foregroundColor: UIColor.white
        ]
        let selectedAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 9, weight: .semibold),
            .foregroundColor: UIColor.white
        ]
        seg.setTitleTextAttributes(normalAttrs, for: .normal)
        seg.setTitleTextAttributes(selectedAttrs, for: .selected)
        seg.addTarget(self, action: #selector(okFxChanged(_:)), for: .valueChanged)
        stack.addArrangedSubview(seg)
        stack.setCustomSpacing(6, after: seg)
        okFxControl = seg

        let hint = UILabel()
        hint.text = "长按右上角 ⚙ 恢复默认"
        hint.textColor = UIColor(white: 1, alpha: 0.55)
        hint.font = .systemFont(ofSize: 11)
        hint.textAlignment = .center
        stack.addArrangedSubview(hint)
        stack.setCustomSpacing(6, after: hint)

        let diagBtn = UIButton(type: .system)
        diagBtn.setTitle("诊断记录  ›", for: .normal)
        diagBtn.setTitleColor(okTint, for: .normal)
        diagBtn.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        diagBtn.backgroundColor = tint.withAlphaComponent(0.16)
        diagBtn.layer.cornerRadius = 9
        diagBtn.layer.borderWidth = 1
        diagBtn.layer.borderColor = tint.withAlphaComponent(0.55).cgColor
        diagBtn.heightAnchor.constraint(equalToConstant: 38).isActive = true
        diagBtn.addTarget(self, action: #selector(openDiag), for: .touchUpInside)
        stack.addArrangedSubview(diagBtn)

        NSLayoutConstraint.activate([
            p.topAnchor.constraint(equalTo: gearButton.bottomAnchor, constant: 8),
            p.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            p.widthAnchor.constraint(equalToConstant: 252),
            stack.topAnchor.constraint(equalTo: p.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: p.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: p.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: p.bottomAnchor, constant: -10)
        ])
    }

    @objc private func tapGear() {
        guard let p = tunePanel else { return }
        let show = p.isHidden
        p.isHidden = !show
        tuneBackdrop.isHidden = !show
        if show {
            view.bringSubviewToFront(tuneBackdrop)
            view.bringSubviewToFront(p)
        }
    }

    @objc private func tapBackdrop() {
        tunePanel?.isHidden = true
        tuneBackdrop.isHidden = true
    }

    // MARK: - 诊断记录

    private func recordGrabDiag(imageData: Data?, imageSize: CGSize?, ok: Bool, status: String,
                                lines: [String], ocrText: [String], shotAt: CFTimeInterval,
                                t0: CFTimeInterval, rotationDeg: CGFloat, path: String) {
        let now = CACurrentMediaTime()
        let date = Date()
        let id = UUID().uuidString
        var imgName: String?
        if let d = imageData {
            let head = [UInt8](d.prefix(3))
            let isJpg = head.count >= 2 && head[0] == 0xFF && head[1] == 0xD8
            imgName = "\(id).\(isJpg ? "jpg" : "heic")"
        }
        let dur = shotAt > 0 ? max(0, Int((now - shotAt) * 1000)) : 0
        let recMs: Int? = t0 > 0 ? max(0, Int((now - t0) * 1000)) : nil
        let rec = ScanDiagRecord(
            id: id, time: diagTimeString(date), ts: date.timeIntervalSince1970,
            mode: "grab", ok: ok, status: status, lines: lines, ocrText: ocrText,
            durationMs: dur, recognizeMs: recMs, rotationDeg: Double(rotationDeg),
            hasBetLine: Self.hasBetLine(lines), path: path, imageFile: imgName,
            imageW: imageSize.map { Int($0.width) }, imageH: imageSize.map { Int($0.height) },
            endedBy: nil, callbacks: nil, maxLines: nil, collected: nil
        )
        ScanDiagStore.shared.add(rec, imageData: imageData)
    }

    private func recordLiveDiag(status: String, lines: [String], force: Bool = false) {
        if !force {
            guard liveMode, liveActive else { return }
        }
        liveActive = false
        liveEndNote = ""
        let now = CACurrentMediaTime()
        let date = Date()
        let dur = liveStartAt > 0 ? max(0, Int((now - liveStartAt) * 1000)) : 0
        let hasBet = Self.hasBetLine(lines)
        let rec = ScanDiagRecord(
            id: UUID().uuidString, time: diagTimeString(date), ts: date.timeIntervalSince1970,
            mode: "live", ok: hasBet, status: status, lines: lines,
            ocrText: liveLastOcrText, durationMs: dur, recognizeMs: nil, rotationDeg: 0,
            hasBetLine: hasBet, path: nil, imageFile: nil, imageW: nil, imageH: nil,
            endedBy: status, callbacks: liveCallbacks, maxLines: liveMaxLines,
            collected: collected.map { $0.text }
        )
        ScanDiagStore.shared.add(rec, imageData: nil)
    }

    @objc private func openDiag() {
        guard diagNav == nil else { return }
        guard !busy else {
            setTip("正在识别，稍后再看诊断记录")
            return
        }
        tapBackdrop()
        cancelAutoShot()
        if liveMode {
            cancelLiveTimer()
            recordLiveDiag(status: "查看诊断中止", lines: [])
            stopLiveScanner()
        }
        let list = ScanDiagListViewController()
        let nav = UINavigationController(rootViewController: list)
        nav.overrideUserInterfaceStyle = .dark
        nav.view.frame = view.bounds
        nav.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(nav)
        view.addSubview(nav.view)
        nav.didMove(toParent: self)
        list.onClose = { [weak self] in self?.closeDiag() }
        diagNav = nav
    }

    private func closeDiag() {
        guard let nav = diagNav else { return }
        nav.willMove(toParent: nil)
        nav.view.removeFromSuperview()
        nav.removeFromParent()
        diagNav = nil
        if liveMode, !done {
            startLiveScanner()
        } else if !liveMode, Self.autoShotOn(), !done, !busy, !autoShotDone {
            scheduleAutoShot()
        }
    }

    @objc private func tuneSwitchChanged(_ sw: UISwitch) {
        guard let it = Self.tuneItems.first(where: { $0.tag == sw.tag }) else { return }
        UserDefaults.standard.set(sw.isOn, forKey: it.key)
        if it.key == Self.autoShotKey { autoShotToggled(sw.isOn) }
    }

    /// 面板里拨「自动抓帧」：关 → 立即取消待拍定时器；开 → 本轮没拍过且空闲时重新开始 1.5s 倒计时
    private func autoShotToggled(_ on: Bool) {
        if !on {
            cancelAutoShot()
            if !liveMode, !done, !busy {
                setTip("对准票面，点「抓一帧」拍照")
            }
        } else {
            if !liveMode, !done, !busy, !autoShotDone {
                setTip("对准票面，会自动抓一张；没抓准就点「抓一帧」重拍")
                scheduleAutoShot()
            }
        }
    }

    @objc private func okFxChanged(_ seg: UISegmentedControl) {
        UserDefaults.standard.set(seg.selectedSegmentIndex + 1, forKey: Self.okFxKey)
    }

    @objc private func longPressGear(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        for it in Self.tuneItems {
            UserDefaults.standard.set(it.def, forKey: it.key)
        }
        for sw in tuneSwitches {
            if let it = Self.tuneItems.first(where: { $0.tag == sw.tag }) { sw.isOn = it.def }
        }
        UserDefaults.standard.set(Self.okFxDefault, forKey: Self.okFxKey)
        okFxControl?.selectedSegmentIndex = Self.okFxDefault - 1
        tapBackdrop()
        setTip("参数已恢复默认")
        // 自动抓帧复位为开：本轮没拍过且空闲时恢复 1.5s 倒计时
        cancelAutoShot()
        if Self.autoShotOn(), !liveMode, !done, !busy, !autoShotDone {
            scheduleAutoShot()
        }
    }

    /// 模式切换后同步界面：实时用系统 DataScanner 时隐藏取景框/扫描线/照片预览，只保留提示和按钮
    private func applyModeUI() {
        modeButton.setTitle(liveMode ? "实时" : "抓帧", for: .normal)
        modeButton.setTitleColor(liveMode ? tint : okTint, for: .normal)
        modeButton.layer.borderColor = (liveMode ? tint : okTint).withAlphaComponent(0.7).cgColor
        shotButton.isHidden = liveMode
        dimLayer.isHidden = liveMode
        boxLayer.isHidden = liveMode
        cornerLayer.isHidden = liveMode
        scanLayer.isHidden = liveMode
        previewLayer?.isHidden = liveMode
        resetCollect()
        if liveMode {
            setTip("对准票面，正在实时识别…")
        } else if Self.autoShotOn() {
            setTip("对准票面，会自动抓一张；没抓准就点「抓一帧」重拍")
        } else {
            setTip("对准票面，点「抓一帧」拍照")
        }
        scheduleAutoShot()
    }

    /// 抓帧模式进场自动拍一张（只一次）：等 1.5s 让对焦稳定，快门只响一声；
    /// 失败或用户手动拍过之后不再自动，改手点「抓一帧」；开关「自动抓帧」关掉时不调度
    private func scheduleAutoShot() {
        autoTimer?.invalidate()
        autoTimer = nil
        guard Self.autoShotOn(), !liveMode, !done, !autoShotDone, session.isRunning else { return }
        autoTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.autoTimer = nil
            guard Self.autoShotOn(), !self.done, !self.busy, !self.autoShotDone else { return }
            self.autoShotDone = true
            self.tapShot()
        }
    }

    private func cancelAutoShot() {
        autoTimer?.invalidate()
        autoTimer = nil
    }

    private func resetCollect() {
        collected.removeAll()
        noGrowStreak = 0
    }

    @objc private func tapMode() {
        let wasValidating = validationPending
        cancelAutoRetry()
        cancelValidation()
        // 6.41：只有“等网页确认”时才清 busy；拍照/OCR 中的 busy 保留到旧回调收尾，靠序号作废旧结果
        if wasValidating { busy = false }
        activeScanSeq += 1
        shotAttempt = 0
        if liveMode {
            // 从实时切回抓帧：停掉系统实时识别，重新拉起照片相机会话
            cancelLiveTimer()
            recordLiveDiag(status: "切换到抓帧", lines: [])
            liveMode = false
            UserDefaults.standard.set(false, forKey: Self.liveModeKey)
            stopLiveScanner()
            autoShotDone = false
            cancelAutoShot()
            applyModeUI()
            resumePhotoSession()
        } else {
            // 从抓帧切到实时：先停照片会话释放相机，再交给 DataScanner
            liveMode = true
            UserDefaults.standard.set(true, forKey: Self.liveModeKey)
            autoShotDone = false
            cancelAutoShot()
            resetCollect()
            applyModeUI()
            sessionQueue.async {
                if self.session.isRunning { self.session.stopRunning() }
                DispatchQueue.main.async {
                    guard self.liveMode, !self.done else { return }
                    self.startLiveScanner()
                }
            }
        }
    }

    private func resumePhotoSession(tipAfter: String? = nil) {
        guard !done, !liveMode else { return }
        sessionQueue.async {
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async {
                guard !self.done, !self.liveMode else { return }
                self.applyModeUI()
                if let tip = tipAfter { self.setTip(tip) }
            }
        }
    }

    private func stopLiveScanner() {
        cancelLiveTimer()
        if #available(iOS 16.0, *), let ds = liveScanner as? DataScannerViewController {
            ds.stopScanning()
        }
        liveScanner?.willMove(toParent: nil)
        liveScanner?.view.removeFromSuperview()
        liveScanner?.removeFromParent()
        liveScanner = nil
    }

    private func cancelLiveTimer() {
        liveTimer?.invalidate()
        liveTimer = nil
    }

    private func startLiveScanner() {
        liveStartAt = CACurrentMediaTime()
        liveCallbacks = 0
        liveMaxLines = 0
        liveLastOcrText = []
        liveEndNote = ""
        liveActive = false
        guard #available(iOS 16.0, *) else {
            liveUnavailable()
            return
        }
        guard DataScannerViewController.isSupported, DataScannerViewController.isAvailable else {
            liveUnavailable()
            return
        }
        let types: Set<DataScannerViewController.RecognizedDataType> = [
            .text(languages: ["zh-Hans", "en-US"])
        ]
        let ds = DataScannerViewController(
            recognizedDataTypes: types,
            qualityLevel: .accurate,
            recognizesMultipleItems: true,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: false,
            isGuidanceEnabled: false,
            isHighlightingEnabled: false
        )
        ds.delegate = self
        addChild(ds)
        view.insertSubview(ds.view, at: 0)
        ds.view.frame = view.bounds
        ds.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        ds.didMove(toParent: self)
        liveScanner = ds
        resetCollect()
        do {
            try ds.startScanning()
            liveActive = true
        } catch {
            cancelLiveTimer()
            recordLiveDiag(status: "实时启动失败", lines: [], force: true)
            stopLiveScanner()
            liveMode = false
            UserDefaults.standard.set(false, forKey: Self.liveModeKey)
            applyModeUI()
            resumePhotoSession(tipAfter: "实时识别不可用，已切回抓帧")
            return
        }
        liveTimer?.invalidate()
        liveTimer = Timer.scheduledTimer(withTimeInterval: maxScanTime, repeats: false) { [weak self] _ in
            guard let self = self, self.liveMode, !self.done else { return }
            self.liveTimer = nil
            if !self.collected.isEmpty {
                self.liveEndNote = "超时带回"
                self.succeed(with: self.collected.map { $0.text })
            } else {
                self.liveEndNote = "超时无结果"
                self.finish(nil, "没读到号码，请靠近一点再试")
            }
        }
    }

    private func liveUnavailable() {
        cancelLiveTimer()
        recordLiveDiag(status: "当前系统不支持实时识别", lines: [], force: true)
        liveMode = false
        UserDefaults.standard.set(false, forKey: Self.liveModeKey)
        applyModeUI()
        resumePhotoSession(tipAfter: "当前系统不支持实时识别，请用抓帧")
    }

    /// 系统实时识别回调的文字按行累积；判定口径与原实时一致（读到完整号码且连续稳定后收工）
    private func consumeLiveLines(_ lines: [VisualLine]) {
        guard liveMode, liveActive, !done else { return }
        liveCallbacks += 1
        liveMaxLines = max(liveMaxLines, lines.count)
        liveLastOcrText = lines.map { $0.text }
        var frameSigs: [String] = []
        var grew = false
        for l in lines {
            let sig = String(l.text.filter { $0.isNumber })
            guard sig.count >= 4 else { continue }
            frameSigs.append(sig)
            var bestIdx: Int?
            var bestDelta = CGFloat.greatestFiniteMagnitude
            for (i, c) in collected.enumerated() {
                let d = abs(c.midY - l.midY)
                if d < max(c.height, l.height) && d < bestDelta {
                    bestDelta = d
                    bestIdx = i
                }
            }
            if let i = bestIdx {
                if sig.count > collected[i].sig.count {
                    collected[i] = (sig, l.text, l.midY, l.height)
                }
            } else {
                collected.append((sig, l.text, l.midY, l.height))
                grew = true
            }
        }
        let covered = frameSigs.count >= collected.count
        if grew || !covered || frameSigs.isEmpty {
            noGrowStreak = 0
        } else {
            noGrowStreak += 1
        }
        let strongCount = collected.filter { $0.sig.count >= 6 }.count
        if strongCount > 0 && noGrowStreak >= 2 {
            liveEndNote = "稳定成功"
            succeed(with: collected.map { $0.text })
            return
        }
        if collected.isEmpty {
            setTip("把号码区对准取景范围，正在实时识别…")
        } else if strongCount == 0 {
            setTip("号码还不完整，再靠近一点、让号码占满画面")
        } else {
            setTip("已读到 \(collected.count) 行，继续补全…")
        }
    }

    @objc private func tapShot() {
        guard !done, !busy, !validationPending else { return }
        guard photoReady, session.isRunning else {
            setTip("抓帧还没就绪，稍等一下再点")
            return
        }
        autoShotDone = true
        cancelAutoShot()
        cancelAutoRetry()
        shotAttempt = 1
        startPhotoCapture(tip: "正在拍照…")
    }

    private func startPhotoCapture(tip: String) {
        busy = true
        activeScanSeq += 1
        captureSeq = activeScanSeq
        shotStartAt = CACurrentMediaTime()
        setTip(tip)
        let settings = AVCapturePhotoSettings()
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    /// 6.40：网页判定首张失败后，自动补拍一张（每次抓帧动作最多 2 张）
    private func scheduleAutoRetry() {
        cancelAutoRetry()
        guard !done, !liveMode, shotAttempt < 2 else { return }
        setTip("没解析出号码，自动补拍（2/2）…")
        retryTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.retryTimer = nil
            guard !self.done, !self.busy, !self.validationPending, !self.liveMode else { return }
            guard self.photoReady, self.session.isRunning else {
                self.setTip("抓帧还没就绪，请点「抓一帧」重试")
                return
            }
            self.shotAttempt = 2
            self.startPhotoCapture(tip: "自动补拍（2/2）…")
        }
    }

    private func cancelAutoRetry() {
        retryTimer?.invalidate()
        retryTimer = nil
    }

    private func cancelValidation() {
        validationPending = false
        validationCompletion = nil
    }

    /// 插件收到网页 confirmScanAttempt 后回调（主线程）；timedOut=true 表示网页没按时回调，按旧流程放行
    func completeValidation(accept: Bool, timedOut: Bool = false) {
        guard !done, validationPending else { return }
        validationPending = false
        busy = false
        let cb = validationCompletion
        validationCompletion = nil
        cb?(accept, timedOut)
    }

    /// 引导框：横向 86% 宽不变；高度拉长成竖状（实票是一注一行、多注往下叠），顶部上提到屏高 16%
    private func guideRect() -> CGRect {
        let w = view.bounds.width * 0.86
        let h = min(view.bounds.height * 0.68, 580)
        let x = (view.bounds.width - w) / 2
        let y = max(view.bounds.height * 0.16, 90)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// 四角 L 形描边（局部坐标，配合 cornerLayer.frame = 框）
    private func cornerPath(_ r: CGRect) -> CGPath {
        let len = min(28, min(r.width, r.height) / 3)
        let p = UIBezierPath()
        p.move(to: CGPoint(x: 0, y: len));            p.addLine(to: CGPoint(x: 0, y: 0));            p.addLine(to: CGPoint(x: len, y: 0))
        p.move(to: CGPoint(x: r.width - len, y: 0));  p.addLine(to: CGPoint(x: r.width, y: 0));      p.addLine(to: CGPoint(x: r.width, y: len))
        p.move(to: CGPoint(x: r.width, y: r.height - len)); p.addLine(to: CGPoint(x: r.width, y: r.height)); p.addLine(to: CGPoint(x: r.width - len, y: r.height))
        p.move(to: CGPoint(x: len, y: r.height));     p.addLine(to: CGPoint(x: 0, y: r.height));     p.addLine(to: CGPoint(x: 0, y: r.height - len))
        return p.cgPath
    }

    private func layoutOverlay() {
        guard view.bounds.width > 0, !done else { return }   // 成功后不再重排，避免打断成功动效的 transform
        let hole = guideRect()

        // 直角框：遮罩洞、细边框都不带圆角，四角 L 形描边单独贴上去
        let path = UIBezierPath(rect: view.bounds)
        path.append(UIBezierPath(rect: hole))
        path.usesEvenOddFillRule = true
        dimLayer.frame = view.bounds
        dimLayer.path = path.cgPath

        boxLayer.frame = hole
        boxLayer.path = UIBezierPath(rect: CGRect(origin: .zero, size: hole.size)).cgPath

        cornerLayer.frame = hole
        cornerLayer.path = cornerPath(CGRect(origin: .zero, size: hole.size))

        scanLayer.frame = CGRect(x: hole.minX + 6, y: hole.minY + 8, width: hole.width - 12, height: 3)
        ensureScanAnimation()
        roiRect = computeROI(expand: 0.06)
    }

    /// 把引导框（每边外扩 expand）换算成 Vision 的归一化识别区域。
    /// previewLayer 是 resizeAspectFill，直接用 AVFoundation 的坐标转换，裁切与方向都由它处理；
    /// 设备坐标与输出分辨率无关，所以 4K 视频帧和 12MP 照片都能用同一套换算。
    /// Vision 的 regionOfInterest 原点在左下，所以 y 要翻过来。
    private func computeROI(expand: CGFloat) -> CGRect? {
        guard let pl = previewLayer, view.bounds.width > 0 else { return nil }
        let g = guideRect()
        let r = g.insetBy(dx: -g.width * expand, dy: -g.height * expand)
        let p1 = pl.captureDevicePointConverted(fromLayerPoint: CGPoint(x: r.minX, y: r.minY))
        let p2 = pl.captureDevicePointConverted(fromLayerPoint: CGPoint(x: r.maxX, y: r.maxY))
        let x0 = min(p1.x, p2.x), x1 = max(p1.x, p2.x)
        let y0 = min(p1.y, p2.y), y1 = max(p1.y, p2.y)
        var out = CGRect(x: x0, y: 1 - y1, width: x1 - x0, height: y1 - y0)
        out = out.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        if out.isNull || out.width < 0.1 || out.height < 0.05 { return nil }
        return out
    }

    /// 扫描光带：框内上下往返（单程约 1.3s，框拉高后不显得赶）
    private func ensureScanAnimation() {
        if scanLayer.animation(forKey: "scan") != nil { return }
        let r = guideRect()
        let dist = max(0, r.height - 24)
        let a = CABasicAnimation(keyPath: "transform.translation.y")
        a.fromValue = 0
        a.toValue = dist
        a.duration = 1.3
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        scanLayer.add(a, forKey: "scan")
    }

    /// 绕超层里的指定点 center 缩放（layer.transform 是绕自身 anchorPoint 生效，这里补一个平移分量）
    private func scaleTransform(for layer: CALayer, around center: CGPoint, scale s: CGFloat) -> CATransform3D {
        let p = layer.position
        let t = CATransform3DMakeTranslation((1 - s) * (center.x - p.x), (1 - s) * (center.y - p.y), 0)
        return CATransform3DConcat(t, CATransform3DMakeScale(s, s, 1))
    }

    /// 识别成功：两框统一变绿、线宽都 2、光带隐藏，不做位移缩放（甲方案）；
    /// ⚙「成功动效」可叠加：1=填充（框内绿 15% 闪一次 0.3s）、2=放大（遮罩洞+框+四角+填充整块 scale 1.04 0.18s）、
    /// 3=填充+放大（两者同时开始，总 0.3s）
    private func markSuccess() {
        scanLayer.removeAllAnimations()
        scanLayer.opacity = 0
        let hole = guideRect()
        let c = CGPoint(x: hole.midX, y: hole.midY)
        let fx = Self.okFx()

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        cornerLayer.strokeColor = okTint.cgColor
        boxLayer.strokeColor = okTint.cgColor
        boxLayer.lineWidth = 2
        cornerLayer.lineWidth = 2
        cornerLayer.transform = CATransform3DIdentity
        dimLayer.transform = CATransform3DIdentity
        if fx == 2 || fx == 3 {
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            let s: CGFloat = 1.04
            dimLayer.transform = scaleTransform(for: dimLayer, around: c, scale: s)
            boxLayer.transform = scaleTransform(for: boxLayer, around: c, scale: s)
            cornerLayer.transform = scaleTransform(for: cornerLayer, around: c, scale: s)
        }
        CATransaction.commit()

        if fx == 1 || fx == 3 {
            let fill = CAKeyframeAnimation(keyPath: "fillColor")
            fill.values = [
                UIColor.clear.cgColor,
                okTint.withAlphaComponent(0.15).cgColor,
                UIColor.clear.cgColor
            ]
            fill.keyTimes = [0, 0.5, 1]
            fill.duration = 0.30
            fill.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            boxLayer.add(fill, forKey: "okFill")
        }

        tipLabel.text = "识别成功" + Self.okFxSuffix
        tipLabel.textColor = okTint
    }

    // MARK: - 相机

    private func requestPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { self.startSession() } else { self.finish(nil, "相机权限被拒绝") }
                }
            }
        default:
            finish(nil, "相机权限被拒绝")
        }
    }

    private func startSession() {
        guard !done else { return }

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            finish(nil, "找不到后置摄像头")
            return
        }

        session.beginConfiguration()
        if session.inputs.isEmpty, session.canAddInput(input) { session.addInput(input) }
        cameraDevice = device
        // 抓帧用 .photo：12MP 4:3 全画幅，上下比 16:9 多出不少画面
        session.sessionPreset = .photo
        photoReady = false
        if session.outputs.isEmpty, session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoReady = true
        }

        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isAutoFocusRangeRestrictionSupported {
                device.autoFocusRangeRestriction = .near
            }
            device.unlockForConfiguration()
        } catch {
            // 对焦设置失败不影响识别
        }

        session.commitConfiguration()

        if previewLayer == nil {
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            layer.isHidden = liveMode
            view.layer.insertSublayer(layer, at: 0)
            previewLayer = layer
            if let pc = layer.connection, pc.isVideoOrientationSupported {
                pc.videoOrientation = .portrait
            }
        }

        // previewLayer 就绪后重算一次，保证 ROI 与框的位置对得上
        layoutOverlay()

        if liveMode {
            DispatchQueue.main.async {
                guard self.liveMode, !self.done else { return }
                self.startLiveScanner()
            }
            return
        }
        sessionQueue.async {
            if !self.session.isRunning { self.session.startRunning() }
            // 相机起来后刷新一次提示
            DispatchQueue.main.async {
                if !self.done, !self.liveMode {
                    self.applyModeUI()
                }
            }
        }
    }

    private func stopSessionIfNeeded() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    @objc private func tapClose() {
        if done { return }
        done = true
        cancelAutoShot()
        cancelAutoRetry()
        cancelValidation()
        busy = false
        cancelLiveTimer()
        recordLiveDiag(status: "已关闭取消", lines: [])
        stopLiveScanner()
        stopSessionIfNeeded()
        dismiss(animated: true) {
            self.onFinish?([], "已取消扫描")
        }
    }

    // MARK: - 实时（VisionKit DataScanner）

    @available(iOS 16.0, *)
    fileprivate func liveScannerLines(_ items: [RecognizedItem]) -> [VisualLine] {
        let screenH = max(view.bounds.height, 1)
        var raw: [(midY: CGFloat, height: CGFloat, x: CGFloat, text: String)] = []
        for item in items {
            guard case .text(let textItem) = item else { continue }
            let transcript = textItem.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            if transcript.isEmpty { continue }
            let bb = textItem.bounds
            let xs = [bb.topLeft.x, bb.topRight.x, bb.bottomLeft.x, bb.bottomRight.x]
            let ys = [bb.topLeft.y, bb.topRight.y, bb.bottomLeft.y, bb.bottomRight.y]
            let minX = xs.min() ?? 0, minY = ys.min() ?? 0
            let bh = max((ys.max() ?? minY) - minY, 1)
            let parts = transcript.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !parts.isEmpty else { continue }
            let partH = bh / CGFloat(parts.count)
            for (idx, part) in parts.enumerated() {
                let midY = (minY + partH * (CGFloat(idx) + 0.5)) / screenH
                raw.append((midY, max(partH / screenH, 0.001), minX, part))
            }
        }
        guard !raw.isEmpty else { return [] }
        raw.sort { $0.midY < $1.midY }
        var groups: [[(midY: CGFloat, height: CGFloat, x: CGFloat, text: String)]] = []
        for it in raw {
            var placed = false
            if let idx = groups.indices.last, let ref = groups[idx].first {
                let overlap = min(ref.midY + ref.height / 2, it.midY + it.height / 2)
                            - max(ref.midY - ref.height / 2, it.midY - it.height / 2)
                let smaller = min(ref.height, it.height)
                if smaller > 0 && overlap > smaller * 0.5 {
                    groups[idx].append(it)
                    placed = true
                }
            }
            if !placed { groups.append([it]) }
        }
        return groups.map { g in
            let ys = g.map { $0.midY }
            let hs = g.map { $0.height }
            let text = g.sorted { $0.x < $1.x }.map { $0.text }.joined(separator: " ")
            return VisualLine(text: text,
                              midY: ys.reduce(0, +) / CGFloat(max(g.count, 1)),
                              height: hs.max() ?? 0.001)
        }
    }

    /// 归一化矩形（Vision 原点左下）跟着图像一起旋转后，求新尺寸下的包围盒
    private func rotatedROI(_ r: CGRect, orig: CGSize, angle: CGFloat, new: CGSize) -> CGRect {
        guard orig.width > 0, orig.height > 0, new.width > 0, new.height > 0 else { return r }
        let px = CGRect(x: r.minX * orig.width, y: r.minY * orig.height,
                        width: r.width * orig.width, height: r.height * orig.height)
        let cx = orig.width / 2, cy = orig.height / 2
        let cosA = cos(angle), sinA = sin(angle)
        var xs: [CGFloat] = [], ys: [CGFloat] = []
        for p in [CGPoint(x: px.minX, y: px.minY), CGPoint(x: px.maxX, y: px.minY),
                  CGPoint(x: px.minX, y: px.maxY), CGPoint(x: px.maxX, y: px.maxY)] {
            let dx = p.x - cx, dy = p.y - cy
            xs.append(dx * cosA - dy * sinA + cx)
            ys.append(dx * sinA + dy * cosA + cy)
        }
        // 旋转后整体平移过（minX/minY 归零），包围盒同步平移
        let shiftX = (new.width - orig.width) / 2
        let shiftY = (new.height - orig.height) / 2
        let minX = (xs.min() ?? 0) + shiftX, minY = (ys.min() ?? 0) + shiftY
        let maxX = (xs.max() ?? 0) + shiftX, maxY = (ys.max() ?? 0) + shiftY
        let bb = CGRect(x: minX / new.width, y: minY / new.height,
                        width: (maxX - minX) / new.width, height: (maxY - minY) / new.height)
        return bb.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// 把 Vision 的文本块按“同一视觉行”合并：
    /// 垂直区间重叠 ≥ 较小行高的 50% → 同一行，按 x 从左到右用空格拼起来。
    /// 用重叠而不是“y 中心差”，是因为票面倾斜时同一行左右两端的中心 y 会差出半行高。
    private func mergeVisualLinesDetailed(_ obs: [VNRecognizedTextObservation]?) -> [VisualLine] {
        guard let obs = obs, !obs.isEmpty else { return [] }
        var items: [(box: CGRect, text: String)] = []
        for o in obs {
            guard let t = o.topCandidates(1).first?.string else { continue }
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            // 6.34：丢弃体彩票面右侧红条竖排「中国体育彩票」被切成的小碎框：
            // 不含数字、去空白后 ≤2 个字、位于画面最右窄带、单字尺寸 —— 避免拼进号码行/标题行或变成「数量不足」垃圾行
            let b = o.boundingBox
            let compact = trimmed.filter { !$0.isWhitespace && !$0.isNewline }
            if !trimmed.contains(where: { $0.isNumber }),
               compact.count <= 2,
               b.midX > 0.86,
               b.width < 0.04,
               b.height < 0.045 { continue }
            items.append((b, trimmed))
        }
        if items.isEmpty { return [] }

        // Vision 原点在左下：y 越大越靠上
        items.sort { $0.box.midY > $1.box.midY }

        var groups: [[(box: CGRect, text: String)]] = []
        for it in items {
            var placed = false
            if let idx = groups.indices.last, let ref = groups[idx].first {
                let overlap = min(ref.box.maxY, it.box.maxY) - max(ref.box.minY, it.box.minY)
                let smaller = min(ref.box.height, it.box.height)
                if smaller > 0 && overlap > smaller * 0.5 {
                    groups[idx].append(it)
                    placed = true
                }
            }
            if !placed { groups.append([it]) }
        }
        return groups.map { g in
            let ys = g.map { $0.box.midY }
            let hs = g.map { $0.box.height }
            let text = g.sorted { $0.box.minX < $1.box.minX }.map { $0.text }.joined(separator: " ")
            return VisualLine(text: text,
                              midY: ys.reduce(0, +) / CGFloat(max(g.count, 1)),
                              height: hs.max() ?? 0.02)
        }
    }

    /// 只要文本的版本（照片路径用）
    private func mergeVisualLines(_ obs: [VNRecognizedTextObservation]?) -> [String] {
        mergeVisualLinesDetailed(obs).map { $0.text }
    }

    /// 判“读到完整号码”的门槛：至少一行含 ≥6 位数字
    private func hasStrongLine(_ lines: [String]) -> Bool {
        for l in lines where l.filter({ $0.isNumber }).count >= 6 { return true }
        return false
    }

    // MARK: - 抓帧（照片）路径

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        busy = false
        let seq = captureSeq
        guard !done, !liveMode, seq == activeScanSeq else { return }
        if let err = error {
            recordGrabDiag(imageData: nil, imageSize: nil, ok: false, status: "拍照失败",
                           lines: [], ocrText: [err.localizedDescription], shotAt: shotStartAt,
                           t0: 0, rotationDeg: 0, path: "拍照失败")
            setTip("拍照失败，再点一次「抓一帧」")
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            recordGrabDiag(imageData: nil, imageSize: nil, ok: false, status: "拍照失败",
                           lines: [], ocrText: ["fileDataRepresentation 为空"], shotAt: shotStartAt,
                           t0: 0, rotationDeg: 0, path: "拍照失败")
            setTip("拍照失败，再点一次「抓一帧」")
            return
        }
        guard let image = UIImage(data: data), let cg = image.cgImage else {
            recordGrabDiag(imageData: data, imageSize: nil, ok: false, status: "图片解码失败",
                           lines: [], ocrText: ["UIImage 解码失败"], shotAt: shotStartAt,
                           t0: 0, rotationDeg: 0, path: "图片解码失败")
            setTip("拍照失败，再点一次「抓一帧」")
            return
        }
        recognizePhoto(cg, orientation: cgOrientation(image.imageOrientation),
                       photoData: data, pixelSize: CGSize(width: cg.width, height: cg.height),
                       shotAt: shotStartAt, seq: seq)
    }

    private func cgOrientation(_ o: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch o {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }

    /// 抓帧路径：整张 12MP 照片识别（像素不裁不缩），按开关选走：
    /// ① 找到票边且开「透视校正」→ 四角展开成矩形 → 整张识别（展开图即票面，不再用引导框）
    /// ② 找到票边未开透视 → 超过 3° 按角度旋转 → 按框识别（默认整张识别后按 bbox 过滤；开「只识别框内」用 regionOfInterest）
    /// ③ 找不到票边 → 开「多角度兜底」则小图五角度投票定角度再旋转，否则原样识别
    /// 任一主路径没读到完整号码，都退回原图整张再判一次（兜底）。
    /// 先把 EXIF 方向烘进像素（oriented），之后全在“眼睛看到”的坐标系里，只有一套数字。
    private func recognizePhoto(_ cgImage: CGImage, orientation: CGImagePropertyOrientation,
                                photoData: Data, pixelSize: CGSize, shotAt: CFTimeInterval, seq: Int) {
        guard !done, !liveMode, seq == activeScanSeq else { busy = false; return }
        busy = true
        setTip("正在识别…")
        let roi = roiRect
        let t0 = CACurrentMediaTime()

        // 主线程读一次开关快照，后台全程用这份，避免识别中途切开关前后不一致
        let perspOn = Self.tuneFlag(1)
        let roiOnlyOn = Self.tuneFlag(2)
        let smallOn = Self.tuneFlag(3)
        let scaleUpOn = Self.tuneFlag(4)
        let docSegOn = Self.tuneFlag(5)
        let multiOn = Self.tuneFlag(6)
        let showDiag = Self.tuneFlag(7)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let base = CIImage(cgImage: cgImage)
                .oriented(forExifOrientation: Int32(orientation.rawValue))
            let origSize = base.extent.size

            var photo = base
            var box = roi
            var pathNote = "没找到票边，按普通模式识别"
            var rotationDeg: CGFloat = 0
            var lastOcrText: [String] = []

            let found = self.detectTicketQuad(base, docSeg: docSegOn)
            if let q = found {
                let ang = self.tiltFromCorners(q.quad) ?? 0
                let prefix = q.doc ? "文档分割 · " : ""
                var perspNote = ""
                // 透视：只在这里尝试；被闸拒或展开失败都不丢后面的旋转老路
                if perspOn {
                    if let gate = q.gate {
                        perspNote = "透视跳过（\(gate)）"
                    } else if let pc = self.perspectiveCorrect(base, quad: q.quad, scale: scaleUpOn ? 1.5 : 1.0) {
                        let lines = self.mergeVisualLines(self.runOCR(pc, roi: nil, roiOnly: false, small: smallOn))
                        lastOcrText = lines
                        if self.hasStrongLine(lines) {
                            self.finishPhoto(lines, pathNote: prefix + "透视 \(self.fmtDeg(ang))°", t0: t0,
                                             showDiag: showDiag, rotationDeg: 0, ocrText: lastOcrText,
                                             photoData: photoData, pixelSize: pixelSize, shotAt: shotAt, seq: seq)
                            return
                        }
                        perspNote = "透视未成，回退"
                    }
                }
                // 老路：有票边，超 3° 就按角度旋转（跟 pkg15 之前完全一致）
                if abs(ang) > 0.052 {
                    photo = self.rotateCI(base, by: -ang)
                    rotationDeg = ang * 180 / CGFloat.pi
                    if let r = roi {
                        box = self.rotatedROI(r, orig: origSize, angle: -ang, new: photo.extent.size)
                    }
                    pathNote = prefix + "旋转 \(self.fmtDeg(ang))°"
                } else {
                    pathNote = prefix + "未倾斜"
                }
                if !perspNote.isEmpty { pathNote += " · " + perspNote }
            } else if multiOn, let ang = self.multiAngleTilt(base) {
                photo = self.rotateCI(base, by: -ang)
                rotationDeg = ang * 180 / CGFloat.pi
                if let r = roi {
                    box = self.rotatedROI(r, orig: origSize, angle: -ang, new: photo.extent.size)
                }
                let d = Int((ang * 180 / CGFloat.pi).rounded())
                pathNote = "没找到票边，多角度（\(d > 0 ? "+" : "")\(d)°）"
            }

            if roiOnlyOn, let b = box {
                // 只识别框内：Vision 的 regionOfInterest 直接在框区域跑，结果坐标相对框，不需要再过滤
                let lines = self.mergeVisualLines(self.runOCR(photo, roi: b, roiOnly: true, small: smallOn))
                lastOcrText = lines
                if self.hasStrongLine(lines) {
                    self.finishPhoto(lines, pathNote: pathNote, t0: t0, showDiag: showDiag,
                                     rotationDeg: rotationDeg, ocrText: lastOcrText,
                                     photoData: photoData, pixelSize: pixelSize, shotAt: shotAt, seq: seq)
                    return
                }
                // 兜底：框内没读到就退整张
                let whole = self.mergeVisualLines(self.runOCR(photo, roi: nil, roiOnly: false, small: smallOn))
                lastOcrText = whole
                if self.hasStrongLine(whole) {
                    self.finishPhoto(whole, pathNote: pathNote + "·兜底整张", t0: t0, showDiag: showDiag,
                                     rotationDeg: rotationDeg, ocrText: lastOcrText,
                                     photoData: photoData, pixelSize: pixelSize, shotAt: shotAt, seq: seq)
                    return
                }
            } else {
                let obs = self.runOCR(photo, roi: nil, roiOnly: false, small: smallOn)
                if let b = box {
                    let inside = obs.filter {
                        b.contains(CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY))
                    }
                    let lines = self.mergeVisualLines(inside)
                    lastOcrText = lines
                    if self.hasStrongLine(lines) {
                        self.finishPhoto(lines, pathNote: pathNote, t0: t0, showDiag: showDiag,
                                         rotationDeg: rotationDeg, ocrText: lastOcrText,
                                         photoData: photoData, pixelSize: pixelSize, shotAt: shotAt, seq: seq)
                        return
                    }
                    // 兜底：框内没读到完整号码，退整张再判一次
                    if inside.count != obs.count {
                        let whole = self.mergeVisualLines(obs)
                        lastOcrText = whole
                        if self.hasStrongLine(whole) {
                            self.finishPhoto(whole, pathNote: pathNote + "·兜底整张", t0: t0, showDiag: showDiag,
                                             rotationDeg: rotationDeg, ocrText: lastOcrText,
                                             photoData: photoData, pixelSize: pixelSize, shotAt: shotAt, seq: seq)
                            return
                        }
                    }
                } else {
                    let lines = self.mergeVisualLines(obs)
                    lastOcrText = lines
                    if self.hasStrongLine(lines) {
                        self.finishPhoto(lines, pathNote: pathNote, t0: t0, showDiag: showDiag,
                                         rotationDeg: rotationDeg, ocrText: lastOcrText,
                                         photoData: photoData, pixelSize: pixelSize, shotAt: shotAt, seq: seq)
                        return
                    }
                }
            }

            let elapsed = CACurrentMediaTime() - t0
            let ocrForDiag = lastOcrText
            DispatchQueue.main.async {
                self.busy = false
                guard !self.done, !self.liveMode, seq == self.activeScanSeq else { return }
                let canRetry = self.onValidateAttempt != nil && self.shotAttempt < 2
                self.recordGrabDiag(imageData: photoData, imageSize: pixelSize, ok: false,
                                    status: canRetry ? "没读到完整号码·自动补拍" : "没读到完整号码",
                                    lines: [], ocrText: ocrForDiag,
                                    shotAt: shotAt, t0: t0, rotationDeg: rotationDeg, path: pathNote)
                if canRetry {
                    self.scheduleAutoRetry()
                } else if showDiag {
                    self.setTip(String(format: "没读到完整号码，再点「抓一帧」\n%@ · %.2fs", pathNote, elapsed))
                } else {
                    self.setTip("没读到完整号码，把票放正、让号码占满框，再点「抓一帧」")
                }
            }
        }
    }

    /// 后台收工：算耗时、拼诊断，回主线程；新流程先交网页确认，失败再自动补拍一张
    private func finishPhoto(_ lines: [String], pathNote: String, t0: CFTimeInterval, showDiag: Bool,
                             rotationDeg: CGFloat, ocrText: [String], photoData: Data,
                             pixelSize: CGSize, shotAt: CFTimeInterval, seq: Int) {
        let elapsed = CACurrentMediaTime() - t0
        let hasBet = Self.hasBetLine(lines)
        let diag: String? = showDiag ? String(format: "%@ · %.2fs · %d 行", pathNote, elapsed, lines.count) : nil
        DispatchQueue.main.async {
            self.busy = false
            guard seq == self.activeScanSeq, !self.done, !self.liveMode else { return }
            if let validator = self.onValidateAttempt {
                self.validationPending = true
                self.busy = true
                self.setTip("正在确认号码…")
                self.validationCompletion = { [weak self] accept, timedOut in
                    guard let self = self, seq == self.activeScanSeq, !self.done, !self.liveMode else { return }
                    if accept {
                        self.recordGrabDiag(imageData: photoData, imageSize: pixelSize,
                                            ok: true, status: timedOut ? "网页确认超时·已放行" : "成功",
                                            lines: lines, ocrText: ocrText, shotAt: shotAt, t0: t0,
                                            rotationDeg: rotationDeg, path: pathNote)
                        self.succeed(with: lines, diag: diag, forceOk: true)
                    } else {
                        let canRetry = self.shotAttempt < 2
                        self.recordGrabDiag(imageData: photoData, imageSize: pixelSize,
                                            ok: false, status: canRetry ? "网页未解析·自动补拍" : "网页未解析",
                                            lines: lines, ocrText: ocrText, shotAt: shotAt, t0: t0,
                                            rotationDeg: rotationDeg, path: pathNote)
                        if canRetry {
                            self.scheduleAutoRetry()
                        } else if showDiag {
                            self.setTip(String(format: "没解析出号码，再点「抓一帧」重试\n%@ · %.2fs", pathNote, elapsed))
                        } else {
                            self.setTip("没解析出号码，再点「抓一帧」重试")
                        }
                    }
                }
                validator(lines)
            } else {
                self.recordGrabDiag(imageData: photoData, imageSize: pixelSize,
                                    ok: hasBet, status: hasBet ? "成功" : "没识别到号码",
                                    lines: lines, ocrText: ocrText, shotAt: shotAt, t0: t0,
                                    rotationDeg: rotationDeg, path: pathNote)
                self.succeed(with: lines, diag: diag)
            }
        }
    }

    private func fmtDeg(_ a: CGFloat) -> String {
        String(format: "%.1f", abs(a) * 180 / CGFloat.pi)
    }

    /// 同步跑一次文字识别（后台线程用）。roiOnly=true 时只识别 roi 区域（Vision 的 regionOfInterest）
    private func runOCR(_ image: CIImage, roi: CGRect?, roiOnly: Bool, small: Bool) -> [VNRecognizedTextObservation] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.minimumTextHeight = small ? 0.004 : 0.008
        if roiOnly, let r = roi {
            req.regionOfInterest = r
        }
        let handler = VNImageRequestHandler(ciImage: image, orientation: .up, options: [:])
        do {
            try handler.perform([req])
        } catch {
            return []
        }
        return req.results as? [VNRecognizedTextObservation] ?? []
    }

    /// 找票边四角：开文档分割时先用文档分割器，没结果自动退回矩形检测。
    /// 只要检测器给出四边形就算找到（用于旋转，和旧版一致）；透视能不能做由 perspectiveGate 单独判，拒了也不丢旋转。
    private func detectTicketQuad(_ image: CIImage, docSeg: Bool) -> (quad: VNRectangleObservation, doc: Bool, gate: String?)? {
        let e = image.extent
        if docSeg {
            if #available(iOS 15.0, *) {
                let req = VNDetectDocumentSegmentationRequest()
                let handler = VNImageRequestHandler(ciImage: image, orientation: .up, options: [:])
                if (try? handler.perform([req])) != nil,
                   let o = (req.results as? [VNRectangleObservation])?.first,
                   o.confidence >= 0.5,
                   quadArea(o) >= 0.02 {
                    return (o, true, self.perspectiveGate(o, extent: e))
                }
            }
        }
        let req = VNDetectRectanglesRequest()
        req.maximumObservations = 1
        req.minimumAspectRatio = 0.2
        req.minimumSize = 0.2
        req.minimumConfidence = 0.5
        req.quadratureTolerance = 35
        let handler = VNImageRequestHandler(ciImage: image, orientation: .up, options: [:])
        guard (try? handler.perform([req])) != nil,
              let o = (req.results as? [VNRectangleObservation])?.first else { return nil }
        return (o, false, self.perspectiveGate(o, extent: e))
    }

    /// 四边形归一化面积（占整张画面的比例，0–1）
    private func quadArea(_ o: VNRectangleObservation) -> CGFloat {
        let n = [o.topLeft, o.topRight, o.bottomRight, o.bottomLeft]
        var a: CGFloat = 0
        for i in 0..<4 {
            let p = n[i], q = n[(i + 1) % 4]
            a += p.x * q.y - q.x * p.y
        }
        return abs(a) / 2
    }

    /// 透视资格闸（只管要不要尝试透视展开；被拒只是不做透视，旋转照旧）：
    /// 角离画面边 0.5%、面积 ≥ 8%、长短边比 1.1–5.0（短票 1.24–1.29、长票 3.86 都过）、置信度 ≥ 0.5。通过返回 nil，被拒返回原因。
    private func perspectiveGate(_ o: VNRectangleObservation, extent: CGRect) -> String? {
        let n = [o.topLeft, o.topRight, o.bottomRight, o.bottomLeft]
        if n.contains(where: { $0.x < 0.005 || $0.x > 0.995 || $0.y < 0.005 || $0.y > 0.995 }) { return "角贴边" }
        let area = quadArea(o)
        if area < 0.08 { return String(format: "面积 %.0f%%", area * 100) }
        let px = n.map { CGPoint(x: $0.x * extent.width, y: $0.y * extent.height) }
        func edge(_ i: Int) -> CGFloat {
            let a = px[i], b = px[(i + 1) % 4]
            let dx = b.x - a.x, dy = b.y - a.y
            return (dx * dx + dy * dy).squareRoot()
        }
        let g1 = (edge(0) + edge(2)) / 2
        let g2 = (edge(1) + edge(3)) / 2
        let ratio = max(g1, g2) / max(min(g1, g2), 0.0001)
        if ratio < 1.1 || ratio > 5.0 { return String(format: "比例 %.1f", ratio) }
        if o.confidence < 0.5 { return String(format: "置信 %.2f", o.confidence) }
        return nil
    }

    /// 把四角按 左上→右上→右下→左下 排好（图像坐标 y 向上；CIPerspectiveCorrection 要这个顺序）
    private func orderedQuad(_ o: VNRectangleObservation, extent: CGRect) -> (CGPoint, CGPoint, CGPoint, CGPoint)? {
        let raw = [o.topLeft, o.topRight, o.bottomRight, o.bottomLeft].map {
            CGPoint(x: extent.minX + $0.x * extent.width, y: extent.minY + $0.y * extent.height)
        }
        let cx = raw.reduce(0) { $0 + $1.x } / 4
        let cy = raw.reduce(0) { $0 + $1.y } / 4
        var pts = raw.sorted {
            atan2($0.y - cy, $0.x - cx) < atan2($1.y - cy, $1.x - cx)
        }
        var signed: CGFloat = 0
        for i in 0..<4 {
            let a = pts[i], b = pts[(i + 1) % 4]
            signed += a.x * b.y - b.x * a.y
        }
        if signed > 0 { pts.reverse() }   // 统一成顺时针（y 向上的图像坐标下 tl→tr→br→bl）
        var start = 0
        var best = CGFloat.greatestFiniteMagnitude
        for (i, p) in pts.enumerated() {
            let score = (p.x - cx) - (p.y - cy)
            if score < best { best = score; start = i }
        }
        return (pts[start], pts[(start + 1) % 4], pts[(start + 2) % 4], pts[(start + 3) % 4])
    }

    /// 四角透视展开：把梯形票面拉成矩形，输出尺寸按真实边长（上下边均长 × 左右边均长）乘倍率
    private func perspectiveCorrect(_ image: CIImage, quad: VNRectangleObservation, scale: CGFloat) -> CIImage? {
        guard let q = orderedQuad(quad, extent: image.extent) else { return nil }
        let (tl, tr, br, bl) = q
        func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            let dx = b.x - a.x, dy = b.y - a.y
            return (dx * dx + dy * dy).squareRoot()
        }
        let w = (dist(tl, tr) + dist(bl, br)) / 2 * scale
        let h = (dist(tl, bl) + dist(tr, br)) / 2 * scale
        guard w >= 100, h >= 100, w <= 8000, h <= 8000 else { return nil }
        guard let f = CIFilter(name: "CIPerspectiveCorrection") else { return nil }
        f.setValue(image, forKey: kCIInputImageKey)
        f.setValue(CIVector(cgPoint: tl), forKey: "inputTopLeft")
        f.setValue(CIVector(cgPoint: tr), forKey: "inputTopRight")
        f.setValue(CIVector(cgPoint: br), forKey: "inputBottomRight")
        f.setValue(CIVector(cgPoint: bl), forKey: "inputBottomLeft")
        guard let out = f.outputImage else { return nil }
        let r = out.extent
        guard r.width.isFinite, r.height.isFinite, r.width >= 50, r.height >= 50 else { return nil }
        // 滤镜输出尺寸是四角外接矩形，按真实宽高比缩回目标尺寸
        let sx = w / r.width, sy = h / r.height
        guard sx.isFinite, sy.isFinite, sx > 0, sy > 0 else { return nil }
        let moved = out.transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
        let scaled = moved.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        return scaled.cropped(to: CGRect(origin: .zero, size: CGSize(width: w, height: h)))
    }

    /// 按角度旋转 CI 图并平移到原点
    private func rotateCI(_ image: CIImage, by angle: CGFloat) -> CIImage {
        let rotated = image.transformed(by: CGAffineTransform(rotationAngle: angle))
        return rotated.transformed(by: CGAffineTransform(translationX: -rotated.extent.minX,
                                                         y: -rotated.extent.minY))
    }

    /// 无票边兜底：原图缩到长边约 1200px，按 -8/-4/0/+4/+8 度各快识一次，
    /// 以“含 ≥4 位数字的行数”打分，选最好的角度；至少 2 行、优于 0° 且不为 0 才采用。
    private func multiAngleTilt(_ image: CIImage) -> CGFloat? {
        let e = image.extent
        let longSide = max(e.width, e.height)
        guard longSide > 1 else { return nil }
        let k = 1200 / longSide
        let small = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        let angles: [CGFloat] = [-8, -4, 0, 4, 8]
        var scores: [(CGFloat, Int)] = []
        for deg in angles {
            let r = rotateCI(small, by: -deg * CGFloat.pi / 180)
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .fast
            req.usesLanguageCorrection = false
            req.recognitionLanguages = ["zh-Hans", "en-US"]
            req.minimumTextHeight = 0.01
            let h = VNImageRequestHandler(ciImage: r, orientation: .up, options: [:])
            guard (try? h.perform([req])) != nil else { continue }
            let lines = mergeVisualLines(req.results as? [VNRecognizedTextObservation])
            var score = 0
            for l in lines where l.filter({ $0.isNumber }).count >= 4 { score += 1 }
            scores.append((deg, score))
        }
        let s0 = scores.first(where: { $0.0 == 0 })?.1 ?? 0
        guard let top = scores.max(by: { $0.1 < $1.1 }) else { return nil }
        guard top.1 >= 2, top.1 > s0, abs(top.0) >= 4 else { return nil }
        return top.0 * CGFloat.pi / 180
    }

    /// 票面倾斜角：四条边取最长边，角度归到 ±45°。
    /// 长短边互相垂直、相差 90°，对 90° 取模后两者一致，所以取哪条边都不影响结果；
    /// 归到 ±45° 同时消掉“上边其实是侧边”的 90° 歧义。
    private func tiltFromCorners(_ o: VNRectangleObservation) -> CGFloat? {
        let pts = [o.topLeft, o.topRight, o.bottomRight, o.bottomLeft]
        var bestLen: CGFloat = 0
        var bestAngle: CGFloat = 0
        for i in 0..<4 {
            let a = pts[i], b = pts[(i + 1) % 4]
            let dx = b.x - a.x, dy = b.y - a.y
            let len = (dx * dx + dy * dy).squareRoot()
            if len > bestLen {
                bestLen = len
                bestAngle = atan2(dy, dx)
            }
        }
        guard bestLen > 0.0001 else { return nil }
        var ang = bestAngle
        let deg = ang * 180 / CGFloat.pi
        if deg > 45 {
            ang -= CGFloat.pi / 2
        } else if deg < -45 {
            ang += CGFloat.pi / 2
        }
        return ang
    }

    /// 实时、抓帧两条路径共用的收工动作；diag 非空时在 tip 上显示诊断并多停 0.7 秒让人看清。
    /// 只有识别到 ≥1 注号码（hasBetLine）才走 markSuccess 的变绿/动效；没有号码时框和四角保持原样、不变绿、不缩放
    private func succeed(with lines: [String], diag: String? = nil, forceOk: Bool = false) {
        guard !done else { return }
        done = true
        cancelAutoShot()
        cancelAutoRetry()
        cancelValidation()
        if liveMode {
            recordLiveDiag(status: liveEndNote.isEmpty ? "稳定成功" : liveEndNote, lines: lines)
        }
        stopLiveScanner()
        let hasBet = forceOk || Self.hasBetLine(lines)
        if hasBet { markSuccess() }
        stopSessionIfNeeded()
        let wait: TimeInterval
        if let d = diag, !d.isEmpty {
            tipLabel.text = hasBet ? ("识别成功 · \(d)" + Self.okFxSuffix) : "没识别到号码 · \(d)"
            tipLabel.textColor = hasBet ? okTint : .white
            wait = 1.0
        } else {
            tipLabel.text = hasBet ? ("识别成功" + Self.okFxSuffix) : "没识别到号码"
            tipLabel.textColor = hasBet ? okTint : .white
            wait = 0.45   // 有动效（最长 0.3s）时保证播完
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            self.dismiss(animated: true) {
                self.onFinish?(lines, nil)
            }
        }
    }

    // MARK: - 杂

    private func setTip(_ text: String) {
        tipLabel.text = text
    }

    private func finish(_ lines: [String]?, _ error: String?) {
        if done { return }
        done = true
        cancelAutoShot()
        if liveMode {
            recordLiveDiag(status: liveEndNote.isEmpty ? "超时无结果" : liveEndNote, lines: [])
        }
        stopLiveScanner()
        stopSessionIfNeeded()
        let payload = lines ?? []
        dismiss(animated: true) {
            self.onFinish?(payload, error)
        }
    }

    func cancelAndDismiss() {
        cancelAutoRetry()
        cancelValidation()
        if !done {
            done = true
            cancelAutoShot()
            cancelLiveTimer()
            recordLiveDiag(status: "已关闭取消", lines: [])
            stopLiveScanner()
            stopSessionIfNeeded()
        }
        dismiss(animated: true, completion: nil)
    }
}

@available(iOS 16.0, *)
extension LuckyScanViewController: DataScannerViewControllerDelegate {
    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        guard liveMode, liveActive, !done else { return }
        consumeLiveLines(liveScannerLines(allItems))
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        guard liveMode, liveActive, !done else { return }
        consumeLiveLines(liveScannerLines(allItems))
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didRemove removedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        guard liveMode, liveActive, !done else { return }
        consumeLiveLines(liveScannerLines(allItems))
    }

    func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
        DispatchQueue.main.async {
            guard self.liveMode, self.liveActive, !self.done else { return }
            self.cancelLiveTimer()
            self.recordLiveDiag(status: "实时不可用", lines: [])
            self.stopLiveScanner()
            self.liveMode = false
            UserDefaults.standard.set(false, forKey: Self.liveModeKey)
            self.applyModeUI()
            self.resumePhotoSession(tipAfter: "实时识别不可用，已切回抓帧")
        }
    }
}

// MARK: - 诊断记录界面

private final class ScanDiagCell: UITableViewCell {
    private let thumb = UIImageView()
    private let liveThumb = UILabel()
    private let statusLabel = UILabel()
    private let timeLabel = UILabel()
    private let metricLabel = UILabel()
    private let snippetLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = UIColor(red: 0.086, green: 0.106, blue: 0.125, alpha: 1)
        contentView.layer.cornerRadius = 15
        contentView.layer.borderWidth = 1
        contentView.layer.borderColor = UIColor(white: 1, alpha: 0.08).cgColor
        selectionStyle = .none

        thumb.contentMode = .scaleAspectFill
        thumb.clipsToBounds = true
        thumb.layer.cornerRadius = 8
        thumb.backgroundColor = UIColor(white: 0.9, alpha: 1)
        contentView.addSubview(thumb)

        liveThumb.numberOfLines = 2
        liveThumb.textAlignment = .center
        liveThumb.text = "T\n纯文本"
        liveThumb.textColor = UIColor(red: 0.24, green: 0.86, blue: 0.62, alpha: 1)
        liveThumb.font = .systemFont(ofSize: 10, weight: .semibold)
        liveThumb.backgroundColor = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 0.16)
        liveThumb.layer.cornerRadius = 8
        liveThumb.layer.borderWidth = 1
        liveThumb.layer.borderColor = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 0.4).cgColor
        liveThumb.clipsToBounds = true
        contentView.addSubview(liveThumb)

        statusLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        contentView.addSubview(statusLabel)

        timeLabel.font = .systemFont(ofSize: 10)
        timeLabel.textColor = UIColor(white: 1, alpha: 0.42)
        timeLabel.textAlignment = .right
        contentView.addSubview(timeLabel)

        metricLabel.font = .systemFont(ofSize: 10)
        metricLabel.textColor = UIColor(white: 1, alpha: 0.68)
        contentView.addSubview(metricLabel)

        snippetLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        snippetLabel.textColor = UIColor(white: 1, alpha: 0.64)
        snippetLabel.numberOfLines = 2
        snippetLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(snippetLabel)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ r: ScanDiagRecord) {
        if r.mode == "grab", let url = ScanDiagStore.shared.imageURL(for: r),
           let img = diagLoadThumbnail(url, maxPixel: 160) {
            thumb.image = img
            thumb.isHidden = false
            liveThumb.isHidden = true
        } else {
            thumb.isHidden = true
            liveThumb.isHidden = r.mode == "grab"
        }
        let modeText = r.mode == "grab" ? "抓帧" : "实时"
        statusLabel.text = "\(r.status) · \(modeText)"
        if r.ok {
            statusLabel.textColor = UIColor(red: 0.24, green: 0.86, blue: 0.62, alpha: 1)
        } else if r.status.contains("超时") {
            statusLabel.textColor = UIColor(red: 0.95, green: 0.72, blue: 0.29, alpha: 1)
        } else {
            statusLabel.textColor = UIColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 1)
        }
        timeLabel.text = String(r.time.suffix(8))
        let sign = r.rotationDeg > 0 ? "+" : ""
        metricLabel.text = String(format: "耗时 %.2fs · 旋转 %@%.1f° · hasBetLine %@",
                                  Double(r.durationMs) / 1000.0, sign, r.rotationDeg,
                                  r.hasBetLine ? "true" : "false")
        let sample = r.lines.first ?? r.ocrText.last ?? "（无识别文本）"
        snippetLabel.text = r.lines.isEmpty ? "OCR: \(sample)" : sample
        snippetLabel.textColor = r.lines.isEmpty ? UIColor(white: 1, alpha: 0.48) : UIColor(white: 1, alpha: 0.68)
        snippetLabel.font = r.lines.isEmpty ? .systemFont(ofSize: 10.5) : .monospacedSystemFont(ofSize: 10.5, weight: .regular)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        thumb.frame = CGRect(x: 11, y: 10, width: 58, height: 78)
        liveThumb.frame = thumb.frame
        let x: CGFloat = 80
        let right: CGFloat = 12
        let textW = max(10, w - x - right)
        timeLabel.frame = CGRect(x: w - right - 62, y: 10, width: 62, height: 14)
        statusLabel.frame = CGRect(x: x, y: 10, width: max(10, textW - 66), height: 14)
        metricLabel.frame = CGRect(x: x, y: 27, width: textW, height: 14)
        snippetLabel.frame = CGRect(x: x, y: 44, width: textW, height: 32)
        thumb.layer.cornerRadius = 8
        liveThumb.layer.cornerRadius = 8
    }
}

private final class ScanDiagListViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    var onClose: (() -> Void)?
    private var records: [ScanDiagRecord] = []
    private var filtered: [ScanDiagRecord] = []
    private var filterIndex = 0
    private let summaryLabel = UILabel()
    private let segment = UISegmentedControl(items: ["全部", "抓帧", "实时"])
    private let table = UITableView(frame: .zero, style: .plain)
    private let emptyLabel = UILabel()
    private let exportBtn = UIButton(type: .system)
    private let greenTint = UIColor(red: 0.24, green: 0.86, blue: 0.62, alpha: 1)
    private let tealTint = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 1)
    private let pageBg = UIColor(red: 0.063, green: 0.078, blue: 0.094, alpha: 1)

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = pageBg
        title = "诊断记录"
        navigationController?.navigationBar.tintColor = greenTint
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = pageBg
        appearance.shadowColor = UIColor(white: 1, alpha: 0.1)
        appearance.titleTextAttributes = [.foregroundColor: UIColor.white]
        navigationController?.navigationBar.standardAppearance = appearance
        navigationController?.navigationBar.scrollEdgeAppearance = appearance
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "‹ 返回", style: .plain, target: self, action: #selector(closeTapped))
        let clearItem = UIBarButtonItem(title: "清空", style: .plain, target: self, action: #selector(clearTapped))
        clearItem.tintColor = UIColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 1)
        navigationItem.rightBarButtonItem = clearItem

        summaryLabel.textColor = UIColor(white: 1, alpha: 0.55)
        summaryLabel.font = .systemFont(ofSize: 11.5)
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(summaryLabel)

        segment.selectedSegmentIndex = 0
        segment.selectedSegmentTintColor = tealTint
        segment.addTarget(self, action: #selector(filterChanged), for: .valueChanged)
        segment.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(segment)

        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.rowHeight = 98
        table.dataSource = self
        table.delegate = self
        table.register(ScanDiagCell.self, forCellReuseIdentifier: "diagCell")
        table.contentInset = UIEdgeInsets(top: 4, left: 0, bottom: 84, right: 0)
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)

        emptyLabel.text = "暂无诊断记录\n扫描抓帧或实时识别后会出现在这里"
        emptyLabel.textColor = UIColor(white: 1, alpha: 0.45)
        emptyLabel.font = .systemFont(ofSize: 12.5)
        emptyLabel.numberOfLines = 0
        emptyLabel.textAlignment = .center
        table.backgroundView = emptyLabel

        exportBtn.setTitle("导出全部（index.json + 原图）", for: .normal)
        exportBtn.setTitleColor(greenTint, for: .normal)
        exportBtn.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        exportBtn.backgroundColor = tealTint.withAlphaComponent(0.16)
        exportBtn.layer.cornerRadius = 12
        exportBtn.layer.borderWidth = 1
        exportBtn.layer.borderColor = tealTint.withAlphaComponent(0.55).cgColor
        exportBtn.addTarget(self, action: #selector(exportTapped), for: .touchUpInside)
        exportBtn.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(exportBtn)

        NSLayoutConstraint.activate([
            summaryLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            summaryLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            summaryLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            segment.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 8),
            segment.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            segment.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            segment.heightAnchor.constraint(equalToConstant: 32),
            table.topAnchor.constraint(equalTo: segment.bottomAnchor, constant: 8),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            exportBtn.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            exportBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            exportBtn.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            exportBtn.heightAnchor.constraint(equalToConstant: 42)
        ])
        reloadData()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadData()
    }

    private func reloadData() {
        records = ScanDiagStore.shared.all()
        switch filterIndex {
        case 1: filtered = records.filter { $0.mode == "grab" }
        case 2: filtered = records.filter { $0.mode == "live" }
        default: filtered = records
        }
        let g = records.filter { $0.mode == "grab" }.count
        let l = records.filter { $0.mode == "live" }.count
        summaryLabel.text = "共 \(records.count) 条 · 抓帧 \(g) · 实时 \(l) · 不自动清理"
        navigationItem.rightBarButtonItem?.isEnabled = !records.isEmpty
        exportBtn.isEnabled = !records.isEmpty
        exportBtn.alpha = records.isEmpty ? 0.45 : 1
        table.reloadData()
    }

    @objc private func filterChanged() {
        filterIndex = segment.selectedSegmentIndex
        reloadData()
    }

    @objc private func closeTapped() {
        onClose?()
    }

    @objc private func clearTapped() {
        guard !records.isEmpty else { return }
        let ac = UIAlertController(title: "清空全部诊断记录？",
                                   message: "所有抓帧原图和文本记录都会被删除，无法恢复。不会影响号码记录和识别参数。",
                                   preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: "取消", style: .cancel, handler: nil))
        ac.addAction(UIAlertAction(title: "清空全部", style: .destructive, handler: { [weak self] _ in
            ScanDiagStore.shared.clear()
            self?.reloadData()
        }))
        present(ac, animated: true)
    }

    @objc private func exportTapped() {
        let urls = ScanDiagStore.shared.exportURLs()
        guard !urls.isEmpty else { return }
        let vc = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = exportBtn
        vc.popoverPresentationController?.sourceRect = exportBtn.bounds
        present(vc, animated: true)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        filtered.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "diagCell", for: indexPath) as! ScanDiagCell
        cell.configure(filtered[indexPath.row])
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let vc = ScanDiagDetailViewController(record: filtered[indexPath.row])
        navigationController?.pushViewController(vc, animated: true)
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        98
    }
}

private final class ScanDiagDetailViewController: UIViewController {
    private let record: ScanDiagRecord
    private let greenTint = UIColor(red: 0.24, green: 0.86, blue: 0.62, alpha: 1)
    private let tealTint = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 1)
    private let pageBg = UIColor(red: 0.063, green: 0.078, blue: 0.094, alpha: 1)
    private var shareButton: UIButton?

    init(record: ScanDiagRecord) {
        self.record = record
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = pageBg
        title = "记录详情"
        navigationController?.navigationBar.tintColor = greenTint
        let del = UIBarButtonItem(title: "删除", style: .plain, target: self, action: #selector(deleteTapped))
        del.tintColor = UIColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 1)
        navigationItem.rightBarButtonItem = del

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = true
        view.addSubview(scroll)
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24)
        ])

        let isGrab = record.mode == "grab"
        let imageURL = ScanDiagStore.shared.imageURL(for: record)

        let header = UIView()
        header.backgroundColor = UIColor(red: 0.09, green: 0.112, blue: 0.133, alpha: 1)
        header.layer.cornerRadius = 14
        header.layer.borderWidth = 1
        header.layer.borderColor = UIColor(white: 1, alpha: 0.08).cgColor
        let hStack = UIStackView()
        hStack.axis = .vertical
        hStack.spacing = 4
        hStack.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(hStack)
        NSLayoutConstraint.activate([
            hStack.topAnchor.constraint(equalTo: header.topAnchor, constant: 12),
            hStack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            hStack.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            hStack.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -12)
        ])
        let statusLbl = UILabel()
        statusLbl.text = "\(record.status) · \(isGrab ? "抓帧" : "实时")"
        statusLbl.font = .systemFont(ofSize: 15, weight: .semibold)
        if record.ok {
            statusLbl.textColor = greenTint
        } else if record.status.contains("超时") {
            statusLbl.textColor = UIColor(red: 0.95, green: 0.72, blue: 0.29, alpha: 1)
        } else {
            statusLbl.textColor = UIColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 1)
        }
        let timeLbl = UILabel()
        timeLbl.text = record.time + (isGrab ? " · 成功与失败均保留原图与字段" : " · 实时不存图片，仅文本记录")
        timeLbl.font = .systemFont(ofSize: 11)
        timeLbl.textColor = UIColor(white: 1, alpha: 0.48)
        timeLbl.numberOfLines = 0
        hStack.addArrangedSubview(statusLbl)
        hStack.addArrangedSubview(timeLbl)
        stack.addArrangedSubview(header)

        if isGrab {
            if let u = imageURL, let img = diagLoadThumbnail(u, maxPixel: 1400) {
                let iv = UIImageView(image: img)
                iv.contentMode = .scaleAspectFit
                iv.backgroundColor = UIColor(white: 0.1, alpha: 1)
                iv.layer.cornerRadius = 14
                iv.clipsToBounds = true
                iv.heightAnchor.constraint(equalToConstant: 230).isActive = true
                stack.addArrangedSubview(iv)
                let cap = UILabel()
                let w = record.imageW ?? Int(img.size.width * img.scale)
                let h = record.imageH ?? Int(img.size.height * img.scale)
                cap.text = "原图 \(w)×\(h) · \(record.imageFile ?? "")"
                cap.font = .systemFont(ofSize: 10.5)
                cap.textColor = UIColor(white: 1, alpha: 0.45)
                cap.textAlignment = .center
                stack.addArrangedSubview(cap)
            } else {
                let cap = UILabel()
                cap.text = "此条没有原图（拍照失败或图片丢失）"
                cap.font = .systemFont(ofSize: 11.5)
                cap.textColor = UIColor(white: 1, alpha: 0.5)
                cap.textAlignment = .center
                cap.backgroundColor = UIColor(white: 0.1, alpha: 1)
                cap.layer.cornerRadius = 12
                cap.clipsToBounds = true
                cap.heightAnchor.constraint(equalToConstant: 60).isActive = true
                stack.addArrangedSubview(cap)
            }
        }

        var info: [String] = []
        if isGrab {
            let sec = Double(record.durationMs) / 1000.0
            let recSec = record.recognizeMs.map { String(format: "%.2f s", Double($0) / 1000.0) } ?? "—"
            let sign = record.rotationDeg > 0 ? "+" : ""
            info.append(String(format: "总耗时（快门→结果）：%.2f s", sec))
            info.append("识别耗时：\(recSec)")
            info.append(String(format: "旋转角度：%@%.1f°", sign, record.rotationDeg))
            info.append("hasBetLine：\(record.hasBetLine ? "true" : "false")")
        } else {
            info.append(String(format: "耗时（开始扫描→结束）：%.2f s", Double(record.durationMs) / 1000.0))
            info.append("结束方式：\(record.endedBy ?? record.status)")
            info.append("回调次数 / 最大行数：\(record.callbacks ?? 0) 次 / \(record.maxLines ?? 0) 行")
            info.append("旋转角度：0°（不适用）")
            info.append("hasBetLine：\(record.hasBetLine ? "true" : "false")")
        }
        stack.addArrangedSubview(makeCard(title: "识别数据", body: info.joined(separator: "\n"), mono: false))
        stack.addArrangedSubview(makeCard(title: "最终号码行 lines（\(record.lines.count) 行）",
                                          body: record.lines.isEmpty ? "（空）" : record.lines.joined(separator: "\n"),
                                          mono: true))
        stack.addArrangedSubview(makeCard(title: isGrab ? "OCR 原始文本（最后一次识别）" : "OCR 原始文本（最后一次系统返回）",
                                          body: record.ocrText.isEmpty ? "（无）" : record.ocrText.joined(separator: "\n"),
                                          mono: true))
        if let collected = record.collected {
            stack.addArrangedSubview(makeCard(title: "累积到的行（含不完整片段，\(collected.count) 条）",
                                              body: collected.isEmpty ? "（空）" : collected.joined(separator: "\n"),
                                              mono: true))
        }
        if isGrab, let path = record.path, !path.isEmpty {
            stack.addArrangedSubview(makeCard(title: "识别路径 path", body: path, mono: false))
        }

        let btns = UIStackView()
        btns.axis = .horizontal
        btns.spacing = 8
        btns.distribution = .fillEqually
        if isGrab, imageURL != nil {
            let b = makeActionButton("分享原图", color: greenTint, bg: tealTint.withAlphaComponent(0.16))
            b.addTarget(self, action: #selector(shareTapped(_:)), for: .touchUpInside)
            shareButton = b
            btns.addArrangedSubview(b)
        }
        let copyBtn = makeActionButton("复制文本", color: greenTint, bg: tealTint.withAlphaComponent(0.16))
        copyBtn.addTarget(self, action: #selector(copyTapped), for: .touchUpInside)
        btns.addArrangedSubview(copyBtn)
        let delBtn = makeActionButton("删除", color: UIColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 1),
                                      bg: UIColor(red: 1.0, green: 0.42, blue: 0.42, alpha: 0.1))
        delBtn.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)
        btns.addArrangedSubview(delBtn)
        stack.addArrangedSubview(btns)
    }

    private func makeCard(title: String, body: String, mono: Bool) -> UIView {
        let card = UIView()
        card.backgroundColor = UIColor(red: 0.09, green: 0.112, blue: 0.133, alpha: 1)
        card.layer.cornerRadius = 14
        card.layer.borderWidth = 1
        card.layer.borderColor = UIColor(white: 1, alpha: 0.08).cgColor
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 11),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -11)
        ])
        let t = UILabel()
        t.text = title
        t.font = .systemFont(ofSize: 10.5)
        t.textColor = UIColor(white: 1, alpha: 0.48)
        let b = UILabel()
        b.text = body
        b.numberOfLines = 0
        b.lineBreakMode = .byCharWrapping
        b.font = mono ? .monospacedSystemFont(ofSize: 11, weight: .regular) : .systemFont(ofSize: 12)
        b.textColor = UIColor(white: 1, alpha: 0.8)
        stack.addArrangedSubview(t)
        stack.addArrangedSubview(b)
        return card
    }

    private func makeActionButton(_ title: String, color: UIColor, bg: UIColor) -> UIButton {
        let b = UIButton(type: .system)
        b.setTitle(title, for: .normal)
        b.setTitleColor(color, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
        b.backgroundColor = bg
        b.layer.cornerRadius = 11
        b.layer.borderWidth = 1
        b.layer.borderColor = color.withAlphaComponent(0.35).cgColor
        b.heightAnchor.constraint(equalToConstant: 40).isActive = true
        return b
    }

    @objc private func shareTapped(_ sender: UIButton) {
        guard let url = ScanDiagStore.shared.imageURL(for: record) else { return }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = sender
        vc.popoverPresentationController?.sourceRect = sender.bounds
        present(vc, animated: true)
    }

    @objc private func copyTapped() {
        UIPasteboard.general.string = diagReadableText(record)
        let hud = UILabel(frame: CGRect(x: 0, y: 0, width: 150, height: 34))
        hud.center = CGPoint(x: view.bounds.midX, y: view.bounds.height - 140)
        hud.text = "已复制诊断文本"
        hud.textAlignment = .center
        hud.textColor = .white
        hud.font = .systemFont(ofSize: 12)
        hud.backgroundColor = UIColor(white: 0.12, alpha: 0.95)
        hud.layer.cornerRadius = 10
        hud.clipsToBounds = true
        view.addSubview(hud)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { hud.removeFromSuperview() }
    }

    @objc private func deleteTapped() {
        ScanDiagStore.shared.delete(id: record.id)
        navigationController?.popViewController(animated: true)
    }
}
