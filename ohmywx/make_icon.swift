// 生成 OhMyWx 应用图标（1024x1024 PNG）
import AppKit

let size = NSSize(width: 1024, height: 1024)
let img = NSImage(size: size, flipped: false) { rect in
    NSColor(calibratedRed: 0.027, green: 0.757, blue: 0.376, alpha: 1).setFill()
    let path = NSBezierPath(roundedRect: rect, xRadius: 220, yRadius: 220)
    path.fill()

    // 两个白色气泡（微信风格对话）
    func bubble(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, flip: Bool) {
        NSColor.white.setFill()
        let b = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h),
                             xRadius: h / 2.4, yRadius: h / 2.4)
        b.fill()
        // 小尾巴
        let t = NSBezierPath()
        if flip {
            t.move(to: NSPoint(x: x + w * 0.68, y: y + h - 4))
            t.line(to: NSPoint(x: x + w * 0.86, y: y + h + 60))
            t.line(to: NSPoint(x: x + w * 0.52, y: y + h - 4))
        } else {
            t.move(to: NSPoint(x: x + w * 0.32, y: y + 4))
            t.line(to: NSPoint(x: x + w * 0.14, y: y - 60))
            t.line(to: NSPoint(x: x + w * 0.48, y: y + 4))
        }
        t.close()
        t.fill()
        // 气泡里的眼睛点
        NSColor(calibratedRed: 0.027, green: 0.757, blue: 0.376, alpha: 1).setFill()
        let eyeY = y + h / 2 - 28
        for i in 0..<2 {
            NSBezierPath(ovalIn: NSRect(x: x + w / 2 - 78 + CGFloat(i) * 76,
                                        y: eyeY, width: 56, height: 56)).fill()
        }
    }
    bubble(250, 560, 560, 240, flip: false)   // 上方气泡
    bubble(214, 240, 560, 240, flip: true)    // 下方气泡（错位）
    return true
}

guard let tiff = img.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("icon render failed")
}
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print("icon -> \(CommandLine.arguments[1])")
