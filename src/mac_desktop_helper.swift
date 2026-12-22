// Native macOS screen capture and input injection helper for the Xingxun server.
//
// The server spawns one helper per remote-desktop connection. The helper talks
// to the server over stdin/stdout with length-prefixed frames; it never opens
// a listening socket. Screen capture uses ScreenCaptureKit and input uses
// CGEvent, so the target Mac does not need Screen Sharing, VNC or RDP enabled.
//
// stdout frame: [big-endian u32 payload length][payload]
// payload:      [1 + JSON control message], [2 + u32 seq + u32 w + u32 h + JPEG]
//               or [4 + same header + Annex-B H.264 access unit]
// stdin:        one JSON control message per line, e.g.
//               {"t":"pointer","x":0.5,"y":0.5,"b":1}
//               {"t":"scroll","x":0.5,"y":0.5,"dx":0,"dy":10}
//               {"t":"key","k":0,"f":1048576,"d":true}
//               {"t":"keyframe"}  (ask the H.264 encoder for an IDR frame)

import AppKit
import ApplicationServices
import CoreGraphics
import CoreImage
import Foundation
import ScreenCaptureKit
import VideoToolbox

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

enum VideoCodec: String {
    case jpeg
    case h264
}

struct Options {
    var maxWidth = 1440
    var maxHeight = 0
    var fps = 8
    var quality = 0.62
    var localCursor = false
    var codec = VideoCodec.jpeg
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
            if let number = Int(value) { options.fps = clampInt(number, 1, 144) }
        case "--quality":
            if let number = Double(value) {
                options.quality = min(max(number, 0.2), 0.95)
            }
        case "--local-cursor":
            options.localCursor = value == "1"
        case "--codec":
            if let codec = VideoCodec(rawValue: value) { options.codec = codec }
        default:
            index += 1
            continue
        }
        index += 2
    }
    return options
}

// MARK: - CGEvent input injection

// The server never accepts a source path from the peer. Only file URLs from a
// fresh Copy are readable, in order. Uploads stay private until all bytes arrive.
final class DesktopFileClipboard {
    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
    private let board: NSPasteboard
    private let shortcut: (Int) -> Void
    private var sources: [FileHandle] = []
    private var sizes: [Int] = []
    private var destination: pid_t?
    private var staging: URL?
    private var outputs: [URL] = []
    private var writer: FileHandle?
    private var remaining = 0
    private var total = 0
    private let limit = 1024 * 1024 * 1024
    private let chunk = 384 * 1024
    private let fm = FileManager.default

    init(board: NSPasteboard = .general, shortcut: @escaping (Int) -> Void) {
        self.board = board
        self.shortcut = shortcut
    }

    func reset() {
        for source in sources { try? source.close() }
        sources.removeAll()
        sizes.removeAll()
        try? writer?.close()
        writer = nil
        if let staging { try? fm.removeItem(at: staging) }
        staging = nil
        outputs.removeAll()
        total = 0
        remaining = 0
    }

    deinit { reset() }

