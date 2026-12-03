import AppKit
import SwiftUI

/// Development-only scripted driver, active only when `ATELIER_DEBUG_DIR` is set.
///
/// Drop a `*.cmd` file into that directory; each line is one command:
///   appearance dark|light   prompt <text>   send   stop   newcanvas
///   model <id>   aspect <square|portrait|...>   count <n>   steps <n|auto>   seed <n|random>
///   dropdown model|aspect|count|advanced|none   viewer [index]   closeviewer
///   hover on|off   size <w> <h>   wait <seconds>   snap <name>   trash <filename suffix>   quit
/// Image input:
///   attach <path>   clearattach   mode restyle|edit   strength <0.05–0.95>   matchinput on|off
///   paste <path> (image data via a private pasteboard)   pastefile <path>   drop <path>   dropdata <path>
///   drophighlight on|off   editimage|restyleimage|addref [recent index]   reuse|sameseed [feed image index]
///   viewerpath <filename suffix>   state (prints the composer's input state)
///   click|rightclick <x> <y> (window points from the top-left)   escape   snapall <name> (includes menus)
/// Brand Kit (paths may be absolute or a recents filename suffix):
///   cutout <path>   vectorize <path>   brandkit <path> <name> (headless, default colours)
///   kitsheet <path>   kitname <name>   kitbg <#hex>   kitdark <#hex>   kitpadding <0.05–0.35>
///   kitcutout (the sheet's "Remove background first")   kitcreate   closesheet
///   guide (copies the prompt guide to a private pasteboard; prints its size)   toastoff
/// `snap` renders the app's own window (no screen-recording permission needed) to `<dir>/<name>.png`.
/// When a script finishes it is renamed to `*.done`.
@MainActor
enum DebugDriver {
    static func startIfRequested(model: AppModel) {
        guard let dir = ProcessInfo.processInfo.environment["ATELIER_DEBUG_DIR"], !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        Task {
            while true {
                try? await Task.sleep(for: .milliseconds(300))
                let files = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
                for f in files.sorted(by: { $0.path < $1.path }) where f.pathExtension == "cmd" {
                    let text = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
                    try? FileManager.default.moveItem(at: f, to: f.deletingPathExtension().appendingPathExtension("running"))
                    var log = ""
                    for line in text.split(separator: "\n") {
                        log += await run(String(line), model: model, dir: url) + "\n"
                    }
                    let done = f.deletingPathExtension().appendingPathExtension("done")
                    try? FileManager.default.removeItem(at: done)
                    try? log.write(to: done, atomically: true, encoding: .utf8)
                    try? FileManager.default.removeItem(at: f.deletingPathExtension().appendingPathExtension("running"))
                }
            }
        }
    }

