import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

enum ScreenCaptureError: LocalizedError {
    case permissionDenied
    case noDisplayFound
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is not granted on this Mac. Enable GhostMacAgent in System Settings > Privacy & Security > Screen & System Audio Recording."
        case .noDisplayFound:
            return "No active display found."
        case .encodingFailed:
            return "Failed to encode screenshot as JPEG."
        }
    }
}

final class ScreenCaptureService: @unchecked Sendable {
    static let shared = ScreenCaptureService()

    func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func requestPermission() {
        CGRequestScreenCaptureAccess()
    }

    func mainDisplayLogicalSize() -> (width: Int, height: Int) {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return (max(1, Int(bounds.width)), max(1, Int(bounds.height)))
    }

    /// Captures the main display. With `squareSide`, the frame is stretched to a square of that
    /// many pixels, ignoring its aspect ratio.
    func captureJPEG(maxWidth: Int = 1280, quality: Double = 0.72, squareSide: Int? = nil) async throws -> Data {
        guard hasPermission() else {
            throw ScreenCaptureError.permissionDenied
        }

        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        if content.displays.isEmpty {
            _ = InputController.shared.runShell("caffeinate -u -t 5", timeoutSeconds: 6)
            try? await Task.sleep(nanoseconds: 700_000_000)
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }
        let mainDisplayID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainDisplayID }) ?? content.displays.first else {
            throw ScreenCaptureError.noDisplayFound
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()

        let aspect = Double(display.height) / Double(max(1, display.width))
        let targetW = min(display.width, max(160, maxWidth))
        let targetH = max(90, Int((Double(targetW) * aspect).rounded()))

        config.width = targetW
        config.height = targetH
        config.showsCursor = true
        config.scalesToFit = true

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        if let squareSide {
            return try encodeJPEG(cgImage: Self.stretched(cgImage, toSquare: squareSide), quality: quality)
        }
        return try encodeJPEG(cgImage: cgImage, quality: quality)
    }

    static func stretched(_ image: CGImage, toSquare side: Int) throws -> CGImage {
        guard let ctx = CGContext(
            data: nil,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ScreenCaptureError.encodingFailed
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let result = ctx.makeImage() else {
            throw ScreenCaptureError.encodingFailed
        }
        return result
    }

    private func encodeJPEG(cgImage: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ScreenCaptureError.encodingFailed
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: max(0.1, min(1.0, quality))
        ]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ScreenCaptureError.encodingFailed
        }
        return data as Data
    }
}
