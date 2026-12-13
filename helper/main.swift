// Cursor Overlay helper (macOS).
//
// Przezroczyste okno nad oknem Sublime Text, które przepuszcza kliknięcia i rysuje
// połączenie poprzedniej i nowej pozycji kursora. Wiadomości JSON przychodzą ze stdin,
// jedna na linię. Gdy stdin się zamknie (Sublime zakończył pracę), helper kończy się sam.
//
// Typy wiadomości:
//   {"type": "config", "kind": "line", "color": "#5ac8fa", "width": 3, "draw_ms": 140, ...}
//   {"type": "cursors", "pid": 123, "view": 7, "em": 8.4, "cursors": [[x, y], ...], "scroll": false}
//   {"type": "click", "x": 120.0, "y": 340.0}   // kliknięcie myszą, współrzędne okna Sublime (kalibracja)
//   {"type": "show"} / {"type": "hide"} / {"type": "debug"} / {"type": "quit"}
//
// Punkty kursorów są we współrzędnych okna Sublime (View.text_to_window), y w dół.

import AppKit
import AVFoundation
import QuartzCore

func log(_ message: String) {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
}

/// Nazwy zgodne ze starszymi ustawieniami ("color": "blue" itd.); zwykle kolor to #rrggbb.
let lineColors: [String: NSColor] = [
    "blue": NSColor(srgbRed: 0.35, green: 0.78, blue: 0.98, alpha: 1),
    "amber": NSColor(srgbRed: 1.00, green: 0.70, blue: 0.20, alpha: 1),
    "pink": NSColor(srgbRed: 1.00, green: 0.45, blue: 0.70, alpha: 1),
]

/// Parametry animacji pochodzą z wybranego stylu (wtyczka wybiera go z "styles"/"user_styles"
/// po nazwie i wysyła wszystkie pola), reszta to ustawienia ogólne.
struct Config {
    var kind = "line"            // rodzaj animacji: "line" albo "rainbow"
    var color = lineColors["blue"]!
    var width: CGFloat = 3       // grubość linii w punktach ekranu (wtyczka uwzględnia ui_scale)
    var sound = "none"           // "chimes", "saber", "cartoon" albo "none"
    var landing = "rings"        // efekt lądowania: "rings", "flash", "cloud" albo "none"
    var opacity: Float = 0.4
    var draw: Double = 0.14      // lot od starego miejsca do nowego (tęcza: zawsze rainbowFlight)
    var vanish: Double = 0.13    // znikanie po locie
    var thinOut = true           // linia cienieje do zera
    var shrinkFromTail = true    // linia skraca się od tyłu
    var fadeOut = false          // linia gaśnie (krycie do zera)
    // wysokość łuku: ułamek odległości, ograniczony z dołu i z góry wysokością linii
    var arcHeight: CGFloat = 0.2, arcMinLines: CGFloat = 1.2, arcMaxLines: CGFloat = 2.5
    var sideHeight: CGFloat = 0.2, sideMinLines: CGFloat = 1.5, sideMaxLines: CGFloat = 3
    var minDistanceEm: CGFloat = 2.5
    var titleOffset: CGFloat? = nil   // nil: automatycznie (pasek tytułu albo 0 na pełnym ekranie)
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
    let bounds: CGRect   // układ Quartz: początek w lewym górnym rogu głównego ekranu
    let ownerPID: pid_t
    var fullScreen = false
}

/// Czy okno jest w trybie pełnoekranowym macOS (wtedy nie ma paska tytułu).
/// Prostokąt nie wystarcza: na MacBooku z wcięciem okno pełnoekranowe zaczyna się pod
/// wcięciem (y = 33), dokładnie tam, gdzie zwykłe zmaksymalizowane okno. Zmierzone na
/// macOS 26: w trybie pełnoekranowym ten sam proces ma dodatkowe okno-pasek (warstwa 0,
/// wysokość ok. 32 pt) o tej samej szerokości i tym samym górnym brzegu, a w zwykłym oknie go nie ma.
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

/// Pierwsze (najbardziej z przodu) zwykłe okno Sublime. Najpierw po PID, potem po nazwie właściciela.
/// Nie czyta tytułów okien, więc nie powinno wymagać uprawnienia Nagrywanie ekranu.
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

