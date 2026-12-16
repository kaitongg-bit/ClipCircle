import Cocoa
import ScreenCaptureKit
import AVFoundation
import VideoToolbox
import Carbon.HIToolbox
import ServiceManagement

// MARK: - 设置存储

enum Settings {
    /// 无论怎么启动（双击 / 命令行）都用同一个偏好设置域
    static let store: UserDefaults = UserDefaults(suiteName: "com.local.miaojie.clipcircle") ?? .standard

    static var bufferSeconds: Double {
        get { let v = Settings.store.double(forKey: "bufferSeconds"); return v > 0 ? v : 10 }
        set { Settings.store.set(newValue, forKey: "bufferSeconds") }
    }

    static var saveFolder: URL {
        get {
            if let p = Settings.store.string(forKey: "saveFolder"), !p.isEmpty {
                return URL(fileURLWithPath: p, isDirectory: true)
            }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Movies/高光片段", isDirectory: true)
        }
        set { Settings.store.set(newValue.path, forKey: "saveFolder") }
    }

    static var regionRect: CGRect? {
        get {
            guard let raw = Settings.store.array(forKey: "regionRect"), raw.count == 4 else { return nil }
            let nums = raw.compactMap { v -> Double? in
                if let n = v as? NSNumber { return n.doubleValue }
                if let s = v as? String { return Double(s) }
                return nil
            }
            guard nums.count == 4 else { return nil }
            let r = CGRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
            return (r.width > 40 && r.height > 40) ? r : nil
        }
        set {
            if let r = newValue {
                Settings.store.set([r.origin.x, r.origin.y, r.width, r.height], forKey: "regionRect")
                Settings.store.set("region", forKey: "captureMode")
            } else {
                Settings.store.removeObject(forKey: "regionRect")
                Settings.store.set("full", forKey: "captureMode")
            }
        }
    }

    static var bubbleOrigin: CGPoint? {
        get {
            guard let a = Settings.store.array(forKey: "bubbleOrigin") as? [Double], a.count == 2 else { return nil }
            return CGPoint(x: a[0], y: a[1])
        }
        set {
            guard let p = newValue else { return }
            Settings.store.set([Double(p.x), Double(p.y)], forKey: "bubbleOrigin")
        }
    }
}

func ptsSeconds(_ sb: CMSampleBuffer) -> Double {
    let t = CMSampleBufferGetPresentationTimeStamp(sb)
    return t.isValid ? t.seconds : 0
}

func durSeconds(_ sb: CMSampleBuffer) -> Double {
    let d = CMSampleBufferGetDuration(sb)
    return (d.isValid && d.seconds.isFinite && d.seconds > 0) ? d.seconds : (1.0 / 30.0)
}

func isSyncFrame(_ sb: CMSampleBuffer) -> Bool {
    guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
          let first = arr.first else { return true }
    if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool { return !notSync }
    return true
}

// MARK: - 录制核心（环形缓冲）

