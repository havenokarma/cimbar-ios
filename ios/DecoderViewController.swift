import UIKit
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers

final class DecoderViewController: UIViewController, AVCaptureVideoDataOutputSampleBufferDelegate,
                                   UIDocumentPickerDelegate, PHPickerViewControllerDelegate {
    // capture
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "org.cimbar.session")
    private let frameQueue = DispatchQueue(label: "org.cimbar.frames")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var videoOutput: AVCaptureVideoDataOutput?
    // session state — only touched on sessionQueue
    private var sessionConfigured = false

    // overlays
    private let guidanceView = GuidanceView()
    private let progressView = ProgressBarsView()
    private let modeButton = UIButton(type: .system)
    private let sendButton = UIButton(type: .system)
    private let importButton = UIButton(type: .system)
    private let statusLabel = UILabel()
    private let hintLabel = UILabel()
    private let debugLabel = UILabel()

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
    private var openSettingsButton: UIButton?
    private let frameCounter = FrameCounter()
    private var watchdogTimer: Timer?
    private var debugTimer: Timer?
    private var startRetries = 0
    private let videoLock = NSLock()
    private var _videoDecoding = false
    private var videoDecoding: Bool {
        get { videoLock.lock(); defer { videoLock.unlock() }; return _videoDecoding }
        set { videoLock.lock(); _videoDecoding = newValue; videoLock.unlock() }
    }
    private var pickerIsImport = false
    private let mediaQueue = DispatchQueue(label: "org.cimbar.video", qos: .userInitiated)

    private let modeNames: [Int: String] = [4: "4C", 66: "Bu", 67: "Bm", 68: "B"]

    final class FrameCounter {
        private let lock = NSLock()
        private var value = 0
        private var last = 0
        func bump() {
            lock.lock()
            value += 1
            lock.unlock()
        }
        var count: Int {
            lock.lock(); defer { lock.unlock() }; return value
        }
        func pump() {
            lock.lock(); last = value; lock.unlock()
        }
        var isFlowing: Bool {
            lock.lock(); defer { lock.unlock() }; return value > last
        }
    }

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
        NotificationCenter.default.addObserver(self, selector: #selector(sessionRuntimeError(_:)),
                                               name: .AVCaptureSessionRuntimeError, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionInterrupted(_:)),
                                               name: .AVCaptureSessionWasInterrupted, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionInterruptionEnded(_:)),
                                               name: .AVCaptureSessionInterruptionEnded, object: session)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        NotificationCenter.default.removeObserver(self)
        stopTimers()
        stopSession()
    }

    @objc private func didBecomeActive() {
        UIApplication.shared.isIdleTimerDisabled = true
        ensureCameraAccess()
    }

    @objc private func willResignActive() {
        stopTimers()
        stopSession()
    }

    @objc private func sessionRuntimeError(_ note: Notification) {
        let err = note.userInfo?[AVCaptureSessionErrorKey] as? Error
        let msg = err?.localizedDescription ?? "unknown error"
        NSLog("cfc session runtime error: \(msg)")
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.statusLabel.text = "Camera error: \(msg)\nRetrying…"
            self.retryStartSoon()
        }
    }

    @objc private func sessionInterrupted(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.statusLabel.text = "Camera interrupted…"
        }
    }

    @objc private func sessionInterruptionEnded(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.statusLabel.text = ""
            self.startSessionWhenReady()
        }
    }

    private func retryStartSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.startSessionWhenReady()
        }
    }

    // MARK: - Camera permission

    private func ensureCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            hidePermissionUI()
            startSessionWhenReady()
        case .notDetermined:
            statusLabel.text = "Requesting camera access…"
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if granted {
                        self.statusLabel.text = ""
                        self.startSessionWhenReady()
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

    // MARK: - Timers / diagnostics

    private func stopTimers() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        debugTimer?.invalidate()
        debugTimer = nil
    }

    private func startTimers() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            if self.frameCounter.count == 0 && self.session.isRunning {
                self.statusLabel.text = "No camera frames yet.\nCheck camera permission in Settings → Cimbar."
            }
        }
        debugTimer?.invalidate()
        frameCounter.pump()
        debugTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.updateDebugLabel()
        }
        updateDebugLabel()
    }

    private func updateDebugLabel() {
        if videoDecoding { return }
        let auth: String
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: auth = "ok"
        case .denied: auth = "denied"
        case .restricted: auth = "restricted"
        default: auth = "ask"
        }
        let flowing = frameCounter.isFlowing
        frameCounter.pump()
        let frames = frameCounter.count
        debugLabel.text = "cam \(auth) | inputs \(session.inputs.count) | outputs \(session.outputs.count) | running \(session.isRunning ? 1 : 0) | frames \(frames) \(flowing ? "+" : "-")"
        if frames > 0 {
            if statusLabel.text?.hasPrefix("No camera frames") == true ||
               statusLabel.text == "Requesting camera access…" {
                statusLabel.text = ""
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer?.frame = view.bounds
        CATransaction.commit()
        guidanceView.frame = view.bounds
        progressView.frame = view.bounds
        updateVideoOrientation()
    }

    // MARK: - UI

    private func buildUI() {
        // camera preview at the very bottom of the hierarchy
        let pl = AVCaptureVideoPreviewLayer(session: session)
        pl.videoGravity = .resizeAspectFill
        pl.frame = view.bounds
        view.layer.insertSublayer(pl, at: 0)
        self.previewLayer = pl

        guidanceView.isUserInteractionEnabled = false
        guidanceView.isOpaque = false
        guidanceView.backgroundColor = .clear
        guidanceView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(guidanceView)

        progressView.isUserInteractionEnabled = false
        progressView.isOpaque = false
        progressView.backgroundColor = .clear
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

        stylePillButton(importButton, title: "Import Video")
        importButton.addTarget(self, action: #selector(importVideoTapped), for: .touchUpInside)
        importButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(importButton)
        NSLayoutConstraint.activate([
            importButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            importButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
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

        debugLabel.text = ""
        debugLabel.textColor = UIColor(white: 1.0, alpha: 0.7)
        debugLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        debugLabel.textAlignment = .left
        debugLabel.numberOfLines = 2
        debugLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(debugLabel)
        NSLayoutConstraint.activate([
            debugLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            debugLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -34),
            debugLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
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

    // MARK: - Capture session (all on sessionQueue)

    private func startSessionWhenReady() {
        // AVCaptureSession refuses to start while the app is not active
        // (e.g. right after a permission alert or app switcher).
        guard UIApplication.shared.applicationState == .active else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.sessionConfigured {
                self.configureSessionLocked()
                self.sessionConfigured = true
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            let running = self.session.isRunning
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if running {
                    self.startRetries = 0
                    if self.statusLabel.text?.hasPrefix("Camera error") == true ||
                       self.statusLabel.text == "Camera interrupted…" {
                        self.statusLabel.text = ""
                    }
                    self.startTimers()
                } else if UIApplication.shared.applicationState == .active {
                    self.startRetries += 1
                    if self.startRetries <= 3 {
                        self.statusLabel.text = "Starting camera…"
                        self.retryStartSoon()
                    } else {
                        self.statusLabel.text = "Camera session failed to start\n(see diagnostics below)"
                    }
                }
            }
        }
    }

    private func configureSessionLocked() {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        session.beginConfiguration()
        if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        } else if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video) else {
            session.commitConfiguration()
            DispatchQueue.main.async { [weak self] in
                self?.statusLabel.text = "No camera device found"
            }
            return
        }
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            session.commitConfiguration()
            DispatchQueue.main.async { [weak self] in
                self?.statusLabel.text = "Could not open the camera (input error)"
            }
            return
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        if session.canAddOutput(output) {
            session.addOutput(output)
            videoOutput = output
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
        session.commitConfiguration()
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
        if videoDecoding { return }
        frameCounter.bump()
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

    // MARK: - Import video (decode from a screen recording, no camera)

    @objc private func importVideoTapped() {
        guard !videoDecoding, presentedViewController == nil else { return }
        let sheet = UIAlertController(title: "Import video",
                                      message: "Decode a screen recording of cimbar codes (no camera needed).",
                                      preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "From Photos (screen recording)", style: .default) { [weak self] _ in
            self?.presentPhotoPicker()
        })
        sheet.addAction(UIAlertAction(title: "From Files", style: .default) { [weak self] _ in
            self?.presentFilePickerForImport()
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = importButton
            pop.sourceRect = importButton.bounds
        }
        present(sheet, animated: true)
    }

    private func presentPhotoPicker() {
        var cfg = PHPickerConfiguration()
        cfg.filter = .videos
        cfg.selectionLimit = 1
        let p = PHPickerViewController(configuration: cfg)
        p.delegate = self
        present(p, animated: true)
    }

    private func presentFilePickerForImport() {
        pickerIsImport = true
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie], asCopy: true)
        picker.delegate = self
        picker.modalPresentationStyle = .formSheet
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let item = results.first?.itemProvider else { return }
        let type = UTType.movie.identifier
        guard item.hasItemConformingToTypeIdentifier(type) else {
            statusLabel.text = "Not a video"
            return
        }
        statusLabel.text = "Loading video…"
        item.loadFileRepresentation(forTypeIdentifier: type) { [weak self] url, error in
            guard let self = self else { return }
            guard let url = url else {
                DispatchQueue.main.async { self.statusLabel.text = "Could not load video: \(error?.localizedDescription ?? "unknown")" }
                return
            }
            // the provider URL is temporary — copy it before using
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cimbar-import-\(UUID().uuidString).mov")
            do {
                try FileManager.default.copyItem(at: url, to: tmp)
            } catch {
                DispatchQueue.main.async { self.statusLabel.text = "Could not copy video" }
                return
            }
            DispatchQueue.main.async { self.decodeVideo(at: tmp) }
        }
    }

    private func decodeVideo(at url: URL) {
        guard !videoDecoding else { return }
        videoDecoding = true
        stopTimers()
        stopSession()
        importButton.isEnabled = false
        statusLabel.text = "Decoding video…"
        hintLabel.text = "Reading video frames (no camera)"
        setDebug("video decode started: \(url.lastPathComponent)")

        mediaQueue.async { [weak self] in
            guard let self = self else { return }
            cfc_shutdown()
            let asset = AVURLAsset(url: url)
            guard let track = asset.tracks(withMediaType: .video).first else {
                self.finishVideo(nil, message: "No video track in file")
                try? FileManager.default.removeItem(at: url)
                return
            }
            guard let reader = try? AVAssetReader(asset: asset) else {
                self.finishVideo(nil, message: "Cannot open video")
                try? FileManager.default.removeItem(at: url)
                return
            }
            let settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            out.alwaysCopiesSampleData = false
            guard reader.canAdd(out) else {
                self.finishVideo(nil, message: "Cannot decode video")
                try? FileManager.default.removeItem(at: url)
                return
            }
            reader.add(out)
            guard reader.startReading() else {
                self.finishVideo(nil, message: "Video read error: \(reader.error?.localizedDescription ?? "unknown")")
                try? FileManager.default.removeItem(at: url)
                return
            }

            let duration = CMTimeGetSeconds(asset.duration)
            let dataPath = self.incomingDir.path
            var completedName: String? = nil
            var lastPts = -1.0
            var processed = 0
            var lastUiUpdate = 0.0
            while reader.status == .reading {
                guard let sb = out.copyNextSampleBuffer() else { break }
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
                // cap at ~25 frames/sec of video time
                if pts.isFinite && lastPts >= 0 && pts - lastPts < 0.04 { continue }
                if pts.isFinite { lastPts = pts }
                guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
                guard let base = CVPixelBufferGetBaseAddress(pb) else { continue }
                let width = CVPixelBufferGetWidth(pb)
                let height = CVPixelBufferGetHeight(pb)
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)

                var completedBuf = [CChar](repeating: 0, count: 1024)
                var detected: Int32 = 0
                var status: Int32 = 0
                var progress = [Double](repeating: 0, count: 32)
                var progressCount: Int32 = 32
                let mode = self.modeVal
                let res = dataPath.withCString { cpath in
                    cfc_process_bgra(base.assumingMemoryBound(to: UInt8.self),
                                     Int32(width), Int32(height), Int32(bytesPerRow),
                                     cpath, Int32(mode),
                                     &completedBuf, Int32(completedBuf.count),
                                     &detected, &status,
                                     &progress, &progressCount)
                }
                processed += 1
                let progressSlice = Array(progress.prefix(Int(max(0, progressCount))))
                let detectedVal = Int(detected)
                let statusVal = Int(status)
                let pct = (pts.isFinite && duration > 0) ? Int(max(0, min(100, pts / duration * 100))) : 0
                if res == 1 {
                    completedName = String(cString: completedBuf)
                    break
                }
                if pts.isFinite && pts - lastUiUpdate >= 0.25 {
                    lastUiUpdate = pts
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else { return }
                        self.apply(status: statusVal, detected: detectedVal, progress: progressSlice, completedName: nil)
                        self.statusLabel.text = "Decoding video… \(pct)%"
                    }
                }
            }
            if reader.status == .failed {
                NSLog("cfc video read failed: \(reader.error?.localizedDescription ?? "unknown")")
            }
            try? FileManager.default.removeItem(at: url)
            self.finishVideo(completedName, message: "Video ended: not enough valid frames to rebuild the file", processed: processed)
        }
    }

    private func finishVideo(_ completed: String?, message: String?, processed: Int = 0) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.setDebug("video frames processed: \(processed)")
            if let completed = completed {
                self.videoDecoding = false
                self.importButton.isEnabled = true
                self.statusLabel.text = ""
                self.presentExport(named: completed)
            } else {
                self.mediaQueue.async { cfc_shutdown() }
                self.videoDecoding = false
                self.importButton.isEnabled = true
                self.statusLabel.text = message ?? "Video ended"
                self.hintLabel.text = "Point the camera at an animated cimbar code.  Swipe up to send."
                self.retryStartSoon()
            }
        }
    }

    private func setDebug(_ text: String) {
        debugLabel.text = text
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
        if pickerIsImport {
            pickerIsImport = false
            if let url = urls.first { decodeVideo(at: url) }
        } else {
            finishExport()
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        if pickerIsImport {
            pickerIsImport = false
            return
        }
        finishExport()
    }

    private func finishExport() {
        isExporting = false
        statusLabel.text = ""
        hintLabel.text = "Point the camera at an animated cimbar code.  Swipe up to send."
        if let files = try? FileManager.default.contentsOfDirectory(at: incomingDir,
                                                                   includingPropertiesForKeys: nil) {
            for f in files { try? FileManager.default.removeItem(at: f) }
        }
        // reset decoder state and bring the camera back
        sessionQueue.async { [weak self] in
            cfc_shutdown()
            DispatchQueue.main.async { self?.startSessionWhenReady() }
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
        let corners: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (lx, ty, 1, 1), (rx, ty, -1, 1), (lx, by, 1, -1), (rx, by, -1, -1),
        ]
        // black outline: L shapes slightly outside
        ctx.setStrokeColor(UIColor.black.cgColor)
        ctx.setLineWidth(max(1, outlineWidth))
        let oo = outlineWidth / 2
        for (cx, cy, dx, dy) in corners {
            ctx.move(to: CGPoint(x: cx, y: cy))
            ctx.addLine(to: CGPoint(x: cx + dx * guideLength, y: cy))
            ctx.move(to: CGPoint(x: cx, y: cy))
            ctx.addLine(to: CGPoint(x: cx, y: cy + dy * guideLength))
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
