import AppKit
import UniformTypeIdentifiers

// Bildfehler markieren (ui/MARKIEREN.md), developer mode only: B in the output window, ⌃⌥B from anywhere, the status item,
// the menu Entwickler and the bridge command `mark`. At the press everything is taken at once, before any window: the time,
// the running recording's frames of the last 10 s (by their arrival times), stand, settings, the numbers, and the output
// and the source picture as PNGs. Then a small glass panel asks what was wrong and how much it matters; ⏎ saves, Esc saves
// without text. One JSON line per mark in <recFolder>/marks.jsonl, the pictures in <recFolder>/marks/<time>/.
// A press while the panel is open makes no second mark: the panel comes forward and the picture says so.

/// UserDefaults `devMode`: on unless switched off (menu Entwickler).
var devMode: Bool {
    get { prefs.object(forKey: "devMode") as? Bool ?? true }
    set { prefs.set(newValue, forKey: "devMode") }
}
let marker = Marker()

final class Marker: NSObject {
    /// One mark: its fields (the JSON line) and the pictures still being written.
    final class Mark {
        var fields: [String: Any]
        let folder: String, group = DispatchGroup()
        init(_ fields: [String: Any], folder: String) { self.fields = fields; self.folder = folder }
    }
    private(set) var open: MarkPanel?
    private var openMark: Mark?
    private var counted: (key: String, count: Int)?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(quitting), name: NSApplication.willTerminateNotification, object: nil)
    }

    private static func format(_ f: String) -> DateFormatter { let d = DateFormatter(); d.dateFormat = f; d.locale = Locale(identifier: "en_US_POSIX"); return d }
    private static let folderName = format("yyyyMMdd_HHmmss"), clock = format("HH:mm:ss"), day = format("yyyy-MM-dd")
    private static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.timeZone = .current; return f }()

    func mark() {
        guard devMode else { return }
        if let open {
            open.makeKeyAndOrderFront(nil)
            showToast("Still writing the last flag", seconds: 1)
            print("Mark: the panel is still open, no second mark")
            return
        }
        let date = Date(), now = CACurrentMediaTime(), folder = recFolder
        var dir = folder + "/marks/" + Marker.folderName.string(from: date), n = 2
        while FileManager.default.fileExists(atPath: dir) { dir = folder + "/marks/" + Marker.folderName.string(from: date) + "_\(n)"; n += 1 }
        do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) } catch {
            showToast("Markieren: \(folder) nicht beschreibbar"); print("Mark: cannot write \(dir)"); return
        }
        func ms(_ s: Double) -> NSDecimalNumber { decimal(s, 3) }
        var rec: Any = NSNull()
        if let r = recording {
            let w = Recording.window(10, now: now)
            rec = ["path": r.path, "firstFrame": (w?.first as Any?) ?? NSNull(), "lastFrame": (w?.last as Any?) ?? NSNull(),
                   "fromSec": (w.map { ms($0.from) } as Any?) ?? NSNull(), "toSec": (w.map { ms($0.to) } as Any?) ?? NSNull()] as [String: Any]
        }
        let id = (dir as NSString).lastPathComponent
        let m = Mark(["id": id, "time": Marker.iso.string(from: date), "recording": rec, "stand": ["name": stand, "note": standNote],
                      "settings": ["mode": currentMode(), "fps": targetFps, "lag": currentLag(), "protect": renderer.protectStatic,
                                   "overlay": overlayLevel.rawValue, "preset": currentPreset() ?? "eigene"] as [String: Any],
                      "metrics": controlUI?.measured(drain: false) ?? [:], "text": "", "severity": NSNull(),
                      "screens": ["out": NSNull(), "src": NSNull()]], folder: folder)
        // The pictures: the source frame now, the output's next new picture (a refresh later) as it went to the display.
        let src = pipeline.latest.map { renderer.image(a: $0, b: $0, motion: nil, t: -1).pixels }
        if let src { write(src, as: "src", of: m, dir: dir) }
        if outputRunning {
            m.group.enter()
            final class Once { var done = false }
            let once = Once()
            renderer.grabNextPicture { bytes in
                DispatchQueue.main.async { [self] in
                    guard !once.done else { return }
                    once.done = true
                    if let p = open, openMark === m { p.show(bytes) }
                    write(bytes, as: "out", of: m, dir: dir); m.group.leave()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard !once.done else { return }
                once.done = true; renderer.grabNextPicture(nil)
                print("Mark: no new output picture within 0.5 s, out.png left out"); m.group.leave()
            }
        }
        showToast("Flagged", seconds: 1)
        let meta = Marker.clock.string(from: date) + (recording != nil ? " · letzte 10 s" : "")
        let panel = MarkPanel(meta: meta, hint: recording == nil ? "Keine Aufnahme lief — nur Standbild gespeichert" : nil)
        if let src { panel.show(src) }
        panel.onSave = { [weak self] text, severity in self?.save(m, text: text, severity: severity) }
        open = panel; openMark = m
        panel.present()
        print("Mark \(id): \(String(describing: rec)), pictures in \(dir)")
        controlUI?.changed(save: false)
    }

    private func write(_ bytes: [UInt8], as key: String, of m: Mark, dir: String) {
        m.group.enter()
        let path = dir + "/\(key).png"
        DispatchQueue.global(qos: .utility).async {
            let ok = writePNG(bytes, to: path)
            DispatchQueue.main.async {
                if ok, var s = m.fields["screens"] as? [String: Any] { s[key] = path; m.fields["screens"] = s } else if !ok { print("Mark: could not write \(path)") }
                m.group.leave()
            }
        }
    }

    private func save(_ m: Mark, text: String, severity: Int?) {
        open?.orderOut(nil); open = nil; openMark = nil
        m.fields["text"] = text; m.fields["severity"] = severity ?? NSNull()
        if outputRunning, !outputInPreview { window.makeKeyAndOrderFront(nil) }  // the keys go back to the output
        else if outputInPreview { controlUI?.controlWindow.makeKeyAndOrderFront(nil) }  // or to the control window
        m.group.notify(queue: .main) { [self] in append(m) }
    }
    private func append(_ m: Mark) {
        let path = m.folder + "/marks.jsonl"
        guard let data = try? JSONSerialization.data(withJSONObject: m.fields, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let h = FileHandle(forWritingAtPath: path) else { showToast("Markierung: \(path) nicht beschreibbar"); return }
        h.seekToEndOfFile(); h.write(data + Data("\n".utf8)); try? h.close()
        counted = nil
        print("Mark \(m.fields["id"] ?? "?") saved to \(path): severity \(m.fields["severity"] ?? "-"), text \"\(m.fields["text"] ?? "")\"")
        controlUI?.changed(save: false)
    }
    /// Quit with the panel open: saved with what is typed so far (pictures as far as written).
    @objc private func quitting() {
        guard let p = open, let m = openMark else { return }
        m.fields["text"] = p.typed; m.fields["severity"] = p.severity ?? NSNull()
        open = nil; openMark = nil
        append(m)
    }

    /// Marks saved today (local date) in the current folder (BRIDGE `marks`); the file is read again after each save.
    func today() -> Int {
        let day = Marker.day.string(from: Date()), key = recFolder + "|" + day
        if let c = counted, c.key == key { return c.count }
        let text = (try? String(contentsOfFile: recFolder + "/marks.jsonl", encoding: .utf8)) ?? ""
        counted = (key, text.components(separatedBy: "\n").filter { $0.contains("\"time\":\"\(day)") }.count)
        return counted!.count
    }
}

