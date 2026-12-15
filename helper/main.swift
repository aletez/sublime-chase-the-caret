// Chase the Caret helper (macOS).
//
// A transparent window above the Sublime Text window that lets clicks through and draws
// the link between the previous and the new cursor position. JSON messages arrive on stdin,
// one per line. When stdin closes (Sublime has quit), the helper quits by itself.
//
// Message types:
//   {"type": "config", "kind": "line", "color": "#5ac8fa", "width": 3, "draw_ms": 140, ...}
//   {"type": "cursors", "pid": 123, "view": 7, "em": 8.4, "cursors": [[x, y], ...], "scroll": false}
//   {"type": "click", "x": 120.0, "y": 340.0}   // a mouse click, Sublime window coordinates (calibration)
//   {"type": "show"} / {"type": "hide"} / {"type": "debug"} / {"type": "quit"}
//
// Cursor points are in Sublime window coordinates (View.text_to_window), y down.

import AppKit
import AVFoundation
import QuartzCore

func log(_ message: String) {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
}

/// Animation parameters come from the selected style (the plugin picks it from "styles"/"user_styles"
/// by name and sends all its fields); the rest are general settings.
struct Config {
    var kind = "line"            // animation kind: "line" or "rainbow"
    var color = NSColor(srgbRed: 0.35, green: 0.78, blue: 0.98, alpha: 1)
    var width: CGFloat = 3       // line width in screen points (the plugin applies ui_scale)
    var sound = "none"           // "chimes", "saber", "cartoon" or "none"
    var landing = "rings"        // landing effect: "rings", "flash", "cloud" or "none"
    var opacity: Float = 0.4
    var draw: Double = 0.14      // flight from the old position to the new one (rainbow: always rainbowFlight)
    var vanish: Double = 0.13    // vanishing after the flight
    var fadeOut = false          // the line fades out; otherwise it thins to nothing ("ending")
    var highArc = false          // "arc": "high" or "low"
    var minDistanceEm: CGFloat = 2.5
    var titleOffset: CGFloat? = nil   // nil: automatic (title bar height, or 0 in full screen)
    var crosshair = false
    var onlyWhenFrontmost = true
}