final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {

    static let shared = Recorder()

    enum State { case idle, starting, running, paused, denied, saving }
    private(set) var state: State = .idle { didSet { DispatchQueue.main.async { self.onState?(self.state) } } }
    var onState: ((State) -> Void)?

    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var encoderSize = CGSize.zero
    private var videoRing: [CMSampleBuffer] = []
    private var audioRing: [CMSampleBuffer] = []
    private let captureQueue = DispatchQueue(label: "clip.capture", qos: .userInitiated)
    private let saveQueue = DispatchQueue(label: "clip.save", qos: .userInitiated)
    private let ringLock = NSLock()
    private var lastAudioCount = 0
    private var isStarting = false
    /// 最后一次拿到编码帧的时刻（秒，单调时钟）。用来区分"流还活着"和"流悄悄死了"
    private(set) var lastFrameAt = ProcessInfo.processInfo.systemUptime
    private var audioTotal = 0

    // MARK: 启停

    func startIfNeeded() {
        guard state != .running, state != .saving, state != .starting, !isStarting else { return }
        Task { await self.start() }
    }

    /// 给 async 调用加超时：SCShareableContent / startCapture 在息屏或锁屏后可能永久不返回
    private func withTimeout<T>(_ seconds: Double, _ op: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw NSError(domain: "clip", code: 8,
                              userInfo: [NSLocalizedDescriptionKey: "系统捕获服务没有响应（超过 \(Int(seconds)) 秒）"])
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func start() async {
        guard !isStarting else { return }
        isStarting = true
        state = .starting
        defer { isStarting = false }

        do {
            // 刚唤醒时 SCShareableContent 常常返回空的显示器列表——这是暂时的，不是没权限
            var content: SCShareableContent?
            for attempt in 0..<6 {
                let c = try await withTimeout(8) {
                    try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                }
                if !c.displays.isEmpty { content = c; break }
                NSLog("[ClipCircle] 显示器列表为空，第 \(attempt + 1) 次等待")
                if attempt < 5 { try? await Task.sleep(nanoseconds: 700_000_000) }
            }
            guard let content else {
                throw NSError(domain: "clip", code: 10,
                              userInfo: [NSLocalizedDescriptionKey: "系统还没报告任何显示器（刚唤醒时常见）"])
            }
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                throw NSError(domain: "clip", code: 10, userInfo: [NSLocalizedDescriptionKey: "系统还没报告任何显示器"])
            }

            let myBundle = Bundle.main.bundleIdentifier
            let excluded = content.applications.filter { $0.bundleIdentifier == myBundle }
            let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])

            let cfg = SCStreamConfiguration()
            let pixelW = CGFloat(CGDisplayPixelsWide(display.displayID))
            let pixelH = CGFloat(CGDisplayPixelsHigh(display.displayID))
            let bounds = CGDisplayBounds(display.displayID)
            let scale = pixelW / max(bounds.width, 1)

            if let r = Settings.regionRect {
                cfg.sourceRect = r
                cfg.width = max(64, Int((r.width * scale).rounded() / 2) * 2)
                cfg.height = max(64, Int((r.height * scale).rounded() / 2) * 2)
            } else {
                cfg.width = Int(pixelW)
                cfg.height = Int(pixelH)
            }
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            cfg.queueDepth = 6
            cfg.showsCursor = false
            cfg.scalesToFit = false
            if #available(macOS 13.0, *) {
                cfg.capturesAudio = true
                cfg.excludesCurrentProcessAudio = true
            }

            try setupEncoder(width: cfg.width, height: cfg.height)
            ringLock.lock(); videoRing.removeAll(); audioRing.removeAll(); ringLock.unlock()

            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            if #available(macOS 13.0, *) {
                try? s.addStreamOutput(self, type: .audio, sampleHandlerQueue: captureQueue)
            }
            try await withTimeout(8) { try await s.startCapture() }

            stream = s
            lastFrameAt = ProcessInfo.processInfo.systemUptime
            state = .running
            DispatchQueue.main.async { self.onStarted?() }
            NSLog("[ClipCircle] capture started \(cfg.width)x\(cfg.height)")
        } catch {
            NSLog("[ClipCircle] start failed: \(error)")
            let denied = (error as NSError).code == -3801 || String(describing: error).contains("declined")
            state = denied ? .denied : .idle
            DispatchQueue.main.async { self.onStartError?(error) }
        }
    }

    var onStartError: ((Error) -> Void)?
    var onStarted: (() -> Void)?

    func stop() {
        let s = stream
        stream = nil
        s?.stopCapture { _ in }
        if let e = encoder { VTCompressionSessionCompleteFrames(e, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(e) }
        encoder = nil
        ringLock.lock(); videoRing.removeAll(); audioRing.removeAll(); ringLock.unlock()
        state = .paused
    }

    func togglePause() {
        if state == .running { stop() }
        else if state == .paused || state == .idle || state == .denied { state = .idle; startIfNeeded() }
    }

    func restart() {
        let wasPaused = (state == .paused)
        let s = stream
        stream = nil
        s?.stopCapture { _ in }
        if let e = encoder { VTCompressionSessionCompleteFrames(e, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(e) }
        encoder = nil
        ringLock.lock(); videoRing.removeAll(); audioRing.removeAll(); ringLock.unlock()
        state = wasPaused ? .paused : .idle
        if !wasPaused { startIfNeeded() }
    }

    // MARK: 编码器

    private func setupEncoder(width: Int, height: Int) throws {
        if let e = encoder, Int(encoderSize.width) == width, Int(encoderSize.height) == height { return }
        if let e = encoder { VTCompressionSessionInvalidate(e); encoder = nil }

        let spec: [String: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
        ]
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                width: Int32(width),
                                                height: Int32(height),
                                                codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: spec as CFDictionary,
                                                imageBufferAttributes: nil,
                                                compressedDataAllocator: nil,
                                                outputCallback: nil,
                                                refcon: nil,
                                                compressionSessionOut: &session)
        guard status == noErr, let enc = session else {
            throw NSError(domain: "clip", code: 2, userInfo: [NSLocalizedDescriptionKey: "编码器创建失败 (\(status))"])
        }

        let bitrate = min(28_000_000, Int(Double(width * height) * 30 * 0.13))
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 30 as CFNumber)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1.0 as CFNumber)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 30 as CFNumber)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_Quality, value: 0.85 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(enc)

        encoder = enc
        encoderSize = CGSize(width: width, height: height)
    }

    // MARK: 数据回调

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard CMSampleBufferIsValid(sampleBuffer),
                  CMSampleBufferGetNumSamples(sampleBuffer) > 0,
                  let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
                  let enc = encoder else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let dur = CMTime(value: 1, timescale: 30)
            var flags: VTEncodeInfoFlags = []
            VTCompressionSessionEncodeFrame(enc, imageBuffer: imageBuffer, presentationTimeStamp: pts,
                                            duration: dur, frameProperties: nil, infoFlagsOut: &flags) { [weak self] status, _, out in
                guard let self, status == noErr, let out, CMSampleBufferGetNumSamples(out) > 0 else { return }
                self.appendVideo(out)
            }
        case .audio:
            guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
            appendAudio(sampleBuffer)
        default: break
        }
    }

    private func appendVideo(_ sb: CMSampleBuffer) {
        lastFrameAt = ProcessInfo.processInfo.systemUptime
        let keep = Settings.bufferSeconds + 1.5
        ringLock.lock()
        videoRing.append(sb)
        let now = ptsSeconds(sb)
        let cutoff = now - keep
        var drop = 0
        while drop < videoRing.count - 2 && ptsSeconds(videoRing[drop]) < cutoff { drop += 1 }
        if drop > 0 { videoRing.removeFirst(drop) }
        ringLock.unlock()
    }

    /// 深拷贝 PCM 音频buffer：直接持有系统给的 buffer 会让 ScreenCaptureKit 停止送音频
    private func deepCopy(_ sb: CMSampleBuffer) -> CMSampleBuffer? {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let src = CMSampleBufferGetDataBuffer(sb) else { return nil }
        let len = CMBlockBufferGetDataLength(src)
        guard len > 0 else { return nil }
        var dst: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                 memoryBlock: nil,
                                                 blockLength: len,
                                                 blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil,
                                                 offsetToData: 0,
                                                 dataLength: len,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &dst) == noErr,
              let buf = dst else { return nil }
        var ptr: UnsafeMutablePointer<CChar>?
        var total = 0
        guard CMBlockBufferGetDataPointer(buf, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: &total, dataPointerOut: &ptr) == noErr,
              let p = ptr,
              CMBlockBufferCopyDataBytes(src, atOffset: 0, dataLength: len, destination: p) == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sb),
                                        presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sb),
                                        decodeTimeStamp: .invalid)
        // 音频 timing 里的 duration 是"每个采样帧"的时长，系统给的是整段时长，需要除掉帧数
        let frameCount = CMSampleBufferGetNumSamples(sb)
        if frameCount > 1, timing.duration.isValid, timing.duration.seconds > 0 {
            timing.duration = CMTime(value: timing.duration.value / CMTimeValue(frameCount),
                                     timescale: timing.duration.timescale)
        }
        if !timing.duration.isValid || timing.duration.seconds <= 0 {
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee
            let rate = (asbd?.mSampleRate ?? 48000) > 0 ? (asbd?.mSampleRate ?? 48000) : 48000
            timing.duration = CMTime(value: 1, timescale: CMTimeScale(rate))
        }
        var out: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                        dataBuffer: buf,
                                        formatDescription: fmt,
                                        sampleCount: CMSampleBufferGetNumSamples(sb),
                                        sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 0,
                                        sampleSizeArray: nil,
                                        sampleBufferOut: &out) == noErr else { return nil }
        return out
    }

    private func appendAudio(_ sb: CMSampleBuffer) {
        guard let copy = deepCopy(sb) else { return }
        let keep = Settings.bufferSeconds + 1.5
        let test = ProcessInfo.processInfo.environment["CLIP_TEST"] != nil

        ringLock.lock()
        audioTotal += 1
        let total = audioTotal
        audioRing.append(copy)
        let now = ptsSeconds(copy)
        let cutoff = now - keep
        var drop = 0
        while drop < audioRing.count - 2 && ptsSeconds(audioRing[drop]) < cutoff { drop += 1 }
        if drop > 0 { audioRing.removeFirst(drop) }
        ringLock.unlock()

        if test && (total <= 2 || total % 100 == 0) {
            NSLog("[ClipCircle] audio#\(total) pts=\(String(format: "%.3f", now)) dur=\(String(format: "%.4f", durSeconds(copy)))")
        }
    }

    func stream(_ stoppedStream: SCStream, didStopWithError error: Error) {
        NSLog("[ClipCircle] stream stopped: \(error)")
        if stream === stoppedStream { stream = nil }
        state = .idle
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.state == .idle else { return }
            self.startIfNeeded()
        }
    }

    // MARK: 保存

    /// 距上一帧过去多少秒
    var frameAge: Double { ProcessInfo.processInfo.systemUptime - lastFrameAt }

    var bufferIsEmpty: Bool {
        ringLock.lock(); let n = videoRing.count; ringLock.unlock()
        return n < 5
    }

    /// 息屏或锁屏时 macOS 会悄悄掐掉捕获，此时"还活着"不等于"还能录"
    static var displayUnavailable: Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        if let d = CGSessionCopyCurrentDictionary() as? [String: Any],
           let locked = d["CGSSessionScreenIsLocked"] as? Bool, locked { return true }
        return false
    }

    var bufferInfo: String {
        ringLock.lock(); let n = videoRing.count
        let span = videoRing.isEmpty ? 0 : ptsSeconds(videoRing[videoRing.count - 1]) - ptsSeconds(videoRing[0])
        let a = audioRing.count
        ringLock.unlock()
        return "帧:\(n) 音频:\(a) 覆盖\(String(format: "%.1f", span))s"
    }

    func save(completion: @escaping (Result<URL, Error>) -> Void) {
        let seconds = Settings.bufferSeconds
        ringLock.lock()
        let videos = videoRing
        let audios = audioRing
        ringLock.unlock()

        guard videos.count > 5 else {
            completion(.failure(NSError(domain: "clip", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "缓冲区还没攒够画面，稍等一两秒再试"])))
            return
        }
        state = .saving
        saveQueue.async {
            let result = Result { try self.write(videos: videos, audios: audios, seconds: seconds) }
            DispatchQueue.main.async {
                self.state = (self.stream != nil) ? .running : .paused
                completion(result)
            }
        }
    }

    private func write(videos: [CMSampleBuffer], audios: [CMSampleBuffer], seconds: Double) throws -> URL {
        let lastPts = ptsSeconds(videos[videos.count - 1])
        let lastEnd = lastPts + durSeconds(videos[videos.count - 1])
        let target = lastEnd - seconds

        var startIdx = 0
        var found = false
        for (i, sb) in videos.enumerated() where isSyncFrame(sb) {
            if ptsSeconds(sb) <= target { startIdx = i; found = true } else { if !found { startIdx = i }; break }
        }
        // 从"≤ 目标时间的最后一个关键帧"开始，再按目标时长截尾，保证正好是设定的秒数
        var sliced = Array(videos[startIdx...])
        var startPtsOut = ptsSeconds(sliced[0])
        let windowEnd = startPtsOut + seconds
        sliced = sliced.filter { ptsSeconds($0) < windowEnd }
        guard let first = sliced.first, let fmt = CMSampleBufferGetFormatDescription(first) else {
            throw NSError(domain: "clip", code: 4, userInfo: [NSLocalizedDescriptionKey: "码流异常"])
        }
        let startPts = ptsSeconds(first)
        let endPts = min(lastEnd, startPts + seconds)
        let slice = sliced

        let audioSlice = audios.filter { ptsSeconds($0) >= startPts - 0.08 && ptsSeconds($0) < endPts }

        let fm = FileManager.default
        let folder = Settings.saveFolder
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var url = folder.appendingPathComponent("片段 \(df.string(from: Date())).mp4")
        var n = 2
        while fm.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("片段 \(df.string(from: Date()))-\(n).mp4"); n += 1
        }

        func attempt(withAudio: Bool) throws -> URL {
            try? fm.removeItem(at: url)
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: fmt)
            vIn.expectsMediaDataInRealTime = false
            guard writer.canAdd(vIn) else { throw NSError(domain: "clip", code: 5, userInfo: [NSLocalizedDescriptionKey: "无法写入视频轨"]) }
            writer.add(vIn)

            var aIn: AVAssetWriterInput?
            if withAudio, let af = audioSlice.first, let afmt = CMSampleBufferGetFormatDescription(af),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(afmt)?.pointee {
                let ch = max(1, min(2, Int(asbd.mChannelsPerFrame)))
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: asbd.mSampleRate > 0 ? asbd.mSampleRate : 48000,
                    AVNumberOfChannelsKey: ch,
                    AVEncoderBitRateKey: 128_000
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) { writer.add(input); aIn = input }
            }

            guard writer.startWriting() else {
                throw writer.error ?? NSError(domain: "clip", code: 6, userInfo: [NSLocalizedDescriptionKey: "写入失败"])
            }
            writer.startSession(atSourceTime: CMTime(seconds: startPts, preferredTimescale: 600))

            let group = DispatchGroup()
            group.enter()
            let vFeeder = Feeder(input: vIn, buffers: slice, label: "video") { group.leave() }
            var feeders: [Feeder] = [vFeeder]
            if let aIn, !audioSlice.isEmpty {
                group.enter()
                feeders.append(Feeder(input: aIn, buffers: audioSlice, label: "audio") { group.leave() })
            } else {
                group.leave()
            }
            feeders.forEach { $0.start() }

            if group.wait(timeout: .now() + 30) == .timedOut {
                NSLog("[ClipCircle] 写入超时 video=\(vFeeder.appended)/\(slice.count)")
            }
            vIn.markAsFinished()
            aIn?.markAsFinished()
            NSLog("[ClipCircle] 写入完成 video=\(vFeeder.appended)/\(slice.count) audio=\(feeders.count > 1 ? feeders[1].appended : 0)/\(audioSlice.count)")

            writer.endSession(atSourceTime: CMTime(seconds: endPts, preferredTimescale: 600))
            let sem = DispatchSemaphore(value: 0)
            writer.finishWriting { sem.signal() }
            if sem.wait(timeout: .now() + 20) == .timedOut {
                NSLog("[ClipCircle] 导出超时，取消本次写入")
                writer.cancelWriting()
                throw NSError(domain: "clip", code: 9, userInfo: [NSLocalizedDescriptionKey: "导出超时"])
            }
            if writer.status != .completed {
                throw writer.error ?? NSError(domain: "clip", code: 7, userInfo: [NSLocalizedDescriptionKey: "导出失败"])
            }
            return url
        }

        do {
            return try attempt(withAudio: true)
        } catch {
            NSLog("[ClipCircle] with audio failed (\(error)), retry video only")
            return try attempt(withAudio: false)
        }
    }
}

