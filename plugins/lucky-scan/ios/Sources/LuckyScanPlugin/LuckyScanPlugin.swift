import Foundation
import UIKit
import AVFoundation
import Vision
import QuartzCore
import CoreImage
import Capacitor

// 6.15-scan：彩票票面号码扫描（实时预览 + 引导框 + 自动抓一帧识别，不落盘）
// 只在实验线（lucky-pro-scan）里存在；网页层用能力检测决定是否显示菜单项
@objc(LuckyScanPlugin)
public class LuckyScanPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "LuckyScanPlugin"
    public let jsName = "LuckyScan"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "startScan", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "closeScan", returnType: CAPPluginReturnPromise)
    ]

    private var scanner: LuckyScanViewController?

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
            vc.onFinish = { [weak self] lines, err in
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
            self.scanner?.cancelAndDismiss()
            self.scanner = nil
            call.resolve()
        }
    }
}

// 6.18：改用视频流取帧（AVCaptureVideoDataOutput），不再调 capturePhoto —— 系统快门声随之消失。
// 相机一开就连续识别（每 0.45s 一帧），识别到号码自动收工；引导框加四角描边 + 扫描光带，成功时变绿放大。

/// 合并后的一个视觉行：文本 + 在画面里的纵向位置（Vision 归一化，原点左下）
private struct VisualLine {
    let text: String
    let midY: CGFloat
    let height: CGFloat
}

final class LuckyScanViewController: UIViewController, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {

    var onFinish: (([String], String?) -> Void)?

