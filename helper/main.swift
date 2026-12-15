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
    var kind = "line"            // animation kind: "line", "streaks" or "rainbow"
    var color = NSColor(srgbRed: 0.35, green: 0.78, blue: 0.98, alpha: 1)
    var width: CGFloat = 3       // line width in screen points (the plugin applies ui_scale)
    var flightSound = "none"     // "whistle", "bells", "saber" or "none"
    var targetSound = "none"    // "boing", "pop" or "none"
    var target = "none"         // "cloud", "rabbit", "dust", "sparkles" or "none"
    var opacity: Float = 0.4
    var useCaretColor = false    // "color": "caret": the caret color of the current color scheme
    var targetVanish: Double = 0.7   // the target's own (slow) fading after the landing
    var draw: Double = 0.14      // flight from the old position to the new one ("draw_ms")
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

/// Style sounds, synthesized in code (no files). A jump has a flight sound and a landing sound,
/// chosen separately: flight "whistle" (slide whistle), "bells", "saber" (energy sword swing)
/// or "none"; landing "boing", "pop" or "none". The audio engine starts only when a sound is
/// first needed.
final class StyleSound {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var rate: Double { format.sampleRate }
    private var ready = false
    private var cache: [String: AVAudioPCMBuffer] = [:]   // key: sounds, flight in ms, voices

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

