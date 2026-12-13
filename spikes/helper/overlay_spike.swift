// Spike B: przezroczyste okno nakładki przepuszczające kliknięcia.
// Czyta ze stdin linie JSON:
//   {"type": "marks", "points": [[x, y], ...]}   // współrzędne ekranu Quartz (początek: lewy górny róg głównego ekranu)
//   {"type": "quit"}
// Rysuje czerwony krzyżyk z kółkiem w każdym punkcie. EOF na stdin kończy proces.
import AppKit

final class MarksView: NSView {
    var points: [CGPoint] = [] { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }  // y w dół, jak w Quartz

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.set()
        dirtyRect.fill()
        NSColor.systemRed.setStroke()
        for p in points {
            let path = NSBezierPath()
            path.lineWidth = 2
            path.move(to: CGPoint(x: p.x - 30, y: p.y)); path.line(to: CGPoint(x: p.x + 30, y: p.y))
            path.move(to: CGPoint(x: p.x, y: p.y - 30)); path.line(to: CGPoint(x: p.x, y: p.y + 30))
            path.appendOval(in: CGRect(x: p.x - 12, y: p.y - 12, width: 24, height: 24))
            path.stroke()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var panel: NSPanel!
    let view = MarksView()

    func applicationDidFinishLaunching(_ note: Notification) {
        // Okno pokrywa główny ekran; frame w układzie AppKit, ale widok jest odwrócony,
        // więc punkt Quartz (x, y) to w widoku po prostu (x - minX, y).
        let screen = NSScreen.screens[0]
        panel = NSPanel(contentRect: screen.frame,
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = view
        panel.orderFrontRegardless()
        startReadingStdin()
    }

    func startReadingStdin() {
        Thread.detachNewThread {
            while let line = readLine() {
                guard let data = line.data(using: .utf8),
                      let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = msg["type"] as? String else {
                    FileHandle.standardError.write("zła linia: \(line)\n".data(using: .utf8)!)
                    continue
                }
                DispatchQueue.main.async { self.handle(type: type, msg: msg) }
            }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func handle(type: String, msg: [String: Any]) {
        switch type {
        case "marks":
            let raw = msg["points"] as? [[Double]] ?? []
            view.points = raw.compactMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        case "quit":
            NSApp.terminate(nil)
        default:
            break
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
