// Spike A: wypisuje okna procesu o danym PID z CGWindowListCopyWindowInfo.
// Użycie: window_bounds <pid>
import CoreGraphics
import Foundation

let pid = Int(CommandLine.arguments.dropFirst().first ?? "") ?? -1
let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
let list = (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
var rows: [[String: Any]] = []
for w in list {
    guard let owner = w[kCGWindowOwnerPID as String] as? Int, owner == pid else { continue }
    rows.append([
        "number": w[kCGWindowNumber as String] ?? NSNull(),
        "layer": w[kCGWindowLayer as String] ?? NSNull(),
        "bounds": w[kCGWindowBounds as String] ?? NSNull(),
        "name": w[kCGWindowName as String] ?? "<brak dostępu>",
        "owner": w[kCGWindowOwnerName as String] ?? NSNull(),
    ])
}
let json = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
print(String(data: json, encoding: .utf8)!)
print("Nagrywanie ekranu dozwolone (CGPreflightScreenCaptureAccess):", CGPreflightScreenCaptureAccess())