    func execute(_ request: [String: Any]) throws -> [String: Any] {
        switch request["op"] as? String {
        case "copy":
            reset()
            let before = board.changeCount
            shortcut(8)
            for _ in 0..<50 {
                if board.changeCount != before { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard board.changeCount != before,
                  let urls = board.readObjects(forClasses: [NSURL.self],
                    options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty
            else { return ["files": []] }
            guard urls.count <= 128 else { throw Failure("一次最多复制 128 个文件") }
            var files = [[String: Any]]()
            for url in urls {
                guard url.isFileURL else { throw Failure("仅支持本地文件") }
                let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw Failure("无法读取文件或链接") }
                let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                sources.append(source)
                var info = stat()
                guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                    throw Failure("仅支持普通文件，不支持文件夹和链接")
                }
                guard info.st_size >= 0, info.st_size <= limit - total else { throw Failure("单次复制上限为 1 GiB") }
                let size = Int(info.st_size)
                total += size
                sizes.append(size)
                files.append(["name": url.lastPathComponent, "size": size])
            }
            return ["files": files]
        case "read":
            guard let i = request["index"] as? Int, sources.indices.contains(i), sizes[i] > 0,
                  let bytes = try sources[i].read(upToCount: min(chunk, sizes[i])), !bytes.isEmpty
            else { throw Failure("源文件已变化，请重新复制") }
            sizes[i] -= bytes.count
            return ["data": bytes.base64EncodedString()]
        case "begin":
            reset()
            destination = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let dir = fm.temporaryDirectory.appendingPathComponent("xingxun-clipboard-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            staging = dir
        case "file":
            guard let staging, outputs.count < 128, remaining == 0,
                  let name = request["name"] as? String, !name.isEmpty, name != ".", name != "..",
                  !name.contains("/"), !name.contains("\\"), !name.contains("\0"),
                  let size = request["size"] as? Int, size >= 0, size <= limit - total
            else { throw Failure("文件名或大小无效") }
            try writer?.close()
            let url = staging.appendingPathComponent(name, isDirectory: false)
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure("文件名重复或无法创建文件") }
            writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            outputs.append(url)
            remaining = size
            total += size
        case "chunk":
            guard let writer, let encoded = request["data"] as? String,
                  let data = Data(base64Encoded: encoded), !data.isEmpty,
                  data.count <= min(chunk, remaining) else { throw Failure("文件分块无效") }
            try writer.write(contentsOf: data)
            remaining -= data.count
        case "commit":
            guard remaining == 0, !outputs.isEmpty, request["count"] as? Int == outputs.count
            else { throw Failure("文件传输不完整") }
            try writer?.close()
            writer = nil
            guard destination == NSWorkspace.shared.frontmostApplication?.processIdentifier
            else { throw Failure("远端前台应用已切换，请重新粘贴") }
            board.clearContents()
            guard board.writeObjects(outputs.map { $0 as NSURL }) else { throw Failure("写入远端剪贴板失败") }
            staging = nil // Finder may still be reading after the session closes.
            reset()
            shortcut(9)
        case "paste":
            shortcut(9)
        case "reset":
            reset()
        default: throw Failure("无效的剪贴板操作")
        }
        return [:]
    }

    func handle(_ request: [String: Any]) {
        guard let id = request["id"] as? Int else { return }
        var result: [String: Any]
        do { result = try execute(request) }
        catch {
            reset()
            result = ["error": error.localizedDescription]
        }
        result["t"] = "fileClipboard"
        result["id"] = id
        emitControl(result)
    }
}

final class InputHandler {
    private let source = CGEventSource(stateID: .hidSystemState)
    private let bounds: CGRect
    private let doubleClickInterval: TimeInterval
    private let postEvent: (CGEvent) -> Void
    private struct Click {
        let mask: Int
        let point: CGPoint
        let time: TimeInterval
        let count: Int64
    }
    private var lastClick: Click?
    private var heldCounts: [Int: Int64] = [:]
    private var buttons = 0
    private var lastPoint = CGPoint.zero
    private var hasPoint = false
    private var flags: UInt64 = 0
    private var pressedKeys = Set<CGKeyCode>()
    private lazy var files = DesktopFileClipboard { [weak self] code in
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: self?.source, virtualKey: CGKeyCode(code), keyDown: down)
            event?.flags = .maskCommand
            self?.post(event)
        }
    }
    var onKeyFrame: (() -> Void)?

    init(
        bounds: CGRect,
        doubleClickInterval: TimeInterval = NSEvent.doubleClickInterval,
        postEvent: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    ) {
        self.bounds = bounds
        self.doubleClickInterval = doubleClickInterval
        self.postEvent = postEvent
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
        postEvent(event)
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

    func pointer(
        x: Double, y: Double, buttons newButtons: Int,
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let point = displayPoint(x, y)
        let next = newButtons & 7
        // Track the gesture in remote display points, not capture pixels.
        // A drag out and back must not join the next click.
        if let click = lastClick,
           now - click.time > doubleClickInterval ||
            hypot(point.x - click.point.x, point.y - click.point.y) > 4 {
            lastClick = nil
        }
        if next == buttons && next == 0 && hasPoint && point == lastPoint {
            return
        }
        if next != buttons {
            let released = buttons & ~next
            let pressed = next & ~buttons
            // Release buttons before pressing new ones so a right click that
            // follows a left click cannot leave both held in the event stream.
            for spec in specs where (released & spec.mask) != 0 {
                let event = mouseEvent(spec.up, point, spec.button)
                let count = heldCounts.removeValue(forKey: spec.mask) ?? 1
                event?.setIntegerValueField(.mouseEventClickState, value: count)
                post(event)
            }
            for spec in specs where (pressed & spec.mask) != 0 {
                // Synthetic CGEvents don't infer clickCount from timing.
                // AppKit needs matching values on down and up (1,1,2,2).
                var count: Int64 = 1
                if let click = lastClick, click.mask == spec.mask, buttons == 0 {
                    count = click.count + 1
                }
                lastClick = next == spec.mask && buttons == 0
                    ? Click(mask: spec.mask, point: point, time: now, count: count)
                    : nil
                heldCounts[spec.mask] = count
                let event = mouseEvent(spec.down, point, spec.button)
                event?.setIntegerValueField(.mouseEventClickState, value: count)
                post(event)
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
        lastClick = nil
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
        lastClick = nil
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
        case "fileClipboard" where AXIsProcessTrusted(): files.handle(object)
        case "keyframe":
            onKeyFrame?()
        default:
            break
        }
    }
}

// MARK: - H.264 encoding

/// VideoToolbox H.264 encoder for the screen stream. It converts the
/// encoder's length-prefixed NAL units to Annex-B and puts SPS/PPS in front of
/// every IDR frame, which is what the Flutter decoder expects.
final class H264Encoder {
    private let width: Int
    private let height: Int
    private let fps: Int
    private let onEncoded: (Data) -> Void
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var nextPTS: Int64 = 0
    private var forceKeyFrame = true
    private var pending = 0
    private var needsRebuild = false
    private let maxPending = 4

    init?(
        width: Int,
        height: Int,
        fps: Int,
        onEncoded: @escaping (Data) -> Void
    ) {
        self.width = width
        self.height = height
        self.fps = fps
        self.onEncoded = onEncoded
        guard let created = Self.makeSession(width: width, height: height, fps: fps) else {
            return nil
        }
        session = created
        VTCompressionSessionPrepareToEncodeFrames(created)
    }

    /// Bitrate target for screen content, roughly 0.1 bits per pixel per
    /// frame. Keeps normal text crisp while ordinary desktop changes stay
    /// far smaller than the old full-frame JPEG stream.
    private static func bitrate(width: Int, height: Int, fps: Int) -> Int {
        let bits = Double(width) * Double(height) * Double(fps) * 0.1
        return Int(min(8_000_000, max(400_000, bits)).rounded())
    }

    private static func makeSession(
        width: Int,
        height: Int,
        fps: Int
    ) -> VTCompressionSession? {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else { return nil }
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel),
            (kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps)),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 3)),
            (
                kVTCompressionPropertyKey_AverageBitRate,
                NSNumber(value: bitrate(width: width, height: height, fps: fps))
            ),
            (kVTCompressionPropertyKey_Quality, NSNumber(value: 0.65)),
        ]
        for (key, value) in properties {
            // Some encoders (especially software fallbacks) do not support
            // every tuning property. The session still works when one is
            // rejected, so keep going and only require session creation.
            VTSessionSetProperty(session, key: key, value: value)
        }
        return session
    }

    /// Ask for the next frame to be an IDR key frame (used after setup and
    /// whenever the decoder lost its reference chain).
    func requestKeyFrame() {
        lock.lock()
        forceKeyFrame = true
        lock.unlock()
    }

    /// Submit one captured frame. Called on the serial capture queue.
    func encode(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        if session == nil || (needsRebuild && pending == 0) {
            if let old = session {
                VTCompressionSessionInvalidate(old)
            }
            session = Self.makeSession(width: width, height: height, fps: fps)
            if let session { VTCompressionSessionPrepareToEncodeFrames(session) }
            needsRebuild = false
            forceKeyFrame = true
        }
        guard let session, !needsRebuild, pending < maxPending else {
            lock.unlock()
            return
        }
        let force = forceKeyFrame
        forceKeyFrame = false
        let timestamp = CMTime(value: Int64(nextPTS), timescale: CMTimeScale(fps))
        nextPTS += 1
        pending += 1
        lock.unlock()

        let frameProperties: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: timestamp,
            duration: .invalid,
            frameProperties: frameProperties,
            infoFlagsOut: nil,
            outputHandler: { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            if status == noErr, let sampleBuffer {
                if let annexB = Self.annexBAccessUnit(sampleBuffer) {
                    self.onEncoded(annexB)
                }
            } else if status != noErr {
                self.lock.lock()
                self.needsRebuild = true
                self.lock.unlock()
            }
            self.finished()
            }
        )
        if status != noErr {
            // A synchronous failure does not call the output handler.
            lock.lock()
            pending -= 1
            needsRebuild = true
            lock.unlock()
        }
    }

    private func finished() {
        lock.lock()
        pending -= 1
        lock.unlock()
    }

    private static func parameterSet(
        _ format: CMFormatDescription,
        index: Int,
        headerLength: UnsafeMutablePointer<Int32>? = nil
    ) -> Data? {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format,
            parameterSetIndex: index,
            parameterSetPointerOut: &pointer,
            parameterSetSizeOut: &size,
            parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: headerLength
        )
        guard status == noErr, let pointer, size > 0 else { return nil }
        return Data(bytes: pointer, count: size)
    }

    /// Convert one AVCC sample to Annex-B, including SPS/PPS for IDR frames.
    private static func annexBAccessUnit(_ sampleBuffer: CMSampleBuffer) -> Data? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let block = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { return nil }
        var headerLength: Int32 = 4
        guard let sps = parameterSet(format, index: 0, headerLength: &headerLength) else {
            return nil
        }
        let pps = parameterSet(format, index: 1)

        var totalLength = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &pointer
        ) == kCMBlockBufferNoErr, let pointer else { return nil }
        let bytes = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
        let lengthSize = Int(headerLength)
        guard lengthSize > 0, lengthSize <= 4 else { return nil }

        var units: [Data] = []
        var hasIDR = false
        var offset = 0
        while offset + lengthSize <= totalLength {
            var length = 0
            for index in 0..<lengthSize {
                length = (length << 8) | Int(bytes[offset + index])
            }
            offset += lengthSize
            guard length > 0, offset + length <= totalLength else { return nil }
            let type = bytes[offset] & 0x1f
            if type == 5 { hasIDR = true }
            if type != 7 && type != 8 {
                units.append(Data(bytes: bytes + offset, count: length))
            }
            offset += length
        }
        guard !units.isEmpty else { return nil }

        var output = Data()
        let startCode = Data([0, 0, 0, 1])
        if hasIDR {
            output.append(startCode)
            output.append(sps)
            if let pps {
                output.append(startCode)
                output.append(pps)
            }
        }
        for unit in units {
            output.append(startCode)
            output.append(unit)
        }
        return output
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
    private let sequenceLock = NSLock()
    private var lastJPEG = Data()
    private var encoder: H264Encoder?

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
        if options.codec == .h264 {
            encoder = H264Encoder(
                width: outputWidth,
                height: outputHeight,
                fps: options.fps
            ) { [weak self] accessUnit in
                self?.emitH264(accessUnit)
            }
            if encoder == nil {
                logMessage("xingxun mac desktop: H.264 encoder unavailable; using JPEG")
            }
        }
        input.onKeyFrame = { [weak self] in self?.encoder?.requestKeyFrame() }
    }

    var inputHandler: InputHandler { input }

    private lazy var localCursor = options.localCursor && AXIsProcessTrusted()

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
            "codec": encoder == nil ? "jpeg" : "h264",
            "screenCapture": true,
            "localCursor": localCursor,
            "fileClipboard": true,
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
        configuration.showsCursor = !localCursor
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

        if let encoder {
            encoder.encode(pixelBuffer)
            return
        }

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

        let sequence = nextSequence()
        var payload = Data([2])
        appendU32BE(sequence, to: &payload)
        appendU32BE(UInt32(CVPixelBufferGetWidth(pixelBuffer)), to: &payload)
        appendU32BE(UInt32(CVPixelBufferGetHeight(pixelBuffer)), to: &payload)
        payload.append(jpeg)
        emit(payload)
    }

    private func nextSequence() -> UInt32 {
        sequenceLock.lock()
        defer { sequenceLock.unlock() }
        sequence &+= 1
        return sequence
    }

    private func emitH264(_ accessUnit: Data) {
        var payload = Data([4])
        appendU32BE(nextSequence(), to: &payload)
        appendU32BE(UInt32(outputWidth), to: &payload)
        appendU32BE(UInt32(outputHeight), to: &payload)
        payload.append(accessUnit)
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
