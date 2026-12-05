import AVFoundation
import CoreMedia
import Foundation
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

@MainActor
public final class H264VideoStreamClient: ObservableObject {
    @Published public var isStreaming = false
    @Published public var lastError: String?

    public let displayLayer = AVSampleBufferDisplayLayer()

    private var layers: [UUID: AVSampleBufferDisplayLayer] = [:]
    private var layersAwaitingKeyframe: Set<UUID> = []
    private var lastKeyframeBuffer: CMSampleBuffer?
    private var lastPacketAt: Date = .distantPast
    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var formatDescription: CMVideoFormatDescription?
    private var hasReceivedKeyframe = false
    private let session: URLSession

    public init() {
        displayLayer.videoGravity = .resizeAspect
        let cfg = URLSessionConfiguration.ephemeral
        // Keep long-lived WebSocket open even when remote desktop is static
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 0
        self.session = URLSession(configuration: cfg)
    }

    public func registerLayer(_ layer: AVSampleBufferDisplayLayer) -> UUID {
        let id = UUID()
        layer.videoGravity = .resizeAspect
        configureTimebase(for: layer)
        layers[id] = layer
        layersAwaitingKeyframe.insert(id)
        if let key = lastKeyframeBuffer {
            layer.enqueue(key)
        }
        return id
    }

    private func configureTimebase(for layer: AVSampleBufferDisplayLayer) {
        var timebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if status == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1.0)
            layer.controlTimebase = timebase
        }
    }

    public func unregisterLayer(_ id: UUID) {
        layers.removeValue(forKey: id)
        layersAwaitingKeyframe.remove(id)
    }

    public var isConnectedOrConnecting: Bool {
        webSocketTask != nil
    }

    public func connectIfNeeded(httpBaseURL: String, token: String) {
        guard webSocketTask == nil else { return }
        connect(httpBaseURL: httpBaseURL, token: token)
    }

    public func connect(httpBaseURL: String, token: String) {
        disconnect()
        guard let wsURL = GhostMacURL.webSocketURL(fromHTTPBase: httpBaseURL, path: "/stream") else {
            lastError = "Invalid WebSocket URL"
            return
        }

        var request = URLRequest(url: wsURL)
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let task = session.webSocketTask(with: request)
        self.webSocketTask = task
        self.hasReceivedKeyframe = false
        self.lastPacketAt = Date()
        self.lastError = nil
        task.resume()

        receiveTask = Task { [weak self] in
            guard let self else { return }
            await self.receiveLoop(task: task)
        }

        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self, self.webSocketTask === task else { return }
                task.sendPing { [weak self] error in
                    if error != nil {
                        Task { @MainActor in
                            guard let self, self.webSocketTask === task else { return }
                            // Only tear down on ping error if no video packets have arrived recently
                            // (keeps compatibility with older agents that don't echo ping payloads).
                            if Date().timeIntervalSince(self.lastPacketAt) > 15 {
                                self.disconnect()
                            }
                        }
                    }
                }
            }
        }
    }

    public func disconnect() {
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        isStreaming = false
        hasReceivedKeyframe = false
        formatDescription = nil
        lastKeyframeBuffer = nil
        layersAwaitingKeyframe = Set(layers.keys)
        for layer in layers.values {
            layer.flushAndRemoveImage()
            configureTimebase(for: layer)
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .data(let data):
                    handlePacket(data)
                case .string:
                    break
                @unknown default:
                    break
                }
            } catch {
                if !Task.isCancelled {
                    self.isStreaming = false
                    self.lastError = error.localizedDescription
                    self.webSocketTask = nil
                }
                return
            }
        }
    }

    private func handlePacket(_ data: Data) {
        guard data.count >= 2 else { return }
        lastPacketAt = Date()
        let packetType = data[0]

        if packetType == H264PacketType.parameterSets.rawValue {
            parseParameterSets(data)
        } else if packetType == H264PacketType.videoFrame.rawValue {
            parseVideoFrame(data)
        }
    }

    private func parseParameterSets(_ data: Data) {
        // [0x01][2-byte BE spsLen][sps][2-byte BE ppsLen][pps]
        guard data.count >= 5 else { return }
        let spsLen = Int(UInt16(data[1]) << 8 | UInt16(data[2]))
        let spsStart = 3
        let spsEnd = spsStart + spsLen
        guard data.count >= spsEnd + 2 else { return }

        let ppsLen = Int(UInt16(data[spsEnd]) << 8 | UInt16(data[spsEnd + 1]))
        let ppsStart = spsEnd + 2
        let ppsEnd = ppsStart + ppsLen
        guard data.count >= ppsEnd, spsLen > 0, ppsLen > 0 else { return }

        let sps = Array(data[spsStart..<spsEnd])
        let pps = Array(data[ppsStart..<ppsEnd])

        var desc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBufferPointer { spsBuf in
            pps.withUnsafeBufferPointer { ppsBuf in
                guard let spsPtr = spsBuf.baseAddress, let ppsPtr = ppsBuf.baseAddress else {
                    return -1
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }

        if status == noErr, let desc {
            self.formatDescription = desc
        }
    }

    private func parseVideoFrame(_ data: Data) {
        // [0x02][1-byte flags][AVCC payload...]
        guard data.count > 2, let formatDesc = self.formatDescription else { return }
        let flags = data[1]
        let isKeyframe = (flags & 0x01) != 0

        if !hasReceivedKeyframe {
            guard isKeyframe else { return }
            hasReceivedKeyframe = true
        }

        let payload = data.subdata(in: 2..<data.count)
        let payloadCount = payload.count

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payloadCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payloadCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = payload.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: payloadCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = payloadCount
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 20),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            if !isKeyframe {
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }

        if isKeyframe {
            lastKeyframeBuffer = sampleBuffer
        }

        if layers.isEmpty {
            enqueue(sampleBuffer: sampleBuffer, isKeyframe: isKeyframe, on: displayLayer, id: nil)
        } else {
            for (id, layer) in layers {
                enqueue(sampleBuffer: sampleBuffer, isKeyframe: isKeyframe, on: layer, id: id)
            }
        }

        if !isStreaming {
            isStreaming = true
            lastError = nil
        }
    }

    private func enqueue(
        sampleBuffer: CMSampleBuffer,
        isKeyframe: Bool,
        on layer: AVSampleBufferDisplayLayer,
        id: UUID?
    ) {
        if layer.status == .failed {
            layer.flush()
            configureTimebase(for: layer)
            if !isKeyframe {
                if let id { layersAwaitingKeyframe.insert(id) }
                return
            }
        }

        if let id, layersAwaitingKeyframe.contains(id) {
            if isKeyframe {
                layer.flush()
                configureTimebase(for: layer)
                layersAwaitingKeyframe.remove(id)
            } else {
                return
            }
        }

        if !layer.isReadyForMoreMediaData {
            if isKeyframe {
                layer.flush()
                configureTimebase(for: layer)
            } else {
                // Drop P-frame instead of flushing and feeding a P-frame into an empty decoder
                if let id { layersAwaitingKeyframe.insert(id) }
                return
            }
        }

        layer.enqueue(sampleBuffer)
    }
}

