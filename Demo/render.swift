// Run from the project root: swift Demo/render.swift
import AppKit
import AVFoundation
import CoreText

let width = 1600, height = 900, fps: Int32 = 30
let duration = 36.0
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let destination = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
    ?? root.appendingPathComponent("Demo/codex-quota-watcher.mp4")
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let bitmapFormat = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
let ink = color(0x202237), muted = color(0x5B5B70), accent = color(0x634AC2)
let white = color(0xffffff), paper = color(0xf7f6f3)
typealias Point = CGPoint

func smooth(_ t: Double) -> Double {
    let u = min(1, max(0, t))
    return u * u * (3 - 2 * u)
}
func ramp(_ time: Double, _ start: Double, _ length: Double) -> Double {
    smooth((time - start) / length)
}

struct Canvas {
    let c: CGContext

    func layer(_ draw: () -> Void) {
        c.saveGState()
        draw()
        c.restoreGState()
    }
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ fill: CGColor) {
        c.setFillColor(fill)
        c.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h),
                         cornerWidth: r, cornerHeight: r, transform: nil))
        c.fillPath()
    }
    func line(_ x: CGFloat, _ y: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ stroke: CGColor, _ weight: CGFloat = 1) {
        c.setStrokeColor(stroke)
        c.setLineWidth(weight)
        c.move(to: Point(x: x, y: y))
        c.addLine(to: Point(x: x2, y: y2))
        c.strokePath()
    }
    func dot(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ fill: CGColor) {
        c.setFillColor(fill)
        c.fillEllipse(in: CGRect(x: x-radius, y: y-radius, width: 2*radius, height: 2*radius))
    }
    func text(_ s: String, _ x: CGFloat, _ top: CGFloat, _ size: CGFloat, _ fill: CGColor = ink,
              _ weight: NSFont.Weight = .regular, mono: Bool = false) {
        let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(cgColor: fill)!]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        layer {
            c.translateBy(x: x, y: top + font.ascender)
            c.scaleBy(x: 1, y: -1)
            c.textMatrix = .identity
            c.textPosition = .zero
            CTLineDraw(line, c)
        }
    }
    func image(_ image: CGImage, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
        layer {
            c.translateBy(x: x, y: y+h)
            c.scaleBy(x: 1, y: -1)
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }
    func gradient(_ colors: [CGColor], _ from: Point, _ to: Point) {
        let gradient = CGGradient(colorsSpace: srgb, colors: colors as CFArray, locations: nil)!
        c.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    func ring(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ percent: Int) {
        dot(x, y, r, color(0x757582))
        dot(x, y, r-2.8, color(0x333343))
        c.setLineWidth(2.8)
        c.setStrokeColor(white)
        c.addArc(center: Point(x: x, y: y), radius: r-1.4, startAngle: -.pi/2,
                 endAngle: -.pi/2 + 2 * .pi * CGFloat(percent)/100, clockwise: false)
        c.strokePath()
        let value = "\(percent)%"
        text(value, x - (percent < 10 ? 8 : 12), y-7.5, 12, white, .bold)
    }
    func pointer(_ pos: Point, click: Double? = nil) {
        layer {
            c.translateBy(x: pos.x, y: pos.y)
            if let click, (0..<1).contains(click) {
                c.setStrokeColor(color(0x7862dc, 1-click))
                c.setLineWidth(3)
                let r = CGFloat(8 + click*21)
                c.strokeEllipse(in: CGRect(x: -r, y: -r, width: 2*r, height: 2*r))
            }
            c.move(to: .zero)
            for p in [Point(x: 2, y: 24), Point(x: 8, y: 18), Point(x: 14, y: 29),
                      Point(x: 19, y: 26), Point(x: 13, y: 16), Point(x: 23, y: 16)] { c.addLine(to: p) }
            c.closePath()
            c.setFillColor(color(0x242436)); c.setStrokeColor(white); c.setLineWidth(1.8)
            c.drawPath(using: .fillStroke)
        }
    }
}

let desktopWidth = 1000, desktopHeight = 586
func bitmap(_ w: Int, _ h: Int, draw: (Canvas) -> Void) -> CGImage {
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                      space: srgb, bitmapInfo: bitmapFormat)!
    c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1)
    draw(Canvas(c: c))
    return c.makeImage()!
}

