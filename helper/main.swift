// Cursor Overlay helper (macOS).
//
// Przezroczyste okno nad oknem Sublime Text, które przepuszcza kliknięcia i rysuje
// połączenie poprzedniej i nowej pozycji kursora. Wiadomości JSON przychodzą ze stdin,
// jedna na linię. Gdy stdin się zamknie (Sublime zakończył pracę), helper kończy się sam.
//
// Typy wiadomości:
//   {"type": "config", "style": "brush", "color": "#ff3b30", "width": 10, ...}
//   {"type": "cursors", "pid": 123, "view": 7, "em": 8.4, "cursors": [[x, y], ...], "scroll": false}
//   {"type": "click", "x": 120.0, "y": 340.0}   // kliknięcie myszą, współrzędne okna Sublime (kalibracja)
//   {"type": "show"} / {"type": "hide"} / {"type": "debug"} / {"type": "quit"}
//
// Punkty kursorów są we współrzędnych okna Sublime (View.text_to_window), y w dół.

import AppKit
import QuartzCore

func log(_ message: String) {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
}

struct Config {
    var style = "brush"
    var color = NSColor(srgbRed: 1, green: 0.23, blue: 0.19, alpha: 1)
    var width: CGFloat = 10
    var duration: Double = 0.5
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
        if let v = o["style"] as? String { config.style = v }
        if let v = o["color"] as? String, let c = parseColor(v) { config.color = c }
        if let v = o["width"] as? Double { config.width = CGFloat(v) }
        if let v = o["duration_ms"] as? Double { config.duration = max(v, 50) / 1000 }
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
        for (from, to) in pair(previous: previous, next: points) {
            if let from = from {
                if distance(from, to) < threshold { continue }   // zwykłe pisanie: bez animacji
                if config.style == "rings" {
                    rings(from: from, to: to)
                } else {
                    brush(from: from, to: to)
                }
            } else {
                ringsAt(toLayer(to))
            }
        }
    }

    /// Ta sama liczba kursorów: pary po indeksie. Inna: każdy nowy z najbliższym starym.
    func pair(previous: [CGPoint], next: [CGPoint]) -> [(CGPoint?, CGPoint)] {
        if previous.isEmpty { return next.map { (nil, $0) } }
        if previous.count == next.count { return zip(previous, next).map { ($0, $1) } }
        return next.map { p in (previous.min { distance($0, p) < distance($1, p) }, p) }
    }

    func path(from a: CGPoint, to b: CGPoint) -> CGPath {
        let path = CGMutablePath()
        path.move(to: a)
        let d = distance(a, b)
        if d > 200 {
            // łagodny łuk przy dalekich skokach, żeby linia nie zlewała się z wierszem tekstu
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            let nx = -(b.y - a.y) / d, ny = (b.x - a.x) / d
            let bend = min(d * 0.15, 60)
            path.addQuadCurve(to: b, control: CGPoint(x: mid.x + nx * bend, y: mid.y + ny * bend))
        } else {
            path.addLine(to: b)
        }
        return path
    }

    func addTemporary(_ layer: CALayer, lifetime: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.addSublayer(layer)
        CATransaction.commit()
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime + 0.05) { layer.removeFromSuperlayer() }
    }

    /// Pociągnięcie pędzlem: linia szybko biegnie od starego do nowego miejsca,
    /// potem cienieje i zwija się w stronę nowego kursora.
    /// Uproszczenie prototypu: grubość stała wzdłuż linii (bez zwężania ku P0).
    func brush(from a: CGPoint, to b: CGPoint) {
        let layer = CAShapeLayer()
        layer.frame = root.bounds
        layer.path = path(from: toLayer(a), to: toLayer(b))
        layer.fillColor = nil
        layer.strokeColor = config.color.cgColor
        layer.lineCap = .round
        layer.lineJoin = .round
        // stan końcowy modelu (po animacji warstwa i tak znika)
        layer.strokeEnd = 1
        layer.strokeStart = 1
        layer.lineWidth = 0

        let draw = config.duration * 0.3, fade = config.duration * 0.7
        let grow = CABasicAnimation(keyPath: "strokeEnd")
        grow.fromValue = 0
        grow.toValue = 1
        grow.duration = draw
        grow.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let thin = CABasicAnimation(keyPath: "lineWidth")
        thin.fromValue = config.width
        thin.toValue = 0
        thin.beginTime = draw
        thin.duration = fade
        thin.fillMode = .backwards
        thin.timingFunction = CAMediaTimingFunction(name: .easeIn)

        let tail = CABasicAnimation(keyPath: "strokeStart")
        tail.fromValue = 0
        tail.toValue = 1
        tail.beginTime = draw
        tail.duration = fade
        tail.fillMode = .backwards
        tail.timingFunction = CAMediaTimingFunction(name: .easeIn)

        let group = CAAnimationGroup()
        group.animations = [grow, thin, tail]
        group.duration = draw + fade
        layer.add(group, forKey: "brush")
        addTemporary(layer, lifetime: draw + fade)
    }

    /// Kręgi: cienka przerywana linia od starego miejsca, kręgi w nowym.
    func rings(from a: CGPoint, to b: CGPoint) {
        let line = CAShapeLayer()
        line.frame = root.bounds
        line.path = path(from: toLayer(a), to: toLayer(b))
        line.fillColor = nil
        line.strokeColor = config.color.cgColor
        line.lineWidth = max(config.width / 4, 1.5)
        line.lineDashPattern = [6, 5]
        line.strokeStart = 1
        let tail = CABasicAnimation(keyPath: "strokeStart")
        tail.fromValue = 0
        tail.toValue = 1
        tail.duration = config.duration
        tail.timingFunction = CAMediaTimingFunction(name: .easeIn)
        line.add(tail, forKey: "tail")
        addTemporary(line, lifetime: config.duration)
        ringsAt(toLayer(b))
    }

    func ringsAt(_ p: CGPoint) {
        let radius = max(config.width * 1.5, 10)
        for i in 0..<3 {
            let ring = CAShapeLayer()
            ring.frame = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
            ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
            ring.fillColor = nil
            ring.strokeColor = config.color.cgColor
            ring.lineWidth = 2.5
            ring.opacity = 0

            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.3
            scale.toValue = 2
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [scale, fade]
            group.duration = config.duration
            group.beginTime = CACurrentMediaTime() + Double(i) * 0.12
            group.fillMode = .backwards
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(group, forKey: "ring")
            addTemporary(ring, lifetime: config.duration + Double(i) * 0.12)
        }
    }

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