/// The question after a mark: a small glass panel with the picture, a text field (focused) and a scale 1-10. Digits set
/// the scale while the text is empty (⌘ + digit always; 0 = 10), ⏎ saves, Esc saves without text.
final class MarkPanel: NSPanel, NSTextFieldDelegate {
    let field = NSTextField()
    let scale = NSSegmentedControl(labels: (1...10).map(String.init), trackingMode: .selectOne, target: nil, action: nil)
    private let picture = NSImageView()
    let hint: String?
    var onSave: ((String, Int?) -> Void)?

    init(meta: String, hint: String?) {
        self.hint = hint
        super.init(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        hidesOnDeactivate = false; isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)

        func label(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular, _ color: NSColor = .labelColor) -> NSTextField {
            let l = NSTextField(labelWithString: s); l.font = .systemFont(ofSize: size, weight: weight); l.textColor = color; return l
        }
        let rowW: CGFloat = 424, titleW = rowW - 160 - 14  // every row 424 pt; the titles beside the picture wrap in the rest
        func wrapping(_ l: NSTextField) -> NSTextField { l.lineBreakMode = .byWordWrapping; l.maximumNumberOfLines = 0; l.preferredMaxLayoutWidth = titleW; return l }
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true; picture.layer?.cornerRadius = 8; picture.layer?.masksToBounds = true
        picture.widthAnchor.constraint(equalToConstant: 160).isActive = true
        picture.heightAnchor.constraint(equalToConstant: 90).isActive = true
        var right: [NSView] = [label("Bildfehler markiert", 13, .semibold), label(meta, 11.5, .regular, .secondaryLabelColor)]
        if let hint { right.append(wrapping(label(hint, 11.5, .medium, .systemOrange))) }
        right.append(wrapping(label("Kurz beschreiben und einstufen, wie wichtig die Lösung ist.", 11.5, .regular, .secondaryLabelColor)))
        let titles = NSStackView(views: right); titles.orientation = .vertical; titles.alignment = .leading; titles.spacing = 4
        titles.setCustomSpacing(10, after: right[1])
        titles.widthAnchor.constraint(equalToConstant: titleW).isActive = true
        let top = NSStackView(views: [picture, titles]); top.alignment = .top; top.spacing = 14

        field.placeholderString = "Was hat gestört? z. B. Halo um die Figur beim Drehen"
        field.font = .systemFont(ofSize: 13); field.bezelStyle = .roundedBezel; field.delegate = self
        field.lineBreakMode = .byTruncatingTail
        scale.segmentDistribution = .fillEqually
        scale.selectedSegment = -1
        let ends = NSStackView(views: [label("1 kaum", 11, .regular, .secondaryLabelColor), NSView(), label("dringend 10", 11, .regular, .secondaryLabelColor)])
        let save = NSButton(title: "Speichern", target: self, action: #selector(saveClicked)); save.keyEquivalent = "\r"; save.bezelStyle = .push
        let help = label("Ziffern 1–9, 0 = 10 · beim Schreiben ⌘ + Ziffer · Esc ohne Text", 11, .regular, .tertiaryLabelColor)
        let bottom = NSStackView(views: [help, NSView(), save])
        let stack = NSStackView(views: [top, field, scale, ends, bottom])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 16, right: 18)
        stack.setCustomSpacing(4, after: scale)
        for v in [top, field, scale, ends, bottom] { v.widthAnchor.constraint(equalToConstant: rowW).isActive = true }

        let glass = NSGlassEffectView()
        glass.cornerRadius = 20
        glass.tintColor = NSColor(white: 0.08, alpha: 0.55)  // readable over a bright desktop, like the Glas theme
        glass.contentView = stack
        contentView = glass
        setContentSize(stack.fittingSize)
    }
    override var canBecomeKey: Bool { true }