// A small set of cubic curves builds the desktop wallpaper. It is rendered once.
let wallpaper = bitmap(desktopWidth, desktopHeight) { d in
    d.gradient([color(0x302859), color(0x72639b), color(0xc7aecb)], Point(x: 80, y: 0), Point(x: 830, y: 586))
    func wave(_ start: CGFloat, _ bend: CGFloat, _ end: CGFloat, _ shades: [CGColor]) {
        d.layer {
            let c = d.c
            c.move(to: Point(x: 0, y: start))
            c.addCurve(to: Point(x: 1000, y: end), control1: Point(x: 470, y: start+bend),
                       control2: Point(x: 570, y: end-bend))
            c.addLine(to: Point(x: 1000, y: 590)); c.addLine(to: Point(x: 0, y: 590)); c.closePath(); c.clip()
            d.gradient(shades, Point(x: 270, y: start-80), Point(x: 770, y: end+260))
        }
    }
    wave(355, -250, 10, [color(0xd7b8be), color(0x957cae), color(0x514777)])
    wave(400, -255, 24, [color(0xf1cec7), color(0xbd9eb9), color(0x756194)])
    wave(478, -310, 93, [color(0x9782af), color(0x524675), color(0x393759)])
    wave(544, -244, 243, [color(0x473f70), color(0x35395b), color(0x505373)])
}

struct Chapter {
    let start: Double
    let name: String
    let heading: [String]
    let copy: [String]
    let detail: String
    let value: String
}
let chapters = [
    Chapter(start: 0, name: "查看额度", heading: ["菜单栏里的", "Codex 额度"], copy: ["圆环显示各周期中", "最低的剩余比例。", "点开菜单，查看额度和", "重置时间。"], detail: "当前限制周期", value: "5 小时额度"),
    Chapter(start: 6.5, name: "额度提醒", heading: ["低额度与", "恢复提醒"], copy: ["两个周期可分别设置阈值。", "降至阈值时提醒，", "回升后再提醒。"], detail: "示例提醒阈值", value: "10%"),
    Chapter(start: 14.5, name: "待处理会话", heading: ["还有哪些会话", "在等你？"], copy: ["打开「待处理会话」，", "查看原因。", "点击条目即可回到对应会话。"], detail: "当前待处理", value: "2 个会话"),
    Chapter(start: 22, name: "tmux 跳转", heading: ["点击通知", "回到 tmux"], copy: ["监视器定位会话所在的窗口，", "并选中对应的分屏面板。"], detail: "打开方式", value: "tmux 面板"),
    Chapter(start: 29, name: "桌面回退", heading: ["找不到面板时", "打开桌面会话"], copy: ["通过 codex:// 链接", "打开同一会话，", "可以直接接着处理。"], detail: "打开方式", value: "codex://threads/…")
]

let iconURL = root.appendingPathComponent("Assets/AppIcon.svg")
guard let nativeIcon = NSImage(contentsOf: iconURL),
      let icon = nativeIcon.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fatalError("Cannot load \(iconURL.path)")
}

func topBar(_ d: Canvas, quota: Int, clock: String, selected: Bool, app: String) {
    d.box(0, 0, 1000, 48, 0, color(0x282738, 0.88))
    d.text(app, 23, 12, 20, white, .semibold)
    d.text("文件     编辑     显示", 108, 14, 16, color(0xe9e6ef))
    if selected { d.box(727, 3, 53, 42, 8, color(0x7c768f, 0.6)) }
    d.ring(754, 24, 18, quota)
    // Wi-Fi and battery status are drawn at the same scale as the menu extra.
    d.layer {
        for r in [CGFloat(6), 11, 16] {
            d.c.setLineWidth(2.4); d.c.setStrokeColor(white)
            d.c.addArc(center: Point(x: 820, y: 32), radius: r, startAngle: -.pi*0.75, endAngle: -.pi*0.25, clockwise: false)
            d.c.strokePath()
        }
    }
    d.box(850, 16, 31, 15, 4, color(0xe4e3eb)); d.box(853, 19, 21, 9, 1, color(0x4f4d61))
    d.box(882, 20, 3, 7, 1, color(0xdcdbe3))
    d.text(clock, 910, 12, 18, white, .medium, mono: true)
}