/// Dźwięk tęczy, syntetyzowany w kodzie (bez plików): dzwoneczki w czasie lotu
/// i miękkie „pyk”, gdy chmurka się pojawia. Silnik audio startuje dopiero przy włączeniu.
/// Dźwięki stylów, syntetyzowane w kodzie: "chimes" (tęcza), "saber" (łuk), "cartoon" (linia).
final class StyleSound {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var ready = false
    private var cache: [String: AVAudioPCMBuffer] = [:]   // klucz: rodzaj i czasy w ms

    func prepare() {
        guard !ready else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.5
        do {
            try engine.start()
            ready = true
        } catch {
            log("dźwięk: nie udało się uruchomić silnika audio: \(error)")
        }
    }

    /// kind: "chimes", "saber" albo "cartoon"; flight: czas lotu do nowego miejsca,
    /// vanish: czas znikania po locie.
    /// voices > 1 (kilka kursorów naraz): dźwięk powtarza się do 4 razy, co 45 ms i za
    /// każdym razem o tercję wielką wyżej, ciszej, żeby nie sumował się w hałas.
    func play(_ kind: String, flight: Double, vanish: Double, voices: Int = 1) {
        prepare()
        guard ready else { return }
        let n = min(max(voices, 1), 4)
        let key = "\(kind)-\(Int(flight * 1000))-\(Int(vanish * 1000))-\(n)"
        let result: AVAudioPCMBuffer
        if let cached = cache[key] {
            result = cached
        } else {
            var buffer: AVAudioPCMBuffer
            switch kind {
            case "saber": buffer = renderSaber(flight: flight, vanish: vanish)
            case "cartoon": buffer = renderCartoon(flight: flight)
            default: buffer = render(flight: flight)
            }
            if n > 1 { buffer = chorus(buffer, voices: n) }
            cache[key] = buffer
            result = buffer
        }
        let buffer = result
        // .interrupts: nowy skok przerywa poprzedni dźwięk zamiast czekać w kolejce
        player.scheduleBuffer(buffer, at: nil, options: [.interrupts], completionHandler: nil)
        if !player.isPlaying { player.play() }
    }

