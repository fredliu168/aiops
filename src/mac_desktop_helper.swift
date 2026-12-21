// Native macOS screen capture and input injection helper for the Xingxun server.
//
// The server spawns one helper per remote-desktop connection. The helper talks
// to the server over stdin/stdout with length-prefixed frames; it never opens
// a listening socket. Screen capture uses ScreenCaptureKit and input uses
// CGEvent, so the target Mac does not need Screen Sharing, VNC or RDP enabled.
//
// stdout frame: [big-endian u32 payload length][payload]
// payload:      [1 + JSON control message] or [2 + u32 seq + u32 w + u32 h + JPEG]
// stdin:        one JSON control message per line, e.g.
//               {"t":"pointer","x":0.5,"y":0.5,"b":1}
//               {"t":"scroll","x":0.5,"y":0.5,"dx":0,"dy":10}
//               {"t":"key","k":0,"f":1048576,"d":true}

import ApplicationServices
import CoreGraphics
import CoreImage
import Foundation
import ScreenCaptureKit

signal(SIGPIPE, SIG_IGN)

let outputQueue = DispatchQueue(label: "xingxun.mac-desktop.output")
let captureQueue = DispatchQueue(label: "xingxun.mac-desktop.capture")

func appendU32BE(_ value: UInt32, to data: inout Data) {
    var bigEndian = value.bigEndian
    withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
}

func writeData(_ data: Data) {
    let handle = FileHandle.standardOutput
    do {
        try handle.write(contentsOf: data)
    } catch {
        exit(0)
    }
}

/// Queue a length-prefixed payload for the server. All output goes through one
/// serial queue so a frame and its length prefix are never interleaved.
func emit(_ payload: Data) {
    var prefix = Data()
    appendU32BE(UInt32(payload.count), to: &prefix)
    outputQueue.async {
        writeData(prefix)
        writeData(payload)
    }
}

func emitControl(_ object: [String: Any]) {
    guard let json = try? JSONSerialization.data(withJSONObject: object) else { return }
    var payload = Data([1])
    payload.append(json)
    emit(payload)
}

func emitError(_ code: String, _ message: String) {
    emitControl(["t": "error", "code": code, "message": message])
}