    /// flight: time of the flight to the new position. voices > 1 (several cursors at once):
    /// the sound repeats up to 4 times, every 45 ms and a major third higher each time, more
    /// quietly, so that it does not add up to noise.
    func play(flightSound: String, targetSound: String, flight: Double, voices: Int = 1) {
        guard flightSound != "none" || targetSound != "none" else { return }
        prepare()
        guard ready else { return }
        let n = min(max(voices, 1), 4)
        let key = "\(flightSound)-\(targetSound)-\(Int(flight * 1000))-\(n)"
        let buffer = cache[key] ?? render(flightSound, targetSound, flight: flight, voices: n)
        cache[key] = buffer
        // .interrupts: a new jump cuts off the previous sound instead of queueing after it
        player.scheduleBuffer(buffer, at: nil, options: [.interrupts], completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    private func render(_ flightSound: String, _ targetSound: String, flight: Double,
                        voices: Int) -> AVAudioPCMBuffer {
        var parts: [(start: Double, samples: [Float])] = []
        switch flightSound {
        case "whistle": parts.append((start: 0, samples: whistle(flight: flight)))
        case "bells": parts.append((start: 0, samples: bells()))
        case "saber": parts.append((start: 0, samples: saber(flight: flight)))
        default: break
        }
        switch targetSound {
        case "boing": parts.append((start: flight, samples: boing()))
        case "pop": parts.append((start: flight * Overlay.popAt, samples: pop()))   // with the target
        default: break
        }
        let length = parts.map { Int($0.start * rate) + $0.samples.count }.max() ?? 1
        var mix = [Float](repeating: 0, count: max(length, 1))
        for part in parts {
            let start = Int(part.start * rate)
            for (i, v) in part.samples.enumerated() { mix[start + i] += v }
        }
        return buffer(voices > 1 ? chorus(mix, voices: voices) : mix)
    }

    private func buffer(_ samples: [Float]) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let out = buffer.floatChannelData![0]
        for (i, v) in samples.enumerated() { out[i] = v }
        return buffer
    }

    /// Copies of the sound: each one 45 ms later and a major third (×1.26) higher.
    private func chorus(_ src: [Float], voices: Int) -> [Float] {
        let length = src.count
        let step = Int(0.045 * rate)
        var out = [Float](repeating: 0, count: length + step * (voices - 1))
        let gain = Float(1 / sqrt(Double(voices)))
        for v in 0..<voices {
            let speed = pow(1.26, Double(v))   // higher = played faster
            let start = step * v
            var i = 0
            while true {
                let pos = Double(i) * speed
                let j = Int(pos)
                guard j + 1 < length, start + i < out.count else { break }
                let frac = Float(pos - Double(j))
                out[start + i] += gain * (src[j] * (1 - frac) + src[j + 1] * frac)
                i += 1
            }
        }
        return out
    }

    /// Energy sword swing: a short, deep "vwoom". A low, detuned tone around 65 Hz with a buzz
    /// that swells and falls around the landing (only a slight Doppler shift, so it does not
    /// sound like an engine), plus a dark whoosh of air. About 0.35 s long.
    private func saber(flight: Double) -> [Float] {
        let peak = min(flight, 0.2)                 // peak at landing, at most 0.2 s in
        let total = peak + 0.15
        var out = [Float](repeating: 0, count: Int(total * rate))
        var phase1 = 0.0, phase2 = 0.0, noise = 0.0, seed: UInt32 = 12345
        for i in 0..<out.count {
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
        return out
    }

    /// Slide whistle going up during the flight.
    private func whistle(flight: Double) -> [Float] {
        var out = [Float](repeating: 0, count: Int(flight * rate))
        var phase = 0.0
        for i in 0..<out.count {
            let t = Double(i) / rate
            let k = t / max(flight, 0.01)
            let f = 520 * pow(2.6, k) * (1 + 0.03 * sin(2 * .pi * 7 * t))
            phase += 2 * .pi * f / rate
            let env = min(t / 0.01, 1) * min((flight - t) / 0.01, 1)
            out[i] = Float(0.11 * env * (sin(phase) + 0.15 * sin(2 * phase)))
        }
        return out
    }

    /// A sweet, high, bunny-like "boing": a soft toy-spring tone around 620 Hz that bounces up
    /// a little, with a quick vibrato that slows and fades (about 0.3 s) and a tiny "tup" of
    /// a paw at the start.
    private func boing() -> [Float] {
        let length = 0.3
        var out = [Float](repeating: 0, count: Int(length * rate))
        var phase = 0.0, tup = 0.0
        for i in 0..<out.count {
            let t = Double(i) / rate
            // the vibrato slows (from about 17 to 11 Hz) and weakens; the pitch hops up and settles
            let wobbleRate = 11 + 6 * exp(-t * 8)
            let depth = 0.22 * exp(-t * 7)
            let hop = 1 + 0.25 * exp(-t * 25) * (1 - exp(-t * 200))   // a quick little upward hop
            let f = 620 * hop * (1 + 0.08 * t) * (1 + depth * sin(2 * .pi * wobbleRate * t))
            phase += 2 * .pi * f / rate
            let raw = sin(phase) + 0.3 * sin(2 * phase) + 0.08 * sin(3 * phase)
            let tone = tanh(1.1 * raw)                         // soft, round timbre
            let env = exp(-t * 9) * min(t / 0.003, 1) * min((length - t) / 0.03, 1)
            tup += 2 * .pi * (260 + 340 * exp(-t * 60)) / rate
            let paw = sin(tup) * exp(-t * 45)                  // a tiny soft "tup"
            out[i] = Float(0.17 * env * tone + 0.12 * paw)
        }
        return out
    }

    /// Four bells (E6, G#6, B6, E7), always at their natural pace (spread over 168 ms) whatever
    /// the flight time: with a fast flight they ring on after the landing instead of speeding up.
    /// A bell: the fundamental and an inharmonic partial (×2.76) with exponential decay.
    private func bells() -> [Float] {
        let span = 0.168
        let length = Int(0.35 * rate)
        let notes: [Double] = [1318.5, 1661.2, 1975.5, 2637.0]
        var out = [Float](repeating: 0, count: Int(span * rate) + length)
        for (n, f) in notes.enumerated() {
            let start = Int(span * Double(n) / Double(notes.count) * rate)
            for i in 0..<length where start + i < out.count {
                let t = Double(i) / rate
                let env = exp(-t * 11) * min(t / 0.002, 1)   // 2 ms attack, no click
                let v = 0.6 * sin(2 * .pi * f * t) + 0.25 * sin(2 * .pi * f * 2.76 * t) * exp(-t * 20)
                out[start + i] += Float(0.16 * env * v)
            }
        }
        return out
    }

    /// "Pop": a short tone falling from about 900 to 250 Hz.
    private func pop() -> [Float] {
        var out = [Float](repeating: 0, count: Int(0.07 * rate))
        var phase = 0.0
        for i in 0..<out.count {
            let t = Double(i) / rate
            let f = 250 + 650 * exp(-t * 60)
            phase += 2 * .pi * f / rate
            let env = exp(-t * 55) * min(t / 0.001, 1)
            out[i] = Float(0.35 * env * sin(phase))
        }
        return out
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
    var caretColor: NSColor? = nil // caret color of the view's color scheme, from the plugin
    var jump = 0                   // counts animated jumps (all cursors moving at once = one jump)
    var targets: [(jump: Int, layer: CALayer)] = []  // targets still on screen

    /// The line color: the style color, or the caret color for "color": "caret".
    var lineColor: CGColor {
        (config.useCaretColor ? caretColor ?? config.color : config.color).cgColor
    }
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
            if let v = obj["caret_color"] as? String, let c = parseColor(v) { caretColor = c }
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
        if let v = o["color"] as? String {
            config.useCaretColor = (v == "caret")
            if let c = parseColor(v) { config.color = c }
        }
        if let v = o["target_vanish_ms"] as? Double { config.targetVanish = max(v, 20) / 1000 }
        if let v = o["width"] as? Double { config.width = CGFloat(min(max(v, 0.5), 40)) }
        if let v = o["target"] as? String { config.target = v }
        if let v = o["flight_sound"] as? String { config.flightSound = v }
        if let v = o["target_sound"] as? String { config.targetSound = v }
        if config.flightSound != "none" || config.targetSound != "none" { sound.prepare() }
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
        jump += 1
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
        if moved > 0 {
            let flight = config.draw
            sound.play(flightSound: config.flightSound, targetSound: config.targetSound,
                       flight: flight, voices: moved)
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

    /// A straight line from a to b, as points (so that caretCut sees its direction at both ends).
    func straightPoints(from a: CGPoint, to b: CGPoint, samples: Int = 8) -> [CGPoint] {
        (0...samples).map { i in
            let t = CGFloat(i) / CGFloat(samples)
            return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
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
        layer.lineCap = .butt        // the ends are cut along the caret (caretCut)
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
        // "streaks": two straight lines from the top and the bottom end of the caret;
        // otherwise one line along an arc between the caret centres
        let paths: [[CGPoint]]
        if config.kind == "streaks" {
            let h = lineHeight * 0.45   // half the caret height (layer coordinates: y up)
            paths = [-h, h].map { dy in
                straightPoints(from: CGPoint(x: a.x, y: a.y + dy), to: CGPoint(x: b.x, y: b.y + dy))
            }
        } else {
            paths = [arcPoints(from: a, to: b, bulge: bulge(from: a, to: b))]
        }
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
        for pts in paths {
            let cut = caretCut(pts, width: width)
            let layer = strokeLayer(pathThrough(cut.extend(pts)), color: lineColor, width: width)
            layer.mask = cut.mask
            layer.add(group, forKey: "line")
            addTemporary(layer, lifetime: total)
        }
        land(at: b, draw: draw, vanish: vanish)
    }

    /// Both ends of a line or rainbow are cut the way the caret would cut them: along a vertical
    /// line through the old and the new cursor position, so no corner sticks out past the
    /// cursor whatever the angle (a square cut across the line would leave one).
    /// `extend` lengthens a path (the centerline or a parallel rainbow band) a little past both
    /// cuts along the centerline's direction there, so the band reaches each cut over its whole
    /// width, and `mask` keeps only the part between the cuts. The extension is capped at half
    /// a line height, so it stays within the caret's height. Where the line is nearly vertical,
    /// a vertical cut would run along it, so that end keeps the square (butt) cut instead.
    struct CaretCut {
        var mask: CALayer?
        var startStep = CGVector.zero, endStep = CGVector.zero

        func extend(_ pts: [CGPoint]) -> [CGPoint] {
            guard let first = pts.first, let last = pts.last else { return pts }
            var out = pts
            if startStep != .zero { out.insert(CGPoint(x: first.x + startStep.dx, y: first.y + startStep.dy), at: 0) }
            if endStep != .zero { out.append(CGPoint(x: last.x + endStep.dx, y: last.y + endStep.dy)) }
            return out
        }
    }

    /// `pts`: the centerline; `width`: the full width of the line or of the whole rainbow.
    func caretCut(_ pts: [CGPoint], width: CGFloat) -> CaretCut {
        var result = CaretCut()
        guard pts.count >= 2 else { return result }
        let bounds = root.bounds
        var lo = bounds.minX, hi = bounds.maxX

        /// The step past `p` along the outward direction (dx, dy); narrows the kept side.
        func cut(at p: CGPoint, outward dx: CGFloat, _ dy: CGFloat) -> CGVector {
            let len = hypot(dx, dy)
            guard len > 0.0001 else { return .zero }
            let tx = dx / len, ty = dy / len
            guard abs(tx) > 0.05 else { return .zero }
            let reach = min(width / 2 * abs(ty / tx), lineHeight / 2)
            if tx > 0 { hi = min(hi, p.x) } else { lo = max(lo, p.x) }
            return CGVector(dx: tx * reach, dy: ty * reach)
        }

        let a = pts[0], a1 = pts[1], b = pts[pts.count - 1], b1 = pts[pts.count - 2]
        result.startStep = cut(at: a, outward: a.x - a1.x, a.y - a1.y)
        result.endStep = cut(at: b, outward: b.x - b1.x, b.y - b1.y)
        guard lo > bounds.minX || hi < bounds.maxX else { return result }
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = CGPath(rect: CGRect(x: lo, y: bounds.minY, width: max(hi - lo, 0),
                                        height: bounds.height), transform: nil)
        mask.fillColor = NSColor.black.cgColor
        result.mask = mask
        return result
    }

    /// A small rainbow: six parallel bands (constant width along the whole length) fly along an
    /// arc from the old position to the new one. The rainbow does not curl up or thin out:
    /// it fades all at once. The landing effect (by default a pixel-art cloud) follows.
    /// The style color is ignored; "width" is the width of the whole rainbow (all six bands).
    func rainbow(from a: CGPoint, to b: CGPoint) {
        let colors: [(CGFloat, CGFloat, CGFloat)] = [
            (1.00, 0.23, 0.19), (1.00, 0.58, 0.00), (1.00, 0.84, 0.04),
            (0.20, 0.78, 0.35), (0.04, 0.52, 1.00), (0.69, 0.32, 0.87),
        ]
        let band = max(config.width / CGFloat(colors.count), 1)
        let v = bulge(from: a, to: b)
        // the bells and the pop scale with the flight time, so they stay in sync with any draw_ms
        let draw = config.draw, fade = config.vanish
        // all bands are cut together, along the caret at both ends (see caretCut)
        let cut = caretCut(arcPoints(from: a, to: b, bulge: v), width: band * CGFloat(colors.count))
        let container = CALayer()
        container.frame = root.bounds
        container.mask = cut.mask
        for (i, c) in colors.enumerated() {
            // red on the outside of the arc, violet inside, as in a real rainbow
            let offset = (CGFloat(colors.count - 1) / 2 - CGFloat(i)) * band
            let layer = strokeLayer(pathThrough(cut.extend(arcPoints(from: a, to: b, bulge: v, offset: offset))),
                                    color: NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1).cgColor,
                                    width: band + 0.5)   // +0.5 pt: no gaps between bands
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
            container.addSublayer(layer)
        }
        addTemporary(container, lifetime: draw + fade)
        land(at: b, draw: draw, vanish: fade)
    }

    /// The target of the selected style (the "target" setting): a small pixel-art figure where
    /// the cursor lands, or "none".
    func land(at b: CGPoint, draw: Double, vanish: Double) {
        if let image = Overlay.targetImages[config.target] ?? nil { target(image, at: b, draw: draw) }
    }

    /// Opacity: full (per the settings) while drawing and a moment after, then to zero.
    func holdThenFade(draw: Double, fade: Double) -> CAKeyframeAnimation {
        let alpha = CAKeyframeAnimation(keyPath: "opacity")
        alpha.values = [config.opacity, config.opacity, 0]
        alpha.keyTimes = [0, NSNumber(value: (draw + fade * 0.3) / (draw + fade)), 1]
        return alpha
    }

    /// Targets: small pixel-art figures in the style of the cloud (outline, soft shading, some
    /// with a face). Each character is one pixel; "." is transparent. Colors: targetPalette.
    static let targetPixels: [String: [String]] = [
        // a cloud with a face and blushes
        "cloud": [
            ".....XXX......",
            "....XWWWX.XX..",
            "..XXWWWWWXWWX.",
            ".XWWWWWWWWWWWX",
            "XWWWWEWWEWWWWX",
            "XWWPPWWWWPPWSX",
            "XSWWWWWWWWWSSX",
            ".XSSSSSSSSSSX.",
            "..XXXXXXXXXX..",
        ],
        // the White Rabbit's head: long ears, eyes, a pink nose and blushes
        "rabbit": [
            "..XX...XX..",
            ".XWPX.XPWX.",
            ".XWPX.XPWX.",
            ".XWPX.XPWX.",
            "..XWXXXWX..",
            ".XWWWWWWWX.",
            "XWWEWWWEWWX",
            "XWPWWNWWPWX",
            "XSWWWWWWWSX",
            ".XSSSSSSSX.",
            "..XXXXXXX..",
        ],
        // a puff of dust kicked up on landing, with a few specks around it
        "dust": [
            ".D....DD.....D",
            "....DDddD.DD..",
            "..DDdddddDddD.",
            ".DdddddddddddD",
            "..DDddddDDddD.",
            "....DDDD..DD..",
            "D..........D..",
        ],
        // magic dust: a twinkling star with smaller sparkles around it
        "sparkles": [
            "......Y......",
            "......Y...p..",
            ".p...YWY.....",
            "..YYYWWWYYY..",
            ".....YWY...Y.",
            "......Y...YWY",
            "..L...Y....Y.",
            ".LWL.........",
            "..L.....p....",
        ],
    ]

    static let targetPalette: [Character: (UInt8, UInt8, UInt8)] = [
        "X": (0x8f, 0xa6, 0xc4),   // outline
        "W": (0xff, 0xff, 0xff),   // white
        "S": (0xd6, 0xe3, 0xf3),   // shadow
        "E": (0x3b, 0x3b, 0x52),   // eyes
        "P": (0xff, 0x9e, 0xc4),   // blushes, inner ears
        "N": (0xff, 0x6f, 0xa3),   // the rabbit's nose
        "D": (0xb8, 0xa8, 0x94),   // dust, darker
        "d": (0xe6, 0xdc, 0xcc),   // dust, lighter
        "Y": (0xff, 0xd3, 0x4d),   // golden sparkle
        "L": (0xc9, 0xa7, 0xff),   // lilac sparkle
        "p": (0xff, 0x9e, 0xc4),   // pink speck
    ]

    static let targetImages: [String: CGImage?] =
        targetPixels.mapValues { Overlay.pixelImage($0) }

    static func pixelImage(_ rows: [String]) -> CGImage? {
        let w = rows.map { $0.count }.max() ?? 0, h = rows.count
        guard w > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        for (y, row) in rows.enumerated() {
            for (x, ch) in row.enumerated() {
                guard let c = targetPalette[ch] else { continue }
                let i = (y * w + x) * 4
                data[i] = c.0; data[i + 1] = c.1; data[i + 2] = c.2; data[i + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(data) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// The target pops up just before the line reaches the new position (with the "pop" sound),
    /// stays a moment after the landing and then fades slowly, on its own time
    /// ("target_vanish_ms"). It sits half a line below the cursor and behind the line.
    /// At most two jumps' targets are on screen: older ones fade out quickly.
    func target(_ image: CGImage, at p: CGPoint, draw: Double) {
        let px = max((lineHeight / 8).rounded(), 2)   // one pixel of the figure in points
        let size = CGSize(width: CGFloat(image.width) * px, height: CGFloat(image.height) * px)
        let layer = CALayer()
        let center = CGPoint(x: p.x, y: p.y - lineHeight / 2)   // layer coordinates: y up
        layer.frame = CGRect(x: (center.x - size.width / 2).rounded(), y: (center.y - size.height / 2).rounded(),
                             width: size.width, height: size.height)
        layer.contents = image
        layer.magnificationFilter = .nearest   // sharp pixels
        layer.zPosition = -1                   // behind the line
        layer.opacity = 0
        let start = draw * Overlay.popAt
        let hold = draw - start + 0.08, life = hold + config.targetVanish
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [0.4, 1.15, 1]
        pop.keyTimes = [0, 0.6, 1]
        pop.duration = 0.18
        let alpha = CAKeyframeAnimation(keyPath: "opacity")
        // semi-transparent, so the text shows through
        let top: Float = 0.6
        alpha.values = [top, top, 0]
        alpha.keyTimes = [0, NSNumber(value: hold / life), 1]
        let group = CAAnimationGroup()
        group.animations = [pop, alpha]
        group.duration = life
        group.beginTime = CACurrentMediaTime() + start
        group.fillMode = .backwards
        layer.add(group, forKey: "target")
        addTemporary(layer, lifetime: start + life)
        targets.removeAll { $0.layer.superlayer == nil }
        for old in targets where old.jump < jump - 1 { dismiss(old.layer) }
        targets.removeAll { $0.jump < jump - 1 }
        targets.append((jump: jump, layer: layer))
    }

    /// Fades a layer out quickly from wherever its animation is now, then removes it.
    func dismiss(_ layer: CALayer, duration: Double = 0.12) {
        let current = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.opacity = 0
        CATransaction.commit()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current
        fade.toValue = 0
        fade.duration = duration
        layer.add(fade, forKey: "dismiss")
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.02) { layer.removeFromSuperlayer() }
    }

    /// Fraction of the flight time at which the target pops (the pop sound plays at the same moment).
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
        crossLayer.strokeColor = lineColor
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

// A process started from Sublime can still be made active by the system when it launches;
// give the focus straight back, so starting the overlay never takes it from Sublime.
DispatchQueue.main.async {
    if NSApp.isActive {
        log("the helper became active at launch; giving the focus back")
        NSApp.deactivate()
    }
}

app.run()