func menu(_ d: Canvas, pending: Bool, hovered: Bool) {
    let x: CGFloat = 603, y: CGFloat = 54, w: CGFloat = 355
    d.layer {
        d.c.setShadow(offset: CGSize(width: 0, height: 6), blur: 18, color: color(0x232039, 0.25))
        d.box(x, y, w, 512, 13, color(0xf7f6fa, 0.98))
    }
    let left = x+20
    d.text("Codex 额度", left, y+12, 21, ink, .semibold)
    d.text("5 小时额度　剩余 \(pending ? 100 : 64)%", left, y+52, 21)
    d.text(pending ? "今天 19:00 重置" : "今天 14:00 重置", left, y+80, 17, muted)
    d.text("每周额度　剩余 82%", left, y+112, 21)
    d.text("星期五 09:00 重置", left, y+140, 17, muted)
    for offset in [175, 231, 350, 461] as [CGFloat] { d.line(x+11, y+offset, x+w-11, y+offset, color(0xd8d6df)) }
    d.text("重置卡　可用 1 张", left, y+189, 20)
    d.text(pending ? "上次更新于 今天 14:00" : "上次更新于 今天 09:41", left, y+242, 17, muted)
    d.text("立即刷新", left, y+274, 20)
    d.text("低额度提醒设置…", left, y+310, 20)
    if hovered { d.box(x+8, y+359, w-16, 34, 6, accent) }
    d.text(pending ? "待处理会话 · 2" : "待处理会话 · 暂无", left, y+364, 20, hovered ? white : ink)
    if pending { d.text("‹", x+w-32, y+360, 24, hovered ? white : ink) }
    d.text("登录时启动", left, y+415, 20)
    d.text("退出 Codex 额度监视器", left, y+474, 20)
}

func submenu(_ d: Canvas, highlighted: Bool) {
    d.layer {
        d.c.setShadow(offset: CGSize(width: 0, height: 4), blur: 13, color: color(0x29233e, 0.24))
        d.box(230, 405, 370, 102, 11, color(0xf8f7fb))
    }
    if highlighted { d.box(237, 412, 356, 38, 6, color(0xe3dcf4)) }
    d.text("修复导出逻辑", 251, 418, 20, ink, .medium)
    d.text("等待审批", 475, 421, 17, muted)
    d.line(247, 456, 584, 456, color(0xdfdce5))
    d.text("整理发布说明", 251, 468, 20, ink, .medium)
    d.text("等待回答", 475, 471, 17, muted)
}

func banner(_ d: Canvas, title: String, body: String, reveal: Double) {
    guard reveal > 0 else { return }
    d.layer {
        d.c.translateBy(x: (1-reveal)*405, y: 0)
        d.c.setAlpha(reveal)
        d.layer {
            d.c.setShadow(offset: CGSize(width: 0, height: 4), blur: 16, color: color(0x28213d, 0.22))
            d.box(538, 66, 442, 110, 20, color(0xf8f7fb, 0.97))
        }
        d.image(icon, 552, 88, 65, 65)
        d.text("Codex 额度监视器", 629, 77, 14, muted, .medium)
        d.text("现在", 922, 77, 14, muted)
        d.text(title, 629, 99, 22, ink, .semibold)
        d.text(body, 629, 132, 18, ink)
    }
}

func window(_ d: Canvas, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, title: String, dark: Bool) {
    let fill = dark ? color(0x242635) : color(0xfaf9fc)
    d.layer {
        d.c.setShadow(offset: CGSize(width: 0, height: 6), blur: 22, color: color(0x211d36, 0.33))
        d.box(x, y, w, h, 15, fill)
    }
    d.dot(x+23, y+23, 6, color(0xef756d)); d.dot(x+43, y+23, 6, color(0xeabe69))
    d.dot(x+63, y+23, 6, color(0x84bc8d)); d.text(title, x+91, y+10, 18, dark ? white : ink, .medium)
    d.line(x, y+45, x+w, y+45, dark ? color(0x464756) : color(0xdcd9e3))
}