#if os(macOS)
public struct H264DisplayView: NSViewRepresentable {
    public let streamClient: H264VideoStreamClient?
    public let displayLayer: AVSampleBufferDisplayLayer

    public init(displayLayer: AVSampleBufferDisplayLayer) {
        self.streamClient = nil
        self.displayLayer = displayLayer
    }

    public init(streamClient: H264VideoStreamClient) {
        self.streamClient = streamClient
        self.displayLayer = AVSampleBufferDisplayLayer()
    }

    public func makeNSView(context: Context) -> NSView {
        let layerToUse = streamClient != nil ? AVSampleBufferDisplayLayer() : displayLayer
        let view = SampleBufferContainerView(displayLayer: layerToUse)
        if let client = streamClient {
            let id = client.registerLayer(layerToUse)
            view.onDeinit = {
                Task { @MainActor in
                    client.unregisterLayer(id)
                }
            }
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        nsView.needsLayout = true
    }

    private final class SampleBufferContainerView: NSView {
        private let displayLayer: AVSampleBufferDisplayLayer
        var onDeinit: (() -> Void)?

        init(displayLayer: AVSampleBufferDisplayLayer) {
            self.displayLayer = displayLayer
            super.init(frame: .zero)
            displayLayer.videoGravity = .resizeAspect
            self.layer = displayLayer
            self.wantsLayer = true
        }

        required init?(coder: NSCoder) { fatalError() }

        deinit {
            onDeinit?()
        }
    }
}
#elseif os(iOS)
public struct H264DisplayView: UIViewRepresentable {
    public let streamClient: H264VideoStreamClient?
    public let displayLayer: AVSampleBufferDisplayLayer

    public init(displayLayer: AVSampleBufferDisplayLayer) {
        self.streamClient = nil
        self.displayLayer = displayLayer
    }

    public init(streamClient: H264VideoStreamClient) {
        self.streamClient = streamClient
        self.displayLayer = AVSampleBufferDisplayLayer()
    }

    public func makeUIView(context: Context) -> UIView {
        let layerToUse = streamClient != nil ? AVSampleBufferDisplayLayer() : displayLayer
        let view = SampleBufferContainerView(displayLayer: layerToUse)
        if let client = streamClient {
            let id = client.registerLayer(layerToUse)
            view.onDeinit = {
                Task { @MainActor in
                    client.unregisterLayer(id)
                }
            }
        }
        return view
    }

    public func updateUIView(_ uiView: UIView, context: Context) {
        uiView.setNeedsLayout()
    }

    private final class SampleBufferContainerView: UIView {
        private let displayLayer: AVSampleBufferDisplayLayer
        var onDeinit: (() -> Void)?

        init(displayLayer: AVSampleBufferDisplayLayer) {
            self.displayLayer = displayLayer
            super.init(frame: .zero)
            backgroundColor = .clear
            displayLayer.videoGravity = .resizeAspect
            layer.addSublayer(displayLayer)
        }

        required init?(coder: NSCoder) { fatalError() }

        deinit {
            onDeinit?()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            displayLayer.frame = bounds
            CATransaction.commit()
        }
    }
}
#endif
