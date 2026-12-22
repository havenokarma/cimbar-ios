import UIKit
import AVFoundation

final class DecoderViewController: UIViewController, AVCaptureVideoDataOutputSampleBufferDelegate,
                                   UIDocumentPickerDelegate {
    // capture
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "org.cimbar.session")
    private let frameQueue = DispatchQueue(label: "org.cimbar.frames")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var videoOutput: AVCaptureVideoDataOutput?

    // overlays
    private let guidanceView = GuidanceView()
    private let progressView = ProgressBarsView()
    private let modeButton = UIButton(type: .system)
    private let sendButton = UIButton(type: .system)
    private let statusLabel = UILabel()
    private let hintLabel = UILabel()

    // state
    private let incomingDir: URL
    // 0 = autodetect; 4/66/67/68 = fixed. Guarded: written on main, read on frameQueue.
    private let modeLock = NSLock()
    private var _modeVal: Int = 0
    private var modeVal: Int {
        get { modeLock.lock(); defer { modeLock.unlock() }; return _modeVal }
        set { modeLock.lock(); _modeVal = newValue; modeLock.unlock() }
    }
    private var lastDetectedMode: Int = 68
    private var lastFrameTime: CFAbsoluteTime = 0
    private let minFrameInterval: TimeInterval = 1.0 / 15.0
    private var isExporting = false
    private var sessionConfigured = false
    private var previewContainer: UIView?
    private var openSettingsButton: UIButton?
    private var framesSeen = false
    private var watchdogTimer: Timer?

    private let modeNames: [Int: String] = [4: "4C", 66: "Bu", 67: "Bm", 68: "B"]

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("incoming", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.incomingDir = dir
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        buildUI()
        configureSessionIfNeeded()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        UIApplication.shared.isIdleTimerDisabled = true
        ensureCameraAccess()
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive),
                                               name: UIApplication.willResignActiveNotification, object: nil)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        NotificationCenter.default.removeObserver(self)
        stopSession()
    }

    @objc private func didBecomeActive() {
        UIApplication.shared.isIdleTimerDisabled = true
        ensureCameraAccess()
    }

    @objc private func willResignActive() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        stopSession()
    }

    // MARK: - Camera permission

    private func ensureCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            hidePermissionUI()
            configureSessionIfNeeded()
            startSession()
        case .notDetermined:
            statusLabel.text = "Requesting camera access…"
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if granted {
                        self.statusLabel.text = ""
                        self.configureSessionIfNeeded()
                        self.startSession()
                    } else {
                        self.showPermissionDenied()
                    }
                }
            }
        default:
            showPermissionDenied()
        }
    }

    private func showPermissionDenied() {
        statusLabel.text = "Camera access is disabled.\nEnable it in Settings → Cimbar → Camera, then return here."
        if openSettingsButton == nil {
            let b = UIButton(type: .system)
            b.setTitle("Open Settings", for: .normal)
            b.setTitleColor(.black, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 16, weight: .bold)
            b.backgroundColor = .white
            b.layer.cornerRadius = 16
            b.contentEdgeInsets = UIEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
            b.translatesAutoresizingMaskIntoConstraints = false
            b.addTarget(self, action: #selector(openSettings), for: .touchUpInside)
            view.addSubview(b)
            NSLayoutConstraint.activate([
                b.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                b.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 16),
            ])
            openSettingsButton = b
        }
        openSettingsButton?.isHidden = false
    }

    private func hidePermissionUI() {
        openSettingsButton?.isHidden = true
        if statusLabel.text?.hasPrefix("Camera access is disabled") == true {
            statusLabel.text = ""
        }
    }

    @objc private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func startWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            if !self.framesSeen && self.session.isRunning {
                let auth = AVCaptureDevice.authorizationStatus(for: .video)
                let authStr: String
                switch auth {
                case .authorized: authStr = "authorized"
                case .denied: authStr = "denied"
                case .restricted: authStr = "restricted"
                default: authStr = "notDetermined"
                }
                NSLog("cfc watchdog: no camera frames. auth=\(authStr) running=\(self.session.isRunning) inputs=\(self.session.inputs.count) outputs=\(self.session.outputs.count)")
                self.statusLabel.text = "No camera frames yet (auth: \(authStr)).\nTry switching apps and back, or reinstall."
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = (previewContainer ?? view).bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer?.frame = bounds
        CATransaction.commit()
        guidanceView.frame = view.bounds
        progressView.frame = view.bounds
        updateVideoOrientation()
    }

    // MARK: - UI

    private func buildUI() {
        let previewContainer = UIView()
        previewContainer.backgroundColor = .black
        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(previewContainer)
        self.previewContainer = previewContainer
        NSLayoutConstraint.activate([
            previewContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            previewContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            previewContainer.topAnchor.constraint(equalTo: view.topAnchor),
            previewContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        let pl = AVCaptureVideoPreviewLayer(session: session)
        pl.videoGravity = .resizeAspectFill
        pl.frame = view.bounds
        previewContainer.layer.addSublayer(pl)
        self.previewLayer = pl

        guidanceView.isUserInteractionEnabled = false
        guidanceView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(guidanceView)

        progressView.isUserInteractionEnabled = false
        progressView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(progressView)

        stylePillButton(sendButton, title: "Send  📤")
        stylePillButton(modeButton, title: "Mode: Auto")
        sendButton.addTarget(self, action: #selector(openEncoder), for: .touchUpInside)
        modeButton.addTarget(self, action: #selector(toggleMode), for: .touchUpInside)
        let topBar = UIStackView(arrangedSubviews: [sendButton, modeButton])
        topBar.axis = .horizontal
        topBar.spacing = 10
        topBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topBar)
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            topBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
        ])

        statusLabel.text = ""
        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 58),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -16),
        ])

        hintLabel.text = "Point the camera at an animated cimbar code.  Swipe up to send."
        hintLabel.textColor = UIColor(white: 1.0, alpha: 0.75)
        hintLabel.font = .systemFont(ofSize: 12, weight: .medium)
        hintLabel.textAlignment = .center
        hintLabel.numberOfLines = 2
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hintLabel)
        NSLayoutConstraint.activate([
            hintLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hintLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            hintLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -16),
        ])

        let swipeUp = UISwipeGestureRecognizer(target: self, action: #selector(openEncoder))
        swipeUp.direction = .up
        view.addGestureRecognizer(swipeUp)
    }

    private func stylePillButton(_ button: UIButton, title: String) {
        button.setTitle(title, for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        button.backgroundColor = UIColor(white: 0.0, alpha: 0.55)
        button.layer.cornerRadius = 16
        button.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
    }

    private func updateModeButtonTitle() {
        if modeVal == 0 {
            let detected = modeNames[lastDetectedMode] ?? "B"
            modeButton.setTitle("Mode: Auto (\(detected))", for: .normal)
        } else {
            let name = modeNames[modeVal] ?? "\(modeVal)"
            modeButton.setTitle("Mode: \(name)", for: .normal)
        }
    }

    @objc private func toggleMode() {
        // Mirrors ModeSelToggle in the Android app: toggle Auto <-> detected mode.
        let newMode = (modeVal == 0) ? lastDetectedMode : 0
        modeVal = newMode
        updateModeButtonTitle()
    }

    @objc private func openEncoder() {
        guard presentedViewController == nil else { return }
        let vc = EncoderViewController()
        vc.modalPresentationStyle = .fullScreen
        present(vc, animated: true)
    }

    // MARK: - Capture session

    private func configureSessionIfNeeded() {
        guard !sessionConfigured else { return }
        sessionConfigured = true
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(.hd1920x1080) {
                self.session.sessionPreset = .hd1920x1080
            } else if self.session.canSetSessionPreset(.high) {
                self.session.sessionPreset = .high
            }

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video) else {
                self.session.commitConfiguration()
                DispatchQueue.main.async { [weak self] in
                    self?.statusLabel.text = "No camera device found"
                }
                return
            }
            if let input = try? AVCaptureDeviceInput(device: device), self.session.canAddInput(input) {
                self.session.addInput(input)
            } else {
                self.session.commitConfiguration()
                DispatchQueue.main.async { [weak self] in
                    self?.statusLabel.text = "Could not open the camera (input error)"
                }
                return
            }
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: self.frameQueue)
            if self.session.canAddOutput(output) {
                self.session.addOutput(output)
                self.videoOutput = output
            }
            if let conn = output.connection(with: .video), conn.isVideoOrientationSupported {
                conn.videoOrientation = .landscapeRight
            }
            if (try? device.lockForConfiguration()) != nil {
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            }
            self.session.commitConfiguration()
        }
    }

    private func startSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            DispatchQueue.main.async {
                if self.session.isRunning {
                    self.startWatchdog()
                } else {
                    self.statusLabel.text = "Camera session failed to start"
                }
            }
        }
    }

    private func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func updateVideoOrientation() {
        guard let conn = videoOutput?.connection(with: .video) ?? session.outputs.first?.connection(with: .video),
              conn.isVideoOrientationSupported else { return }
        let orientation: AVCaptureVideoOrientation
        switch view.window?.windowScene?.interfaceOrientation ?? .portrait {
        case .landscapeLeft: orientation = .landscapeLeft
        case .landscapeRight: orientation = .landscapeRight
        case .portraitUpsideDown: orientation = .portraitUpsideDown
        default: orientation = .portrait
        }
        if conn.videoOrientation != orientation {
            conn.videoOrientation = orientation
        }
    }

    // MARK: - Frame processing

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if !framesSeen {
            framesSeen = true
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.watchdogTimer?.invalidate()
                self.watchdogTimer = nil
                if self.statusLabel.text?.hasPrefix("No camera frames") == true ||
                   self.statusLabel.text == "Requesting camera access…" {
                    self.statusLabel.text = ""
                }
            }
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastFrameTime < minFrameInterval { return }
        lastFrameTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        var completedBuf = [CChar](repeating: 0, count: 1024)
        var detected: Int32 = 0
        var status: Int32 = 0
        var progress = [Double](repeating: 0, count: 32)
        var progressCount: Int32 = 32
        let mode = modeVal
        let dataPath = incomingDir.path

        let res = dataPath.withCString { cpath in
            cfc_process_bgra(base.assumingMemoryBound(to: UInt8.self),
                             Int32(width), Int32(height), Int32(bytesPerRow),
                             cpath, Int32(mode),
                             &completedBuf, Int32(completedBuf.count),
                             &detected, &status,
                             &progress, &progressCount)
        }
        let progressSlice = Array(progress.prefix(Int(max(0, progressCount))))
        let completedName: String? = (res == 1) ? String(cString: completedBuf) : nil

        DispatchQueue.main.async { [weak self] in
            self?.apply(status: Int(status), detected: Int(detected),
                        progress: progressSlice, completedName: completedName)
        }
    }

    private func apply(status: Int, detected: Int, progress: [Double], completedName: String?) {
        if detected > 0 && detected != lastDetectedMode {
            lastDetectedMode = detected
            updateModeButtonTitle()
        }
        guidanceView.transferStatus = status
        progressView.progress = progress.map { CGFloat(max(0, min(1, $0))) }

        if status == 2 {
            hintLabel.text = "Decoding frame — keep steady"
        } else if status == 1 {
            hintLabel.text = "Code detected — collecting data"
        }

        if let name = completedName {
            presentExport(named: name)
        }
    }

    // MARK: - Saving the received file

    private func presentExport(named name: String) {
        guard !isExporting else { return }
        let url = incomingDir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        isExporting = true
        statusLabel.text = "File received: \(name)"
        hintLabel.text = "Choose where to save it"

        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = self
        picker.modalPresentationStyle = .formSheet
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finishExport()
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finishExport()
    }

    private func finishExport() {
        isExporting = false
        statusLabel.text = ""
        hintLabel.text = "Point the camera at an animated cimbar code.  Swipe up to send."
        // clean up temp files once exported
        if let files = try? FileManager.default.contentsOfDirectory(at: incomingDir,
                                                                   includingPropertiesForKeys: nil) {
            for f in files { try? FileManager.default.removeItem(at: f) }
        }
    }
}