// MARK: - 单轨供数器（交给 AVAssetWriter 按需拉取）

final class Feeder {
    private let input: AVAssetWriterInput
    private let buffers: [CMSampleBuffer]
    private let queue: DispatchQueue
    private let completion: () -> Void
    private var idx = 0
    private(set) var appended = 0
    private var finished = false

    init(input: AVAssetWriterInput, buffers: [CMSampleBuffer], label: String, completion: @escaping () -> Void) {
        self.input = input
        self.buffers = buffers
        self.queue = DispatchQueue(label: "clip.feed.\(label)")
        self.completion = completion
    }

    func start() {
        input.requestMediaDataWhenReady(on: queue) { [weak self] in
            guard let self, !self.finished else { return }
            while self.input.isReadyForMoreMediaData {
                if self.idx >= self.buffers.count {
                    self.finish()
                    return
                }
                let sb = self.buffers[self.idx]
                self.idx += 1
                if self.input.append(sb) {
                    self.appended += 1
                } else {
                    NSLog("[ClipCircle] feed append 失败")
                    self.finish()
                    return
                }
            }
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        input.markAsFinished()
        completion()
    }
}

// MARK: - 悬浮小圆点

final class BubbleView: NSView {
    var onClick: (() -> Void)?
    var onRightClick: ((NSEvent) -> Void)?
    var onMoved: (() -> Void)?