func logMessage(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func clampInt(_ value: Int, _ low: Int, _ high: Int) -> Int {
    return min(max(value, low), high)
}

struct Options {
    var maxWidth = 1440
    var maxHeight = 0
    var fps = 8
    var quality = 0.62
}

/// A zero limit means "no cap on this axis"; positive limits are clamped to
/// the ranges the server validates so bad arguments cannot create a huge
/// capture configuration.
func sizeLimit(_ value: String, low: Int, high: Int) -> Int? {
    guard let number = Int(value) else { return nil }
    return number == 0 ? 0 : clampInt(number, low, high)
}

func parseOptions() -> Options {
    var options = Options()
    let arguments = CommandLine.arguments
    var index = 1
    while index + 1 < arguments.count {
        let key = arguments[index]
        let value = arguments[index + 1]
        switch key {
        case "--max-width":
            if let number = sizeLimit(value, low: 320, high: 7680) { options.maxWidth = number }
        case "--max-height":
            if let number = sizeLimit(value, low: 240, high: 4320) { options.maxHeight = number }
        case "--fps":
            if let number = Int(value) { options.fps = clampInt(number, 1, 60) }
        case "--quality":
            if let number = Double(value) {
                options.quality = min(max(number, 0.2), 0.95)
            }
        default:
            index += 1
            continue
        }
        index += 2
    }
    return options
}

// MARK: - CGEvent input injection

final class InputHandler {
    private let source = CGEventSource(stateID: .hidSystemState)
    private let bounds: CGRect
    private var buttons = 0
    private var lastPoint = CGPoint.zero
    private var hasPoint = false
    private var flags: UInt64 = 0
    private var pressedKeys = Set<CGKeyCode>()

    init(bounds: CGRect) {
        self.bounds = bounds
    }

    private func displayPoint(_ x: Double, _ y: Double) -> CGPoint {
        let nx = min(max(x.isFinite ? x : 0, 0), 1)
        let ny = min(max(y.isFinite ? y : 0, 0), 1)
        return CGPoint(
            x: bounds.minX + nx * bounds.width,
            y: bounds.minY + ny * bounds.height
        )
    }

    private func post(_ event: CGEvent?) {
        guard let event else { return }
        event.post(tap: .cghidEventTap)
    }

    private func mouseEvent(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton) -> CGEvent? {
        let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        )
        event?.flags = CGEventFlags(rawValue: flags)
        return event
    }

    private struct ButtonSpec {
        let mask: Int
        let button: CGMouseButton
        let down: CGEventType
        let up: CGEventType
        let dragged: CGEventType
    }

    private let specs: [ButtonSpec] = [
        ButtonSpec(mask: 1, button: .left, down: .leftMouseDown, up: .leftMouseUp, dragged: .leftMouseDragged),
        ButtonSpec(mask: 2, button: .right, down: .rightMouseDown, up: .rightMouseUp, dragged: .rightMouseDragged),
        ButtonSpec(mask: 4, button: .center, down: .otherMouseDown, up: .otherMouseUp, dragged: .otherMouseDragged),
    ]

    func pointer(x: Double, y: Double, buttons newButtons: Int) {
        let point = displayPoint(x, y)
        let next = newButtons & 7
        if next == buttons && next == 0 && hasPoint && point == lastPoint {
            return
        }
        if next != buttons {
            let released = buttons & ~next
            let pressed = next & ~buttons
            // Release buttons before pressing new ones so a right click that
            // follows a left click cannot leave both held in the event stream.
            for spec in specs where (released & spec.mask) != 0 {
                post(mouseEvent(spec.up, point, spec.button))
            }
            for spec in specs where (pressed & spec.mask) != 0 {
                post(mouseEvent(spec.down, point, spec.button))
            }
        } else if next == 0 {
            post(mouseEvent(.mouseMoved, point, .left))
        } else {
            for spec in specs where (next & spec.mask) != 0 {
                post(mouseEvent(spec.dragged, point, spec.button))
                break
            }
        }
        buttons = next
        lastPoint = point
        hasPoint = true
    }

    func scroll(x: Double, y: Double, dx: Double, dy: Double) {
        let point = displayPoint(x, y)
        if buttons == 0 && (!hasPoint || point != lastPoint) {
            post(mouseEvent(.mouseMoved, point, .left))
            lastPoint = point
            hasPoint = true
        }
        let wheel1 = Int32(min(max(dy.isFinite ? dy.rounded() : 0, -2000), 2000))
        let wheel2 = Int32(min(max(dx.isFinite ? dx.rounded() : 0, -2000), 2000))
        guard wheel1 != 0 || wheel2 != 0 else { return }
        let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: wheel1,
            wheel2: wheel2,
            wheel3: 0
        )
        event?.location = point
        event?.flags = CGEventFlags(rawValue: flags)
        post(event)
    }

    func key(code: Int, down: Bool, newFlags: UInt64) {
        guard code >= 0, code <= Int(UInt16.max) else { return }
        let keyCode = CGKeyCode(code)
        guard let event = CGEvent(
            keyboardEventSource: source,
            virtualKey: keyCode,
            keyDown: down
        ) else { return }
        event.flags = CGEventFlags(rawValue: newFlags)
        post(event)
        flags = newFlags
        if down {
            pressedKeys.insert(keyCode)
        } else {
            pressedKeys.remove(keyCode)
        }
    }

    /// The client releases keys when its window loses focus. Sending key-ups
    /// on disconnect also prevents a modifier from staying stuck on the Mac.
    func releaseAll() {
        for code in pressedKeys {
            guard let event = CGEvent(
                keyboardEventSource: source,
                virtualKey: code,
                keyDown: false
            ) else { continue }
            event.flags = []
            post(event)
        }
        pressedKeys.removeAll()
        flags = 0
    }

    func handle(_ object: [String: Any]) {
        guard let type = object["t"] as? String else { return }
        switch type {
        case "pointer":
            guard let x = (object["x"] as? NSNumber)?.doubleValue,
                  let y = (object["y"] as? NSNumber)?.doubleValue,
                  let buttons = (object["b"] as? NSNumber)?.intValue
            else { return }
            pointer(x: x, y: y, buttons: buttons)
        case "scroll":
            guard let x = (object["x"] as? NSNumber)?.doubleValue,
                  let y = (object["y"] as? NSNumber)?.doubleValue,
                  let dx = (object["dx"] as? NSNumber)?.doubleValue,
                  let dy = (object["dy"] as? NSNumber)?.doubleValue
            else { return }
            scroll(x: x, y: y, dx: dx, dy: dy)
        case "key":
            guard let code = (object["k"] as? NSNumber)?.intValue,
                  let down = object["d"] as? Bool
            else { return }
            let flags = (object["f"] as? NSNumber)?.uint64Value ?? 0
            key(code: code, down: down, newFlags: flags)
        default:
            break
        }
    }
}

// MARK: - Screen capture

