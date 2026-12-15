import Foundation
import CoreGraphics
import CoreImage
import ScreenCaptureKit
import AppKit

/// Maintains a hot ScreenCaptureKit frame ring-buffer in RAM so grabbing the latest
/// desktop frame takes ~0ms instead of blocking on a cold screenshot call.
/// Falls back to one-shot SCScreenshotManager if the hot stream is not running.
public final class ScreenCaptureBuffer: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var latestFrame: ScreenFrame?
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "com.harpaljadeja.opendive.capture", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var maxWidth: Int = 1280
    private var jpegQuality: Double = 0.55
    private var lastEncodeTime: CFAbsoluteTime = 0
    private let minEncodeInterval: CFAbsoluteTime = 0.12 // ~8 fps hot buffer in RAM

    public override init() {
        super.init()
    }

    public func configure(maxWidth: Int, jpegQuality: Double) {
        lock.lock()
        self.maxWidth = max(320, maxWidth)
        self.jpegQuality = min(0.95, max(0.2, jpegQuality))
        lock.unlock()
    }

    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Starts the continuous background SCStream into RAM.
    public func startHotStream() async throws {
        if stream != nil { return }
        guard Self.hasScreenRecordingPermission() else {
            throw NSError(domain: "OpenDive.Capture", code: 4, userInfo: [NSLocalizedDescriptionKey: "Screen Recording permission required — grant in System Settings and restart OpenDive"])
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "OpenDive.Capture", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active display found"])
        }

        let selfBundleID = Bundle.main.bundleIdentifier
        let excludedWindows = content.windows.filter { win in
            guard let bid = selfBundleID else { return false }
            return win.owningApplication?.bundleIdentifier == bid
        }
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let cfg = SCStreamConfiguration()
        let scale = min(1.0, Double(maxWidth) / Double(max(1, display.width)))
        cfg.width = max(320, Int(Double(display.width) * scale))
        cfg.height = max(200, Int(Double(display.height) * scale))
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        cfg.queueDepth = 2
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true

        let scStream = SCStream(filter: filter, configuration: cfg, delegate: nil)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try await scStream.startCapture()

        lock.withLock {
            self.stream = scStream
        }
    }

    public func stopHotStream() async {
        let active: SCStream? = lock.withLock {
            let s = stream
            stream = nil
            return s
        }
        if let active {
            try? await active.stopCapture()
        }
    }

    /// Returns the most recent hot frame if fresh (within `maxAgeSeconds`), otherwise captures on-demand.
    public func grabLatestFrame(maxAgeSeconds: TimeInterval = 0.45) async throws -> ScreenFrame {
        let cached: ScreenFrame? = lock.withLock { latestFrame }

        if let cached, Date().timeIntervalSince(cached.capturedAt) <= maxAgeSeconds {
            return cached
        }
        return try await captureOnce()
    }

    /// One-shot fast capture via ScreenCaptureKit's SCScreenshotManager.
    public func captureOnce() async throws -> ScreenFrame {
        guard Self.hasScreenRecordingPermission() else {
            throw NSError(domain: "OpenDive.Capture", code: 4, userInfo: [NSLocalizedDescriptionKey: "Screen Recording permission required — grant in System Settings and restart OpenDive"])
        }
        let screenBounds = CGDisplayBounds(CGMainDisplayID())
        let screenW = Double(screenBounds.width)
        let screenH = Double(screenBounds.height)

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(domain: "OpenDive.Capture", code: 2, userInfo: [NSLocalizedDescriptionKey: "No display available"])
        }

        let (targetMaxW, quality): (Int, Double) = lock.withLock { (maxWidth, jpegQuality) }

        let scale = min(1.0, Double(targetMaxW) / Double(max(1, display.width)))
        let outW = max(320, Int(Double(display.width) * scale))
        let outH = max(200, Int(Double(display.height) * scale))

        let selfBundleID = Bundle.main.bundleIdentifier
        let excludedWindows = content.windows.filter { win in
            guard let bid = selfBundleID else { return false }
            return win.owningApplication?.bundleIdentifier == bid
        }
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let cfg = SCStreamConfiguration()
        cfg.width = outW
        cfg.height = outH
        cfg.showsCursor = true

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        let frame = try encode(cgImage: cgImage, screenWidth: screenW, screenHeight: screenH, quality: quality)

        lock.withLock {
            self.latestFrame = frame
        }

        return frame
    }

    /// Computes a fast 64-bit difference hash (dHash) for frame-diffing.
    public static func computeDHash(cgImage: CGImage) -> UInt64 {
        let width = 9
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hash: UInt64 = 0
        var bit: UInt64 = 0
        for row in 0..<height {
            for col in 0..<8 {
                let left = pixels[row * width + col]
                let right = pixels[row * width + col + 1]
                if left > right {
                    hash |= (1 << bit)
                }
                bit += 1
            }
        }
        return hash
    }

    public static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }

    private func encode(cgImage: CGImage, screenWidth: Double, screenHeight: Double, quality: Double) throws -> ScreenFrame {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) else {
            throw NSError(domain: "OpenDive.Capture", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode JPEG"])
        }
        let dhash = Self.computeDHash(cgImage: cgImage)
        return ScreenFrame(
            jpegData: jpeg,
            imageWidth: cgImage.width,
            imageHeight: cgImage.height,
            screenWidth: screenWidth,
            screenHeight: screenHeight,
            perceptualHash: dhash,
            capturedAt: Date()
        )
    }
}

extension ScreenCaptureBuffer: SCStreamOutput {
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let shouldEncode = (now - lastEncodeTime) >= minEncodeInterval
        let quality = jpegQuality
        if shouldEncode { lastEncodeTime = now }
        lock.unlock()
        guard shouldEncode else { return }

        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvImageBuffer: imageBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0,
              let cgImage = ciContext.createCGImage(ciImage, from: extent) else { return }

        let bounds = CGDisplayBounds(CGMainDisplayID())
        if let frame = try? encode(cgImage: cgImage, screenWidth: Double(bounds.width), screenHeight: Double(bounds.height), quality: quality) {
            lock.lock()
            self.latestFrame = frame
            lock.unlock()
        }
    }
}
