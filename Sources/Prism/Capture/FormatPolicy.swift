import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// MARK: - Format Policy, Audio Matching & Frame Analysis

extension CaptureEngine {
    public static func extractFormats(from device: AVCaptureDevice) -> [VideoFormatOption] {
        var seenKeys = Set<String>()
        var options: [VideoFormatOption] = []

        for (index, format) in device.formats.enumerated() {
            let desc = format.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            let pixelName = PixelFormatClassifier.fourCCString(subType)

            let maxFPS = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30.0
            let minFPS = format.videoSupportedFrameRateRanges.map(\.minFrameRate).min() ?? 30.0
            let extensions = CMFormatDescriptionGetExtensions(desc) as? [String: Any]
            let decompressedRaw = extensions?["com.apple.cmio.format_extension.decompressed_from_format_type"]
            let isDecompressed = decompressedRaw != nil
            let decompressedSourceFourCC: String?
            if let num = decompressedRaw as? NSNumber {
                decompressedSourceFourCC = PixelFormatClassifier.fourCCString(OSType(num.uint32Value))
            } else if let str = decompressedRaw as? String, !str.isEmpty {
                decompressedSourceFourCC = str
            } else {
                decompressedSourceFourCC = nil
            }

            let compressionTag = decompressedSourceFourCC ?? (isDecompressed ? "compressed" : "raw")
            let dedupKey = "\(dims.width)x\(dims.height)-\(pixelName)-\(Int(maxFPS.rounded()))-\(compressionTag)"
            guard seenKeys.insert(dedupKey).inserted else { continue }

            options.append(
                VideoFormatOption(
                    id: "\(index)-\(dedupKey)",
                    formatIndex: index,
                    width: dims.width,
                    height: dims.height,
                    mediaSubType: subType,
                    pixelFormatName: pixelName,
                    maxFPS: maxFPS,
                    minFPS: minFPS,
                    isDecompressedFromCompressed: isDecompressed,
                    decompressedSourceFourCC: decompressedSourceFourCC
                )
            )
        }

        return options.sorted { lhs, rhs in
            if lhs.maxFPS != rhs.maxFPS { return lhs.maxFPS > rhs.maxFPS }
            let lhsPixels = Int(lhs.width) * Int(lhs.height)
            let rhsPixels = Int(rhs.width) * Int(rhs.height)
            if lhsPixels != rhsPixels { return lhsPixels > rhsPixels }
            if lhs.isPreferredUncompressed != rhs.isPreferredUncompressed {
                return lhs.isPreferredUncompressed && !rhs.isPreferredUncompressed
            }
            return lhs.pixelFormatName < rhs.pixelFormatName
        }
    }

    public static func pickLowestLatencyFormat(
        from formats: [VideoFormatOption],
        usbLink: USBLinkInfo? = nil,
        respectLinkBudget: Bool = true
    ) -> VideoFormatOption? {
        if respectLinkBudget, let usbLink {
            let budget = usbLink.usablePayloadMbps
            let fitting = formats.filter { $0.estimatedBandwidthMbps <= budget }
            if !fitting.isEmpty {
                // On USB 2.0 only tiny uncompressed formats fit; compressed 1080p60 beats raw 480p.
                if let uncompressed60 = fitting.first(where: { $0.maxFPS >= 59.0 && $0.isPreferredUncompressed && $0.height >= 720 }) {
                    return uncompressed60
                }
                if let any60 = fitting.first(where: { $0.maxFPS >= 59.0 }) {
                    return any60
                }
                return fitting.first
            }
        }

        // Prefer uncompressed 60fps+ at highest resolution, then any 60fps+, then fallback to first
        if let uncompressed60 = formats.first(where: { $0.maxFPS >= 59.0 && $0.isPreferredUncompressed }) {
            return uncompressed60
        }
        if let any60 = formats.first(where: { $0.maxFPS >= 59.0 }) {
            return any60
        }
        return formats.first
    }