    var state: Recorder.State = .idle { didSet { needsDisplay = true } }
    private var hovered = false
    private var dragStart: NSPoint = .zero
    private var windowStart: NSPoint = .zero
    private var dragged = false
    private var pulse: CGFloat = 0
    private var pulseTimer: Timer?

    override var isFlipped: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.pulse += 0.05
            if self.state == .running || self.state == .saving { self.needsDisplay = true }
        }
        RunLoop.main.add(pulseTimer!, forMode: .common)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        dragStart = NSEvent.mouseLocation
        windowStart = window?.frame.origin ?? .zero
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        let cur = NSEvent.mouseLocation
        let dx = cur.x - dragStart.x
        let dy = cur.y - dragStart.y
        if abs(dx) > 2 || abs(dy) > 2 { dragged = true }
        if dragged {
            window?.setFrameOrigin(NSPoint(x: windowStart.x + dx, y: windowStart.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if dragged { onMoved?() } else { onClick?() }
    }

    override func rightMouseDown(with event: NSEvent) { onRightClick?(event) }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = 5
        let circle = bounds.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(ovalIn: circle)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 8
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.set()
        NSColor(calibratedWhite: 0.08, alpha: hovered ? 0.85 : 0.68).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        // 外圈
        let ringColor: NSColor
        switch state {
        case .saving: ringColor = NSColor.systemGreen
        case .starting: ringColor = NSColor.systemYellow
        case .paused: ringColor = NSColor.systemGray
        case .denied: ringColor = NSColor.systemOrange
        default: ringColor = NSColor.white.withAlphaComponent(0.9)
        }
        ringColor.setStroke()
        let ring = NSBezierPath(ovalIn: circle.insetBy(dx: 1.5, dy: 1.5))
        ring.lineWidth = hovered ? 2.4 : 1.8
        ring.stroke()

        // 中心指示
        switch state {
        case .saving:
            NSColor.systemGreen.setFill()
            NSBezierPath(ovalIn: circle.insetBy(dx: circle.width * 0.26, dy: circle.width * 0.26)).fill()
        case .starting:
            NSColor.systemYellow.withAlphaComponent(0.9).setFill()
            NSBezierPath(ovalIn: circle.insetBy(dx: circle.width * 0.3, dy: circle.width * 0.3)).fill()
        case .paused, .denied:
            let c = circle.insetBy(dx: circle.width * 0.3, dy: circle.width * 0.3)
            NSColor.white.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: c, xRadius: 2, yRadius: 2).fill()
        default:
            let alpha = 0.55 + 0.45 * CGFloat((sin(pulse * 2) + 1) / 2)
            NSColor.systemRed.withAlphaComponent(alpha).setFill()
            NSBezierPath(ovalIn: circle.insetBy(dx: circle.width * 0.3, dy: circle.width * 0.3)).fill()
        }
    }
}