    /// Cztery dzwoneczki (E6, G#6, B6, E7) rozłożone na czas lotu i „pyk” w chwili pojawienia
    /// się chmurki. Dzwoneczek: ton podstawowy i nieharmoniczny alikwot (×2,76) z wykładniczym
    /// wygasaniem; pyk: krótki ton opadający z ok. 900 do 250 Hz.
    /// Kopie dźwięku: każda następna 45 ms później i o tercję wielką (×1,26) wyżej.
    private func chorus(_ source: AVAudioPCMBuffer, voices: Int) -> AVAudioPCMBuffer {
        let rate = format.sampleRate
        let src = source.floatChannelData![0], length = Int(source.frameLength)
        let step = Int(0.045 * rate)
        let (buffer, out, frames) = makeBuffer(seconds: Double(length + step * (voices - 1)) / rate)
        let gain = Float(1 / sqrt(Double(voices)))
        for v in 0..<voices {
            let speed = pow(1.26, Double(v))   // wyżej = szybciej odtworzone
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

    /// Machnięcie energetycznym mieczem: krótkie, głębokie „wuum”. Niski, rozstrojony ton
    /// ok. 65 Hz z brzęczeniem, który narasta i opada w okolicy lądowania (tylko lekki Doppler,
    /// żeby nie brzmiał jak silnik), i ciemny szum powietrza. Trwa ok. 0,35 s.
    private func renderSaber(flight: Double, vanish: Double) -> AVAudioPCMBuffer {
        let rate = format.sampleRate
        let peak = min(flight, 0.2)                 // szczyt przy lądowaniu, najpóźniej po 0,2 s
        let total = peak + 0.15
        let (buffer, out, frames) = makeBuffer(seconds: total)
        var phase1 = 0.0, phase2 = 0.0, noise = 0.0, seed: UInt32 = 12345
        for i in 0..<frames {
            let t = Double(i) / rate
            let x = (t - peak) / (t < peak ? peak * 0.6 : 0.07)
            let bump = exp(-x * x)                  // 0..1: szybko narasta, szybko opada
            let f = 65 * (1 + 0.1 * bump)
            phase1 += 2 * .pi * f / rate
            phase2 += 2 * .pi * f * 1.015 / rate    // rozstrojenie: dudnienie
            var v = 0.6 * sin(phase1) + 0.35 * sin(phase2) + 0.2 * sin(2 * phase1) + 0.08 * sin(3.01 * phase1)
            v = tanh(1.2 * v)                       // lekkie brzęczenie
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let white = Double(seed) / Double(UInt32.max) * 2 - 1
            noise += (0.015 + 0.06 * bump) * (white - noise)   // ciemny szum
            let fadeIn = min(t / 0.01, 1), fadeOut = min((total - t) / 0.02, 1)
            let env = bump * fadeIn * fadeOut
            out[i] = Float(env * (0.32 * v + 0.9 * noise))
        }
        return buffer
    }

    /// Kreskówka: gwizdek ślizgowy w górę w czasie lotu i krótki sprężynowy „boing” przy
    /// lądowaniu: drumla z szerokim, szybko gasnącym wibrato (ok. 0,35 s), lekko przesterowana,
    /// do tego krótkie „plum” uderzenia na początku.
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
            // wibrato zwalnia (z 11 do ok. 7 Hz) i słabnie, ton lekko rośnie: „boyoyoying”
            let wobbleRate = 9 + 5 * exp(-t * 6)
            let depth = 0.45 * exp(-t * 5)
            let f = (190 + 40 * t) * (1 + depth * sin(2 * .pi * wobbleRate * t))
            phase += 2 * .pi * f / rate
            let raw = sin(phase) + 0.5 * sin(2 * phase) + 0.25 * sin(3 * phase)
            let twang = tanh(2.2 * raw)                       // brzęk drumli
            let env = exp(-t * 7) * min(t / 0.004, 1) * min((boingLength - t) / 0.03, 1)
            thud += 2 * .pi * (90 + 160 * exp(-t * 40)) / rate
            let plum = sin(thud) * exp(-t * 28)                // krótkie „plum” na starcie
            out[whistleEnd + i] += Float(0.2 * env * twang + 0.3 * plum)
        }
        return buffer
    }

    private func render(flight: Double) -> AVAudioPCMBuffer {
        let rate = format.sampleRate
        let popTime = flight * Overlay.popAt
        let total = popTime + 0.45
        let frames = AVAudioFrameCount(total * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let out = buffer.floatChannelData![0]
        for i in 0..<Int(frames) { out[i] = 0 }

        let notes: [Double] = [1318.5, 1661.2, 1975.5, 2637.0]
        for (n, f) in notes.enumerated() {
            let start = Int(popTime * Double(n) / Double(notes.count) * rate)
            let length = Int(0.35 * rate)
            for i in 0..<length where start + i < Int(frames) {
                let t = Double(i) / rate
                let env = exp(-t * 11) * min(t / 0.002, 1)   // 2 ms narastania, bez trzasku
                let v = 0.6 * sin(2 * .pi * f * t) + 0.25 * sin(2 * .pi * f * 2.76 * t) * exp(-t * 20)
                out[start + i] += Float(0.16 * env * v)
            }
        }

        let popStart = Int(popTime * rate)
        let popLength = Int(0.07 * rate)
        var phase = 0.0
        for i in 0..<popLength where popStart + i < Int(frames) {
            let t = Double(i) / rate
            let f = 250 + 650 * exp(-t * 60)
            phase += 2 * .pi * f / rate
            let env = exp(-t * 55) * min(t / 0.001, 1)
            out[popStart + i] += Float(0.35 * env * sin(phase))
        }
        return buffer
    }
}

/// Ostatnie próbki przesunięcia, osobno dla okna i pełnego ekranu; wynik to mediana.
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
        return (sorted[sorted.count / 2] * 2).rounded() / 2   // mediana, do 0,5 pt
    }
}