func terminal(_ d: Canvas, highlight: Double) {
    window(d, x: 50, y: 100, w: 900, h: 400, title: "kitty   /   tmux", dark: true)
    d.text("❯ git status", 78, 176, 20, color(0xdcd7ed), .medium, mono: true)
    d.text("On branch main", 78, 215, 17, color(0x9d9aae), mono: true)
    d.text("working tree clean", 78, 244, 17, color(0x9d9aae), mono: true)
    d.box(375, 155, 563, 284, 5, color(0x9180ca, 0.45 + 0.55*highlight))
    d.box(378, 158, 557, 278, 3, color(0x2a2b3c))
    d.text("›  Codex", 401, 184, 22, color(0xdacbf9), .bold, mono: true)
    d.text("修复导出逻辑", 401, 231, 28, white, .semibold)
    d.text("需要审批才能运行以下命令", 401, 285, 20, color(0xd0cce0))
    d.text("$ swift test", 401, 325, 20, white, mono: true)
    d.text("›  允许一次", 401, 376, 20, color(0xdacbf9), .semibold)
    d.box(62, 453, 876, 33, 5, color(0x38384a))
    d.text("dev", 76, 460, 15, white, .bold, mono: true)
    d.text("1:shell", 144, 460, 15, color(0xc5bfd4), mono: true)
    d.box(249, 456, 159, 27, 4, color(0x8573b6))
    d.text("2:export*", 265, 460, 15, white, .bold, mono: true)
}

func workingWindow(_ d: Canvas) {
    window(d, x: 46, y: 201, w: 622, h: 251, title: "kitty   /   export-tool", dark: true)
    d.text("$ codex", 73, 275, 19, color(0xbab5cc), mono: true)
    d.text("›  修复导出逻辑", 73, 323, 25, white, .semibold)
    d.text("正在检查导出流程…", 73, 377, 20, color(0xcac4db))
}

func desktopClient(_ d: Canvas) {
    window(d, x: 65, y: 89, w: 870, h: 429, title: "Codex", dark: false)
    d.box(75, 147, 220, 360, 8, color(0xf0eef3))
    d.text("会话", 96, 175, 17, muted, .semibold)
    d.box(84, 219, 201, 44, 7, color(0xe2dbf3))
    d.text("整理发布说明", 96, 228, 19, ink, .medium)
    d.text("修复导出逻辑", 96, 282, 19, muted)
    d.text("整理发布说明", 328, 166, 31, ink, .semibold)
    d.box(467, 246, 429, 56, 14, color(0xeeeaf4))
    d.text("请整理这次更新的发布说明。", 485, 261, 20)
    d.text("Codex", 331, 330, 17, accent, .bold)
    d.text("发布说明已整理，包含额度提醒", 331, 367, 23)
    d.text("和待处理会话列表的改动。", 331, 402, 23)
}

func cursor(_ d: Canvas, at time: Double, from: Point, to: Point, start: Double, click: Double) {
    let p = ramp(time, start, click-start)
    d.pointer(Point(x: from.x+(to.x-from.x)*p, y: from.y+(to.y-from.y)*p), click: (time-click)/0.55)
}