final class BubbleWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class BubbleController {
    let size: CGFloat = 54
    var window: BubbleWindow!
    var view: BubbleView!
    var onSave: (() -> Void)?
    var onMenu: ((NSEvent) -> Void)?

    init() {
        window = BubbleWindow(contentRect: NSRect(x: 0, y: 0, width: size, height: size),
                              styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = false

        view = BubbleView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.onClick = { [weak self] in self?.onSave?() }
        view.onRightClick = { [weak self] e in self?.onMenu?(e) }
        view.onMoved = { [weak self] in self?.persistPosition() }
        window.contentView = view

        place()
        window.orderFrontRegardless()
    }

    private func place() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        var origin = Settings.bubbleOrigin ?? NSPoint(x: screen.frame.maxX - size - 24,
                                                      y: screen.frame.minY + 140)
        let visible = screen.visibleFrame
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - size)
        window.setFrameOrigin(origin)
    }

    private func persistPosition() {
        Settings.bubbleOrigin = window.frame.origin
    }

    func setState(_ s: Recorder.State) { view.state = s }
}

// MARK: - 轻提示

final class Toast {
    static var current: NSWindow?

    static func show(_ text: String, onClick: (() -> Void)? = nil) {
        current?.orderOut(nil)
        let w: CGFloat = 420, h: CGFloat = 62
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let rect = NSRect(x: screen.frame.midX - w / 2, y: screen.frame.minY + 120, width: w, height: h)
        let win = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.level = .statusBar
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        win.ignoresMouseEvents = (onClick == nil)

        let v = NSView(frame: rect)
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor(calibratedWhite: 0.1, alpha: 0.92).cgColor
        v.layer?.cornerRadius = 14
        let label = NSTextField(labelWithString: text)
        label.frame = NSRect(x: 18, y: 12, width: w - 36, height: h - 24)
        label.textColor = .white
        label.font = .systemFont(ofSize: 13.5, weight: .medium)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        v.addSubview(label)
        win.contentView = v
        win.orderFrontRegardless()
        current = win

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            if Toast.current === win { win.orderOut(nil); if Toast.current === win { Toast.current = nil } }
        }
        if let onClick {
            let clickView = ClickCatcher(frame: rect, action: onClick)
            clickView.addSubview(v)
            v.frame = clickView.bounds
            win.contentView = clickView
        }
    }
}

