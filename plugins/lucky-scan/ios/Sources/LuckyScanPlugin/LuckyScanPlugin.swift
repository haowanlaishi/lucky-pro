import Foundation
import UIKit
import AVFoundation
import Vision
import QuartzCore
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

    private let photoOutput = AVCapturePhotoOutput()
    private var photoReady = false
    /// true = 实时（视频流取帧，无声）；false = 抓帧（拍一张照片，有快门声）
    private var liveMode = true
    private let modeKey = "lucky_scan_mode"

    private var busy = false
    private var done = false
    private var lastTry: CFTimeInterval = 0
    private let tryInterval: CFTimeInterval = 0.45
    /// 多帧累积的行（按数字序列去重）：解决“一两帧只读到几行就收工”的缺行问题
    private var collected: [(sig: String, text: String)] = []
    /// 帧间稳定性：连续两帧读到一模一样的行集合才收工
    private var lastFrameSig = ""
    private var stableStreak = 0
    private var firstTry: CFTimeInterval = 0
    private let maxScanTime: CFTimeInterval = 6.0
    /// 引导框换算出的 Vision 归一化识别区域（原点左下），由主线程算、取帧线程读
    private var roiRect: CGRect?

    private let tint = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 1)
    private let okTint = UIColor(red: 0.24, green: 0.86, blue: 0.62, alpha: 1)

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        liveMode = (UserDefaults.standard.string(forKey: modeKey) ?? "live") != "photo"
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
            shotButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    /// 模式切换后同步界面：抓帧模式显示按钮、停掉实时累积与扫描线
    private func applyModeUI() {
        syncPhotoOutput()
        modeButton.setTitle(liveMode ? "实时" : "抓帧", for: .normal)
        modeButton.setTitleColor(liveMode ? tint : okTint, for: .normal)
        modeButton.layer.borderColor = (liveMode ? tint : okTint).withAlphaComponent(0.7).cgColor
        shotButton.isHidden = liveMode
        scanLayer.isHidden = !liveMode
        resetCollect()
        if liveMode {
            setTip("对准票面的号码区，正在识别…")
        } else if photoReady {
            setTip("调好画面后，点下方「抓一帧」")
        } else {
            setTip("这台设备不支持抓帧，请切回「实时」")
        }
    }

    private func resetCollect() {
        collected.removeAll()
        lastFrameSig = ""
        stableStreak = 0
        firstTry = 0
    }

    /// 会话在跑时按模式增删照片输出（切过去预览会闪一下，但实时模式的视频格式不受牵连）
    private func syncPhotoOutput() {
        guard session.isRunning else { return }
        if !liveMode, !photoReady {
            if session.canAddOutput(photoOutput) {
                session.beginConfiguration()
                session.addOutput(photoOutput)
                session.commitConfiguration()
                photoReady = true
            } else {
                setTip("这台设备不支持抓帧，只能实时识别")
            }
        } else if liveMode, photoReady {
            session.beginConfiguration()
            session.removeOutput(photoOutput)
            session.commitConfiguration()
            photoReady = false
        }
    }

    @objc private func tapMode() {
        liveMode.toggle()
        UserDefaults.standard.set(liveMode ? "live" : "photo", forKey: modeKey)
        applyModeUI()
    }

    @objc private func tapShot() {
        guard !done, !busy else { return }
        guard photoReady, session.isRunning else {
            setTip("相机没准备好，切回「实时」再试")
            return
        }
        busy = true
        setTip("正在拍照…")
        let settings = AVCapturePhotoSettings()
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
        guard view.bounds.width > 0 else { return }
        let hole = guideRect()

        let path = UIBezierPath(rect: view.bounds)
        path.append(UIBezierPath(roundedRect: hole, cornerRadius: 12))
        path.usesEvenOddFillRule = true
        dimLayer.frame = view.bounds
        dimLayer.path = path.cgPath

        boxLayer.frame = hole
        boxLayer.path = UIBezierPath(roundedRect: CGRect(origin: .zero, size: hole.size), cornerRadius: 12).cgPath

        cornerLayer.frame = hole
        cornerLayer.path = cornerPath(CGRect(origin: .zero, size: hole.size))

        scanLayer.frame = CGRect(x: hole.minX + 12, y: hole.minY + 8, width: hole.width - 24, height: 3)
        ensureScanAnimation()
        roiRect = computeROI()
    }

    /// 把引导框（每边外扩 6%）换算成 Vision 的归一化识别区域。
    /// previewLayer 是 resizeAspectFill，直接用 AVFoundation 的坐标转换，裁切与方向都由它处理；
    /// Vision 的 regionOfInterest 原点在左下，所以 y 要翻过来。
    private func computeROI() -> CGRect? {
        guard let pl = previewLayer, view.bounds.width > 0 else { return nil }
        let g = guideRect()
        let r = g.insetBy(dx: -g.width * 0.06, dy: -g.height * 0.06)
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

    /// 识别成功：描边与光带转亮绿、框轻微放大，然后由调用方延时收相机
    private func markSuccess() {
        scanLayer.removeAllAnimations()
        scanLayer.opacity = 0
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        cornerLayer.strokeColor = okTint.cgColor
        boxLayer.strokeColor = okTint.cgColor
        boxLayer.lineWidth = 2.5
        cornerLayer.transform = CATransform3DMakeScale(1.04, 1.04, 1)
        CATransaction.commit()
        tipLabel.text = "识别成功"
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
        // inputPriority 才能用 activeFormat 手动指定 4K；否则 preset 会覆盖
        session.sessionPreset = .inputPriority
        if session.canAddInput(input) { session.addInput(input) }

        // 尽量上 4K（3840×2160）：字更大，Vision 才不会把一行拆成两行；拿不到就退 1080p
        if !applyBestFormat(device) {
            session.sessionPreset = .hd1920x1080
        }

        // 视频流取帧（无快门声），帧率交给 alwaysDiscardsLateVideoFrames 控制
        // 4K 下用 NV12（8bit 420）而不是 BGRA：单帧 12.4MB，省下三分之二内存，Vision 同样认
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

        // 照片输出只在“抓帧”模式挂载：避免它拖低实时模式的视频格式，两个模式对比才公平
        photoReady = false
        if !liveMode, session.canAddOutput(photoOutput) {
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
        // 只识别引导框内（外扩 6%）的区域：等同把有效像素放大，还能躲开票面其他文字
        if let roi = roiRect {
            request.regionOfInterest = roi
        }

        // 连接方向已固定为 portrait，帧方向与预览一致
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            DispatchQueue.main.async { self.busy = false }
        }
    }

    private func handleRecognition(_ request: VNRequest, _ error: Error?) {
        guard !done else { return }
        if firstTry == 0 { firstTry = CACurrentMediaTime() }
        let timeout = CACurrentMediaTime() - firstTry > maxScanTime

        // 先按几何位置把“被切碎的同一视觉行”拼回去，再累积
        let lines = mergeVisualLines(request.results as? [VNRecognizedTextObservation])

        if lines.isEmpty && collected.isEmpty {
            setTip("没读到文字，请靠近一点，把号码区对准框内")
            if timeout { finish(nil, "没读到号码，请靠近一点再试") }
            return
        }

        var frameSigs: [String] = []
        for l in lines {
            let sig = String(l.filter { $0.isNumber })
            guard sig.count >= 4 else { continue }
            frameSigs.append(sig)
            if !collected.contains(where: { $0.sig == sig }) {
                collected.append((sig, l))
            }
        }

        // 帧间稳定性：本帧的行集合与上一帧完全相同 → 稳定计数 +1
        let frameSig = frameSigs.joined(separator: "|")
        if frameSig == lastFrameSig && !frameSig.isEmpty {
            stableStreak += 1
        } else {
            lastFrameSig = frameSig
            stableStreak = 0
        }

        let strongCount = collected.filter { $0.sig.count >= 6 }.count

        // 收工：已读到至少一行完整号码，且连续 2 帧读到完全相同的行集合（框内读全了）
        if (strongCount > 0 && stableStreak >= 1) || (timeout && !collected.isEmpty) {
            succeed(with: collected.map { $0.text })
            return
        }

        if timeout && collected.isEmpty {
            finish(nil, "没读到号码，请靠近一点再试")
            return
        }

        if strongCount == 0 {
            setTip("号码还不完整，再靠近一点、让号码占满框")
        } else {
            setTip("已读到 \(collected.count) 行，继续补全…")
        }
    }

    /// 把 Vision 的文本块按“同一视觉行”合并：
    /// 垂直区间重叠 ≥ 较小行高的 50% → 同一行，按 x 从左到右用空格拼起来。
    /// 用重叠而不是“y 中心差”，是因为票面倾斜时同一行左右两端的中心 y 会差出半行高。
    private func mergeVisualLines(_ obs: [VNRecognizedTextObservation]?) -> [String] {
        guard let obs = obs, !obs.isEmpty else { return [] }
        var items: [(box: CGRect, text: String)] = []
        for o in obs {
            guard let t = o.topCandidates(1).first?.string else { continue }
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { items.append((o.boundingBox, trimmed)) }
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
            g.sorted { $0.box.minX < $1.box.minX }.map { $0.text }.joined(separator: " ")
        }
    }

    // MARK: - 抓帧（照片）路径

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        busy = false
        guard !done else { return }
        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let image = UIImage(data: data),
              let cg = image.cgImage else {
            setTip("拍照失败，再点一次「抓一帧」")
            return
        }
        recognizePhoto(cg, orientation: cgOrientation(image.imageOrientation))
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

    /// 抓帧模式：一张照片只识别一次，命中完整号码就收工（不做多帧累积）
    private func recognizePhoto(_ cgImage: CGImage, orientation: CGImagePropertyOrientation) {
        busy = true
        setTip("正在识别…")
        let request = VNRecognizeTextRequest { [weak self] req, err in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.busy = false
                guard !self.done else { return }
                let lines = self.mergeVisualLines(req.results as? [VNRecognizedTextObservation])
                let strong = lines.filter { $0.filter { $0.isNumber }.count >= 6 }
                if err != nil || strong.isEmpty {
                    self.setTip("没读到完整号码，把票放正、让号码占满框，再点「抓一帧」")
                    return
                }
                self.succeed(with: lines)
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.minimumTextHeight = 0.008
        // 照片分辨率和比例可能与预览不同，框的映射不可靠 → 整张识别，引导框只作取景提示

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try handler.perform([request])
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    self.setTip("识别出错，再点一次「抓一帧」")
                }
            }
        }
    }

    /// 实时、抓帧两条路径共用的收工动作
    private func succeed(with lines: [String]) {
        guard !done else { return }
        done = true
        markSuccess()
        stopSessionIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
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
        stopSessionIfNeeded()
        let payload = lines ?? []
        dismiss(animated: true) {
            self.onFinish?(payload, error)
        }
    }

    func cancelAndDismiss() {
        if !done {
            done = true
            stopSessionIfNeeded()
        }
        dismiss(animated: true, completion: nil)
    }
}
