import AppKit

// `Holler --ghost-pictures DIR` draws the overlay for a set of made-up text boxes into PNG files, without opening
// a window, so its look can be checked (by eye or by a script) on a Mac that someone is busy using.
struct GhostScene {
    let name: String
    let text: String
    var listening = true
    var existing = ""                // text already in the box, drawn before the caret
    var field: CGRect                // Cocoa coordinates inside a pretend 900 x 600 screen
    var caret: CGRect?
    var forceBubble = false
    var dark = false

    static let screen = CGRect(x: 0, y: 0, width: 900, height: 600)
    static let long = (1...12).map { _ in "I went out to the garden this morning and checked on the tomatoes." }.joined(separator: " ")
    static let all: [GhostScene] = {
        let top = CGRect(x: 60, y: 380, width: 520, height: 160), chat = CGRect(x: 60, y: 14, width: 520, height: 44)
        func caret(_ field: CGRect, afterWidth: CGFloat = 0) -> CGRect { CGRect(x: field.minX + 8 + afterWidth, y: field.maxY - 30, width: 0, height: 22) }
        return [
            GhostScene(name: "caret-short", text: "Testing Holler in the garden", field: top, caret: caret(top)),
            GhostScene(name: "caret-short-dark", text: "Testing Holler in the garden", field: top, caret: caret(top), dark: true),
            GhostScene(name: "caret-midline", text: "and the lettuce needs more water", existing: "The tomatoes are fine", field: top, caret: caret(top, afterWidth: 165)),
            GhostScene(name: "caret-long", text: long, field: top, caret: caret(top)),
            GhostScene(name: "caret-long-chat-box-at-screen-bottom", text: long, field: chat, caret: caret(chat)),
            GhostScene(name: "bubble-under-field", text: "Words appear here when no caret is available", field: top, caret: nil),
            GhostScene(name: "bubble-long", text: long, field: top, caret: nil),
            GhostScene(name: "bubble-field-at-screen-bottom", text: "Words appear here when no caret is available", field: chat, caret: nil),
            GhostScene(name: "notice", text: "Couldn't type here. Cmd+Ctrl+V pastes it.", listening: false, field: top, caret: caret(top), forceBubble: true),
            GhostScene(name: "listening-dot-only", text: "", field: top, caret: caret(top)),
        ]
    }()
    var layout: GhostLayout {
        GhostLayout.make(text: text, listening: listening, caret: caret, field: field, visible: GhostScene.screen, forceBubble: forceBubble)
    }
}

func drawGhostPictures(into directory: String) -> Int32 {
    _ = NSApplication.shared
    let out = URL(fileURLWithPath: directory, isDirectory: true)
    do { try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
    catch { fputs("Cannot create \(directory)\n", stderr); return 2 }
    var failed = 0
    for scene in GhostScene.all {
        let appearance = NSAppearance(named: scene.dark ? .darkAqua : .aqua)!
        var png: Data?
        appearance.performAsCurrentDrawingAppearance {
            let ghost = Ghost()
            let layout = scene.layout
            ghost.apply(layout, appearance: appearance)
            guard let overlay = ghost.picture(),
                  let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(GhostScene.screen.width), pixelsHigh: Int(GhostScene.screen.height),
                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: canvas) else { return }
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
            NSColor.windowBackgroundColor.setFill(); GhostScene.screen.fill()
            NSColor.textBackgroundColor.setFill(); NSBezierPath(roundedRect: scene.field, xRadius: 6, yRadius: 6).fill()
            NSColor.separatorColor.setStroke(); NSBezierPath(roundedRect: scene.field, xRadius: 6, yRadius: 6).stroke()
            if let caret = scene.caret {
                let font = NSFont.systemFont(ofSize: caret.height * 0.78)
                (scene.existing as NSString).draw(at: CGPoint(x: scene.field.minX + 8, y: caret.minY), withAttributes: [.font: font, .foregroundColor: NSColor.labelColor])
                NSColor.controlAccentColor.setFill(); CGRect(x: caret.minX, y: caret.minY, width: 1.5, height: caret.height).fill()
            }
            overlay.draw(in: layout.frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            png = canvas.representation(using: .png, properties: [:])
        }
        let file = out.appendingPathComponent(scene.name + ".png")
        if let png, (try? png.write(to: file)) != nil { print("drew \(file.lastPathComponent): \(scene.layout.frame.integral) \(scene.layout.bubble ? "bubble" : "caret")") }
        else { print("FAIL \(scene.name)"); failed += 1 }
    }
    return failed == 0 ? 0 : 1
}