func desktop(_ d: Canvas, chapter: Int, time t: Double) {
    d.image(wallpaper, 0, 0, 1000, 586)
    let quota = chapter == 0 ? 64 : chapter == 1 && t < 4.2 ? 8 : 82
    let open = (chapter == 0 && t >= 0.95) || (chapter == 2 && t >= 0.6)
    let app = chapter == 1 || chapter == 3 && t >= 2.45 ? "kitty" : chapter == 4 && t >= 2.45 ? "Codex" : "Finder"
    topBar(d, quota: quota, clock: chapter == 0 ? "09:41" : chapter == 1 && t < 4.2 ? "13:55" : "14:00",
           selected: open, app: app)
    switch chapter {
    case 0, 2:
        let pending = chapter == 2, opened = pending ? 0.6 : 0.95
        if open {
            d.layer {
                let p = ramp(t, opened, 0.25)
                d.c.setAlpha(p); d.c.translateBy(x: 0, y: (p-1)*12)
                menu(d, pending: pending, hovered: pending && t > 2.3)
            }
        }
        if pending && t > 2.3 {
            d.layer { d.c.setAlpha(ramp(t, 2.3, 0.25)); submenu(d, highlighted: t > 3.6) }
        }
        if t < opened+0.35 {
            cursor(d, at: t, from: Point(x: 520,y: 196), to: Point(x: 757,y: 27), start: 0.05, click: opened)
        } else {
            let q = ramp(t, opened+0.35, pending ? 1.35 : 1.0)
            let hover = Point(x: 757 + 81*q, y: 27 + (pending ? 406 : 118)*q)
            let move = pending ? ramp(t, 2.85, 0.75) : 0
            d.pointer(Point(x: hover.x+(463-hover.x)*move, y: hover.y+(436-hover.y)*move))
        }
    case 1:
        workingWindow(d)
        let low = t < 4.2
        let reveal = low ? ramp(t, 0.15, 0.35) * (1-ramp(t, 3.8, 0.35)) : ramp(t, 4.25, 0.4)
        banner(d, title: low ? "5 小时额度偏低" : "5 小时额度已恢复", body: low ? "当前剩余 8%" : "当前剩余 100%", reveal: reveal)
    default:
        let clicked = 2.45
        let p = ramp(t, clicked, 0.45)
        if p > 0 {
            d.layer {
                d.c.setAlpha(p)
                d.c.translateBy(x: 0, y: 15*(1-p))
                if chapter == 3 { terminal(d, highlight: ramp(t, clicked+0.15, 0.5)) } else { desktopClient(d) }
            }
        }
        banner(d, title: chapter == 3 ? "Codex 等待审批" : "Codex 本轮已完成",
               body: chapter == 3 ? "修复导出逻辑" : "整理发布说明", reveal: ramp(t, 0.05, 0.35)*(1-p))
        if t < clicked+0.4 {
            cursor(d, at: t, from: Point(x: 485,y: 310), to: Point(x: 790,y: 125), start: 1.0, click: clicked)
        }
    }
}

