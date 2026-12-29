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
final class LuckyScanViewController: UIViewController, AVCaptureVideoDataOutputSampleBufferDelegate {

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

    private var busy = false
    private var done = false
    private var lastTry: CFTimeInterval = 0
    private var hitStreak = 0
    private let tryInterval: CFTimeInterval = 0.45

    private let tint = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 1)
    private let okTint = UIColor(red: 0.24, green: 0.86, blue: 0.62, alpha: 1)

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        buildUI()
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

        NSLayoutConstraint.activate([
            tipLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            tipLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            tipLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -40),

            closeButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            closeButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            closeButton.widthAnchor.constraint(equalToConstant: 64),
            closeButton.heightAnchor.constraint(equalToConstant: 32)
        ])
    }

    /// 引导框：横向 86% 宽、贴上部三分之一，高度不超过 220
    private func guideRect() -> CGRect {
        let w = view.bounds.width * 0.86
        let h = min(view.bounds.height * 0.34, 220)
        let x = (view.bounds.width - w) / 2
        let y = max(view.bounds.height * 0.30, 90)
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
    }

    /// 扫描光带：框内上下往返（1.6s 一个来回）
    private func ensureScanAnimation() {
        if scanLayer.animation(forKey: "scan") != nil { return }
        let r = guideRect()
        let dist = max(0, r.height - 24)
        let a = CABasicAnimation(keyPath: "transform.translation.y")
        a.fromValue = 0
        a.toValue = dist
        a.duration = 0.8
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
        session.beginConfiguration()
        if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        } else if session.canSetSessionPreset(.hd1280x720) {
            session.sessionPreset = .hd1280x720
        } else {
            session.sessionPreset = .high
        }

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            session.commitConfiguration()
            finish(nil, "找不到后置摄像头")
            return
        }
        if session.canAddInput(input) { session.addInput(input) }

        // 视频流取帧（无快门声），帧率交给 alwaysDiscardsLateVideoFrames 控制
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }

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

        if let conn = videoOutput.connection(with: .video), conn.isVideoOrientationSupported {
            conn.videoOrientation = .portrait
        }

        DispatchQueue.global(qos: .userInitiated).async {
            self.session.startRunning()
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
        guard !done, !busy else { return }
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
        guard error == nil, let observed = request.results as? [VNRecognizedTextObservation], !observed.isEmpty else {
            hitStreak = 0
            setTip("没读到文字，请靠近一点，把号码区对准框内")
            return
        }

        var lines: [String] = []
        for obs in observed {
            if let text = obs.topCandidates(1).first?.string {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { lines.append(trimmed) }
            }
        }

        // 完整一注的门槛：单行至少 6 个数字（双色球 6+1、大乐透 5+2、七星彩 7 都过线；
        // 只有前区 5 个的残行过不了，避免把半行当成一注收工）
        let strong = lines.filter { line in
            line.filter { $0.isNumber }.count >= 6
        }
        if strong.isEmpty {
            hitStreak = 0
            setTip("号码还不完整，再靠近一点、让号码占满框")
            return
        }

        // 连续 2 帧都读到完整号码才收工，避免抓到刚对焦时的糊帧
        hitStreak += 1
        if hitStreak < 2 {
            setTip("已读到号码，确认中…")
            return
        }

        done = true
        markSuccess()
        stopSessionIfNeeded()
        let result = lines
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
            self.dismiss(animated: true) {
                self.onFinish?(result, nil)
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