    public static func pickBottleneckFallbackFormat(
        from formats: [VideoFormatOption],
        current: VideoFormatOption
    ) -> VideoFormatOption? {
        let lowerBandwidth = formats.filter {
            $0.id != current.id && $0.estimatedBandwidthMbps < (current.estimatedBandwidthMbps * 0.85)
        }
        guard !lowerBandwidth.isEmpty else { return nil }

        // 1. Same resolution at 60fps+ (e.g. raw 1080p60 yuvs -> 1080p60 MJPEG)
        if let sameRes60 = lowerBandwidth.first(where: {
            $0.width == current.width && $0.height == current.height && $0.maxFPS >= 59.0
        }) {
            return sameRes60
        }
        // 2. Any 60fps+ format with lower bandwidth (e.g. 720p60)
        if let any60 = lowerBandwidth.first(where: { $0.maxFPS >= 59.0 }) {
            return any60
        }
        // 3. Best remaining lower-bandwidth format (e.g. 1080p30)
        return lowerBandwidth.first
    }

    public static func matchAudioDevice(for videoDevice: VideoDeviceOption, in audioDevices: [AudioDeviceOption]) -> AudioDeviceOption? {
        let excludedSubstrings = [
            "microphone", "headset", "headphone", "airpods", "beats", "earpods",
            "wave:", "yeti", "podcast"
        ]
        let excludedWordTokens: Set<String> = ["mic"]
        func isVoiceAccessory(_ device: AudioDeviceOption) -> Bool {
            let name = device.localizedName.lowercased()
            if excludedSubstrings.contains(where: { name.contains($0) }) {
                return true
            }
            let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            return words.contains(where: { excludedWordTokens.contains($0) })
        }

        let videoName = videoDevice.localizedName.lowercased()
        let tokens = videoName
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && $0 != "usb" && $0 != "video" && $0 != "camera" }

        if let exact = audioDevices.first(where: { $0.localizedName.lowercased() == videoName }) {
            return exact
        }

        // Strongest signal: the audio interface of the same physical USB device. macOS USB audio IDs
        // usually embed the device's locationID (which starts a UVC video ID too), with or without
        // leading zeros, as one of their colon-separated parts.
        if let parsed = USBLinkInspector.parseAVCaptureUniqueID(videoDevice.id), parsed.locationID != 0 {
            let location = String(format: "%08x", parsed.locationID)
            if let sameDevice = audioDevices.first(where: { device in
                let id = device.id.lowercased()
                return id.contains(location) || id.split(separator: ":").contains { part in
                    let digits = part.hasPrefix("0x") ? part.dropFirst(2) : part
                    return digits.count >= 6 && UInt32(digits, radix: 16) == parsed.locationID
                }
            }) {
                return sameDevice
            }
        }

        // A shared brand word must not pair the card with that brand's microphone or headset,
        // so name-token matches skip voice accessories just like the vendor match does.
        for token in tokens {
            if let match = audioDevices.first(where: {
                !isVoiceAccessory($0) && $0.localizedName.lowercased().contains(token)
            }) {
                return match
            }
        }

        let vendor = videoDevice.manufacturer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !vendor.isEmpty, vendor != "unknown", vendor != "generic", vendor != "apple", vendor != "apple inc." {
            if let vendorMatch = audioDevices.first(where: {
                !isVoiceAccessory($0)
                    && ($0.manufacturer.lowercased() == vendor || $0.localizedName.lowercased().contains(vendor))
            }) {
                return vendorMatch
            }
        }

        if videoDevice.isExternal {
            return audioDevices.first(where: {
                guard !isVoiceAccessory($0) else { return false }
                let name = $0.localizedName.lowercased()
                return name.contains("capture") || name.contains("hdmi")
            })
        }

