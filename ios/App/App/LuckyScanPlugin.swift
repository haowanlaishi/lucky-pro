import Foundation
import UIKit
import AVFoundation
import Vision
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

final class LuckyScanViewController: UIViewController, AVCapturePhotoCaptureDelegate {

    var onFinish: (([String], String?) -> Void)?

    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private let dimLayer = CAShapeLayer()
    private let boxLayer = CAShapeLayer()
    private let tipLabel = UILabel()
    private let shutterButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)
    private var busy = false
    private var done = false
    private var autoTimer: Timer?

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
        autoTimer?.invalidate()
        autoTimer = nil
        stopSessionIfNeeded()
    }

    // MARK: - UI

    private func buildUI() {
        dimLayer.fillColor = UIColor(white: 0, alpha: 0.55).cgColor
        dimLayer.fillRule = .evenOdd
        view.layer.addSublayer(dimLayer)

        boxLayer.fillColor = UIColor.clear.cgColor
        boxLayer.strokeColor = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 1).cgColor
        boxLayer.lineWidth = 2
        view.layer.addSublayer(boxLayer)

        tipLabel.text = "把票面的「投注号码」放进取景框，自动识别"
        tipLabel.textColor = .white
        tipLabel.font = .systemFont(ofSize: 13, weight: .medium)
        tipLabel.textAlignment = .center
        tipLabel.numberOfLines = 2
        tipLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tipLabel)

        shutterButton.setTitle("手动抓一帧", for: .normal)
        shutterButton.setTitleColor(.white, for: .normal)
        shutterButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .bold)
        shutterButton.backgroundColor = UIColor(red: 0.18, green: 0.66, blue: 0.58, alpha: 1)
        shutterButton.layer.cornerRadius = 20
        shutterButton.translatesAutoresizingMaskIntoConstraints = false
        shutterButton.addTarget(self, action: #selector(tapShutter), for: .touchUpInside)
        view.addSubview(shutterButton)

        closeButton.setTitle("取消", for: .normal)
        closeButton.setTitleColor(.white, for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 14)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addTarget(self, action: #selector(tapClose), for: .touchUpInside)
        view.addSubview(closeButton)

        NSLayoutConstraint.activate([
            tipLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            tipLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            tipLabel.bottomAnchor.constraint(equalTo: shutterButton.topAnchor, constant: -18),

            shutterButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            shutterButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
            shutterButton.widthAnchor.constraint(equalToConstant: 140),
            shutterButton.heightAnchor.constraint(equalToConstant: 40),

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

    private func layoutOverlay() {
        guard view.bounds.width > 0 else { return }
        let hole = UIBezierPath(roundedRect: guideRect(), cornerRadius: 12)
        let path = UIBezierPath(rect: view.bounds)
        path.append(hole)
        path.usesEvenOddFillRule = true
        dimLayer.frame = view.bounds
        dimLayer.path = path.cgPath
        boxLayer.frame = view.bounds
        boxLayer.path = hole.cgPath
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
        session.sessionPreset = .photo

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            session.commitConfiguration()
            finish(nil, "找不到后置摄像头")
            return
        }
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }

        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            device.unlockForConfiguration()
        } catch {
            // 对焦模式设置失败不影响识别，只是可能更依赖重试
        }
        session.commitConfiguration()

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.insertSublayer(layer, at: 0)
        previewLayer = layer

        DispatchQueue.global(qos: .userInitiated).async {
            self.session.startRunning()
            DispatchQueue.main.async {
                guard !self.done else { return }
                self.autoTimer?.invalidate()
                self.autoTimer = Timer.scheduledTimer(withTimeInterval: 1.3, repeats: false) { _ in
                    self.capture()
                }
            }
        }
    }

    private func stopSessionIfNeeded() {
        if session.isRunning {
            DispatchQueue.global(qos: .utility).async {
                self.session.stopRunning()
            }
        }
    }

    // MARK: - 抓帧

    @objc private func tapShutter() {
        capture()
    }

    @objc private func tapClose() {
        if done { return }
        done = true
        autoTimer?.invalidate()
        autoTimer = nil
        stopSessionIfNeeded()
        dismiss(animated: true) {
            self.onFinish?([], "已取消扫描")
        }
    }

    private func capture() {
        guard !done, !busy, session.isRunning else { return }
        busy = true
        setTip("正在识别…")
        let settings = AVCapturePhotoSettings()
        // 不设 flashMode：设备不支持时设置会抛异常，取默认即可
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        busy = false
        guard !done else { return }
        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let image = UIImage(data: data),
              let cgImage = image.cgImage else {
            setTip("抓帧失败，请点「手动抓一帧」重试")
            return
        }
        recognize(cgImage, orientation: cgOrientation(image.imageOrientation))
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

    // MARK: - 识别

    private func recognize(_ cgImage: CGImage, orientation: CGImagePropertyOrientation) {
        let request = VNRecognizeTextRequest { [weak self] req, err in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.handleRecognition(req, err)
            }
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["zh-Hans", "en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try handler.perform([request])
            } catch {
                DispatchQueue.main.async {
                    self.setTip("识别失败，请点「手动抓一帧」重试")
                }
            }
        }
    }

    private func handleRecognition(_ request: VNRequest, _ error: Error?) {
        guard !done else { return }
        guard error == nil, let observed = request.results as? [VNRecognizedTextObservation], !observed.isEmpty else {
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

        // 粗筛：至少要有一行含 4 个以上数字，否则认为没对准号码区
        let digitHeavy = lines.filter { line in
            line.filter { $0.isNumber }.count >= 4
        }
        if digitHeavy.isEmpty {
            setTip("没读到号码，请把号码区放进框内再试")
            return
        }

        done = true
        autoTimer?.invalidate()
        autoTimer = nil
        stopSessionIfNeeded()
        let result = lines
        dismiss(animated: true) {
            self.onFinish?(result, nil)
        }
    }

    // MARK: - 杂

    private func setTip(_ text: String) {
        tipLabel.text = text
    }

    private func finish(_ lines: [String]?, _ error: String?) {
        if done { return }
        done = true
        autoTimer?.invalidate()
        autoTimer = nil
        stopSessionIfNeeded()
        let payload = lines ?? []
        dismiss(animated: true) {
            self.onFinish?(payload, error)
        }
    }

    func cancelAndDismiss() {
        if !done {
            done = true
            autoTimer?.invalidate()
            autoTimer = nil
            stopSessionIfNeeded()
        }
        dismiss(animated: true, completion: nil)
    }
}