    private static func run(_ line: String, model: AppModel, dir: URL) async -> String {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard let cmd = parts.first else { return "" }
        let arg = parts.count > 1 ? parts[1] : ""
        switch cmd {
        case "appearance":
            NSApp.appearance = arg == "dark" ? NSAppearance(named: .darkAqua) : arg == "light" ? NSAppearance(named: .aqua) : nil
        case "prompt": model.prompt = arg
        case "send": model.submit()
        case "stop": model.stopAll()
        case "newcanvas": model.newCanvas()
        case "model": model.selectedModelID = arg
        case "aspect": if let a = AspectRatio(rawValue: arg) { model.aspect = a }
        case "count": model.count = Int(arg) ?? 1
        case "steps": model.steps = Int(arg)
        case "seed": model.fixedSeed = Int(arg)
        case "negative": model.negativePrompt = arg
        case "dropdown":
            model.openDropdown = switch arg {
            case "model": .model
            case "aspect": .aspect
            case "count": .count
            case "advanced": .advanced
            case "strength": .strength
            default: nil
            }
        case "viewer":
            let imgs = model.turns.flatMap { t in t.images.map { model.record(for: $0, in: t) } }
            let i = Int(arg) ?? 0
            model.viewer = i < imgs.count ? imgs[i] : model.recents.first
        case "closeviewer": model.viewer = nil
        case "viewerpath":
            guard let r = model.recents.first(where: { $0.path.hasSuffix(arg) }) else { return "viewerpath: none" }
            model.viewer = r
        case "attach": model.addAttachments([arg])
        case "clearattach": model.attachments = []
        case "mode": if let m = InputMode(rawValue: arg) { model.inputMode = m }
        case "strength": model.strength = min(max(Double(arg) ?? 0.6, 0.05), 0.95)
        case "matchinput": model.matchInputSize = arg != "off"
        case "drophighlight": model.isDropTargeted = arg == "on"
        case "paste", "pastefile":
            // A private pasteboard so the user's clipboard is left alone.
            let pb = NSPasteboard(name: NSPasteboard.Name("atelier.debug"))
            pb.clearContents()
            if cmd == "pastefile" {
                pb.writeObjects([URL(fileURLWithPath: arg) as NSURL])
            } else if let data = try? Data(contentsOf: URL(fileURLWithPath: arg)) {
                pb.setData(data, forType: .png)
            }
            let ok = model.attachFromPasteboard(pb)
            pb.releaseGlobally()
            return "\(cmd): \(ok ? "attached" : "not handled")"
        case "drop":
            return "drop: \(model.handleDrop([NSItemProvider(object: URL(fileURLWithPath: arg) as NSURL)]))"
        case "dropdata":
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: arg)) else { return "dropdata: unreadable" }
            return "dropdata: \(model.handleDrop([NSItemProvider(item: data as NSData, typeIdentifier: "public.png")]))"
        case "editimage", "restyleimage", "addref":
            let i = Int(arg) ?? 0
            guard i < model.recents.count else { return "\(cmd): no recent \(i)" }
            let path = model.recents[i].path
            switch cmd {
            case "editimage": model.useImage(path, as: .edit)
            case "restyleimage": model.useImage(path, as: .restyle)
            default: model.addReference(path)
            }
        case "reuse", "sameseed":
            let imgs = model.turns.flatMap { t in t.images.map { model.record(for: $0, in: t) } }
            let i = Int(arg) ?? 0
            guard i < imgs.count else { return "\(cmd): no image \(i)" }
            if cmd == "reuse" { model.reusePrompt(imgs[i]) } else { model.rerunSameSeed(imgs[i]) }
        case "state":
            return """
                state: model=\(model.selectedModelID) stashed=\(model.stashedModelID ?? "-") mode=\(model.inputMode.rawValue) \
                strength=\(model.strength) match=\(model.matchInputSize) attachments=\(model.attachments.map(\.path)) \
                used=\(model.usedAttachments.count) note=\(model.modelNote ?? "-") picker=\(model.pickerModels.map(\.id)) \
                placeholder=\(model.composerPlaceholder)
                """
        case "trash":
            if let r = model.recents.first(where: { $0.path.hasSuffix(arg) }) { model.moveToTrash(r.path) }
            else { return "trash: no recent matching \(arg)" }
        case "hover": model.debugForceHover = arg == "on"
        case "size":
            let n = arg.split(separator: " ").compactMap { Double($0) }
            if n.count == 2, let w = mainWindow {
                w.setFrame(NSRect(x: 80, y: 80, width: n[0], height: n[1]), display: true)
            }
        case "wait":
            try? await Task.sleep(for: .seconds(Double(arg) ?? 1))
        case "snap":
            try? await Task.sleep(for: .milliseconds(450))
            return snapshot(to: dir.appendingPathComponent(arg.isEmpty ? "snap" : arg).appendingPathExtension("png"))
        case "dump":
            guard let v = mainWindow?.contentView?.superview else { return "no window" }
            var out = ""
            func walk(_ v: NSView, _ d: Int) {
                guard d < Int(arg) ?? 7 else { return }
                out += String(repeating: "  ", count: d) + "\(type(of: v)) \(v.frame)\n"
                v.subviews.forEach { walk($0, d + 1) }
            }
            walk(v, 0)
            return out
        case "click", "rightclick":
            // Posted (not sent) so the context menu's tracking loop doesn't block this script.
            let n = arg.split(separator: " ").compactMap { Double($0) }
            guard n.count == 2, let w = mainWindow, let content = w.contentView else { return "rightclick: bad args" }
            let p = NSPoint(x: n[0], y: content.bounds.height - n[1])
            let types: [NSEvent.EventType] = cmd == "click" ? [.leftMouseDown, .leftMouseUp] : [.rightMouseDown, .rightMouseUp]
            for type in types {
                if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    NSApp.postEvent(e, atStart: false)
                }
            }
        case "escape":
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: mainWindow?.windowNumber ?? 0, context: nil, characters: "\u{1b}",
                                        charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
                NSApp.postEvent(e, atStart: false)
            }
        case "snapall":
            try? await Task.sleep(for: .milliseconds(450))
            return snapshotAll(to: dir.appendingPathComponent(arg.isEmpty ? "snapall" : arg).appendingPathExtension("png"))
        case "cutout":
            guard let path = resolve(arg, model) else { return "cutout: no image \(arg)" }
            guard let out = await model.cutOut(path) else {
                return "cutout: failed — \(model.turns.last?.action?.error ?? "?")"
            }
            let method = AppModel.readSidecar(for: out)?.method ?? "?"
            return "cutout(\(method)): \(out)"
        case "vectorize":
            guard let path = resolve(arg, model) else { return "vectorize: no image \(arg)" }
            model.exportSVG(path)
            await waitUntil(20) { model.toast?.style != .busy }
            return "vectorize: \(model.toast?.title ?? "-") \(model.toast?.revealPath ?? model.toast?.detail ?? "")"
        case "brandkit":
            // "<path> <name>": the path ends at its extension.
            guard let r = arg.range(of: ".png "), let path = resolve(String(arg[..<r.upperBound]).trimmingCharacters(in: .whitespaces), model)
            else { return "brandkit: usage brandkit <path.png> <name>" }
            model.openBrandKit(path)
            guard let d = model.brandKitDraft else { return "brandkit: unavailable (\(model.brandServerHelp ?? "?"))" }
            d.name = String(arg[r.upperBound...])
            await waitUntil(10) { !d.loadingPalette }
            model.createBrandKit(d)
            await waitUntil(60) { !d.creating }
            if let e = d.error { return "brandkit: error \(e)" }
            return "brandkit: \(model.toast?.revealPath ?? "-") preview=\(model.viewer?.path ?? "-")"
        case "kitsheet":
            guard let path = resolve(arg, model) else { return "kitsheet: no image \(arg)" }
            model.openBrandKit(path)
            await waitUntil(10) { !(model.brandKitDraft?.loadingPalette ?? false) }
            let d = model.brandKitDraft
            return "kitsheet: palette=\(d?.palette ?? []) bg=\(d?.background ?? "-") dark=\(d?.darkBackground ?? "-") transparent=\(d?.isTransparent ?? false)"
        case "kitname": model.brandKitDraft?.name = arg
        case "kitbg": model.brandKitDraft?.setBackground(arg)
        case "kitdark": model.brandKitDraft?.setDark(arg)
        case "kitpadding": model.brandKitDraft?.padding = min(max(Double(arg) ?? 0.18, 0.05), 0.35)
        case "kitcutout":
            guard let d = model.brandKitDraft else { return "kitcutout: no sheet" }
            model.cutOutMark(for: d)
            await waitUntil(20) { !d.removingBackground && !d.loadingPalette }
            return "kitcutout: mark=\(d.markPath) transparent=\(d.isTransparent) palette=\(d.palette)"
        case "kitcreate":
            guard let d = model.brandKitDraft else { return "kitcreate: no sheet" }
            model.createBrandKit(d)
            await waitUntil(60) { !d.creating }
            return "kitcreate: \(d.error ?? model.toast?.revealPath ?? "-")"
        case "closesheet": model.brandKitDraft = nil
        case "toastoff": model.dismissToast()
        case "guide":
            let pb = NSPasteboard(name: NSPasteboard.Name("atelier.debug"))
            let ok = PromptGuide.copy(to: pb)
            let n = pb.string(forType: .string)?.count ?? 0
            pb.releaseGlobally()
            return "guide: \(ok ? "copied \(n) chars" : "not found")"
        case "quit": NSApp.terminate(nil)
        default: return "unknown: \(line)"
        }
        return "ok: \(line)"
    }

    /// An absolute path, or the newest recent whose path ends with `arg`.
    private static func resolve(_ arg: String, _ model: AppModel) -> String? {
        if arg.hasPrefix("/") { return FileManager.default.fileExists(atPath: arg) ? arg : nil }
        return model.recents.first { $0.path.hasSuffix(arg) }?.path
    }

    private static func waitUntil(_ seconds: Double, _ done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private static var mainWindow: NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.canBecomeMain && $0.contentView != nil }
    }

    private typealias WindowListCreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// Captures our own window through the window server (includes Liquid Glass / backdrop
    /// effects, which `cacheDisplay` can't render). The symbol is looked up at runtime because
    /// it is no longer exposed in the SDK; an app may capture its own windows without
    /// screen-recording permission.
    private static func windowServerImage(_ win: NSWindow) -> CGImage? {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let fn = unsafeBitCast(sym, to: WindowListCreateImage.self)
        // kCGWindowListOptionIncludingWindow = 1 << 3; boundsIgnoreFraming = 1 | bestResolution = 1 << 3
        return fn(.null, 1 << 3, UInt32(win.windowNumber), 1 | (1 << 3))?.takeRetainedValue()
    }

    private typealias WindowListCreateImageFromArray = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?

    /// Like `snapshot`, but composites every on-screen window of this process (menus included).
    private static func snapshotAll(to url: URL) -> String {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray"),
              let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return "snapall failed: no symbol" }
        let pid = ProcessInfo.processInfo.processIdentifier
        var ids = info.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }
            .compactMap { $0[kCGWindowNumber as String] as? UInt32 }
        // Without screen-recording permission the window list can come back empty; our own visible
        // windows (sheets, open menus) are enough.
        if ids.isEmpty { ids = NSApp.windows.filter(\.isVisible).map { UInt32($0.windowNumber) } }
        guard !ids.isEmpty, let win = mainWindow else { return "snapall failed: no windows" }
        // Pad the main window's bounds so a menu poking out still shows. CG coordinates: top-left origin.
        let screenH = NSScreen.screens.first?.frame.height ?? 0
        let f = win.frame
        let rect = CGRect(x: f.minX, y: screenH - f.maxY, width: f.width, height: f.height).insetBy(dx: -40, dy: -40)
        // A CFArray of raw CGWindowIDs (no retain callbacks), as the API expects.
        var raw = ids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        guard let array = raw.withUnsafeMutableBufferPointer({ CFArrayCreate(nil, $0.baseAddress, $0.count, nil) })
        else { return "snapall failed: array" }
        let fn = unsafeBitCast(sym, to: WindowListCreateImageFromArray.self)
        guard let cg = fn(rect, array, 1 << 3)?.takeRetainedValue(),
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
            return "snapall failed: capture"
        }
        do { try png.write(to: url) } catch { return "snapall failed: \(error)" }
        return "snapall(\(ids.count) windows): \(url.path)"
    }

    private static func snapshot(to url: URL) -> String {
        guard let win = mainWindow, let view = win.contentView?.superview ?? win.contentView else {
            return "snap failed: no window"
        }
        if let cg = windowServerImage(win), cg.width > 10 {
            let rep = NSBitmapImageRep(cgImage: cg)
            if let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil {
                return "snap(ws): \(url.path)"
            }
        }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "snap failed: rep" }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return "snap failed: png" }
        do {
            try png.write(to: url)
            return "snap: \(url.path)"
        } catch {
            return "snap failed: \(error)"
        }
    }
}
