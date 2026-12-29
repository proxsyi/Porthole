import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import VideoToolbox
@preconcurrency import ScreenCaptureKit

/// One ScreenCaptureKit stream for one already-verified native window.
/// The bounded, in-memory mailbox holds only the latest complete window frame.
/// An idle sample is proof from ScreenCaptureKit that its previous pixels did
/// not change; blank, suspended, stopped, and unknown states invalidate them.
@MainActor
final class WindowCapture {
    struct Frame: @unchecked Sendable {
        let image: CGImage
        let witnessedAt: ContinuousClock.Instant
        let epoch: UUID
    }

    private final class Output: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var enabled = true
        private var latest: Frame?
        private var epoch = UUID()
        private func clearLocked() { latest = nil; epoch = UUID() }
        func invalidatePixels() { lock.withLock { clearLocked() } }

        func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen else { return }
            let timestamp = ContinuousClock.now
            guard sample.isValid,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let rawStatus = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: rawStatus) else {
                lock.withLock { clearLocked() }; return
            }
            switch status {
            case .complete:
                guard let pixels = sample.imageBuffer else { lock.withLock { clearLocked() }; return }
                var image: CGImage?
                guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image) == noErr,
                      let image else { lock.withLock { clearLocked() }; return }
                lock.withLock { if enabled { latest = Frame(image: image, witnessedAt: timestamp, epoch: epoch) } }
            case .idle:
                lock.withLock {
                    if enabled, let latest { self.latest = Frame(image: latest.image, witnessedAt: timestamp, epoch: latest.epoch) }
                }
            default:
                lock.withLock { clearLocked() }
            }
        }
        func stream(_ stream: SCStream, didStopWithError error: any Error) { invalidate() }
        func invalidate() { lock.withLock { enabled = false; clearLocked() } }
        func frame(after time: ContinuousClock.Instant) -> Frame? {
            lock.withLock { guard enabled, let latest, latest.witnessedAt >= time else { return nil }; return latest }
        }
    }

    private let output = Output()
    private let stream: SCStream
    private let queue = DispatchQueue(label: "com.proxsyi.porthole.window-stream", qos: .userInitiated)
    let width: Int
    let height: Int

    init(filter: SCContentFilter, configuration: SCStreamConfiguration) throws {
        width = configuration.width
        height = configuration.height
        stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
    }

    func start() async throws { try await stream.startCapture() }
    func stop() { output.invalidate(); let stream = self.stream; Task { try? await stream.stopCapture() } }
    func invalidatePixels() { output.invalidatePixels() }
    func hasFreshFrame(epoch: UUID) -> Bool { output.frame(after: .now.advanced(by: .seconds(-3)))?.epoch == epoch }
    func frame(after time: ContinuousClock.Instant) async throws -> Frame {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while .now < deadline {
            try Task.checkCancellation()
            if let frame = output.frame(after: time) { return frame }
            try await Task.sleep(for: .milliseconds(45))
        }
        throw WindowDriverError.windowTransitionReason("no current complete window frame")
    }
}
