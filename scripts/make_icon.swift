import AppKit

// アプリのアイコンを描く。台帳の行と、更新を表す丸の組み合わせ。
let folder = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(pixels) / 1024
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(x: x * s, y: y * s, width: w * s, height: h * s), xRadius: r * s, yRadius: r * s)
    }
    NSColor(srgbRed: 0.11, green: 0.33, blue: 0.36, alpha: 1).setFill()
    box(100, 100, 824, 824, 185).fill()
    NSColor(srgbRed: 0.97, green: 0.95, blue: 0.90, alpha: 1).setFill()
    box(240, 220, 544, 584, 40).fill()
    for (i, y) in [660, 540, 420, 300].enumerated() {
        let isNew = i == 1
        (isNew ? NSColor(srgbRed: 0.93, green: 0.49, blue: 0.16, alpha: 1)
               : NSColor(srgbRed: 0.45, green: 0.63, blue: 0.62, alpha: 1)).setFill()
        box(300, CGFloat(y), 64, 64, 32).fill()
        box(404, CGFloat(y) + 16, isNew ? 320 : 260, 32, 16).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: URL(fileURLWithPath: "\(folder)/icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: URL(fileURLWithPath: "\(folder)/icon_\(size)x\(size)@2x.png"))
}