final class ClickCatcher: NSView {
    let action: () -> Void
    init(frame: NSRect, action: @escaping () -> Void) { self.action = action; super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) { action(); (superview ?? self).window?.orderOut(nil) }
}

// MARK: - 区域选择遮罩

final class RegionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    var onFinish: ((CGRect?) -> Void)?
    var startPoint: NSPoint?
    var currentRect: NSRect = .zero
}

final class RegionView: NSView {
    weak var regionWindow: RegionWindow?

    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill()
        bounds.fill()
        let r = regionWindow?.currentRect ?? .zero
        if r.width > 1 && r.height > 1 {
            NSColor.clear.setFill()
            r.fill(using: .copy)
            NSColor.systemBlue.setStroke()
            let p = NSBezierPath(rect: r)
            p.lineWidth = 2
            p.stroke()
            let badge = "\(Int(r.width)) × \(Int(r.height))"
            let attrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.white,
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            ]
            let size = badge.size(withAttributes: attrs)
            let box = NSRect(x: r.minX, y: max(r.minY - size.height - 10, 8), width: size.width + 14, height: size.height + 6)
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            badge.draw(at: NSPoint(x: box.minX + 7, y: box.minY + 3), withAttributes: attrs)
        } else {
            let msg = "拖动框选要录制的画面区域    ·    Esc 取消"
            let attrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor.white,
                .font: NSFont.systemFont(ofSize: 17, weight: .medium)
            ]
            let size = msg.size(withAttributes: attrs)
            msg.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        regionWindow?.startPoint = p
        regionWindow?.currentRect = .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let s = regionWindow?.startPoint else { return }
        let p = convert(event.locationInWindow, from: nil)
        regionWindow?.currentRect = NSRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let w = regionWindow, let r = w.currentRect as NSRect?, r.width > 40, r.height > 40 else {
            regionWindow?.onFinish?(nil)
            return
        }
        // 转成显示器坐标（左上角原点）
        let h = w.frame.height
        let rect = CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
        w.onFinish?(rect)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { regionWindow?.onFinish?(nil) }
    }
}

func askForRegion(completion: @escaping (CGRect?) -> Void) {
    let screen = NSScreen.main ?? NSScreen.screens[0]
    let win = RegionWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    win.isOpaque = false
    win.backgroundColor = .clear
    win.level = .screenSaver
    win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    let view = RegionView(frame: NSRect(origin: .zero, size: screen.frame.size))
    view.regionWindow = win
    win.contentView = view
    win.onFinish = { rect in
        win.orderOut(nil)
        win.onFinish = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { completion(rect) }
    }
    win.makeKeyAndOrderFront(nil)
    win.makeFirstResponder(view)
    NSApp.activate(ignoringOtherApps: true)
}

// MARK: - 快捷键