// MARK: - Guidance brackets (port of drawGuidance in jni.cpp)

final class GuidanceView: UIView {
    /// 0 = idle (white), 1 = partial decode (yellow), 2 = full decode (green)
    var transferStatus: Int = 0 {
        didSet { if oldValue != transferStatus { setNeedsDisplay() } }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let w = bounds.width, h = bounds.height
        let minsz = min(w, h)
        let guideWidth = minsz / 128
        let outlineWidth = guideWidth + minsz / 256
        let guideLength = guideWidth * 8
        let guideOffset = minsz / 32

        let color: UIColor
        switch transferStatus {
        case 1: color = UIColor(red: 1.0, green: 244.0 / 255.0, blue: 94.0 / 255.0, alpha: 1)
        case 2: color = UIColor(red: 0, green: 1, blue: 0, alpha: 1)
        default: color = .white
        }

        let xextra = w > h ? (w - h) / 2 : 0
        let yextra = h > w ? (h - w) / 2 : 0
        let lx = guideOffset + xextra
        let ty = guideOffset + yextra
        let rx = w - guideOffset - guideWidth - xextra
        let by = h - guideOffset - guideWidth - yextra

        ctx.setLineCap(.butt)
        // black outline: L shapes slightly outside
        ctx.setStrokeColor(UIColor.black.cgColor)
        ctx.setLineWidth(max(1, outlineWidth))
        let oo = outlineWidth / 2
        let corners: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (lx, ty, 1, 1), (rx, ty, -1, 1), (lx, by, 1, -1), (rx, by, -1, -1),
        ]
        for (cx, cy, dx, dy) in corners {
            ctx.move(to: CGPoint(x: cx, y: cy))
            ctx.addLine(to: CGPoint(x: cx + CGFloat(dx) * guideLength, y: cy))
            ctx.move(to: CGPoint(x: cx, y: cy))
            ctx.addLine(to: CGPoint(x: cx, y: cy + CGFloat(dy) * guideLength))
            ctx.move(to: CGPoint(x: cx - dx * oo, y: cy - dy * oo))
            ctx.addLine(to: CGPoint(x: cx + dx * guideLength - dx * oo,
                                    y: cy - dy * oo))
            ctx.move(to: CGPoint(x: cx - dx * oo, y: cy - dy * oo))
            ctx.addLine(to: CGPoint(x: cx - dx * oo,
                                    y: cy + dy * guideLength - dy * oo))
            ctx.strokePath()
        }
        // colored guide lines
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(max(1, guideWidth))
        for (cx, cy, dx, dy) in corners {
            ctx.move(to: CGPoint(x: cx, y: cy))
            ctx.addLine(to: CGPoint(x: cx + dx * guideLength, y: cy))
            ctx.move(to: CGPoint(x: cx, y: cy))
            ctx.addLine(to: CGPoint(x: cx, y: cy + dy * guideLength))
            ctx.strokePath()
        }
    }
}