    /// Fullscreen: centred on another display if there is one (the output stays direct), else over the output. Otherwise
    /// over the output (the preview) or on the control window's display.
    func present() {
        let control = controlUI?.controlWindow.screen
        let r: NSRect
        if isFullscreen, outputRunning, let s = NSScreen.screens.first(where: { $0 != window.screen }) { r = s.visibleFrame; level = .floating }
        else if outputRunning { r = window.frame; level = isFullscreen ? NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2) : .floating }
        else { r = (control ?? NSScreen.main ?? window.screen!).visibleFrame; level = .floating }
        setFrameOrigin(NSPoint(x: (r.midX - frame.width / 2).rounded(), y: (r.midY - frame.height / 2).rounded()))
        app.activate(ignoringOtherApps: true)  // ⌃⌥B from another app: the text field gets the keys
        makeKeyAndOrderFront(nil)
        makeFirstResponder(field)
    }
    func show(_ bytes: [UInt8]) { if let img = bgraImage(bytes) { picture.image = NSImage(cgImage: img, size: NSSize(width: 160, height: 90)) } }

    var typed: String { field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    var severity: Int? { scale.selectedSegment >= 0 ? scale.selectedSegment + 1 : nil }
    private func finish(keepText: Bool) {
        guard let done = onSave else { return }
        onSave = nil
        done(keepText ? typed : "", severity)
    }
    @objc private func saveClicked() { finish(keepText: true) }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { finish(keepText: true); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { finish(keepText: false); return true }
        return false
    }
    override func cancelOperation(_ sender: Any?) { finish(keepText: false) }

    private func pick(_ event: NSEvent) -> Bool {
        guard let c = event.charactersIgnoringModifiers, c.count == 1, let d = Int(c) else { return false }
        scale.selectedSegment = d == 0 ? 9 : d - 1
        return true
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option]).isEmpty, typed.isEmpty, pick(event) { return }
        super.sendEvent(event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .option]) == .command, pick(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: Pictures (also the screenshots, main.swift)

/// A full-size BGRA picture (the renderer's) as an image.
func bgraImage(_ bytes: [UInt8]) -> CGImage? {
    var bytes = bytes
    return bytes.withUnsafeMutableBytes { p in  // makeImage copies the pixels
        CGContext(data: p.baseAddress, width: frameW, height: frameH, bitsPerComponent: 8, bytesPerRow: frameW * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
    }
}
func writePNG(_ bytes: [UInt8], to path: String) -> Bool {
    guard let image = bgraImage(bytes), let out = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(out, image, nil)
    return CGImageDestinationFinalize(out)
}