func frame(_ d: Canvas, at time: Double) {
    let index = chapters.lastIndex { time >= $0.start } ?? 0
    let chapter = chapters[index], local = time-chapter.start
    d.box(0, 0, 1600, 900, 0, paper)
    let margin: CGFloat = 28
    d.image(icon, margin-4, 10, 36, 36)
    d.text("Codex 额度监视器", margin+41, 15, 22, ink, .semibold)
    d.text("功能演示  /  示例数据", 1426, 19, 16, muted, .medium)
    d.line(margin, 55, CGFloat(width)-margin, 55, color(0xdad7d4))

    let enter = index == 0 ? 1 : ramp(local, 0, 0.32)
    d.layer {
        d.c.setAlpha(enter)
        d.c.translateBy(x: 0, y: 9*(1-enter))
        d.text(chapter.name, margin, 238, 17, accent, .semibold)
        for (i, title) in chapter.heading.enumerated() {
            d.text(title, margin-2, 275+CGFloat(i)*46, 38, ink, .bold)
        }
        for (i, line) in chapter.copy.enumerated() {
            d.text(line, margin, 398+CGFloat(i)*29, 18, muted)
        }
        let ruleY = 398 + CGFloat(chapter.copy.count)*29 + 27
        d.line(margin, ruleY, 249, ruleY, color(0xdad7d4))
        let isQuota = index == 1
        d.text(isQuota ? "5 小时额度剩余 · 阈值 10%" : chapter.detail, margin, ruleY+20, 15, muted, .medium)
        let value = isQuota ? (local < 4.2 ? "8%" : "100%") : chapter.value
        d.text(value, margin-1, ruleY+47, isQuota ? 36 : (index == 4 ? 22 : 27),
               isQuota && local < 4.2 ? color(0xa15135) : ink, .semibold, mono: isQuota || index == 4)
    }

    let desktopX: CGFloat = 292, desktopY: CGFloat = 72
    let stageWidth = CGFloat(width) - margin - desktopX
    let scale = stageWidth / CGFloat(desktopWidth)
    let stage = CGRect(x: desktopX, y: desktopY, width: stageWidth, height: CGFloat(desktopHeight)*scale)
    d.layer {
        d.c.setShadow(offset: CGSize(width: 0, height: 4), blur: 12, color: color(0x403b58, 0.17))
        d.box(stage.minX-2, stage.minY-2, stage.width+4, stage.height+4, 20, white)
    }
    d.layer {
        d.c.addPath(CGPath(roundedRect: stage, cornerWidth: 18, cornerHeight: 18, transform: nil))
        d.c.clip()
        d.c.translateBy(x: stage.minX, y: stage.minY)
        d.c.scaleBy(x: scale, y: scale)
        desktop(d, chapter: index, time: local)
    }

    let segment: CGFloat = 172, gap: CGFloat = 14
    let navWidth = CGFloat(chapters.count)*(segment+gap)-gap
    let navLeft = (CGFloat(width)-navWidth)/2, navTop = stage.maxY+24
    for (i, scene) in chapters.enumerated() {
        let x = navLeft + CGFloat(i)*(segment+gap)
        let end = i+1 < chapters.count ? chapters[i+1].start : duration
        let progress = CGFloat(min(1, max(0, (time-scene.start)/(end-scene.start))))
        d.box(x, navTop, segment, 2, 1, color(0xdedbd9))
        d.box(x, navTop, segment*progress, 2, 1, i == index ? accent : color(0xa398bd))
        d.text(scene.name, x, navTop+8, 16, i == index ? accent : muted, i == index ? .semibold : .regular)
    }
}

struct RenderError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

func render(to output: URL) throws {
    let fm = FileManager.default
    let scratch = output.deletingLastPathComponent().appendingPathComponent(".render-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: scratch) }
    let temporary = scratch.appendingPathComponent("video.mp4")
    let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
    writer.shouldOptimizeForNetworkUse = true
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_500_000,
            AVVideoExpectedSourceFrameRateKey: fps, AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoAllowFrameReorderingKey: false]
    ])
    input.mediaTimeScale = 600
    let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferCGImageCompatibilityKey as String: true, kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
    ])
    guard writer.canAdd(input) else { throw RenderError("H.264 video input unavailable") }
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? RenderError("Cannot start encoder") }
    writer.startSession(atSourceTime: .zero)
    guard let pool = adapter.pixelBufferPool else { throw RenderError("Pixel buffer pool unavailable") }
    for i in 0..<Int(duration*Double(fps)) {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? RenderError("Encoder stopped") }
            Thread.sleep(forTimeInterval: 0.002)
        }
        try autoreleasepool {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
                throw RenderError("Cannot allocate frame \(i)")
            }
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw RenderError("Cannot lock frame") }
            do {
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                guard let c = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: srgb,
                    bitmapInfo: bitmapFormat) else { throw RenderError("Cannot draw frame") }
                c.translateBy(x: 0, y: CGFloat(height)); c.scaleBy(x: 1, y: -1)
                frame(Canvas(c: c), at: Double(i)/Double(fps))
            }
            guard adapter.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: fps)) else {
                throw writer.error ?? RenderError("Cannot append frame \(i)")
            }
        }
    }
    writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: fps))
    input.markAsFinished()
    let finished = DispatchSemaphore(value: 0)
    writer.finishWriting { finished.signal() }
    finished.wait()
    guard writer.status == .completed else { throw writer.error ?? RenderError("Cannot finish movie") }
    if fm.fileExists(atPath: output.path) { _ = try fm.replaceItemAt(output, withItemAt: temporary) }
    else { try fm.moveItem(at: temporary, to: output) }
}

do {
    try render(to: destination)
    print(destination.path)
} catch {
    FileHandle.standardError.write(Data(("Render failed: " + error.localizedDescription + "\n").utf8))
    exit(1)
}