final class CaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let options: Options
    private let displayID: CGDirectDisplayID
    private let bounds: CGRect
    private let outputWidth: Int
    private let outputHeight: Int
    private let input: InputHandler
    private let ciContext: CIContext
    private let colorSpace: CGColorSpace
    private var stream: SCStream?
    private var sequence: UInt32 = 0
    private var lastJPEG = Data()

    init(options: Options, display: SCDisplay, bounds: CGRect, filter: SCContentFilter) {
        self.options = options
        self.displayID = display.displayID
        self.bounds = bounds
        let nativeWidth = max(1, Int((bounds.width * CGFloat(filter.pointPixelScale)).rounded()))
        let nativeHeight = max(1, Int((bounds.height * CGFloat(filter.pointPixelScale)).rounded()))
        var scale = 1.0
        if options.maxWidth > 0 {
            scale = min(scale, Double(options.maxWidth) / Double(nativeWidth))
        }
        if options.maxHeight > 0 {
            scale = min(scale, Double(options.maxHeight) / Double(nativeHeight))
        }
        // JPEG 4:2:0 encoders expect even dimensions on each axis.
        self.outputWidth = max(2, Int(Double(nativeWidth) * scale) & ~1)
        self.outputHeight = max(2, Int(Double(nativeHeight) * scale) & ~1)
        self.input = InputHandler(bounds: bounds)
        self.ciContext = CIContext(options: [.cacheIntermediates: false])
        self.colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        super.init()
    }

    var inputHandler: InputHandler { input }

    var hello: [String: Any] {
        return [
            "t": "hello",
            "platform": "macos",
            "width": outputWidth,
            "height": outputHeight,
            "pointWidth": bounds.width,
            "pointHeight": bounds.height,
            "displayID": Int(displayID),
            "fps": options.fps,
            "screenCapture": true,
            "accessibility": AXIsProcessTrusted(),
        ]
    }

    func start(filter: SCContentFilter, display: SCDisplay) async {
        let configuration = SCStreamConfiguration()
        configuration.width = outputWidth
        configuration.height = outputHeight
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.fps))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.queueDepth = 4
        configuration.showsCursor = true
        configuration.capturesAudio = false
        configuration.scalesToFit = true

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        } catch {
            emitError("capture", "无法注册屏幕采集输出：\(error.localizedDescription)")
            exit(2)
        }
        self.stream = stream
        emitControl(hello)
        do {
            try await stream.startCapture()
        } catch {
            emitError(
                "screen-capture",
                "无法采集屏幕：请在 Mac 的「系统设置 → 隐私与安全性 → 屏幕录制」中允许运行星巡服务的程序，然后重新连接。\(error.localizedDescription)"
            )
            exit(2)
        }
    }

    func shutdown() {
        input.releaseAll()
        if let stream {
            Task {
                try? await stream.stopCapture()
                exit(0)
            }
        } else {
            exit(0)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen else { return }
        guard sampleBuffer.isValid else { return }
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRawValue = attachments[SCStreamFrameInfo.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRawValue),
              status == .complete
        else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let optionKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let jpeg = ciContext.jpegRepresentation(
            of: image,
            colorSpace: colorSpace,
            options: [optionKey: options.quality]
        ) else { return }
        // ScreenCaptureKit can deliver identical frames while nothing moves.
        // Sending them again only wastes mobile bandwidth.
        if jpeg == lastJPEG { return }
        lastJPEG = jpeg

        sequence &+= 1
        var payload = Data([2])
        appendU32BE(sequence, to: &payload)
        appendU32BE(UInt32(CVPixelBufferGetWidth(pixelBuffer)), to: &payload)
        appendU32BE(UInt32(CVPixelBufferGetHeight(pixelBuffer)), to: &payload)
        payload.append(jpeg)
        emit(payload)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        emitError("capture-stopped", "屏幕采集已停止：\(error.localizedDescription)")
        exit(3)
    }
}

// MARK: - Entry point

let options = parseOptions()
let mainDisplay = CGMainDisplayID()
let mainBounds = CGDisplayBounds(mainDisplay)

let screenAllowed = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
if !screenAllowed {
    emitError(
        "screen-recording",
        "已向远端 Mac 请求屏幕录制权限。请在该 Mac 上确认授权。若未弹窗，请在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中允许星巡服务（xingxun-aiops）或启动它的终端，然后重新连接。"
    )
    outputQueue.sync {}
    exit(2)
}

let trusted = AXIsProcessTrusted()
if !trusted {
    logMessage("xingxun mac desktop: Accessibility permission is not granted; input injection may be ignored by macOS")
}

Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == mainDisplay }) ?? content.displays.first else {
            emitError("no-display", "Mac 上没有可供采集的显示器")
            exit(2)
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let session = CaptureSession(options: options, display: display, bounds: mainBounds, filter: filter)

        Thread.detachNewThread {
            // readLine returns nil on EOF. That also happens when the server
            // process disappears; releasing pressed keys first avoids stuck
            // modifiers on the Mac.
            while let line = readLine() {
                guard let bytes = line.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
                else { continue }
                session.inputHandler.handle(object)
            }
            session.shutdown()
        }

        await session.start(filter: filter, display: display)
    } catch {
        emitError(
            "screen-capture",
            "无法采集屏幕：请在 Mac 的「系统设置 → 隐私与安全性 → 屏幕录制」中允许运行星巡服务的程序，然后重新连接。\(error.localizedDescription)"
        )
        outputQueue.sync {}
        exit(2)
    }
}
dispatchMain()