    private let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "lucky.scan.video")
    private var previewLayer: AVCaptureVideoPreviewLayer?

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
    private var contrastControl: UISegmentedControl?
    private var sharpenControl: UISegmentedControl?

    private let photoOutput = AVCapturePhotoOutput()
    private var photoReady = false
    private var videoReady = false
    /// 连拍状态：本轮计划拍几张（1 或 2）、已收到的照片、对焦等待起点
    private var expectedShots = 1
    private var captureQueue: [(CGImage, CGImagePropertyOrientation)] = []
    private var shotWaitStart: CFTimeInterval = 0
    /// true = 实时（视频流取帧，无声）；false = 抓帧（拍一张照片，有快门声）。进来固定是抓帧
    private var liveMode = false

    private var busy = false
    private var done = false
    private var lastTry: CFTimeInterval = 0
    private let tryInterval: CFTimeInterval = 0.45
    /// 多帧累积的行：按画面里的纵向位置归并，同一位置只留一条（数字更多的），避免同一注反复出现
    private var collected: [(sig: String, text: String, midY: CGFloat, height: CGFloat)] = []
    /// 连续多少帧行数没增长且本帧覆盖全部累积行
    private var noGrowStreak = 0
    private var firstTry: CFTimeInterval = 0
    private let maxScanTime: CFTimeInterval = 6.0
    /// 引导框换算出的 Vision 归一化识别区域（原点左下），由主线程算、取帧线程读
    private var roiRect: CGRect?
    private var cameraDevice: AVCaptureDevice?
    /// 当前采集格式是不是实时用的 4K（nil = 还没配过）
    private var formatIsLive: Bool?
    /// 抓帧进场自动拍一次的定时器（老版本是 1.3s，这里用 1.5s）
    private var autoTimer: Timer?
    /// 本轮已经自动拍过（或用户手动拍过），就不再自动拍
    private var autoShotDone = false
    /// 取帧计数：每 5 帧重估一次票面倾斜
    private var frameIndex = 0
    /// 当前票面倾斜角（弧度，正=上边向右上翘）；0 表示不旋转
    private var tiltAngle: CGFloat = 0

    private let tint = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 1)
    private let okTint = UIColor(red: 0.24, green: 0.86, blue: 0.62, alpha: 1)

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        // 每次进来都默认抓帧（稳定准确更好），不记忆上次选择；实时只是本页内的临时切换
        liveMode = false
        // 调参开关的默认值（register 不落盘，只是补默认）
        for it in Self.tuneItems {
            UserDefaults.standard.register(defaults: [it.key: it.def])
        }
        for it in Self.extraBoolItems {
            UserDefaults.standard.register(defaults: [it.key: false])
        }
        UserDefaults.standard.register(defaults: [Self.contrastKey: 0, Self.sharpenKey: 0])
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
    private static let okFxDefault = 3
    private static let okFxTitles = ["填充", "放大", "填充放大"]

    // 6.35 临时实验开关（图像滤镜 + 抓帧策略），默认全关、跨启动保留、长按 ⚙ 一起复位
    private static let grayKey = "luckyscan.tune.gray"
    private static let redKey = "luckyscan.tune.red"
    private static let burst2Key = "luckyscan.tune.burst2"
    private static let fineTiltKey = "luckyscan.tune.fineTilt"
    private static let captureOptKey = "luckyscan.tune.captureOpt"
    private static let contrastKey = "luckyscan.tune.contrast"
    private static let sharpenKey = "luckyscan.tune.sharpen"
    private static let contrastTitles = ["关", "1.15×", "1.3×", "1.5×"]
    private static let sharpenTitles = ["关", "0.3", "0.5", "0.8"]
    private static let contrastValues: [CGFloat] = [1.0, 1.15, 1.3, 1.5]
    private static let sharpenValues: [Float] = [0, 0.3, 0.5, 0.8]
    /// tag 8–12 对应额外 Bool 开关：灰度 / 红通道去红 / 连拍 2 张择优 / 倾斜精修 / 采集端优化
    private static let extraBoolItems: [(tag: Int, key: String, title: String, sub: String)] = [
        (8, "luckyscan.tune.gray", "灰度", "饱和度 → 0，去颜色"),
        (9, "luckyscan.tune.red", "红通道去红", "取 R 通道，红条/红章变白底消失"),
        (10, "luckyscan.tune.burst2", "连拍 2 张择优", "抓帧连拍两张，取行更完整的一张"),
        (11, "luckyscan.tune.fineTilt", "倾斜精修", "两段式角度细化，±10° 内 1° 精度"),
        (12, "luckyscan.tune.captureOpt", "采集端优化", "等对焦/曝光稳定再拍 + 高画质优先")
    ]
    private static func extraSwitch(_ tag: Int) -> Bool {
        guard let it = extraBoolItems.first(where: { $0.tag == tag }) else { return false }
        return UserDefaults.standard.bool(forKey: it.key)
    }
    private static func contrastLevel() -> Int {
        let v = UserDefaults.standard.integer(forKey: contrastKey)
        return (0...3).contains(v) ? v : 0
    }
    private static func sharpenLevel() -> Int {
        let v = UserDefaults.standard.integer(forKey: sharpenKey)
        return (0...3).contains(v) ? v : 0
    }

    private static func tuneFlag(_ tag: Int) -> Bool {
        if let it = tuneItems.first(where: { $0.tag == tag }) {
            return UserDefaults.standard.bool(forKey: it.key)
        }
        if let it = extraBoolItems.first(where: { $0.tag == tag }) {
            return UserDefaults.standard.bool(forKey: it.key)
        }
        return false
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
            // 按非数字切数字段（保留原始空格，不先删空格）
            let segs = half.split(whereSeparator: { !isD($0) })
            // 兜底：整行只有一个数字段、长度 12–14 且不含其它字符（OCR 漏空格的号码行）
            if segs.count == 1, let only = segs.first, (12...14).contains(only.count) {
                let rest = half.filter { !isD($0) }.trimmingCharacters(in: .whitespacesAndNewlines)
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

        // 6.35：内容放进 UIScrollView，面板最大高度到安全区上方，超出可上下滑动
        let sc = UIScrollView()
        sc.translatesAutoresizingMaskIntoConstraints = false
        sc.showsVerticalScrollIndicator = true
        sc.alwaysBounceVertical = true
        p.addSubview(sc)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        sc.addSubview(stack)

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
        stack.setCustomSpacing(8, after: seg)
        okFxControl = seg

        // ===== 图像滤镜 · 临时 =====
        stack.addArrangedSubview(makeSep())
        if let s = stack.arrangedSubviews.last { stack.setCustomSpacing(8, after: s) }
        stack.addArrangedSubview(makeSectionLabel("图像滤镜", temp: true))
        if let s = stack.arrangedSubviews.last { stack.setCustomSpacing(5, after: s) }

        stack.addArrangedSubview(makeTempSwitchRow("灰度", sub: "饱和度 → 0，去颜色", tag: 8, on: Self.extraSwitch(8)))
        stack.setCustomSpacing(6, after: stack.arrangedSubviews.last!)

        stack.addArrangedSubview(makeSmallLabel("对比增强"))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)
        let cSeg = makeSegControl(Self.contrastTitles, selected: Self.contrastLevel(), action: #selector(contrastChanged(_:)))
        stack.addArrangedSubview(cSeg)
        stack.setCustomSpacing(6, after: cSeg)
        contrastControl = cSeg

        stack.addArrangedSubview(makeSmallLabel("锐化"))
        stack.setCustomSpacing(4, after: stack.arrangedSubviews.last!)
        let sSeg = makeSegControl(Self.sharpenTitles, selected: Self.sharpenLevel(), action: #selector(sharpenChanged(_:)))
        stack.addArrangedSubview(sSeg)
        stack.setCustomSpacing(6, after: sSeg)
        sharpenControl = sSeg

        stack.addArrangedSubview(makeTempSwitchRow("红通道去红", sub: "取 R 通道，红条/红章变白底消失", tag: 9, on: Self.extraSwitch(9)))

        // ===== 抓帧策略 · 临时 =====
        stack.addArrangedSubview(makeSep())
        if let s = stack.arrangedSubviews.last { stack.setCustomSpacing(8, after: s) }
        stack.addArrangedSubview(makeSectionLabel("抓帧策略", temp: true))
        if let s = stack.arrangedSubviews.last { stack.setCustomSpacing(5, after: s) }

        stack.addArrangedSubview(makeTempSwitchRow("连拍 2 张择优", sub: "抓帧连拍两张，取行更完整的一张", tag: 10, on: Self.extraSwitch(10)))
        stack.addArrangedSubview(makeTempSwitchRow("倾斜精修", sub: "两段式角度细化，±10° 内 1° 精度", tag: 11, on: Self.extraSwitch(11)))
        stack.addArrangedSubview(makeTempSwitchRow("采集端优化", sub: "等对焦/曝光稳定再拍 + 高画质优先", tag: 12, on: Self.extraSwitch(12)))

        let hint = UILabel()
        hint.text = "长按右上角 ⚙ 恢复默认"
        hint.textColor = UIColor(white: 1, alpha: 0.55)
        hint.font = .systemFont(ofSize: 11)
        hint.textAlignment = .center
        // UIStackView 只有 setCustomSpacing(_:after:)，在 hint 之前给上一行加间距
        if let prev = stack.arrangedSubviews.last { stack.setCustomSpacing(8, after: prev) }
        stack.addArrangedSubview(hint)

        NSLayoutConstraint.activate([
            p.topAnchor.constraint(equalTo: gearButton.bottomAnchor, constant: 8),
            p.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            p.widthAnchor.constraint(equalToConstant: 252),
            p.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            sc.topAnchor.constraint(equalTo: p.topAnchor, constant: 10),
            sc.leadingAnchor.constraint(equalTo: p.leadingAnchor, constant: 12),
            sc.trailingAnchor.constraint(equalTo: p.trailingAnchor, constant: -12),
            sc.bottomAnchor.constraint(equalTo: p.bottomAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: sc.contentLayoutGuide.topAnchor),
            stack.leadingAnchor.constraint(equalTo: sc.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: sc.contentLayoutGuide.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: sc.contentLayoutGuide.bottomAnchor),
            stack.widthAnchor.constraint(equalTo: sc.frameLayoutGuide.widthAnchor)
        ])
        // 内容不多时面板高度贴合内容；内容超出安全区时该约束被打破，改为滚动
        let fit = p.heightAnchor.constraint(equalTo: stack.heightAnchor, constant: 20)
        fit.priority = UILayoutPriority(750)
        fit.isActive = true
    }

    private func makeSep() -> UIView {
        let sep = UIView()
        sep.backgroundColor = UIColor(white: 1, alpha: 0.10)
        sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return sep
    }

    private func makeSectionLabel(_ text: String, temp: Bool) -> UILabel {
        let l = UILabel()
        if temp {
            let a = NSMutableAttributedString(string: text + " ", attributes: [
                .font: UIFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: UIColor.white
            ])
            a.append(NSAttributedString(string: "临时", attributes: [
                .font: UIFont.systemFont(ofSize: 10, weight: .regular),
                .foregroundColor: UIColor(red: 0.94, green: 0.70, blue: 0.35, alpha: 1)
            ]))
            l.attributedText = a
        } else {
            l.text = text
            l.textColor = .white
            l.font = .systemFont(ofSize: 13, weight: .medium)
        }
        return l
    }

    private func makeSmallLabel(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text
        l.textColor = .white
        l.font = .systemFont(ofSize: 12.5, weight: .medium)
        return l
    }

    private func makeSegControl(_ titles: [String], selected: Int, action: Selector) -> UISegmentedControl {
        let seg = UISegmentedControl(items: titles)
        seg.selectedSegmentIndex = min(max(selected, 0), titles.count - 1)
        seg.selectedSegmentTintColor = tint
        seg.heightAnchor.constraint(equalToConstant: 30).isActive = true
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
        seg.addTarget(self, action: action, for: .valueChanged)
        return seg
    }

    private func makeTempSwitchRow(_ title: String, sub: String, tag: Int, on: Bool) -> UIStackView {
        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8
        let col = UIStackView()
        col.axis = .vertical
        col.spacing = 1
        let lbl = UILabel()
        lbl.text = title
        lbl.textColor = .white
        lbl.font = .systemFont(ofSize: 13, weight: .medium)
        let sb = UILabel()
        sb.text = sub
        sb.textColor = UIColor(white: 1, alpha: 0.5)
        sb.font = .systemFont(ofSize: 9.5)
        sb.numberOfLines = 2
        col.addArrangedSubview(lbl)
        col.addArrangedSubview(sb)
        let sw = UISwitch()
        sw.tag = tag
        sw.isOn = on
        sw.onTintColor = tint
        sw.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
        sw.setContentHuggingPriority(.required, for: .horizontal)
        sw.addTarget(self, action: #selector(tuneSwitchChanged(_:)), for: .valueChanged)
        row.addArrangedSubview(col)
        row.addArrangedSubview(sw)
        tuneSwitches.append(sw)
        return row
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

    @objc private func tuneSwitchChanged(_ sw: UISwitch) {
        if let it = Self.tuneItems.first(where: { $0.tag == sw.tag }) {
            UserDefaults.standard.set(sw.isOn, forKey: it.key)
            if it.key == Self.autoShotKey { autoShotToggled(sw.isOn) }
        } else if let it = Self.extraBoolItems.first(where: { $0.tag == sw.tag }) {
            UserDefaults.standard.set(sw.isOn, forKey: it.key)
        }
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

    @objc private func contrastChanged(_ seg: UISegmentedControl) {
        UserDefaults.standard.set(max(0, min(3, seg.selectedSegmentIndex)), forKey: Self.contrastKey)
    }

    @objc private func sharpenChanged(_ seg: UISegmentedControl) {
        UserDefaults.standard.set(max(0, min(3, seg.selectedSegmentIndex)), forKey: Self.sharpenKey)
    }

    @objc private func longPressGear(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        for it in Self.tuneItems {
            UserDefaults.standard.set(it.def, forKey: it.key)
        }
        for it in Self.extraBoolItems {
            UserDefaults.standard.set(false, forKey: it.key)
        }
        for sw in tuneSwitches {
            if let it = Self.tuneItems.first(where: { $0.tag == sw.tag }) { sw.isOn = it.def }
            else if Self.extraBoolItems.contains(where: { $0.tag == sw.tag }) { sw.isOn = false }
        }
        UserDefaults.standard.set(0, forKey: Self.contrastKey)
        UserDefaults.standard.set(0, forKey: Self.sharpenKey)
        contrastControl?.selectedSegmentIndex = 0
        sharpenControl?.selectedSegmentIndex = 0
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

    /// 模式切换后同步界面：抓帧模式显示按钮、停掉实时累积与扫描线
    private func applyModeUI() {
        // 先配好采集格式，再挂/摘输出：避免在 4K 格式上挂照片输出这种别扭的中间状态
        syncCaptureFormat()
        syncOutputs()
        modeButton.setTitle(liveMode ? "实时" : "抓帧", for: .normal)
        modeButton.setTitleColor(liveMode ? tint : okTint, for: .normal)
        modeButton.layer.borderColor = (liveMode ? tint : okTint).withAlphaComponent(0.7).cgColor
        shotButton.isHidden = liveMode
        scanLayer.isHidden = false
        resetCollect()
        if liveMode {
            setTip("让票边与绿框平行，正在识别…")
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
        firstTry = 0
        frameIndex = 0
        tiltAngle = 0
    }

    /// 按模式切换采集格式：抓帧用 .photo（12MP 4:3 全画幅，上下比 16:9 多不少），实时回到 4K
    private func syncCaptureFormat() {
        guard session.isRunning, let device = cameraDevice else { return }
        if formatIsLive == liveMode { return }
        session.beginConfiguration()
        if liveMode {
            session.sessionPreset = .inputPriority
            if !applyBestFormat(device) {
                session.sessionPreset = .hd1920x1080
            }
        } else {
            session.sessionPreset = .photo
        }
        session.commitConfiguration()
        formatIsLive = liveMode
        if let conn = videoOutput.connection(with: .video), conn.isVideoOrientationSupported {
            conn.videoOrientation = .portrait
        }
        // 4:3 和 16:9 的可见区域不同，框的换算要跟着重算一次
        DispatchQueue.main.async {
            if !self.done { self.layoutOverlay() }
        }
    }

    /// 换输出：实时只要视频流、抓帧只要照片。两路不能共存，否则拍照会被视频流抢带宽拖慢，
    /// 所以按模式互斥挂载（切换时预览会闪一下，但拍照速度回到老版本水平）
    private func syncOutputs() {
        guard session.isRunning else { return }
        let addVideo = liveMode && !videoReady
        let addPhoto = !liveMode && !photoReady
        let dropVideo = !liveMode && videoReady
        let dropPhoto = liveMode && photoReady
        guard addVideo || addPhoto || dropVideo || dropPhoto else { return }

        session.beginConfiguration()
        if addVideo, session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
            videoReady = true
        }
        if addPhoto, session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoReady = true
        }
        if dropVideo {
            session.removeOutput(videoOutput)
            videoReady = false
        }
        if dropPhoto {
            session.removeOutput(photoOutput)
            photoReady = false
        }
        session.commitConfiguration()

        if let conn = videoOutput.connection(with: .video), conn.isVideoOrientationSupported {
            conn.videoOrientation = .portrait
        }
    }

    @objc private func tapMode() {
        liveMode.toggle()
        // 切到抓帧算新的一轮，重新允许自动拍一次；切回实时就把待拍的定时器撤掉
        autoShotDone = false
        cancelAutoShot()
        applyModeUI()
    }
    @objc private func tapShot() {
        guard !done, !busy else { return }
        guard photoReady, session.isRunning else {
            setTip("抓帧还没就绪，稍等一下再点")
            return
        }
        autoShotDone = true
        cancelAutoShot()
        busy = true
        // 6.35 采集端优化：对焦/曝光稳定后再拍 + 高画质优先
        if Self.tuneFlag(12) {
            configureCenterFocus()
            shotWaitStart = CACurrentMediaTime()
            setTip("等待对焦稳定…")
            waitFocusThenShoot()
        } else {
            setTip("正在拍照…")
            beginBurstCapture()
        }
    }

    private func configureCenterFocus() {
        guard let dev = cameraDevice,
              dev.isFocusPointOfInterestSupported,
              dev.isExposurePointOfInterestSupported else { return }
        // 每次先回到连续自动模式再切单次对焦，确保重新触发一轮对焦（已是 autoFocus 时再设不会触发）
        do {
            try dev.lockForConfiguration()
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            dev.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
            if dev.isFocusModeSupported(.autoFocus) { dev.focusMode = .autoFocus }
            dev.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
            if dev.isExposureModeSupported(.autoExpose) { dev.exposureMode = .autoExpose }
            dev.unlockForConfiguration()
        } catch {}
    }

    /// 采集端优化拍完收尾：把单次对焦/曝光恢复为连续自动，避免锁死影响下一张和实时模式
    private func restoreContinuousFocus() {
        guard let dev = cameraDevice else { return }
        do {
            try dev.lockForConfiguration()
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            dev.unlockForConfiguration()
        } catch {}
    }

    private func waitFocusThenShoot() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.done, self.busy else { return }
            // 等待过程中可能已关闭页面或切到实时：会话不可用就放弃本次拍照
            guard self.session.isRunning, self.photoReady else {
                self.busy = false
                self.restoreContinuousFocus()
                self.setTip("抓帧已中断，请重新拍")
                return
            }
            let elapsed = CACurrentMediaTime() - self.shotWaitStart
            let adjusting = (self.cameraDevice?.isAdjustingFocus ?? false) || (self.cameraDevice?.isAdjustingExposure ?? false)
            // 刚切模式瞬间 isAdjustingFocus 可能还没变 true：先至少等 0.12s，再等稳定，总上限 0.8s
            if (elapsed < 0.12 || adjusting) && elapsed < 0.8 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                    self?.waitFocusThenShoot()
                }
                return
            }
            self.setTip("正在拍照…")
            self.beginBurstCapture()
        }
    }

    /// 6.35：连拍 2 张择优 —— 抓帧时拍 1 或 2 张，收齐后统一送识别打分选最优
    private func beginBurstCapture() {
        expectedShots = Self.tuneFlag(10) ? 2 : 1
        captureQueue = []
        shootOnce()
    }

    private func shootOnce() {
        let settings = AVCapturePhotoSettings()
        if Self.tuneFlag(12) {
            // 高画质优先：先抬输出上限，再在本次 settings 上声明，避免超出上限抛异常
            photoOutput.maxPhotoQualityPrioritization = .quality
            settings.photoQualityPrioritization = .quality
        }
        photoOutput.capturePhoto(with: settings, delegate: self)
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
        if session.canAddInput(input) { session.addInput(input) }
        cameraDevice = device

        if liveMode {
            // inputPriority 才能用 activeFormat 手动指定 4K；否则 preset 会覆盖
            session.sessionPreset = .inputPriority
            // 尽量上 4K（3840×2160）：字更大，Vision 才不会把一行拆成两行；拿不到就退 1080p
            if !applyBestFormat(device) {
                session.sessionPreset = .hd1920x1080
            }
        } else {
            // 抓帧用 .photo：12MP 4:3 全画幅，上下比 16:9 多出不少画面
            session.sessionPreset = .photo
        }
        formatIsLive = liveMode

        // 视频流取帧（无快门声），帧率交给 alwaysDiscardsLateVideoFrames 控制
        // 4K 下用 NV12（8bit 420）而不是 BGRA：单帧 12.4MB，省下三分之二内存，Vision 同样认
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)

        // 两路输出互斥：实时只要视频流、抓帧只要照片。同时挂会让 4K 视频流抢带宽，拍照变慢
        videoReady = false
        photoReady = false
        if liveMode {
            if session.canAddOutput(videoOutput) {
                session.addOutput(videoOutput)
                videoReady = true
            }
        } else if session.canAddOutput(photoOutput) {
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

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.insertSublayer(layer, at: 0)
        previewLayer = layer

        if let pc = layer.connection, pc.isVideoOrientationSupported {
            pc.videoOrientation = .portrait
        }
        if let conn = videoOutput.connection(with: .video), conn.isVideoOrientationSupported {
            conn.videoOrientation = .portrait
        }

        // previewLayer 就绪后重算一次，保证 ROI 与框的位置对得上
        layoutOverlay()

        DispatchQueue.global(qos: .userInitiated).async {
            self.session.startRunning()
            // 相机起来后按真实挂载结果刷新一次提示，避免一进页面就误报“不支持抓帧”
            DispatchQueue.main.async {
                if !self.done {
                    self.applyModeUI()
                }
            }
        }
    }

    /// 选设备上最大的 16:9 格式（一般 3840×2160），并锁 30fps；失败返回 false 让上层退回 1080p
    @discardableResult
    private func applyBestFormat(_ device: AVCaptureDevice) -> Bool {
        var best: AVCaptureDevice.Format?
        var bestPixels = 0
        for f in device.formats {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard d.width > 0, d.height > 0, Int(d.width) * 9 == Int(d.height) * 16 else { continue }
            let ok = f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
            guard ok else { continue }
            let px = Int(d.width) * Int(d.height)
            if px > bestPixels { bestPixels = px; best = f }
        }
        guard let fmt = best, bestPixels >= 1920 * 1080 else { return false }
        do {
            try device.lockForConfiguration()
            device.activeFormat = fmt
            let dur = CMTime(value: 1, timescale: 30)
            device.activeVideoMinFrameDuration = dur
            device.activeVideoMaxFrameDuration = dur
            device.unlockForConfiguration()
            return true
        } catch {
            return false
        }
    }

    private func stopSessionIfNeeded() {
        if session.isRunning {
            DispatchQueue.global(qos: .utility).async {
                self.session.stopRunning()
            }
        }
    }

    @objc private func tapClose() {
        if done { return }
        done = true
        stopSessionIfNeeded()
        dismiss(animated: true) {
            self.onFinish?([], "已取消扫描")
        }
    }

    // MARK: - 取帧

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard liveMode, !done, !busy else { return }
        let now = CACurrentMediaTime()
        if now - lastTry < tryInterval { return }
        lastTry = now
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        busy = true

        // 票面倾斜：每 5 帧重估一次；检测不到票边就沿用旧值，变化超过 8° 才更新（避免坐标系来回跳，位置去重才能对齐）
        frameIndex += 1
        if frameIndex % 5 == 1, let a = detectTilt(pixelBuffer) {
            if abs(tiltAngle) < 0.052 || abs(a - tiltAngle) > 0.14 {
                tiltAngle = a
            }
        }

        let request = makeRecognizeRequest()
        let handler: VNImageRequestHandler
        if abs(tiltAngle) > 0.052 {
            // 倾斜超过 3°：把整帧按反方向转正再识别（转正后按新尺寸重算识别区域）
            let ci = CIImage(cvPixelBuffer: pixelBuffer)
            var rotated = ci.transformed(by: CGAffineTransform(rotationAngle: -tiltAngle))
            rotated = rotated.transformed(by: CGAffineTransform(translationX: -rotated.extent.minX,
                                                              y: -rotated.extent.minY))
            if let r = roiRect {
                request.regionOfInterest = rotatedROI(r, orig: ci.extent.size,
                                                      angle: -tiltAngle, new: rotated.extent.size)
            }
            handler = VNImageRequestHandler(ciImage: rotated, orientation: .up, options: [:])
        } else {
            if let roi = roiRect { request.regionOfInterest = roi }
            // 连接方向已固定为 portrait，帧方向与预览一致
            handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        }

        do {
            try handler.perform([request])
        } catch {
            DispatchQueue.main.async { self.busy = false }
        }
    }

    private func makeRecognizeRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest { [weak self] req, err in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.busy = false
                self.handleRecognition(req, err)
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.minimumTextHeight = 0.008
        return request
    }

    /// 找票面四边形，用上边相对水平的夹角度量平面内的左右倾斜；找不到票边就返回 nil（不旋转）
    private func detectTilt(_ pixelBuffer: CVPixelBuffer) -> CGFloat? {
        let req = VNDetectRectanglesRequest()
        req.maximumObservations = 1
        req.minimumAspectRatio = 0.2
        req.minimumSize = 0.2
        req.minimumConfidence = 0.5
        req.quadratureTolerance = 35
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        guard (try? handler.perform([req])) != nil,
              let o = (req.results as? [VNRectangleObservation])?.first else { return nil }
        return tiltFromCorners(o)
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

    private func handleRecognition(_ request: VNRequest, _ error: Error?) {
        guard !done else { return }
        if firstTry == 0 { firstTry = CACurrentMediaTime() }
        let timeout = CACurrentMediaTime() - firstTry > maxScanTime

        // 先按几何位置把“被切碎的同一视觉行”拼回去，再累积
        let lines = mergeVisualLinesDetailed(request.results as? [VNRecognizedTextObservation])

        if lines.isEmpty && collected.isEmpty {
            setTip("没读到文字，请靠近一点，把号码区对准框内")
            if timeout { finish(nil, "没读到号码，请靠近一点再试") }
            return
        }

        var frameSigs: [String] = []
        var grew = false
        for l in lines {
            let sig = String(l.text.filter { $0.isNumber })
            guard sig.count >= 4 else { continue }
            frameSigs.append(sig)
            // 位置去重：找纵向最接近的已有行（同一行带）→ 认定是同一注，只保留数字更多的那份，不再追加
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

        // 上一帧的行里，如果有一半以上在本帧消失了，说明这一帧读到的东西比上一帧少，不算“读全了”
        let covered = frameSigs.count >= collected.count
        if grew || !covered || frameSigs.isEmpty {
            noGrowStreak = 0
        } else {
            noGrowStreak += 1
        }

        let strongCount = collected.filter { $0.sig.count >= 6 }.count

        // 收工：读到过完整号码 + 连续 2 帧行数不再增长且本帧覆盖全部累积行（票读全了就走，不熬 6 秒）
        if (strongCount > 0 && noGrowStreak >= 2) || (timeout && !collected.isEmpty) {
            succeed(with: collected.map { $0.text })
            return
        }

        if timeout && collected.isEmpty {
            finish(nil, "没读到号码，请靠近一点再试")
            return
        }

        if strongCount == 0 {
            if abs(tiltAngle) > 0.052 {
                setTip("票面已自动转正 \(Int(abs(tiltAngle) * 180 / Double.pi))°，继续补全…")
            } else {
                setTip("号码还不完整，再靠近一点、让号码占满框")
            }
        } else {
            setTip("已读到 \(collected.count) 行，继续补全…")
        }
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
        guard !done else {
            restoreContinuousFocus()
            return
        }
        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let image = UIImage(data: data),
              let cg = image.cgImage else {
            busy = false
            captureQueue = []
            expectedShots = 1
            restoreContinuousFocus()
            setTip("拍照失败，再点一次「抓一帧」")
            return
        }
        captureQueue.append((cg, cgOrientation(image.imageOrientation)))
        if captureQueue.count < expectedShots {
            // 6.35 连拍：立刻补拍第二张
            shootOnce()
            return
        }
        let shots = captureQueue
        captureQueue = []
        expectedShots = 1
        restoreContinuousFocus()
        recognizePhotos(shots)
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

    private struct FilterOpts {
        let red: Bool
        let gray: Bool
        let contrast: Int
        let sharpen: Int
    }

    private struct PhotoOpts {
        let perspOn: Bool
        let roiOnlyOn: Bool
        let smallOn: Bool
        let scaleUpOn: Bool
        let docSegOn: Bool
        let multiOn: Bool
        let fineTiltOn: Bool
        let showDiag: Bool
        let roi: CGRect?
        let filter: FilterOpts
        let captureOptOn: Bool
    }

    private struct PhotoOCR {
        let lines: [String]
        let pathNote: String
    }

    private static func currentFilterOpts() -> FilterOpts {
        let d = UserDefaults.standard
        return FilterOpts(red: d.bool(forKey: redKey),
                          gray: d.bool(forKey: grayKey),
                          contrast: contrastLevel(),
                          sharpen: sharpenLevel())
    }

    /// 6.35 抓帧入口：1 张或连拍 2 张，逐张识别后打分择优
    private func recognizePhotos(_ photos: [(CGImage, CGImagePropertyOrientation)]) {
        guard !done, !photos.isEmpty else { return }
        let opts = PhotoOpts(perspOn: Self.tuneFlag(1),
                             roiOnlyOn: Self.tuneFlag(2),
                             smallOn: Self.tuneFlag(3),
                             scaleUpOn: Self.tuneFlag(4),
                             docSegOn: Self.tuneFlag(5),
                             multiOn: Self.tuneFlag(6),
                             fineTiltOn: Self.tuneFlag(11),
                             showDiag: Self.tuneFlag(7),
                             roi: roiRect,
                             filter: Self.currentFilterOpts(),
                             captureOptOn: Self.tuneFlag(12))
        let burst = photos.count > 1
        busy = true
        setTip("正在识别…")
        let t0 = CACurrentMediaTime()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var bestLines: [String] = []
            var bestNote = ""
            var bestIdx = 0
            var bestScore = -1
            var lastNote = ""
            for (i, p) in photos.enumerated() {
                let r = self.recognizePhotoSync(p.0, orientation: p.1, opts: opts)
                lastNote = r.pathNote
                guard !r.lines.isEmpty else { continue }
                let sc = self.scoreLines(r.lines)
                if sc > bestScore {
                    bestScore = sc
                    bestLines = r.lines
                    bestNote = r.pathNote
                    bestIdx = i
                }
            }
            let totalElapsed = CACurrentMediaTime() - t0
            DispatchQueue.main.async {
                self.busy = false
                guard !self.done else { return }
                guard !bestLines.isEmpty else {
                    if opts.showDiag {
                        self.setTip(String(format: "没读到完整号码，再点「抓一帧」\n%@%@ · %.2fs", lastNote, Self.tuneSummary(opts.filter, captureOpt: opts.captureOptOn), totalElapsed))
                    } else {
                        self.setTip("没读到完整号码，把票放正、让号码占满框，再点「抓一帧」")
                    }
                    return
                }
                var note = bestNote
                if burst { note += " · 连拍2选\(bestIdx + 1)" }
                let diag: String? = opts.showDiag ? String(format: "%@%@ · %.2fs · %d 行", note, Self.tuneSummary(opts.filter, captureOpt: opts.captureOptOn), totalElapsed, bestLines.count) : nil
                self.succeed(with: bestLines, diag: diag)
            }
        }
    }

    /// 连拍择优打分：含 ≥4 位数字的行数 → 号码数字总数 → 是否像号码行
    private func scoreLines(_ lines: [String]) -> Int {
        var rich = 0
        var digits = 0
        for l in lines {
            let d = l.filter { $0.isNumber }.count
            digits += d
            if d >= 4 { rich += 1 }
        }
        return rich * 1000 + digits * 10 + (Self.hasBetLine(lines) ? 1 : 0)
    }

    /// 诊断用：按本次识别开始时的快照拼滤镜/采集优化摘要
    private static func tuneSummary(_ f: FilterOpts, captureOpt: Bool) -> String {
        var items: [String] = []
        if f.red { items.append("红通道") } else if f.gray { items.append("灰度") }
        if f.contrast > 0 { items.append("对比" + contrastTitles[f.contrast]) }
        if f.sharpen > 0 { items.append("锐化" + sharpenTitles[f.sharpen]) }
        var parts: [String] = []
        if !items.isEmpty { parts.append("滤镜:" + items.joined(separator: "+")) }
        if captureOpt { parts.append("采集优化") }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
    }

    /// 抓帧路径：整张 12MP 照片识别（像素不裁不缩），按开关选走：
    /// ① 找到票边且开「透视校正」→ 四角展开成矩形 → 整张识别（展开图即票面，不再用引导框）
    /// ② 找到票边未开透视 → 超过门槛角度就旋转 → 按框识别（默认整张识别后按 bbox 过滤；开「只识别框内」用 regionOfInterest）
    /// ③ 找不到票边 → 开启「倾斜精修」先两段式扫角度；否则开「多角度兜底」则小图五角度投票定角度再旋转；否则原样识别
    /// 任一主路径没读到完整号码，都退回原图整张再判一次（兜底）。
    /// 先把 EXIF 方向烘进像素（oriented），之后全在“眼睛看到”的坐标系里，只有一套数字。
    private func recognizePhotoSync(_ cgImage: CGImage, orientation: CGImagePropertyOrientation, opts: PhotoOpts) -> PhotoOCR {
        let roi = opts.roi
        let perspOn = opts.perspOn
        let roiOnlyOn = opts.roiOnlyOn
        let smallOn = opts.smallOn
        let scaleUpOn = opts.scaleUpOn
        let docSegOn = opts.docSegOn
        let multiOn = opts.multiOn
        let fineOn = opts.fineTiltOn

        let base = CIImage(cgImage: cgImage)
            .oriented(forExifOrientation: Int32(orientation.rawValue))
        let origSize = base.extent.size

        var photo = base
        var box = roi
        var pathNote = "没找到票边，按普通模式识别"

        let found = self.detectTicketQuad(base, docSeg: docSegOn)
        if let q = found {
            let ang0 = self.tiltFromCorners(q.quad) ?? 0
            var ang = ang0
            let prefix = q.doc ? "文档分割 · " : ""
            var perspNote = ""
            // 透视：只在这里尝试；被闸拒或展开失败都不丢后面的旋转老路
            if perspOn {
                if let gate = q.gate {
                    perspNote = "透视跳过（\(gate)）"
                } else if let pc = self.perspectiveCorrect(base, quad: q.quad, scale: scaleUpOn ? 1.5 : 1.0) {
                    let pcF = Self.applyFilters(pc, opts.filter)
                    let lines = self.mergeVisualLines(self.runOCR(pcF, roi: nil, roiOnly: false, small: smallOn))
                    if self.hasStrongLine(lines) {
                        return PhotoOCR(lines: lines, pathNote: prefix + "透视 \(self.fmtDeg(ang0))°")
                    }
                    perspNote = "透视未成，回退"
                }
            }
            // 6.35 倾斜精修：只有透视没走通、回退到旋转路径，且角点角度本身 >1° 才细化（避免白跑快识）
            if fineOn && abs(ang0) * 180 / CGFloat.pi > 1.0 {
                ang = self.refineAngle(base, aroundDeg: ang0 * 180 / CGFloat.pi, filter: opts.filter) * CGFloat.pi / 180
            }
            // 老路：有票边，超门槛就按角度旋转（默认 3°；倾斜精修开时门槛降到 1°）
            let tiltThresh: CGFloat = fineOn ? (1.0 * CGFloat.pi / 180) : 0.052
            if abs(ang) > tiltThresh {
                photo = self.rotateCI(base, by: -ang)
                if let r = roi {
                    box = self.rotatedROI(r, orig: origSize, angle: -ang, new: photo.extent.size)
                }
                pathNote = prefix + (fineOn ? "倾斜精修 " : "旋转 ") + self.fmtDeg(ang) + "°"
            } else {
                pathNote = prefix + "未倾斜"
            }
            if !perspNote.isEmpty { pathNote += " · " + perspNote }
        } else if fineOn, let ang = self.fineAngleTilt(base, filter: opts.filter) {
            photo = self.rotateCI(base, by: -ang)
            if let r = roi {
                box = self.rotatedROI(r, orig: origSize, angle: -ang, new: photo.extent.size)
            }
            let d = (ang * 180 / CGFloat.pi).rounded()
            pathNote = "没找到票边，倾斜精修（\(d > 0 ? "+" : "")\(Int(d))°）"
        } else if multiOn, let ang = self.multiAngleTilt(base) {
            photo = self.rotateCI(base, by: -ang)
            if let r = roi {
                box = self.rotatedROI(r, orig: origSize, angle: -ang, new: photo.extent.size)
            }
            let d = Int((ang * 180 / CGFloat.pi).rounded())
            pathNote = "没找到票边，多角度（\(d > 0 ? "+" : "")\(d)°）"
        }

        // 6.35 滤镜只算一次：框内识别和兜底整张共用同一张滤镜图
        let ocrPhoto = Self.applyFilters(photo, opts.filter)
        if roiOnlyOn, let b = box {
            // 只识别框内：Vision 的 regionOfInterest 直接在框区域跑，结果坐标相对框，不需要再过滤
            let lines = self.mergeVisualLines(self.runOCR(ocrPhoto, roi: b, roiOnly: true, small: smallOn))
            if self.hasStrongLine(lines) {
                return PhotoOCR(lines: lines, pathNote: pathNote)
            }
            // 兜底：框内没读到就退整张
            let whole = self.mergeVisualLines(self.runOCR(ocrPhoto, roi: nil, roiOnly: false, small: smallOn))
            if self.hasStrongLine(whole) {
                return PhotoOCR(lines: whole, pathNote: pathNote + "·兜底整张")
            }
        } else {
            let obs = self.runOCR(ocrPhoto, roi: nil, roiOnly: false, small: smallOn)
            if let b = box {
                let inside = obs.filter {
                    b.contains(CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY))
                }
                let lines = self.mergeVisualLines(inside)
                if self.hasStrongLine(lines) {
                    return PhotoOCR(lines: lines, pathNote: pathNote)
                }
                // 兜底：框内没读到完整号码，退整张再判一次
                if inside.count != obs.count {
                    let whole = self.mergeVisualLines(obs)
                    if self.hasStrongLine(whole) {
                        return PhotoOCR(lines: whole, pathNote: pathNote + "·兜底整张")
                    }
                }
            } else {
                let lines = self.mergeVisualLines(obs)
                if self.hasStrongLine(lines) {
                    return PhotoOCR(lines: lines, pathNote: pathNote)
                }
            }
        }
        return PhotoOCR(lines: [], pathNote: pathNote)
    }

    /// 6.35 倾斜精修 · 有票边：在角点角度附近 ±2° 内以 1°→0.5° 细化，选打分最高的角度（度）
    /// 先测 0° 基准分，只有候选严格高于基准才替换，避免平分时被拉到 -2°
    private func refineAngle(_ image: CIImage, aroundDeg baseDeg: CGFloat, filter: FilterOpts) -> CGFloat {
        guard let rawSmall = downscaledForSearch(image) else { return baseDeg }
        let small = Self.applyFilters(rawSmall, filter)
        var bestDeg = baseDeg
        var bestScore = angleScore(small, deg: baseDeg)
        for d in [-2, -1, 1, 2] as [CGFloat] {
            let sc = angleScore(small, deg: baseDeg + d)
            if sc > bestScore { bestScore = sc; bestDeg = baseDeg + d }
        }
        if bestScore > 0 {
            for d in [-0.5, 0.5] as [CGFloat] {
                let sc = angleScore(small, deg: bestDeg + d)
                if sc > bestScore { bestScore = sc; bestDeg = bestDeg + d }
            }
        }
        return bestDeg
    }

    /// 6.35 倾斜精修 · 无票边：±10° 粗扫（3° 步长）再在最优附近 ±2° 细扫（1° 步长），返回弧度；都没读出号码返回 nil
    private func fineAngleTilt(_ image: CIImage, filter: FilterOpts) -> CGFloat? {
        guard let rawSmall = downscaledForSearch(image) else { return nil }
        let small = Self.applyFilters(rawSmall, filter)
        var bestDeg: CGFloat = 0
        var bestScore = -1
        var deg: CGFloat = -10
        while deg <= 10 {
            let sc = angleScore(small, deg: deg)
            if sc > bestScore { bestScore = sc; bestDeg = deg }
            deg += 3
        }
        guard bestScore > 0 else { return nil }
        // 补测 +10°（步长 3 时只扫到 8°）
        let topSc = angleScore(small, deg: 10)
        if topSc > bestScore { bestScore = topSc; bestDeg = 10 }
        for d in [-2, -1, 0, 1, 2] as [CGFloat] {
            let sc = angleScore(small, deg: bestDeg + d)
            if sc > bestScore { bestScore = sc; bestDeg = bestDeg + d }
        }
        guard abs(bestDeg) >= 1 else { return nil }
        return bestDeg * CGFloat.pi / 180
    }

    /// 倾斜搜索用的小图（长边 1200，最快识别档只用来打分）
    private func downscaledForSearch(_ image: CIImage) -> CIImage? {
        let e = image.extent
        let maxSide = max(e.width, e.height)
        guard maxSide > 0 else { return nil }
        let k = min(1, 1200 / maxSide)
        guard k < 1 else { return image }
        return image.transformed(by: CGAffineTransform(scaleX: k, y: k))
    }

    /// 把图按 deg 度旋转后做快速 OCR，score = 含 ≥4 位数字的行数×2 + 数字总数（越小图越快）
    private func angleScore(_ image: CIImage, deg: CGFloat) -> Int {
        let rot = rotateCI(image, by: -deg * CGFloat.pi / 180)
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.minimumTextHeight = 0.008
        let handler = VNImageRequestHandler(ciImage: rot, orientation: .up, options: [:])
        guard (try? handler.perform([req])) != nil else { return -1 }
        let obs = (req.results as? [VNRecognizedTextObservation]) ?? []
        let lines = mergeVisualLines(obs)
        var s = 0
        for l in lines {
            let d = l.filter { $0.isNumber }.count
            if d >= 4 { s += 2 }
            s += d
        }
        return s
    }

    private func fmtDeg(_ a: CGFloat) -> String {
        String(format: "%.1f", abs(a) * 180 / CGFloat.pi)
    }

    /// 6.35 图像滤镜：红通道去红 → 灰度 → 对比 → 锐化（全关直接返回原图，零额外开销）
    private static func applyFilters(_ image: CIImage, _ f: FilterOpts) -> CIImage {
        if !f.red && !f.gray && f.contrast == 0 && f.sharpen == 0 { return image }
        var img = image
        if f.red {
            // 取 R 通道复制到 G/B：红条、红章、红字会变成接近白色的高亮底，红占比差别消失
            if let flt = CIFilter(name: "CIColorMatrix") {
                flt.setValue(img, forKey: kCIInputImageKey)
                flt.setValue(CIVector(x: 1, y: 0, z: 0, w: 0), forKey: "inputRVector")
                flt.setValue(CIVector(x: 1, y: 0, z: 0, w: 0), forKey: "inputGVector")
                flt.setValue(CIVector(x: 1, y: 0, z: 0, w: 0), forKey: "inputBVector")
                flt.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
                flt.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBiasVector")
                if let o = flt.outputImage { img = o }
            }
        }
        if f.gray || f.contrast > 0 {
            if let flt = CIFilter(name: "CIColorControls") {
                flt.setValue(img, forKey: kCIInputImageKey)
                flt.setValue(f.gray ? 0.0 : 1.0, forKey: kCIInputSaturationKey)
                flt.setValue([0.0, 1.15, 1.3, 1.5][f.contrast], forKey: kCIInputContrastKey)
                flt.setValue(1.0, forKey: kCIInputBrightnessKey)
                if let o = flt.outputImage { img = o }
            }
        }
        if f.sharpen > 0 {
            if let flt = CIFilter(name: "CISharpenLuminance") {
                flt.setValue(img, forKey: kCIInputImageKey)
                flt.setValue([0.0, 0.3, 0.5, 0.8][f.sharpen], forKey: kCIInputSharpnessKey)
                if let o = flt.outputImage { img = o }
            }
        }
        return img
    }

    /// 同步跑一次文字识别（后台线程用）。roiOnly=true 时只识别 roi 区域（Vision 的 regionOfInterest）
    /// 图像滤镜由调用方提前套好（同一张图多次 OCR 共用，避免重复算）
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
    private func succeed(with lines: [String], diag: String? = nil) {
        guard !done else { return }
        done = true
        cancelAutoShot()
        let hasBet = Self.hasBetLine(lines)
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
        stopSessionIfNeeded()
        let payload = lines ?? []
        dismiss(animated: true) {
            self.onFinish?(payload, error)
        }
    }

    func cancelAndDismiss() {
        if !done {
            done = true
            cancelAutoShot()
            stopSessionIfNeeded()
        }
        dismiss(animated: true, completion: nil)
    }
}