final class Overlay {
    var calibration = Calibration()
    let sound = StyleSound()
    var lineHeight: CGFloat = 20   // wysokość linii tekstu w punktach, z wtyczki
    let panel: NSPanel
    let root = CALayer()
    let crossLayer = CAShapeLayer()
    var config = Config()
    var pid: pid_t = 0
    var window: WindowInfo?
    var visible = false
    var lastView: Int?
    var last: [CGPoint] = []   // ostatnie pozycje kursorów, współrzędne okna Sublime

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
        content.layer = root          // widok "hostujący" warstwę: układ y w górę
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

    // MARK: położenie okna

    func refreshWindow() {
        let found = sublimeWindow(pid: pid)
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let frontOK = !config.onlyWhenFrontmost || found == nil || frontPID == found?.ownerPID
        guard visible, frontOK, let w = found else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        if w.bounds != window?.bounds || w.fullScreen != window?.fullScreen {
            let mainHeight = NSScreen.screens.first?.frame.height ?? 0
            let frame = NSRect(x: w.bounds.minX, y: mainHeight - w.bounds.maxY,
                               width: w.bounds.width, height: w.bounds.height)
            panel.setFrame(frame, display: false)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.frame = CGRect(origin: .zero, size: frame.size)
            crossLayer.frame = root.bounds
            CATransaction.commit()
            window = w
            drawCrosshair(last.first)
        }
        window = w
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// Współrzędne okna Sublime (y w dół) -> współrzędne warstwy (y w górę).
    func toLayer(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: root.bounds.height - (p.y + titleOffset))
    }

    /// Przesunięcie między układem okna Sublime (text_to_window) a górną krawędzią okna z Quartz,
    /// czyli wysokość paska tytułu. Kolejność:
    /// 1. ręczne title_offset z ustawień,
    /// 2. kalibracja z kliknięć myszą (mediana ostatnich próbek),
    /// 3. wysokość paska tytułu z AppKit (macOS 26: 32 pt), a 0 na pełnym ekranie.
    /// Zmierzone pikselowo (pasek zaznaczenia) na macOS 26 / Sublime 4215: 32 pt w oknie,
    /// 0 na pełnym ekranie; kliknięcia Kuby dały 31,5 pt. Motyw, themed_title_bar i pasek
    /// zakładek tego nie zmieniają (są już wliczone w text_to_window).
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

    /// Kalibracja z kliknięć: wtyczka podaje punkt kliknięcia we współrzędnych okna Sublime
    /// (args["event"] komendy drag_select), helper zna położenie myszy na ekranie.
    /// Różnica w pionie to szukane przesunięcie. Działa bez żadnych uprawnień.
    func calibrate(windowPoint e: CGPoint) {
        guard let w = sublimeWindow(pid: pid) else { return }
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let m = NSEvent.mouseLocation   // AppKit: y w górę
        let dx = m.x - w.bounds.minX - e.x
        let dy = (mainHeight - m.y) - w.bounds.minY - e.y
        // mysz zdążyła się ruszyć albo punkt jest z innego układu: odrzucamy próbkę
        guard abs(dx) <= 2, dy >= -2, dy <= 80 else {
            log("kalibracja: odrzucona próbka dx=\(dx) dy=\(dy)")
            return
        }
        let before = titleOffset
        calibration.add(dy, fullScreen: w.fullScreen)
        if titleOffset != before {
            log("kalibracja: przesunięcie \(titleOffset) pt (próbka \(dy) pt, pełny ekran: \(w.fullScreen))")
            drawCrosshair(last.first)
        }
    }

    // MARK: wiadomości

    func handle(_ line: String) {
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String else {
            log("niezrozumiała wiadomość: \(line)")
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
            log("nieznany typ wiadomości: \(type)")
        }
    }

