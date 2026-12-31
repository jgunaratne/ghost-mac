import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import GhostMacShared
import VideoToolbox

final class H264StreamService: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = H264StreamService()

    private let lock = NSLock()
    private let videoQueue = DispatchQueue(label: "com.ghostmac.h264.video", qos: .userInteractive)
    private var subscribers: [UUID: (Data) -> Void] = [:]
    private var stream: SCStream?
    private var compressionSession: VTCompressionSession?
    private var latestParamPacket: Data?
    private var latestKeyframePacket: Data?
    private var forceNextKeyframe = false
    private var isStarting = false

    func addSubscriber(_ handler: @escaping (Data) -> Void) -> UUID {
        let id = UUID()
        var shouldStart = false
        var cachedParams: Data?
        var cachedKey: Data?

        lock.lock()
        subscribers[id] = handler
        forceNextKeyframe = true
        cachedParams = latestParamPacket
        cachedKey = latestKeyframePacket
        if stream == nil && !isStarting {
            isStarting = true
            shouldStart = true
        }
        lock.unlock()

        if let cachedParams {
            handler(cachedParams)
            if let cachedKey {
                handler(cachedKey)
            }
        }

        if shouldStart {
            Task {
                await self.startCapture()
            }
        }
        return id
    }

    func removeSubscriber(_ id: UUID) {
        var shouldStop = false
        lock.lock()
        subscribers.removeValue(forKey: id)
        if subscribers.isEmpty {
            shouldStop = true
        }
        lock.unlock()

        if shouldStop {
            Task {
                await self.stopCapture()
            }
        }
    }

    private func startCapture() async {
        guard ScreenCaptureService.shared.hasPermission() else {
            lock.withLock { isStarting = false }
            return
        }

        do {
            var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if content.displays.isEmpty {
                _ = InputController.shared.runShell("caffeinate -u -t 5", timeoutSeconds: 6)
                try? await Task.sleep(nanoseconds: 700_000_000)
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            }
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                lock.withLock { isStarting = false }
                return
            }

            let aspect = Double(display.height) / Double(max(1, display.width))
            var targetW = min(display.width, 1920)
            var targetH = Int((Double(targetW) * aspect).rounded())
            // H.264 requires even dimensions
            targetW = max(160, targetW - (targetW % 2))
            targetH = max(160, targetH - (targetH % 2))

            try setupCompressionSession(width: Int32(targetW), height: Int32(targetH))

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = targetW
            cfg.height = targetH
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 20) // 20 fps
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            cfg.showsCursor = true
            cfg.scalesToFit = true
            cfg.queueDepth = 3

            let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            try await scStream.startCapture()

            let emptyNow = lock.withLock { () -> Bool in
                self.stream = scStream
                self.isStarting = false
                return self.subscribers.isEmpty
            }

            if emptyNow {
                await stopCapture()
            }
        } catch {
            lock.withLock { self.isStarting = false }
            await stopCapture()
            await restartCaptureIfSubscribersRemain(delayNanoseconds: 2_000_000_000)
        }
    }

    private func restartCaptureIfSubscribersRemain(delayNanoseconds: UInt64) async {
        try? await Task.sleep(nanoseconds: delayNanoseconds)
        let shouldRestart = lock.withLock { () -> Bool in
            guard !subscribers.isEmpty, stream == nil, !isStarting else { return false }
            isStarting = true
            forceNextKeyframe = true
            return true
        }
        if shouldRestart {
            await startCapture()
        }
    }

    private func stopCapture() async {
        let (activeStream, session) = lock.withLock { () -> (SCStream?, VTCompressionSession?) in
            let s = self.stream
            self.stream = nil
            let c = self.compressionSession
            self.compressionSession = nil
            self.latestParamPacket = nil
            self.latestKeyframePacket = nil
            return (s, c)
        }

        if let activeStream {
            try? await activeStream.stopCapture()
        }
        if let session {
            VTCompressionSessionInvalidate(session)
        }
    }

    private func setupCompressionSession(width: Int32, height: Int32) throws {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw NSError(domain: "H264StreamService", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Failed to create VTCompressionSession"])
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 40))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 3.0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 6_000_000))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: 0.85))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: 20))
        VTCompressionSessionPrepareToEncodeFrames(session)

        lock.lock()
        if let old = self.compressionSession {
            VTCompressionSessionInvalidate(old)
        }
        self.compressionSession = session
        lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        lock.lock()
        guard let session = self.compressionSession else {
            lock.unlock()
            return
        }
        let forceKey = self.forceNextKeyframe
        self.forceNextKeyframe = false
        lock.unlock()

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let frameProps: CFDictionary? = forceKey
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil

        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, encodedSampleBuffer in
            guard let self, status == noErr, let encodedSampleBuffer else { return }
            self.handleEncodedSample(encodedSampleBuffer)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task {
            await self.stopCapture()
            await self.restartCaptureIfSubscribersRemain(delayNanoseconds: 1_000_000_000)
        }
    }

    private func handleEncodedSample(_ sampleBuffer: CMSampleBuffer) {
        let isKeyframe: Bool = {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
                  let first = attachments.first else {
                return true
            }
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            return !notSync
        }()

        var paramPacketToSend: Data?
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if let packet = buildParameterSetPacket(from: formatDesc) {
                lock.lock()
                self.latestParamPacket = packet
                lock.unlock()
                paramPacketToSend = packet
            }
        }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 else { return }

        var framePacket = Data(capacity: totalLength + 2)
        framePacket.append(H264PacketType.videoFrame.rawValue)
        framePacket.append(isKeyframe ? 0x01 : 0x00)
        framePacket.append(UnsafeBufferPointer(start: UnsafeRawPointer(dataPointer).assumingMemoryBound(to: UInt8.self), count: totalLength))

        lock.lock()
        if isKeyframe {
            self.latestKeyframePacket = framePacket
        }
        let targets = Array(subscribers.values)
        lock.unlock()

        for send in targets {
            if let paramPacketToSend {
                send(paramPacketToSend)
            }
            send(framePacket)
        }
    }

    private func buildParameterSetPacket(from formatDesc: CMFormatDescription) -> Data? {
        var spsPtr: UnsafePointer<UInt8>?
        var spsSize = 0
        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize = 0

        let s1 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        )
        let s2 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        )
        guard s1 == noErr, s2 == noErr, let spsPtr, let ppsPtr, spsSize > 0, ppsSize > 0, spsSize <= 65535, ppsSize <= 65535 else {
            return nil
        }

        var packet = Data(capacity: 5 + spsSize + ppsSize)
        packet.append(H264PacketType.parameterSets.rawValue)
        packet.append(UInt8((spsSize >> 8) & 0xFF))
        packet.append(UInt8(spsSize & 0xFF))
        packet.append(UnsafeBufferPointer(start: spsPtr, count: spsSize))
        packet.append(UInt8((ppsSize >> 8) & 0xFF))
        packet.append(UInt8(ppsSize & 0xFF))
        packet.append(UnsafeBufferPointer(start: ppsPtr, count: ppsSize))
        return packet
    }
}