final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var action: (() -> Void)?

    func register(keyCode: UInt32, modifiers: UInt32) {
        var gid = EventHotKeyID(signature: OSType(0x434C4950), id: 1) // 'CLIP'
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData -> OSStatus in
            guard let userData else { return noErr }
            let mgr = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { mgr.action?() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)

        RegisterEventHotKey(keyCode, modifiers, gid, GetApplicationEventTarget(), 0, &ref)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var bubble: BubbleController!
    var hotKey: HotKey!
    var statusItem: NSStatusItem?
    var healthTimer: Timer?
    var quietRetryWorkItem: DispatchWorkItem?
    var reviveWorkItem: DispatchWorkItem?
    var quietRetryCount = 0
    var hasShownPermissionAlert = false
    let recorder = Recorder.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        bubble = BubbleController()
        bubble.onSave = { [weak self] in self?.saveNow() }
        bubble.onMenu = { [weak self] event in self?.showMenu(event) }

        recorder.onState = { [weak self] state in self?.bubble.setState(state) }
        recorder.onStartError = { [weak self] error in self?.handleStartError(error) }
        recorder.onStarted = { [weak self] in self?.resetRetryBackoff() }

        hotKey = HotKey()
        hotKey.action = { [weak self] in self?.saveNow() }
        hotKey.register(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(optionKey | shiftKey))

        buildStatusItem()
        recorder.startIfNeeded()
        installRecoveryObservers()

        if ProcessInfo.processInfo.environment["CLIP_TEST"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 13) {
                print("TEST buffer before save:", self.recorder.bufferInfo)
                self.recorder.save { result in
                    switch result {
                    case .success(let url):
                        print("TEST_SAVED \(url.path)")
                    case .failure(let error):
                        print("TEST_FAIL \(error)")
                    }
                    exit(0)
                }
            }
        }
    }

    /// 息屏、睡眠、锁屏都会让系统悄悄掐掉捕获流；醒来/解锁后必须重建，否则永远不会再送帧
    private func installRecoveryObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.revive("系统唤醒")
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.revive("显示器唤醒")
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            self?.revive("显示器配置变化")
        }
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                                                            object: nil, queue: .main) { [weak self] _ in
            self?.revive("解锁")
        }

        // 兜底：醒着、没锁屏，却三分钟没一帧，说明流已经死了
        healthTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.recorder.state == .running, self.recorder.frameAge > 180, !Recorder.displayUnavailable {
                NSLog("[ClipCircle] 超过 180 秒没有画面，自动重建捕获")
                self.recorder.restart()
            }
        }
        RunLoop.main.add(healthTimer!, forMode: .common)
    }

    private func revive(_ why: String) {
        guard recorder.state == .running || recorder.state == .idle else { return }
        guard reviveWorkItem == nil else { return }   // 唤醒通知会连发两三条，只认一条
        NSLog("[ClipCircle] \(why)：重建捕获")
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reviveWorkItem = nil
            guard self.recorder.state == .running || self.recorder.state == .idle else { return }
            self.recorder.restart()
        }
        reviveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let sub = NSMenu()
        sub.addItem(NSMenuItem(title: "退出 秒截", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = sub
        NSApp.mainMenu = main
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(NSMenuItem(title: "保存最近 \(Int(Settings.bufferSeconds)) 秒  ⌥⇧R", action: #selector(saveFromMenu), keyEquivalent: ""))
        let durItem = NSMenuItem(title: "缓冲区时长", action: nil, keyEquivalent: "")
        let durSub = NSMenu()
        for s in [5, 8, 10, 15, 20, 30] {
            let i = NSMenuItem(title: "\(s) 秒", action: #selector(setDuration(_:)), keyEquivalent: "")
            i.tag = s
            if Int(Settings.bufferSeconds) == s { i.state = .on }
            durSub.addItem(i)
        }
        durItem.submenu = durSub
        menu.addItem(durItem)
        menu.addItem(.separator())

        let regionItem = NSMenuItem(title: Settings.regionRect == nil ? "框选截取区域…" : "重新框选截取区域…", action: #selector(selectRegion), keyEquivalent: "")
        menu.addItem(regionItem)
        let fullItem = NSMenuItem(title: "整屏录制", action: #selector(selectFullScreen), keyEquivalent: "")
        fullItem.state = Settings.regionRect == nil ? .on : .off
        menu.addItem(fullItem)
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "打开保存文件夹", action: #selector(openFolder), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "更改保存位置…", action: #selector(changeFolder), keyEquivalent: ""))
        menu.addItem(.separator())
        let pause = NSMenuItem(title: recorder.state == .running ? "暂停捕获（省电）" : "开始捕获", action: #selector(togglePause), keyEquivalent: "")
        pause.tag = 99
        menu.addItem(pause)
        let launch = NSMenuItem(title: "开机自动启动", action: #selector(toggleLoginItem(_:)), keyEquivalent: "")
        launch.state = isLoginItemOn() ? .on : .off
        menu.addItem(launch)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "关于 / 权限帮助", action: #selector(showHelp), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "秒截")
            button.image?.isTemplate = true
        }
        statusItem?.menu = makeMenu()
    }

    private func showMenu(_ event: NSEvent) {
        let menu = makeMenu()
        if let view = bubble.window.contentView {
            menu.popUp(positioning: nil,
                       at: NSPoint(x: 0, y: view.bounds.height + 6),
                       in: view)
        }
    }

    // MARK: 动作

    func saveNow() {
        guard recorder.state == .running else {
            switch recorder.state {
            case .denied:
                Toast.show("还没有屏幕录制权限，去系统设置里打开吧")
                openScreenRecordingSettings()
            case .paused:
                Toast.show("捕获已暂停，右键小圆点选择“开始捕获”")
            case .saving:
                Toast.show("正在写入上一段，稍等一下")
            case .starting:
                Toast.show("正在重启捕获，1 秒后再按一次")
            case .idle:
                Toast.show("捕获已中断，正在重启，1 秒后再按一次")
                recorder.startIfNeeded()
            case .running:
                break
            }
            return
        }
        // 流还"在跑"但很久没给过帧，说明它悄悄死了（息屏/锁屏后常见）
        let stale = recorder.frameAge > 30
        if recorder.bufferIsEmpty || (stale && Recorder.displayUnavailable) {
            recorder.restart()
            Toast.show("捕获已中断，正在重启，1 秒后再按一次")
            return
        }
        bubble.setState(.saving)
        recorder.save { [weak self] result in
            switch result {
            case .success(let url):
                self?.bubble.setState(.running)
                Toast.show("已保存：\(url.lastPathComponent)  点我打开文件夹") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                    NSWorkspace.shared.open(url)
                }
            case .failure(let error):
                self?.bubble.setState(self?.recorder.state ?? .idle)
                Toast.show("保存失败：\(error.localizedDescription)")
            }
        }
    }

    @objc private func saveFromMenu() { saveNow() }

    @objc private func setDuration(_ sender: NSMenuItem) {
        Settings.bufferSeconds = Double(sender.tag)
        sender.menu?.items.forEach { $0.state = ($0.tag == sender.tag) ? .on : .off }
        Toast.show("缓冲区已设为 \(sender.tag) 秒")
    }

    @objc private func selectRegion() {
        bubble.window.orderOut(nil)
        askForRegion { [weak self] rect in
            self?.bubble.window.orderFrontRegardless()
            guard let rect else { return }
            Settings.regionRect = rect
            self?.recorder.restart()
            Toast.show("已限定截取区域 \(Int(rect.width))×\(Int(rect.height))")
        }
    }

    @objc private func selectFullScreen() {
        Settings.regionRect = nil
        recorder.restart()
        Toast.show("已恢复整屏录制")
    }

    @objc private func openFolder() {
        let url = Settings.saveFolder
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    @objc private func changeFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择"
        panel.message = "选择录屏片段的保存文件夹"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            Settings.saveFolder = url
            Toast.show("保存位置：\(url.path)")
        }
    }

    @objc private func togglePause() {
        recorder.togglePause()
        if let item = statusItem?.menu?.item(withTag: 99) {
            item.title = (recorder.state == .running) ? "暂停捕获（省电）" : "开始捕获"
        }
        Toast.show(recorder.state == .running ? "已恢复捕获" : "已暂停捕获")
    }

    private func isLoginItemOn() -> Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }

    @objc private func toggleLoginItem(_ sender: NSMenuItem) {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                    sender.state = .off
                } else {
                    try SMAppService.mainApp.register()
                    sender.state = .on
                    Toast.show("已加入登录项，下次开机自动运行")
                }
            } catch {
                Toast.show("设置失败：\(error.localizedDescription)。可手动在“登录项”里添加")
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/PreferencePanes/Accounts.prefPane"))
            }
        }
    }

    @objc private func showHelp() {
        let msg = """
        点击小圆点或按 ⌥⇧R：保存刚刚过去的 \(Int(Settings.bufferSeconds)) 秒。

        右键小圆点可以：改缓冲区时长、框选截取区域、换保存文件夹、暂停捕获。

        首次使用需要在「系统设置 › 隐私与安全性 › 屏幕录制」里勾选本 App，然后重新打开。

        当前状态：\(recorder.state)，\(recorder.bufferInfo)
        """
        let alert = NSAlert()
        alert.messageText = "秒截"
        alert.informativeText = msg
        alert.addButton(withTitle: "打开屏幕录制设置")
        alert.addButton(withTitle: "好")
        if alert.runModal() == .alertFirstButtonReturn { openScreenRecordingSettings() }
    }

    private func handleStartError(_ error: Error) {
        NSLog("[ClipCircle] error: \(error)")
        let ns = error as NSError
        let denied = ns.code == -3801 || ns.code == -3802
            || String(describing: error).localizedCaseInsensitiveContains("declined")
            || String(describing: error).localizedCaseInsensitiveContains("not authorized")

        if denied {
            // 真的没权限。一次启动只提示一次，之后用户自己处理，不再反复弹
            guard !hasShownPermissionAlert else { return }
            hasShownPermissionAlert = true
            let alert = NSAlert()
            alert.messageText = "需要屏幕录制权限"
            alert.informativeText = "请在「系统设置 › 隐私与安全性 › 屏幕录制」中勾选“秒截”，然后重新打开本 App。"
            alert.addButton(withTitle: "打开设置")
            alert.addButton(withTitle: "稍后")
            if alert.runModal() == .alertFirstButtonReturn { openScreenRecordingSettings() }
            return
        }

        // 其余都是暂时的（刚唤醒、显示器还没就绪、系统服务忙）：静默退避重试，不弹窗、不抢焦点
        scheduleQuietRetry()
    }

    fileprivate func resetRetryBackoff() {
        quietRetryCount = 0
        quietRetryWorkItem?.cancel()
        quietRetryWorkItem = nil
    }

    /// 失败后的静默重试：2s → 4s → 8s → 15s → 30s，成功即清零
    private func scheduleQuietRetry() {
        guard recorder.state != .paused else { return }
        guard quietRetryWorkItem == nil else { return }
        let delay = min(30.0, 2.0 * pow(2.0, Double(quietRetryCount)))
        quietRetryCount += 1
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.quietRetryWorkItem = nil
            if self.recorder.state != .running { self.recorder.startIfNeeded() }
        }
        quietRetryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        if let first = menu.items.first {
            first.title = "保存最近 \(Int(Settings.bufferSeconds)) 秒  ⌥⇧R"
        }
        if let item = menu.item(withTag: 99) {
            item.title = (recorder.state == .running) ? "暂停捕获（省电）" : "开始捕获"
        }
        for i in menu.items where i.submenu != nil {
            if i.title == "缓冲区时长" {
                i.submenu?.items.forEach { $0.state = (Double($0.tag) == Settings.bufferSeconds) ? .on : .off }
            }
        }
    }
}

func openScreenRecordingSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
        NSWorkspace.shared.open(url)
    }
}

// MARK: 启动

// 只允许一个实例，避免出现两个圆点各录一份
let myPID = ProcessInfo.processInfo.processIdentifier
let sameApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.local.miaojie.clipcircle")
    .filter { $0.processIdentifier != myPID }
if !sameApp.isEmpty {
    NSLog("[ClipCircle] 已有实例在运行，退出")
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()