    func applyConfig(_ o: [String: Any]) {
        if let v = o["kind"] as? String { config.kind = v }
        if let v = o["color"] as? String, let c = parseColor(v) ?? lineColors[v] { config.color = c }
        if let v = o["width"] as? Double { config.width = CGFloat(min(max(v, 0.5), 40)) }
        if let v = o["landing"] as? String { config.landing = v }
        if let v = o["sound"] as? String { config.sound = v; if v != "none" { sound.prepare() } }
        if let v = o["opacity"] as? Double { config.opacity = Float(min(max(v, 0.05), 1)) }
        if let v = o["draw_ms"] as? Double { config.draw = max(v, 20) / 1000 }
        if let v = o["vanish_ms"] as? Double { config.vanish = max(v, 20) / 1000 }
        if let v = o["thin_out"] as? Bool { config.thinOut = v }
        if let v = o["shrink_from_tail"] as? Bool { config.shrinkFromTail = v }
        if let v = o["fade_out"] as? Bool { config.fadeOut = v }
        func num(_ key: String) -> CGFloat? { (o[key] as? Double).map { CGFloat(max($0, 0)) } }
        if let v = num("arc_height") { config.arcHeight = v }
        if let v = num("arc_min_lines") { config.arcMinLines = v }
        if let v = num("arc_max_lines") { config.arcMaxLines = v }
        if let v = num("side_height") { config.sideHeight = v }
        if let v = num("side_min_lines") { config.sideMinLines = v }
        if let v = num("side_max_lines") { config.sideMaxLines = v }
        if let v = o["min_distance_em"] as? Double { config.minDistanceEm = CGFloat(v) }
        if o.keys.contains("title_offset") { config.titleOffset = (o["title_offset"] as? Double).map { CGFloat($0) } }
        if let v = o["crosshair"] as? Bool { config.crosshair = v }
        if let v = o["only_when_frontmost"] as? Bool { config.onlyWhenFrontmost = v }
        drawCrosshair(last.first)
    }

    func debug() {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        log("pid z wtyczki: \(pid), ekran główny wysokość: \(mainHeight) pt")
        for (i, s) in NSScreen.screens.enumerated() {
            log("ekran \(i): frame \(s.frame), skala \(s.backingScaleFactor)")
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
            log("okno: właściciel=\(owner) pid=\(ownerPID) warstwa=\(layer) bounds=\(String(describing: bounds)) tytuł=\(name ?? "(brak, bez Nagrywania ekranu)")")
        }
        log("wybrane okno: \(String(describing: sublimeWindow(pid: pid)?.bounds)), pełny ekran: \(sublimeWindow(pid: pid)?.fullScreen ?? false), przesunięcie: \(titleOffset), nakładka: \(panel.frame), widoczna: \(panel.isVisible)")
    }

