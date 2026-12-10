import AVFoundation
import CoreGraphics

/// Records the same frames the AI analyses (via AVAssetWriter), so the Video Director can keep
/// steering focus, exposure and zoom while recording. Thread-safe: append calls come from the
/// capture queues, start/stop from anywhere.
final class VideoRecorder: @unchecked Sendable {
    enum State { case idle, recording, finishing }

    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var url: URL?
    private var rotation: CGFloat = 0
    private(set) var state: State = .idle
    private(set) var startTime: CMTime?

    var isRecording: Bool { lock.withLock { state == .recording } }

    /// `rotationDegrees`: how far the device is rotated from portrait, applied as a track transform.
    func start(rotationDegrees: CGFloat) throws {
        lock.lock(); defer { lock.unlock() }
        guard state == .idle else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString).mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        self.url = url
        rotation = rotationDegrees
        sessionStarted = false
        videoInput = nil
        audioInput = nil
        startTime = nil
        state = .recording
    }

    func appendVideo(_ sample: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard state == .recording, let writer else { return }
        if videoInput == nil {
            guard let fmt = CMSampleBufferGetFormatDescription(sample) else { return }
            let dims = CMVideoFormatDescriptionGetDimensions(fmt)
            let codec: AVVideoCodecType = .hevc
            let bitrate = Int(Double(dims.width) * Double(dims.height) * 30 * 0.12)
            let settings: [String: Any] = [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: dims.width,
                AVVideoHeightKey: dims.height,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate,
                                                  AVVideoExpectedSourceFrameRateKey: 30],
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings, sourceFormatHint: fmt)
            input.expectsMediaDataInRealTime = true
            input.transform = CGAffineTransform(rotationAngle: rotation * .pi / 180)
            guard writer.canAdd(input) else { return }
            writer.add(input)
            videoInput = input
        }
        if !sessionStarted {
            guard audioInput != nil || AVCaptureDevice.authorizationStatus(for: .audio) != .authorized || videoFramesWithoutAudio > 5 else {
                videoFramesWithoutAudio += 1
                return
            }
            guard writer.startWriting() else { state = .idle; return }
            let t = CMSampleBufferGetPresentationTimeStamp(sample)
            writer.startSession(atSourceTime: t)
            startTime = t
            sessionStarted = true
        }
        if let videoInput, videoInput.isReadyForMoreMediaData { videoInput.append(sample) }
    }
    private var videoFramesWithoutAudio = 0

    func appendAudio(_ sample: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard state == .recording, let writer else { return }
        if audioInput == nil, !sessionStarted, let fmt = CMSampleBufferGetFormatDescription(sample) {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2,
                                           AVSampleRateKey: 48_000, AVEncoderBitRateKey: 192_000]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: fmt)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) { writer.add(input); audioInput = input }
        }
        guard sessionStarted, let audioInput, audioInput.isReadyForMoreMediaData else { return }
        audioInput.append(sample)
    }

    func stop() async -> URL? {
        let (writer, url): (AVAssetWriter?, URL?) = lock.withLock {
            guard state == .recording else { return (nil, nil) }
            state = .finishing
            videoInput?.markAsFinished()
            audioInput?.markAsFinished()
            return (sessionStarted ? self.writer : nil, self.url)
        }
        defer { lock.withLock { state = .idle; self.writer = nil; videoFramesWithoutAudio = 0 } }
        guard let writer else { return nil }
        await writer.finishWriting()
        return writer.status == .completed ? url : nil
    }
}