        return nil
    }

    /// Detects uninitialized all-zero YUV buffers (`Y=0, U=0, V=0`) that some USB-C UVC capture cards
    /// emit for 1–3 frames on stream startup. In YCbCr, all-zero bytes decode to bright green instead of
    /// black (`Y=16, U=128, V=128`). Samples a 3×3 grid in < 1 µs and only runs during startup frames.
    public nonisolated static func isUninitializedYUVFrame(_ pixelBuffer: CVPixelBuffer) -> Bool {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 4, height >= 4 else { return false }

        let isPacked422 = (fmt == kCVPixelFormatType_422YpCbCr8_yuvs || fmt == kCVPixelFormatType_422YpCbCr8)
        let isBiPlanar8 = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        let isBiPlanar10 = (
            fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        )
        guard isPacked422 || isBiPlanar8 || isBiPlanar10 else { return false }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return false
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let xs = [width / 4, width / 2, (width * 3) / 4]
        let ys = [height / 4, height / 2, (height * 3) / 4]
        var zeroSamples = 0

        if isPacked422 {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return false }
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in ys {
                let row = ptr.advanced(by: y * bpr)
                for x in xs {
                    let pairOffset = (x & ~1) * 2
                    if row[pairOffset] == 0 && row[pairOffset + 1] == 0
                        && row[pairOffset + 2] == 0 && row[pairOffset + 3] == 0 {
                        zeroSamples += 1
                    }
                }
            }
        } else if isBiPlanar8 {
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
                return false
            }
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let uvBpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
            for y in ys {
                let yRow = yPtr.advanced(by: y * yBpr)
                let uvRow = uvPtr.advanced(by: (y / 2) * uvBpr)
                for x in xs {
                    let uvOff = (x / 2) * 2
                    if yRow[x] == 0 && uvRow[uvOff] == 0 && uvRow[uvOff + 1] == 0 {
                        zeroSamples += 1
                    }
                }
            }
        } else {
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
                return false
            }
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let uvBpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let is422 = (
                fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                    || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
            )
            for y in ys {
                let yRow = yBase.advanced(by: y * yBpr).assumingMemoryBound(to: UInt16.self)
                let uvRow = uvBase.advanced(by: (is422 ? y : (y / 2)) * uvBpr).assumingMemoryBound(to: UInt16.self)
                for x in xs {
                    let uvOff = (x / 2) * 2
                    if yRow[x] == 0 && uvRow[uvOff] == 0 && uvRow[uvOff + 1] == 0 {
                        zeroSamples += 1
                    }
                }
            }
        }

        return zeroSamples >= 7
    }

    /// Detects black overscan/pillarbox borders in a video frame and returns normalized `(x, y)`
    /// overscan trim insets (`0.0...0.15`, rounded to `0.1%`) relative to `aspectOverride`.
    /// Returns `nil` if the frame is predominantly black (e.g. fade-to-black or loading screen).
    public nonisolated static func detectOverscanTrim(
        in pixelBuffer: CVPixelBuffer,
        aspectOverride: AspectRatioOverride
    ) -> (x: Float, y: Float)? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard width >= 32, height >= 32 else { return nil }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let colStep = max(1, width / 640)
        let rowStep = max(1, height / 360)
        let sampledCols = (width + colStep - 1) / colStep
        let sampledRows = (height + rowStep - 1) / rowStep
        var colMax = [UInt8](repeating: 0, count: sampledCols)
        var rowMax = [UInt8](repeating: 0, count: sampledRows)

        let lumaThreshold: UInt8 = 26 // Cleanly above video-range black (16) + analog noise

        if fmt == kCVPixelFormatType_422YpCbCr8_yuvs || fmt == kCVPixelFormatType_422YpCbCr8 {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            let isUYVY = (fmt == kCVPixelFormatType_422YpCbCr8)
            var ry = 0
            for y in stride(from: 0, to: height, by: rowStep) {
                let row = ptr.advanced(by: y * bpr)
                var rMax: UInt8 = 0
                var cx = 0
                for x in stride(from: 0, to: width, by: colStep) {
                    let byteIdx = (x & ~1) * 2 + (isUYVY ? ((x & 1) == 0 ? 1 : 3) : ((x & 1) == 0 ? 0 : 2))
                    let luma = row[byteIdx]
                    if luma > rMax { rMax = luma }
                    if luma > colMax[cx] { colMax[cx] = luma }
                    cx += 1
                }
                rowMax[ry] = rMax
                ry += 1
            }
        } else if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            var ry = 0
            for y in stride(from: 0, to: height, by: rowStep) {
                let row = yPtr.advanced(by: y * yBpr)
                var rMax: UInt8 = 0
                var cx = 0
                for x in stride(from: 0, to: width, by: colStep) {
                    let luma = row[x]
                    if luma > rMax { rMax = luma }
                    if luma > colMax[cx] { colMax[cx] = luma }
                    cx += 1
                }
                rowMax[ry] = rMax
                ry += 1
            }
        } else if fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange {
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            var ry = 0
            for y in stride(from: 0, to: height, by: rowStep) {
                let row = yBase.advanced(by: y * yBpr).assumingMemoryBound(to: UInt16.self)
                var rMax: UInt8 = 0
                var cx = 0
                for x in stride(from: 0, to: width, by: colStep) {
                    let luma = UInt8(row[x] >> 8)
                    if luma > rMax { rMax = luma }
                    if luma > colMax[cx] { colMax[cx] = luma }
                    cx += 1
                }
                rowMax[ry] = rMax
                ry += 1
            }
        } else if fmt == kCVPixelFormatType_32BGRA {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            var ry = 0
            for y in stride(from: 0, to: height, by: rowStep) {
                let row = ptr.advanced(by: y * bpr)
                var rMax: UInt8 = 0
                var cx = 0
                for x in stride(from: 0, to: width, by: colStep) {
                    let px = x * 4
                    let b = Int(row[px + 0])
                    let g = Int(row[px + 1])
                    let r = Int(row[px + 2])
                    let luma = UInt8(min(255, (54 * r + 183 * g + 18 * b) >> 8))
                    if luma > rMax { rMax = luma }
                    if luma > colMax[cx] { colMax[cx] = luma }
                    cx += 1
                }
                rowMax[ry] = rMax
                ry += 1
            }
        } else {
            return nil
        }

        guard let firstCol = colMax.firstIndex(where: { $0 > lumaThreshold }),
              let lastCol = colMax.lastIndex(where: { $0 > lumaThreshold }),
              let firstRow = rowMax.firstIndex(where: { $0 > lumaThreshold }),
              let lastRow = rowMax.lastIndex(where: { $0 > lumaThreshold }) else {
            return nil
        }

        let leftPx = firstCol * colStep
        let rightPx = min(width, (lastCol + 1) * colStep)
        let topPx = firstRow * rowStep
        let bottomPx = min(height, (lastRow + 1) * rowStep)

        let uLeft = Float(leftPx) / Float(width)
        let uRight = Float(rightPx) / Float(width)
        let vTop = Float(topPx) / Float(height)
        let vBottom = Float(bottomPx) / Float(height)

        // Guard against fade-to-black / loading screens where active area is too small
        guard (uRight - uLeft) >= 0.45, (vBottom - vTop) >= 0.60 else {
            return nil
        }

        let base = aspectOverride.uvCrop(overscanX: 0, overscanY: 0)
        let baseRight = base.origin.x + base.size.x
        let baseBottom = base.origin.y + base.size.y

        let leftInset = max(0, (uLeft - base.origin.x) / max(base.size.x, 0.01))
        let rightInset = max(0, (baseRight - uRight) / max(base.size.x, 0.01))
        let topInset = max(0, (vTop - base.origin.y) / max(base.size.y, 0.01))
        let bottomInset = max(0, (baseBottom - vBottom) / max(base.size.y, 0.01))

        let rawX = min(max(max(leftInset, rightInset), 0), 0.15)
        let rawY = min(max(max(topInset, bottomInset), 0), 0.15)

        let roundedX = (rawX * 1000).rounded() / 1000
        let roundedY = (rawY * 1000).rounded() / 1000
        return (roundedX, roundedY)
    }
}