    // MARK: kursory i animacje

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
            // bez poprzedniego miejsca (nowy widok, nowy kursor) nic nie rysujemy
            guard let from = from, distance(from, to) >= threshold else { continue }
            let a = toLayer(from), b = toLayer(to)
            if config.kind == "rainbow" {
                rainbow(from: a, to: b)
            } else {
                line(from: a, to: b, many: many)
            }
            moved += 1
        }
        // jeden dźwięk na skok; przy kilku kursorach powtórzony w górę (do 4 głosów)
        if config.sound != "none" && moved > 0 {
            let flight = config.kind == "rainbow" ? Overlay.rainbowFlight : config.draw
            sound.play(config.sound, flight: flight, vanish: config.vanish, voices: moved)
        }
    }

    /// Ta sama liczba kursorów: pary po indeksie. Inna: każdy nowy z najbliższym starym.
    func pair(previous: [CGPoint], next: [CGPoint]) -> [(CGPoint?, CGPoint)] {
        if previous.isEmpty { return next.map { (nil, $0) } }
        if previous.count == next.count { return zip(previous, next).map { ($0, $1) } }
        return next.map { p in (previous.min { distance($0, p) < distance($1, p) }, p) }
    }

    /// Kierunek i wysokość łuku (współrzędne warstwy, y w górę).
    /// Skok głównie w poziomie: łuk w górę, ponad wierszem, co najmniej 1,2 linii także przy
    /// krótkim skoku (żeby nie wyglądał jak przekreślenie), najwyżej 2,5 linii przy dalekim.
    /// Skok głównie w pionie: łuk w prawo, żeby był widoczny.
    func bulge(from a: CGPoint, to b: CGPoint) -> CGVector {
        let dx = b.x - a.x, dy = b.y - a.y
        let d = max(hypot(dx, dy), 1)
        if abs(dx) >= abs(dy) {
            let h = min(max(lineHeight * config.arcMinLines, d * config.arcHeight), lineHeight * config.arcMaxLines)
            return CGVector(dx: 0, dy: h)
        }
        let h = min(max(lineHeight * config.sideMinLines, d * config.sideHeight), lineHeight * config.sideMaxLines)
        return CGVector(dx: h, dy: 0)
    }

    /// Punkty łuku (krzywa kwadratowa z wierzchołkiem przesuniętym o bulge), przesunięte
    /// o `offset` wzdłuż normalnej w każdym punkcie. Dzięki temu pasma tęczy są równoległe
    /// i tęcza ma tę samą szerokość na całej długości, także na stromych końcach.
    func arcPoints(from a: CGPoint, to b: CGPoint, bulge v: CGVector, offset: CGFloat = 0,
                   samples: Int = 48) -> [CGPoint] {
        let c = CGPoint(x: (a.x + b.x) / 2 + v.dx * 2, y: (a.y + b.y) / 2 + v.dy * 2)
        var pts: [CGPoint] = []
        for i in 0...samples {
            let t = CGFloat(i) / CGFloat(samples), u = 1 - t
            let p = CGPoint(x: u * u * a.x + 2 * u * t * c.x + t * t * b.x,
                            y: u * u * a.y + 2 * u * t * c.y + t * t * b.y)
            // pochodna krzywej kwadratowej -> styczna -> normalna
            let tx = 2 * u * (c.x - a.x) + 2 * t * (b.x - c.x)
            let ty = 2 * u * (c.y - a.y) + 2 * t * (b.y - c.y)
            let len = max(hypot(tx, ty), 0.0001)
            // normalna po stronie wypukłej łuku (tam, gdzie wskazuje bulge)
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
        layer.opacity = 0          // stan po animacji: warstwa i tak zaraz znika
        return layer
    }

    /// Linia: szybko biegnie łukiem od starego miejsca do nowego, a potem równocześnie
    /// cienieje i skraca się od tyłu, aż zniknie w nowym miejscu kursora.
    /// Grubość i kolor z ustawień ("width", "color").
    func line(from a: CGPoint, to b: CGPoint, many: Bool) {
        var width = config.width
        if many { width = max(width * 0.7, 1) }
        let pts = arcPoints(from: a, to: b, bulge: bulge(from: a, to: b))
        let layer = strokeLayer(pathThrough(pts), color: config.color.cgColor, width: width)
        let draw = config.draw, vanish = config.vanish, total = draw + vanish

        let grow = CABasicAnimation(keyPath: "strokeEnd")
        grow.fromValue = 0
        grow.toValue = 1
        grow.duration = draw
        grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
        grow.fillMode = .both
        var animations: [CAAnimation] = [grow]

        if config.shrinkFromTail {   // skracanie od tyłu
            let tail = CABasicAnimation(keyPath: "strokeStart")
            tail.fromValue = 0
            tail.toValue = 1
            tail.beginTime = draw
            tail.duration = vanish
            tail.fillMode = .backwards
            tail.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animations.append(tail)
        }
        if config.thinOut {          // cienienie do zera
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
        if config.fadeOut {          // gaśnięcie: pełne krycie chwilę po locie, potem do zera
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

    /// Kręgi lądowania: gdy głowa linii dociera do kursora, rozchodzą się dwa cienkie kręgi
    /// w kolorze linii (jak kręgi na wodzie).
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

    /// Mała tęcza: sześć równoległych pasm (stała szerokość na całej długości) biegnie łukiem
    /// od starego miejsca do nowego i kończy się pikselową chmurką, która „pyka”, gdy tęcza
    /// do niej dociera. Tęcza się nie zwija ani nie cienieje: gaśnie cała naraz.
    /// Kolor i grubość z ustawień są pomijane (szerokość zależy tylko od wysokości linii).
    func rainbow(from a: CGPoint, to b: CGPoint) {
        let colors: [(CGFloat, CGFloat, CGFloat)] = [
            (1.00, 0.23, 0.19), (1.00, 0.58, 0.00), (1.00, 0.84, 0.04),
            (0.20, 0.78, 0.35), (0.04, 0.52, 1.00), (0.69, 0.32, 0.87),
        ]
        let band = max((lineHeight * 0.1).rounded(), 1.5)
        let v = bulge(from: a, to: b)
        // lot tęczy ma stały czas, bo do niego są zgrane dzwoneczki i pyknięcie (Kuba: „dźwięk
        // perfekt”); vanish_ms ustawia tylko gaśnięcie
        let draw = Overlay.rainbowFlight, fade = config.vanish
        for (i, c) in colors.enumerated() {
            // czerwony na zewnątrz łuku, fiolet w środku, jak w prawdziwej tęczy
            let offset = (CGFloat(colors.count - 1) / 2 - CGFloat(i)) * band
            let layer = strokeLayer(pathThrough(arcPoints(from: a, to: b, bulge: v, offset: offset)),
                                    color: NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1).cgColor,
                                    width: band + 0.5)   // +0,5 pt: pasma bez szczelin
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

    /// Efekt lądowania wybranego stylu (ustawienie "landing").
    func land(at b: CGPoint, draw: Double, vanish: Double, width: CGFloat) {
        switch config.landing {
        case "rings": landingRings(at: b, delay: draw * 0.9, width: width)
        case "flash": flash(at: b, delay: draw * 0.95)
        case "cloud": cloud(at: b, draw: draw, fade: vanish)
        default: break
        }
    }

    /// Błysk: jasny rdzeń i poświata w kolorze linii, które rozbłyskają przy lądowaniu i gasną.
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

    /// Krycie: pełne (wg ustawień) przez rysowanie i chwilę po nim, potem do zera.
    func holdThenFade(draw: Double, fade: Double) -> CAKeyframeAnimation {
        let alpha = CAKeyframeAnimation(keyPath: "opacity")
        alpha.values = [config.opacity, config.opacity, 0]
        alpha.keyTimes = [0, NSNumber(value: (draw + fade * 0.3) / (draw + fade)), 1]
        return alpha
    }

    /// Słodka chmurka w stylu pixel art (14 × 9 pikseli): obrys, biel, cień, oczka i rumieńce.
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
            "X": (0x8f, 0xa6, 0xc4),   // obrys
            "W": (0xff, 0xff, 0xff),   // chmurka
            "S": (0xd6, 0xe3, 0xf3),   // cień
            "E": (0x3b, 0x3b, 0x52),   // oczka
            "P": (0xff, 0x9e, 0xc4),   // rumieńce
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

    /// Chmurka pojawia się, gdy tęcza dociera do nowego miejsca (moment „pyknięcia”),
    /// i gaśnie razem z tęczą.
    func cloud(at p: CGPoint, draw: Double, fade: Double) {
        guard let image = Overlay.cloudImage else { return }
        let px = max((lineHeight / 8).rounded(), 2)   // jeden piksel chmurki w punktach
        let size = CGSize(width: CGFloat(image.width) * px, height: CGFloat(image.height) * px)
        let layer = CALayer()
        layer.frame = CGRect(x: (p.x - size.width / 2).rounded(), y: (p.y - size.height / 2).rounded(),
                             width: size.width, height: size.height)
        layer.contents = image
        layer.magnificationFilter = .nearest   // ostre piksele
        layer.opacity = 0
        let start = draw * Overlay.popAt, life = draw + fade - start
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [0.4, 1.15, 1]
        pop.keyTimes = [0, 0.6, 1]
        pop.duration = 0.18
        let alpha = CAKeyframeAnimation(keyPath: "opacity")
        // chmurka prawie nieprzezroczysta, bo półprzezroczysta biel na tekście wygląda brudno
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

    /// Czas lotu tęczy w sekundach (stały, zgrany z dźwiękiem).
    static let rainbowFlight = 0.21

    /// Ułamek czasu lotu, w którym chmurka „pyka” (dźwięk pyknięcia gra w tej samej chwili).
    static let popAt = 0.8

    /// Krzyżyk do kalibracji (ustawienie "crosshair"): pokazuje, gdzie nakładka widzi kursor.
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
app.setActivationPolicy(.accessory)   // bez ikony w Docku, nie zabiera fokusu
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
