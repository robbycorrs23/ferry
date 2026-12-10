// Renders the Ferry app icon: swift scripts/make-icon.swift <out.png>
import AppKit

let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(calibratedRed: 0.10, green: 0.46, blue: 0.98, alpha: 1),
                    NSColor(calibratedRed: 0.05, green: 0.78, blue: 0.80, alpha: 1)])!
    .draw(in: path, angle: -60)
// Two arrows: up and down.
let cfg = NSImage.SymbolConfiguration(pointSize: 470, weight: .bold)
    .applying(.init(paletteColors: [.white]))
if let sym = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: nil)?
    .withSymbolConfiguration(cfg) {
    let s = sym.size
    sym.draw(in: NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2, width: s.width, height: s.height))
}
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
