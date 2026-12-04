import AppKit
import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import Testing
import UniformTypeIdentifiers
@testable import Prism

extension PrismTests {
    @Test("All UI SF Symbol names resolve to valid system symbols on macOS")
    func uiSFSymbolsExist() {
        let symbols = [
            "cable.connector",
            "camera",
            "arrow.clockwise",
            "rectangle.grid.1x2",
            "bolt.badge.clock.fill",
            "bolt.slash",
            "display.2",
            "arrow.counterclockwise",
            "exclamationmark.triangle.fill",
            "speaker.slash.fill",
            "speaker.wave.2.fill",
            "chevron.up.chevron.down",
            "slider.horizontal.3",
            "wand.and.stars",
            "stop.circle.fill",
            "record.circle",
            "gauge.with.dots.needle.67percent",
            "gauge.with.dots.needle.0percent",
            "pin.fill",
            "pin",
            "bolt.horizontal.circle.fill",
            "bookmark",
            "checkmark.circle.fill",
            "folder",
            "xmark.circle.fill",
            "video.badge.plus",
            "speedometer",
            "film",
            "play.fill",
            "triangle.fill",
            "sun.max",
            "moon",
            "circle.lefthalf.filled",
            "bookmark.fill",
            "trash",
            "video.slash.fill",
            "pause.circle.fill",
            "ellipsis.circle",
            "pencil",
            "doc",
            "circle",
            "display",
            "iphone",
            "sparkles.tv",
            "magnifyingglass",
            "house",
            "checkmark",
            "gearshape",
            "folder.fill",
            "crop",
            "chevron.up",
            "chevron.down",
            "viewfinder"
        ]
        for name in symbols {
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "Missing SF Symbol: \(name)")
        }

        let usbDev = VideoDeviceOption(
            id: "usb-1",
            localizedName: "ShadowCast 2",
            manufacturer: "Genki",
            isExternal: true,
            usbLink: USBLinkInfo(speedTier: .superSpeed, label: "USB 3.1 • 10 Gbps", isBottleneckedFor1080p60: false),
            formats: []
        )
        let continuityDev = VideoDeviceOption(
            id: "iphone-1",
            localizedName: "User's iPhone Camera",
            manufacturer: "Apple Inc.",
            isExternal: false,
            connectionKind: .continuityCamera,
            usbLink: nil,
            formats: []
        )
        let virtualDev = VideoDeviceOption(
            id: "obs-1",
            localizedName: "OBS Virtual Camera",
            manufacturer: "OBS",
            isExternal: true,
            usbLink: nil,
            formats: []
        )
        let builtInDev = VideoDeviceOption(
            id: "facetime-1",
            localizedName: "FaceTime HD Camera",
            manufacturer: "Apple Inc.",
            isExternal: false,
            usbLink: nil,
            formats: []
        )
        #expect(usbDev.connectionSubtitle == "USB 3.1 • 10 Gbps")
        #expect(continuityDev.connectionSubtitle == "Continuity Camera")
        #expect(virtualDev.connectionSubtitle == "Virtual Camera")
        #expect(builtInDev.connectionSubtitle == "Built-in Camera")
    }

    @Test("Automatic black-bar overscan detection measures pillarbox/overscan edges and encodes clipboard PNG")
    func clipboardPNGAndAutomaticOverscanDetection() throws {
        // 1. 320x180 (16:9) YUVS frame with 4:3 pillarbox + ~2.2% overscan black bars:
        //    active X = [44..<275) (u = 0.1375..0.8594), active Y = [4..<176) (v = 0.0222..0.9778)
        let w = 320
        let h = 180
        var yuvsBuf: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_422YpCbCr8_yuvs, nil, &yuvsBuf) == kCVReturnSuccess)
        let yuvs = try #require(yuvsBuf)

        CVPixelBufferLockBaseAddress(yuvs, [])
        let base = try #require(CVPixelBufferGetBaseAddress(yuvs)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(yuvs)
        for y in 0..<h {
            let row = base.advanced(by: y * bpr)
            let activeY = (y >= 4 && y < 176)
            for x in 0..<(w / 2) {
                let px0 = x * 2
                let px1 = px0 + 1
                let y0: UInt8 = (activeY && px0 >= 44 && px0 < 275) ? 140 : 16
                let y1: UInt8 = (activeY && px1 >= 44 && px1 < 275) ? 140 : 16
                row[x * 4 + 0] = y0
                row[x * 4 + 1] = 128
                row[x * 4 + 2] = y1
                row[x * 4 + 3] = 128
            }
        }
        CVPixelBufferUnlockBaseAddress(yuvs, [])

        let detected = try #require(CaptureEngine.detectOverscanTrim(in: yuvs, aspectOverride: .anamorphic16x9))
        #expect(abs(detected.x - 0.021) < 0.005)
        #expect(abs(detected.y - 0.022) < 0.005)

        // 2. Pure black loading-screen frame must return nil (never over-crop)
        CVPixelBufferLockBaseAddress(yuvs, [])
        for y in 0..<h {
            let row = base.advanced(by: y * bpr)
            for x in 0..<(w / 2) {
                row[x * 4 + 0] = 16
                row[x * 4 + 1] = 128
                row[x * 4 + 2] = 16
                row[x * 4 + 3] = 128
            }
        }
        CVPixelBufferUnlockBaseAddress(yuvs, [])
        #expect(CaptureEngine.detectOverscanTrim(in: yuvs, aspectOverride: .anamorphic16x9) == nil)

        // 3. Clipboard PNG encoding produces valid PNG signature bytes
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let pixels = [UInt8](repeating: 255, count: 4 * 4 * 4)
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let img = try #require(CGImage(
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 16,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let png = try #require(CaptureEngine.encodePNGData(cgImage: img))
        #expect(Array(png.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
    }
}