// MARK: - Progress bars (port of drawProgress in jni.cpp)

final class ProgressBarsView: UIView {
    var progress: [CGFloat] = [] {
        didSet { setNeedsDisplay() }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), !progress.isEmpty else { return }
        let w = bounds.width, h = bounds.height
        let minsz = min(w, h)
        let fillWidth = max(1, minsz / 128)
        let outlineWidth = fillWidth + minsz / 256 + 1
        let barLength = minsz / 2 + minsz / 4
        let barOffsetW = (minsz - barLength) / 8
        let barOffsetL = (minsz - barLength) / 2
        let outlineOffset = (outlineWidth - fillWidth) / 2

        var px = barOffsetW
        let py = h - barOffsetL
        for p in progress {
            let fillLength = barLength * max(0, min(1, p))
            ctx.setLineWidth(outlineWidth)
            ctx.setStrokeColor(UIColor.black.cgColor)
            ctx.move(to: CGPoint(x: px - outlineOffset, y: py))
            ctx.addLine(to: CGPoint(x: px - outlineOffset, y: py - barLength))
            ctx.strokePath()

            ctx.setLineWidth(fillWidth)
            ctx.setStrokeColor(UIColor.white.cgColor)
            ctx.move(to: CGPoint(x: px, y: py))
            ctx.addLine(to: CGPoint(x: px, y: py - fillLength))
            ctx.strokePath()
            px += outlineWidth * 2
        }
    }
}