func parseColor(_ text: String) -> NSColor? {
    var hex = text.trimmingCharacters(in: .whitespaces)
    if hex.hasPrefix("#") { hex.removeFirst() }
    guard hex.count == 6 || hex.count == 8, let v = UInt64(hex, radix: 16) else { return nil }
    let alpha = hex.count == 8
    let r = CGFloat((v >> (alpha ? 24 : 16)) & 0xff) / 255
    let g = CGFloat((v >> (alpha ? 16 : 8)) & 0xff) / 255
    let b = CGFloat((v >> (alpha ? 8 : 0)) & 0xff) / 255
    let a = alpha ? CGFloat(v & 0xff) / 255 : 1
    return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

struct WindowInfo {
    let bounds: CGRect   // Quartz coordinates: origin at the top left corner of the main screen
    let ownerPID: pid_t
    var fullScreen = false
}

/// Whether the window is in macOS full screen mode (then it has no title bar).
/// The frame is not enough: on a MacBook with a notch, a full screen window starts below
/// the notch (y = 33), exactly where an ordinary maximized window does. Measured on
/// macOS 26: in full screen the same process has an extra strip window (layer 0, about
/// 32 pt high) with the same width and top edge; an ordinary window has none.
func isFullScreen(_ w: WindowInfo, among list: [[String: Any]]) -> Bool {
    let mainHeight = NSScreen.screens.first?.frame.height ?? 0
    for s in NSScreen.screens {
        let q = CGRect(x: s.frame.minX, y: mainHeight - s.frame.maxY,
                       width: s.frame.width, height: s.frame.height)
        if q == w.bounds { return true }
    }
    for other in list {
        guard (other[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == w.ownerPID,
              (other[kCGWindowLayer as String] as? Int) == 0,
              let dict = other[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: dict as CFDictionary) else { continue }
        if r.height < 50, r.minX == w.bounds.minX, r.width == w.bounds.width, r.minY == w.bounds.minY {
            return true
        }
    }
    return false
}

/// The first (frontmost) ordinary Sublime window. By PID first, then by owner name.
/// It does not read window titles, so it should not need the Screen Recording permission.
func sublimeWindow(pid: pid_t) -> WindowInfo? {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    func info(_ w: [String: Any]) -> WindowInfo? {
        guard (w[kCGWindowLayer as String] as? Int) == 0,
              let dict = w[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
              let owner = w[kCGWindowOwnerPID as String] as? Int,
              rect.width > 50, rect.height > 50 else { return nil }
        return WindowInfo(bounds: rect, ownerPID: pid_t(owner))
    }
    func found(_ i: WindowInfo) -> WindowInfo {
        var i = i
        i.fullScreen = isFullScreen(i, among: list)
        return i
    }
    if pid > 0 {
        for w in list {
            if let i = info(w), i.ownerPID == pid { return found(i) }
        }
    }
    for w in list {
        if (w[kCGWindowOwnerName as String] as? String)?.hasPrefix("Sublime Text") == true, let i = info(w) {
            return found(i)
        }
    }
    return nil
}

func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y) }

/// Style sounds, synthesized in code (no files): "chimes" (rainbow), "saber" (arc), "cartoon" (line).
/// The audio engine starts only when a sound is first needed.
final class StyleSound {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var ready = false
    private var cache: [String: AVAudioPCMBuffer] = [:]   // key: kind, flight in ms, voices

    func prepare() {
        guard !ready else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.5
        do {
            try engine.start()
            ready = true
        } catch {
            log("sound: could not start the audio engine: \(error)")
        }
    }

    /// kind: "chimes", "saber" or "cartoon"; flight: time of the flight to the new position.
    /// voices > 1 (several cursors at once): the sound repeats up to 4 times, every 45 ms and
    /// a major third higher each time, more quietly, so that it does not add up to noise.
    func play(_ kind: String, flight: Double, voices: Int = 1) {
        prepare()
        guard ready else { return }
        let n = min(max(voices, 1), 4)
        let key = "\(kind)-\(Int(flight * 1000))-\(n)"
        let buffer = cache[key] ?? render(kind, flight: flight, voices: n)
        cache[key] = buffer
        // .interrupts: a new jump cuts off the previous sound instead of queueing after it
        player.scheduleBuffer(buffer, at: nil, options: [.interrupts], completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    private func render(_ kind: String, flight: Double, voices: Int) -> AVAudioPCMBuffer {
        let buffer: AVAudioPCMBuffer
        switch kind {
        case "saber": buffer = renderSaber(flight: flight)
        case "cartoon": buffer = renderCartoon(flight: flight)
        default: buffer = renderChimes(flight: flight)
        }
        return voices > 1 ? chorus(buffer, voices: voices) : buffer
    }

    /// Copies of the sound: each one 45 ms later and a major third (×1.26) higher.
    private func chorus(_ source: AVAudioPCMBuffer, voices: Int) -> AVAudioPCMBuffer {
        let rate = format.sampleRate
        let src = source.floatChannelData![0], length = Int(source.frameLength)
        let step = Int(0.045 * rate)
        let (buffer, out, frames) = makeBuffer(seconds: Double(length + step * (voices - 1)) / rate)
        let gain = Float(1 / sqrt(Double(voices)))
        for v in 0..<voices {
            let speed = pow(1.26, Double(v))   // higher = played faster
            let start = step * v
            var i = 0
            while true {
                let pos = Double(i) * speed
                let j = Int(pos)
                guard j + 1 < length, start + i < frames else { break }
                let frac = Float(pos - Double(j))
                out[start + i] += gain * (src[j] * (1 - frac) + src[j + 1] * frac)
                i += 1
            }
        }
        return buffer
    }

    private func makeBuffer(seconds: Double) -> (AVAudioPCMBuffer, UnsafeMutablePointer<Float>, Int) {
        let frames = AVAudioFrameCount(seconds * format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let out = buffer.floatChannelData![0]
        for i in 0..<Int(frames) { out[i] = 0 }
        return (buffer, out, Int(frames))
    }

    /// Energy sword swing: a short, deep "vwoom". A low, detuned tone around 65 Hz with a buzz
    /// that swells and falls around the landing (only a slight Doppler shift, so it does not
    /// sound like an engine), plus a dark whoosh of air. About 0.35 s long.
    private func renderSaber(flight: Double) -> AVAudioPCMBuffer {
        let rate = format.sampleRate
        let peak = min(flight, 0.2)                 // peak at landing, at most 0.2 s in
        let total = peak + 0.15
        let (buffer, out, frames) = makeBuffer(seconds: total)
        var phase1 = 0.0, phase2 = 0.0, noise = 0.0, seed: UInt32 = 12345
        for i in 0..<frames {
            let t = Double(i) / rate
            let x = (t - peak) / (t < peak ? peak * 0.6 : 0.07)
            let bump = exp(-x * x)                  // 0..1: rises quickly, falls quickly
            let f = 65 * (1 + 0.1 * bump)
            phase1 += 2 * .pi * f / rate
            phase2 += 2 * .pi * f * 1.015 / rate    // detuning: beating
            var v = 0.6 * sin(phase1) + 0.35 * sin(phase2) + 0.2 * sin(2 * phase1) + 0.08 * sin(3.01 * phase1)
            v = tanh(1.2 * v)                       // a slight buzz
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let white = Double(seed) / Double(UInt32.max) * 2 - 1
            noise += (0.015 + 0.06 * bump) * (white - noise)   // dark noise
            let fadeIn = min(t / 0.01, 1), fadeOut = min((total - t) / 0.02, 1)
            let env = bump * fadeIn * fadeOut
            out[i] = Float(env * (0.32 * v + 0.9 * noise))
        }
        return buffer
    }

    /// Cartoon: a slide whistle going up during the flight and a short springy "boing" on
    /// landing: a jaw harp with a wide, quickly fading vibrato (about 0.35 s), slightly
    /// overdriven, with a short "plum" thud at the start.
    private func renderCartoon(flight: Double) -> AVAudioPCMBuffer {
        let rate = format.sampleRate
        let boingLength = 0.35
        let (buffer, out, frames) = makeBuffer(seconds: flight + boingLength)
        var phase = 0.0
        let whistleEnd = Int(flight * rate)
        for i in 0..<min(whistleEnd, frames) {
            let t = Double(i) / rate
            let k = t / max(flight, 0.01)
            let f = 520 * pow(2.6, k) * (1 + 0.03 * sin(2 * .pi * 7 * t))
            phase += 2 * .pi * f / rate
            let env = min(t / 0.01, 1) * min((flight - t) / 0.01, 1)
            out[i] += Float(0.11 * env * (sin(phase) + 0.15 * sin(2 * phase)))
        }
        phase = 0
        var thud = 0.0
        for i in 0..<Int(boingLength * rate) where whistleEnd + i < frames {
            let t = Double(i) / rate
            // the vibrato slows (from 11 to about 7 Hz) and weakens, the pitch rises a little: "boyoyoying"
            let wobbleRate = 9 + 5 * exp(-t * 6)
            let depth = 0.45 * exp(-t * 5)
            let f = (190 + 40 * t) * (1 + depth * sin(2 * .pi * wobbleRate * t))
            phase += 2 * .pi * f / rate
            let raw = sin(phase) + 0.5 * sin(2 * phase) + 0.25 * sin(3 * phase)
            let twang = tanh(2.2 * raw)                       // jaw harp twang
            let env = exp(-t * 7) * min(t / 0.004, 1) * min((boingLength - t) / 0.03, 1)
            thud += 2 * .pi * (90 + 160 * exp(-t * 40)) / rate
            let plum = sin(thud) * exp(-t * 28)                // a short "plum" at the start
            out[whistleEnd + i] += Float(0.2 * env * twang + 0.3 * plum)
        }
        return buffer
    }

    /// Four bells (E6, G#6, B6, E7) spread over the flight and a "pop" when the cloud appears.
    /// A bell: the fundamental and an inharmonic partial (×2.76) with exponential decay;
    /// the pop: a short tone falling from about 900 to 250 Hz.
    private func renderChimes(flight: Double) -> AVAudioPCMBuffer {
        let rate = format.sampleRate
        let popTime = flight * Overlay.popAt
        let (buffer, out, frames) = makeBuffer(seconds: popTime + 0.45)

        let notes: [Double] = [1318.5, 1661.2, 1975.5, 2637.0]
        for (n, f) in notes.enumerated() {
            let start = Int(popTime * Double(n) / Double(notes.count) * rate)
            let length = Int(0.35 * rate)
            for i in 0..<length where start + i < frames {
                let t = Double(i) / rate
                let env = exp(-t * 11) * min(t / 0.002, 1)   // 2 ms attack, no click
                let v = 0.6 * sin(2 * .pi * f * t) + 0.25 * sin(2 * .pi * f * 2.76 * t) * exp(-t * 20)
                out[start + i] += Float(0.16 * env * v)
            }
        }

        let popStart = Int(popTime * rate)
        let popLength = Int(0.07 * rate)
        var phase = 0.0
        for i in 0..<popLength where popStart + i < frames {
            let t = Double(i) / rate
            let f = 250 + 650 * exp(-t * 60)
            phase += 2 * .pi * f / rate
            let env = exp(-t * 55) * min(t / 0.001, 1)
            out[popStart + i] += Float(0.35 * env * sin(phase))
        }
        return buffer
    }
}

/// The latest offset samples, separately for a window and for full screen; the result is the median.
struct Calibration {
    private var samples: [Bool: [CGFloat]] = [:]

    mutating func add(_ value: CGFloat, fullScreen: Bool) {
        var list = samples[fullScreen] ?? []
        list.append(value)
        if list.count > 7 { list.removeFirst() }
        samples[fullScreen] = list
    }

    func offset(fullScreen: Bool) -> CGFloat? {
        guard let list = samples[fullScreen], list.count >= 2 else { return nil }
        let sorted = list.sorted()
        return (sorted[sorted.count / 2] * 2).rounded() / 2   // median, to 0.5 pt
    }
}

final class Overlay {
    var calibration = Calibration()
    let sound = StyleSound()
    var lineHeight: CGFloat = 20   // text line height in points, from the plugin
    let panel: NSPanel
    let root = CALayer()
    let crossLayer = CAShapeLayer()
    var config = Config()
    var pid: pid_t = 0
    var window: WindowInfo?
    var visible = false
    var lastView: Int?
    var last: [CGPoint] = []   // latest cursor positions, Sublime window coordinates

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        content.layer = root          // a layer-hosting view: y goes up
        content.wantsLayer = true
        panel.contentView = content

        crossLayer.fillColor = nil
        crossLayer.lineWidth = 1
        crossLayer.lineDashPattern = [4, 4]
        root.addSublayer(crossLayer)

        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.refreshWindow()
        }
    }

    // MARK: window position

    func refreshWindow() {
        let found = sublimeWindow(pid: pid)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let frontOK = !config.onlyWhenFrontmost || found == nil || frontPID == found?.ownerPID
        guard visible, frontOK, let w = found else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        let changed = w.bounds != window?.bounds || w.fullScreen != window?.fullScreen
        window = w
        if changed {
            let mainHeight = NSScreen.screens.first?.frame.height ?? 0
            let frame = NSRect(x: w.bounds.minX, y: mainHeight - w.bounds.maxY,
                               width: w.bounds.width, height: w.bounds.height)
            panel.setFrame(frame, display: false)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.frame = CGRect(origin: .zero, size: frame.size)
            crossLayer.frame = root.bounds
            CATransaction.commit()
            drawCrosshair(last.first)
        }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// Sublime window coordinates (y down) -> layer coordinates (y up).
    func toLayer(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: root.bounds.height - (p.y + titleOffset))
    }

    /// The offset between Sublime window coordinates (text_to_window) and the top edge of the
    /// Quartz window frame, i.e. the title bar height. In order:
    /// 1. a manual title_offset from the settings,
    /// 2. calibration from mouse clicks (median of the latest samples),
    /// 3. the title bar height from AppKit (macOS 26: 32 pt), and 0 in full screen.
    /// Measured pixel by pixel (selection band) on macOS 26 / Sublime 4215: 32 pt in a window,
    /// 0 in full screen; real clicks gave 31.5 pt. The theme, themed_title_bar and the tab bar
    /// do not change this (they are already included in text_to_window).
    var titleOffset: CGFloat {
        if let manual = config.titleOffset { return manual }
        let full = window?.fullScreen ?? false
        if let measured = calibration.offset(fullScreen: full) { return measured }
        return full ? 0 : Overlay.systemTitleBarHeight
    }

    static let systemTitleBarHeight: CGFloat = {
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let content = NSRect(x: 0, y: 0, width: 400, height: 400)
        return NSWindow.frameRect(forContentRect: content, styleMask: style).height - content.height
    }()

    /// Calibration from clicks: the plugin gives the click point in Sublime window coordinates
    /// (args["event"] of the drag_select command), and the helper knows the mouse position on
    /// screen. The vertical difference is the offset we want. Needs no permissions.
    func calibrate(windowPoint e: CGPoint) {
        guard let w = sublimeWindow(pid: pid) else { return }
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let m = NSEvent.mouseLocation   // AppKit: y up
        let dx = m.x - w.bounds.minX - e.x
        let dy = (mainHeight - m.y) - w.bounds.minY - e.y
        // the mouse has moved meanwhile, or the point is from another coordinate space: drop the sample
        guard abs(dx) <= 2, dy >= -2, dy <= 80 else {
            log("calibration: rejected sample dx=\(dx) dy=\(dy)")
            return
        }
        let before = titleOffset
        calibration.add(dy, fullScreen: w.fullScreen)
        if titleOffset != before {
            log("calibration: offset \(titleOffset) pt (sample \(dy) pt, full screen: \(w.fullScreen))")
            drawCrosshair(last.first)
        }
    }

    // MARK: messages

    func handle(_ line: String) {
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String else {
            log("message not understood: \(line)")
            return
        }
        switch type {
        case "config":
            applyConfig(obj)
        case "cursors":
            if let p = obj["pid"] as? Int { pid = pid_t(p) }
            let points = (obj["cursors"] as? [[Double]] ?? []).compactMap {
                $0.count >= 2 ? CGPoint(x: $0[0], y: $0[1]) : nil
            }
            let em = CGFloat(obj["em"] as? Double ?? 8)
            if let lh = obj["line_h"] as? Double, lh > 0 { lineHeight = CGFloat(lh) }
            let scroll = obj["scroll"] as? Bool ?? false
            cursors(view: obj["view"] as? Int ?? 0, points: points, em: em, animate: !scroll)
        case "show":
            visible = true
            window = nil
            refreshWindow()
        case "hide":
            visible = false
            last = []
            lastView = nil
            panel.orderOut(nil)
        case "click":
            if let x = obj["x"] as? Double, let y = obj["y"] as? Double {
                calibrate(windowPoint: CGPoint(x: x, y: y))
            }
        case "debug":
            debug()
        case "quit":
            NSApp.terminate(nil)
        default:
            log("unknown message type: \(type)")
        }
    }

    func applyConfig(_ o: [String: Any]) {
        if let v = o["kind"] as? String { config.kind = v }
        if let v = o["color"] as? String, let c = parseColor(v) { config.color = c }
        if let v = o["width"] as? Double { config.width = CGFloat(min(max(v, 0.5), 40)) }
        if let v = o["landing"] as? String { config.landing = v }
        if let v = o["sound"] as? String { config.sound = v; if v != "none" { sound.prepare() } }
        if let v = o["opacity"] as? Double { config.opacity = Float(min(max(v, 0.05), 1)) }
        if let v = o["draw_ms"] as? Double { config.draw = max(v, 20) / 1000 }
        if let v = o["vanish_ms"] as? Double { config.vanish = max(v, 20) / 1000 }
        if let v = o["ending"] as? String { config.fadeOut = (v == "fade") }
        if let v = o["arc"] as? String { config.highArc = (v == "high") }
        if let v = o["min_distance_em"] as? Double { config.minDistanceEm = CGFloat(v) }
        if o.keys.contains("title_offset") { config.titleOffset = (o["title_offset"] as? Double).map { CGFloat($0) } }
        if let v = o["crosshair"] as? Bool { config.crosshair = v }
        if let v = o["only_when_frontmost"] as? Bool { config.onlyWhenFrontmost = v }
        drawCrosshair(last.first)
    }

    func debug() {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        log("pid from the plugin: \(pid), main screen height: \(mainHeight) pt")
        for (i, s) in NSScreen.screens.enumerated() {
            log("screen \(i): frame \(s.frame), scale \(s.backingScaleFactor)")
        }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
            let ownerPID = w[kCGWindowOwnerPID as String] as? Int ?? -1
            guard owner.hasPrefix("Sublime Text") || pid_t(ownerPID) == pid else { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            let bounds = (w[kCGWindowBounds as String] as? NSDictionary)
                .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            let name = w[kCGWindowName as String] as? String
            log("window: owner=\(owner) pid=\(ownerPID) layer=\(layer) bounds=\(String(describing: bounds)) title=\(name ?? "(none, no Screen Recording)")")
        }
        log("chosen window: \(String(describing: sublimeWindow(pid: pid)?.bounds)), full screen: \(sublimeWindow(pid: pid)?.fullScreen ?? false), offset: \(titleOffset), overlay: \(panel.frame), visible: \(panel.isVisible)")
    }

    // MARK: cursors and animations

    func cursors(view: Int, points: [CGPoint], em: CGFloat, animate: Bool) {
        refreshWindow()
        let previous = (view == lastView) ? last : []
        lastView = view
        last = points
        drawCrosshair(points.first)
        guard animate, panel.isVisible else { return }
        let threshold = config.minDistanceEm * max(em, 1)
        let many = points.count > 1
        var moved = 0
        for (from, to) in pair(previous: previous, next: points) {
            // without a previous position (new view, new cursor) we draw nothing
            guard let from = from, distance(from, to) >= threshold else { continue }
            let a = toLayer(from), b = toLayer(to)
            if config.kind == "rainbow" {
                rainbow(from: a, to: b)
            } else {
                line(from: a, to: b, many: many)
            }
            moved += 1
        }
        // one sound per jump; with several cursors it repeats going up (up to 4 voices)
        if config.sound != "none" && moved > 0 {
            let flight = config.kind == "rainbow" ? Overlay.rainbowFlight : config.draw
            sound.play(config.sound, flight: flight, voices: moved)
        }
    }

    /// Same number of cursors: pairs by index. Different: each new one with the nearest old one.
    func pair(previous: [CGPoint], next: [CGPoint]) -> [(CGPoint?, CGPoint)] {
        if previous.isEmpty { return next.map { (nil, $0) } }
        if previous.count == next.count { return zip(previous, next).map { ($0, $1) } }
        return next.map { p in (previous.min { distance($0, p) < distance($1, p) }, p) }
    }

    /// Direction and height of the arc (layer coordinates, y up): a fraction of the jump
    /// distance, bounded in line heights. A mostly horizontal jump: the arc goes up, above the
    /// line, high enough even for a short jump not to look like a strike-through. A mostly
    /// vertical jump: the arc bends to the right, so that it is visible.
    func bulge(from a: CGPoint, to b: CGPoint) -> CGVector {
        let dx = b.x - a.x, dy = b.y - a.y
        let d = max(hypot(dx, dy), 1)
        func height(_ fraction: CGFloat, min lo: CGFloat, max hi: CGFloat) -> CGFloat {
            min(max(lineHeight * lo, d * fraction), lineHeight * hi)
        }
        if abs(dx) >= abs(dy) {
            let h = config.highArc ? height(0.3, min: 1.2, max: 4.3) : height(0.2, min: 1.2, max: 2.5)
            return CGVector(dx: 0, dy: h)
        }
        let h = config.highArc ? height(0.25, min: 1.5, max: 3.8) : height(0.2, min: 1.5, max: 3)
        return CGVector(dx: h, dy: 0)
    }

    /// Points of the arc (a quadratic curve whose apex is moved by bulge), offset by `offset`
    /// along the normal at each point. This keeps the rainbow bands parallel and the rainbow
    /// the same width along its whole length, also at the steep ends.
    func arcPoints(from a: CGPoint, to b: CGPoint, bulge v: CGVector, offset: CGFloat = 0,
                   samples: Int = 48) -> [CGPoint] {
        let c = CGPoint(x: (a.x + b.x) / 2 + v.dx * 2, y: (a.y + b.y) / 2 + v.dy * 2)
        var pts: [CGPoint] = []
        for i in 0...samples {
            let t = CGFloat(i) / CGFloat(samples), u = 1 - t
            let p = CGPoint(x: u * u * a.x + 2 * u * t * c.x + t * t * b.x,
                            y: u * u * a.y + 2 * u * t * c.y + t * t * b.y)
            // derivative of the quadratic curve -> tangent -> normal
            let tx = 2 * u * (c.x - a.x) + 2 * t * (b.x - c.x)
            let ty = 2 * u * (c.y - a.y) + 2 * t * (b.y - c.y)
            let len = max(hypot(tx, ty), 0.0001)
            // the normal on the convex side of the arc (where bulge points)
            var nx = -ty / len, ny = tx / len
            if nx * v.dx + ny * v.dy < 0 { nx = -nx; ny = -ny }
            pts.append(CGPoint(x: p.x + nx * offset, y: p.y + ny * offset))
        }
        return pts
    }

    func pathThrough(_ pts: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: pts)
        return path
    }

    func addTemporary(_ layer: CALayer, lifetime: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.addSublayer(layer)
        CATransaction.commit()
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime + 0.05) { layer.removeFromSuperlayer() }
    }

    func strokeLayer(_ path: CGPath, color: CGColor, width: CGFloat) -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.frame = root.bounds
        layer.path = path
        layer.fillColor = nil
        layer.strokeColor = color
        layer.lineWidth = width
        layer.lineCap = .round
        layer.lineJoin = .round
        layer.opacity = 0          // state after the animation: the layer is removed right after anyway
        return layer
    }

    /// Line: quickly flies along an arc from the old position to the new one, then thins or
    /// fades while shortening from its tail, until it disappears at the cursor.
    /// Width and color come from the style ("width", "color").
    func line(from a: CGPoint, to b: CGPoint, many: Bool) {
        var width = config.width
        if many { width = max(width * 0.7, 1) }
        var pts = arcPoints(from: a, to: b, bulge: bulge(from: a, to: b))
        let mask = caretCut(&pts, width: width, start: false, end: true)
        let layer = strokeLayer(pathThrough(pts), color: config.color.cgColor, width: width)
        layer.lineCap = .butt
        layer.mask = mask
        let draw = config.draw, vanish = config.vanish, total = draw + vanish

        let grow = CABasicAnimation(keyPath: "strokeEnd")
        grow.fromValue = 0
        grow.toValue = 1
        grow.duration = draw
        grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
        grow.fillMode = .both
        var animations: [CAAnimation] = [grow]

        let tail = CABasicAnimation(keyPath: "strokeStart")   // shortening from the tail
        tail.fromValue = 0
        tail.toValue = 1
        tail.beginTime = draw
        tail.duration = vanish
        tail.fillMode = .backwards
        tail.timingFunction = CAMediaTimingFunction(name: .easeIn)
        animations.append(tail)
        if !config.fadeOut {         // thinning to nothing
            let thin = CABasicAnimation(keyPath: "lineWidth")
            thin.fromValue = width
            thin.toValue = 0
            thin.beginTime = draw
            thin.duration = vanish
            thin.fillMode = .backwards
            thin.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animations.append(thin)
        }
        let alpha = CAKeyframeAnimation(keyPath: "opacity")
        if config.fadeOut {          // fading: full opacity until shortly after the flight, then to zero
            alpha.values = [config.opacity, config.opacity, 0]
            alpha.keyTimes = [0, NSNumber(value: min(draw / total + 0.1, 0.95)), 1]
        } else {
            alpha.values = [config.opacity, config.opacity]
            alpha.keyTimes = [0, 1]
        }
        animations.append(alpha)

        let group = CAAnimationGroup()
        group.animations = animations
        alpha.duration = total
        group.duration = total
        layer.add(group, forKey: "line")
        addTemporary(layer, lifetime: total)
        land(at: b, draw: draw, vanish: vanish, width: width)
    }

    /// The line is cut the way the caret would cut it: along a vertical line through the
    /// caret, so no corner sticks out past the cursor whatever the arrival angle (a square cut
    /// across the line would leave one). The path is extended a little past the cut along its
    /// direction there, so that the band reaches the cut over its whole width, and a mask keeps
    /// only the side the line is on. The extension is capped at half a line height, so it stays
    /// within the caret's height. `start` cuts the beginning of the line the same way.
    func caretCut(_ pts: inout [CGPoint], width: CGFloat, start: Bool, end: Bool) -> CALayer? {
        guard pts.count >= 2 else { return nil }
        let bounds = root.bounds
        var lo = bounds.minX, hi = bounds.maxX

        /// Extends the line past `p` along (dx, dy) and limits the kept side to the one opposite
        /// to the extension. Returns the added point, or nil when the line is nearly vertical
        /// there (a vertical cut would run along the line; the butt cap is enough then).
        func cut(at p: CGPoint, outward dx: CGFloat, _ dy: CGFloat) -> CGPoint? {
            let len = hypot(dx, dy)
            guard len > 0.0001 else { return nil }
            let tx = dx / len, ty = dy / len
            guard abs(tx) > 0.05 else { return nil }
            let reach = min(width / 2 * abs(ty / tx), lineHeight / 2)
            if tx > 0 { hi = min(hi, p.x) } else { lo = max(lo, p.x) }
            return CGPoint(x: p.x + tx * reach, y: p.y + ty * reach)
        }

        if end, let b = pts.last, let q = cut(at: b, outward: b.x - pts[pts.count - 2].x,
                                              b.y - pts[pts.count - 2].y) {
            pts.append(q)
        }
        if start, let a = pts.first, let q = cut(at: a, outward: a.x - pts[1].x, a.y - pts[1].y) {
            pts.insert(q, at: 0)
        }
        guard lo > bounds.minX || hi < bounds.maxX else { return nil }
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = CGPath(rect: CGRect(x: lo, y: bounds.minY, width: max(hi - lo, 0),
                                        height: bounds.height), transform: nil)
        mask.fillColor = NSColor.black.cgColor
        return mask
    }

    /// Landing rings: when the head of the line reaches the cursor, two thin rings spread out
    /// in the line color (like ripples on water).
    func landingRings(at p: CGPoint, delay: Double, width: CGFloat) {
        let radius = lineHeight * 0.5
        for i in 0..<2 {
            let ring = CAShapeLayer()
            ring.frame = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
            ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
            ring.fillColor = nil
            ring.strokeColor = config.color.cgColor
            ring.lineWidth = max(min(width * 0.6, 3), 1.2)
            ring.opacity = 0
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.2
            scale.toValue = 1.6
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = config.opacity
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = 0.45
            group.beginTime = CACurrentMediaTime() + delay + Double(i) * 0.12
            group.fillMode = .backwards
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(group, forKey: "landing")
            addTemporary(ring, lifetime: delay + Double(i) * 0.12 + 0.45)
        }
    }

    /// A small rainbow: six parallel bands (constant width along the whole length) fly along an
    /// arc from the old position to the new one. The rainbow does not curl up or thin out:
    /// it fades all at once. The landing effect (by default a pixel-art cloud) follows.
    /// Color and width from the style are ignored (the width depends only on the line height).
    func rainbow(from a: CGPoint, to b: CGPoint) {
        let colors: [(CGFloat, CGFloat, CGFloat)] = [
            (1.00, 0.23, 0.19), (1.00, 0.58, 0.00), (1.00, 0.84, 0.04),
            (0.20, 0.78, 0.35), (0.04, 0.52, 1.00), (0.69, 0.32, 0.87),
        ]
        let band = max((lineHeight * 0.1).rounded(), 1.5)
        let v = bulge(from: a, to: b)
        // the rainbow flight has a fixed duration, because the bells and the pop are synced to it;
        // vanish_ms sets only the fading
        let draw = Overlay.rainbowFlight, fade = config.vanish
        for (i, c) in colors.enumerated() {
            // red on the outside of the arc, violet inside, as in a real rainbow
            let offset = (CGFloat(colors.count - 1) / 2 - CGFloat(i)) * band
            let layer = strokeLayer(pathThrough(arcPoints(from: a, to: b, bulge: v, offset: offset)),
                                    color: NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1).cgColor,
                                    width: band + 0.5)   // +0.5 pt: no gaps between bands
            layer.lineCap = .butt
            let grow = CABasicAnimation(keyPath: "strokeEnd")
            grow.fromValue = 0
            grow.toValue = 1
            grow.duration = draw
            grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
            grow.fillMode = .both
            let group = CAAnimationGroup()
            group.animations = [grow, holdThenFade(draw: draw, fade: fade)]
            group.duration = draw + fade
            layer.add(group, forKey: "rainbow")
            addTemporary(layer, lifetime: draw + fade)
        }
        land(at: b, draw: draw, vanish: fade, width: band * 2)
    }

    /// The landing effect of the selected style (the "landing" setting).
    func land(at b: CGPoint, draw: Double, vanish: Double, width: CGFloat) {
        switch config.landing {
        case "rings": landingRings(at: b, delay: draw * 0.9, width: width)
        case "flash": flash(at: b, delay: draw * 0.95)
        case "cloud": cloud(at: b, draw: draw, fade: vanish)
        default: break
        }
    }

    /// Flash: a bright core and a glow in the line color that flare up on landing and fade.
    func flash(at p: CGPoint, delay: Double) {
        let radius = lineHeight * 0.45
        let life = 0.3
        for (scaleTo, color, alpha) in [(1.6, config.color.cgColor, Float(config.opacity)),
                                        (0.8, NSColor.white.cgColor, max(Float(config.opacity), 0.7))] {
            let dot = CAShapeLayer()
            dot.frame = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
            dot.path = CGPath(ellipseIn: dot.bounds, transform: nil)
            dot.fillColor = color
            dot.shadowColor = color
            dot.shadowRadius = radius * 0.8
            dot.shadowOpacity = 1
            dot.shadowOffset = .zero
            dot.opacity = 0
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.15
            scale.toValue = scaleTo
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [alpha, alpha, 0]
            fade.keyTimes = [0, 0.25, 1]
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = life
            group.beginTime = CACurrentMediaTime() + delay
            group.fillMode = .backwards
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            dot.add(group, forKey: "flash")
            addTemporary(dot, lifetime: delay + life)
        }
    }

    /// Opacity: full (per the settings) while drawing and a moment after, then to zero.
    func holdThenFade(draw: Double, fade: Double) -> CAKeyframeAnimation {
        let alpha = CAKeyframeAnimation(keyPath: "opacity")
        alpha.values = [config.opacity, config.opacity, 0]
        alpha.keyTimes = [0, NSNumber(value: (draw + fade * 0.3) / (draw + fade)), 1]
        return alpha
    }

    /// A cute pixel-art cloud (14 × 9 pixels): outline, white, shadow, eyes and blushes.
    static let cloudPixels = [
        ".....XXX......",
        "....XWWWX.XX..",
        "..XXWWWWWXWWX.",
        ".XWWWWWWWWWWWX",
        "XWWWWEWWEWWWWX",
        "XWWWPWWWWPWWSX",
        "XSWWWWWWWWWSSX",
        ".XSSSSSSSSSSX.",
        "..XXXXXXXXXX..",
    ]

    static let cloudImage: CGImage? = {
        let rows = Overlay.cloudPixels
        let w = rows[0].count, h = rows.count
        let palette: [Character: (UInt8, UInt8, UInt8)] = [
            "X": (0x8f, 0xa6, 0xc4),   // outline
            "W": (0xff, 0xff, 0xff),   // cloud
            "S": (0xd6, 0xe3, 0xf3),   // shadow
            "E": (0x3b, 0x3b, 0x52),   // eyes
            "P": (0xff, 0x9e, 0xc4),   // blushes
        ]
        var data = [UInt8](repeating: 0, count: w * h * 4)
        for (y, row) in rows.enumerated() {
            for (x, ch) in row.enumerated() {
                guard let c = palette[ch] else { continue }
                let i = (y * w + x) * 4
                data[i] = c.0; data[i + 1] = c.1; data[i + 2] = c.2; data[i + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(data) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()

    /// The cloud appears when the rainbow reaches the new position (the moment of the "pop")
    /// and fades together with the rainbow.
    func cloud(at p: CGPoint, draw: Double, fade: Double) {
        guard let image = Overlay.cloudImage else { return }
        let px = max((lineHeight / 8).rounded(), 2)   // one cloud pixel in points
        let size = CGSize(width: CGFloat(image.width) * px, height: CGFloat(image.height) * px)
        let layer = CALayer()
        layer.frame = CGRect(x: (p.x - size.width / 2).rounded(), y: (p.y - size.height / 2).rounded(),
                             width: size.width, height: size.height)
        layer.contents = image
        layer.magnificationFilter = .nearest   // sharp pixels
        layer.opacity = 0
        let start = draw * Overlay.popAt, life = draw + fade - start
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [0.4, 1.15, 1]
        pop.keyTimes = [0, 0.6, 1]
        pop.duration = 0.18
        let alpha = CAKeyframeAnimation(keyPath: "opacity")
        // the cloud is nearly opaque, because semi-transparent white on text looks dirty
        let top = max(config.opacity, 0.9)
        alpha.values = [top, top, 0]
        alpha.keyTimes = [0, 0.55, 1]
        let group = CAAnimationGroup()
        group.animations = [pop, alpha]
        group.duration = life
        group.beginTime = CACurrentMediaTime() + start
        group.fillMode = .backwards
        layer.add(group, forKey: "cloud")
        addTemporary(layer, lifetime: start + life)
    }

    /// Rainbow flight time in seconds (fixed, synced with the sound).
    static let rainbowFlight = 0.21

    /// Fraction of the flight time at which the cloud pops (the pop sound plays at the same moment).
    static let popAt = 0.8

    /// Calibration crosshair (the "crosshair" setting): shows where the overlay sees the cursor.
    func drawCrosshair(_ point: CGPoint?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard config.crosshair, let point = point else {
            crossLayer.path = nil
            return
        }
        let p = toLayer(point)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: p.y))
        path.addLine(to: CGPoint(x: root.bounds.width, y: p.y))
        path.move(to: CGPoint(x: p.x, y: 0))
        path.addLine(to: CGPoint(x: p.x, y: root.bounds.height))
        crossLayer.strokeColor = config.color.cgColor
        crossLayer.path = path
    }
}

// MARK: start

let app = NSApplication.shared
app.setActivationPolicy(.accessory)   // no Dock icon, does not take focus
let overlay = Overlay()

var buffer = Data()
FileHandle.standardInput.readabilityHandler = { handle in
    let chunk = handle.availableData
    if chunk.isEmpty {
        handle.readabilityHandler = nil
        DispatchQueue.main.async { NSApp.terminate(nil) }
        return
    }
    buffer.append(chunk)
    while let newline = buffer.firstIndex(of: 0x0A) {
        let lineData = buffer.subdata(in: buffer.startIndex..<newline)
        buffer.removeSubrange(buffer.startIndex...newline)
        if let line = String(data: lineData, encoding: .utf8), !line.isEmpty {
            DispatchQueue.main.async { overlay.handle(line) }
        }
    }
}

app.run()
