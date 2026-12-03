import AppKit
import SwiftUI

// MARK: - Model: Remove Background, Export SVG, Make Brand Kit (SPEC "Brand Kit (API 3)")

extension AppModel {
    /// Export SVG and Brand Kit run on the server and need API 3; Remove Background works offline.
    var canUseBrandServer: Bool { connection == .online && (health?.hasBrandKit ?? false) }

    /// Why the server-side brand actions are disabled (tooltip), or nil when they're available.
    var brandServerHelp: String? {
        guard !canUseBrandServer else { return nil }
        return connection == .online
            ? "Needs a newer Atelier server (API 3) — update it to export SVGs and brand kits"
            : "The Atelier server is offline"
    }

    /// What the menu bar's Brand Kit items act on: the open image, else the newest one in the feed, else
    /// the newest recent.
    var brandTarget: ImageRecord? {
        if let viewer { return viewer }
        for t in turns.reversed() {
            if let a = t.action {
                if a.kind == .cutout, let r = a.result { return recents.first { $0.path == r } ?? ImageRecord(path: r) }
                continue
            }
            if let img = t.images.last(where: { !t.trashedPaths.contains($0.path) }) { return record(for: img, in: t) }
        }
        return recents.first
    }

    // MARK: Remove Background

    func removeBackground(_ path: String) {
        Task { await cutOut(path) }
    }

    /// Cuts the image out (app-side), saves `<stem>-cutout.png` + sidecar in the images folder and shows
    /// it in the feed. Returns the cutout's path, or nil on failure (the feed turn shows why).
    @discardableResult
    func cutOut(_ path: String) async -> String? {
        guard !cutoutsInFlight.contains(path) else { return nil }
        cutoutsInFlight.insert(path)
        defer { cutoutsInFlight.remove(path) }
        viewer = nil
        openDropdown = nil
        let action = FeedAction(kind: .cutout, source: path)
        withAnimation(.smooth(duration: 0.35)) { turns.append(Turn(action: action)) }
        let dir = imagesDir
        let result = await Task.detached(priority: .userInitiated) {
            Result { try Self.writeCutout(source: path, into: dir) }
        }.value
        switch result {
        case .success(let (out, method)):
            action.detail = method.label
            action.result = out
            await refreshRecents()
            return out
        case .failure(let error):
            action.error = error.localizedDescription
            return nil
        }
    }

    /// Writes the cutout and its sidecar: the original's record (prompt, model, seed…) with
    /// `"mode": "cutout"`, `"inputs": [original]` and `"method"`.
    nonisolated static func writeCutout(source: String, into dir: URL) throws -> (String, BackgroundRemover.Method) {
        let start = Date()
        let src = URL(fileURLWithPath: source)
        let out = try BackgroundRemover.run(url: src)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let stem = src.deletingPathExtension().lastPathComponent
        var dest = dir.appendingPathComponent("\(stem)-cutout.png")
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(stem)-cutout-\(n).png")
            n += 1
        }
        try out.png.write(to: dest)
        let sidecarURL = src.deletingPathExtension().appendingPathExtension("json")
        var side = (try? Data(contentsOf: sidecarURL))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        side["path"] = dest.path
        side["mode"] = "cutout"
        side["inputs"] = [source]
        side["method"] = out.method.rawValue
        side["width"] = out.width
        side["height"] = out.height
        side["strength"] = NSNull()
        side["mask"] = NSNull()
        side["created"] = Date().timeIntervalSince1970
        // A decimal so the JSON says 0.1, not 0.10000000000000001.
        side["duration_s"] = NSDecimalNumber(string: String(format: "%.1f", Date().timeIntervalSince(start)))
        if side["prompt"] == nil { side["prompt"] = NSNull() }
        let json = try JSONSerialization.data(withJSONObject: side, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: dest.deletingPathExtension().appendingPathExtension("json"))
        return (dest.path, out.method)
    }

    // MARK: Export SVG

    func exportSVG(_ path: String) {
        guard canUseBrandServer else { NSSound.beep(); return }
        let name = URL(fileURLWithPath: path).lastPathComponent
        showToast(Toast(style: .busy, title: "Exporting SVG…", detail: name))
        Task {
            do {
                let r = try await api.vectorize(path, preset: "logo")
                let kb = r.bytes.map { " · \(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file))" } ?? ""
                showToast(Toast(style: .done, title: "SVG exported",
                                detail: URL(fileURLWithPath: r.svg).lastPathComponent + kb, revealPath: r.svg))
                // Scripted test runs leave the user's Finder alone.
                if ProcessInfo.processInfo.environment["ATELIER_DEBUG_DIR"] == nil { showInFinder(r.svg) }
            } catch {
                showToast(Toast(style: .error, title: "Couldn't export the SVG", detail: Self.message(error)))
            }
        }
    }

    // MARK: Brand Kit

    func openBrandKit(_ path: String) {
        guard canUseBrandServer else { NSSound.beep(); return }
        viewer = nil
        openDropdown = nil
        let draft = BrandKitDraft(markPath: path)
        brandKitDraft = draft
        loadPalette(for: draft)
    }

    /// Fetches colour suggestions for the draft's mark; prefills the colours unless the user (or a
    /// remembered brand) already chose them.
    func loadPalette(for draft: BrandKitDraft) {
        let path = draft.markPath
        draft.loadingPalette = true
        Task {
            let colors = (try? await api.palette(path, count: 6)) ?? []
            guard draft.markPath == path else { return }
            draft.loadingPalette = false
            draft.palette = colors
            if !draft.colorsChosen { draft.applySuggestedColors() }
        }
    }

    /// "Remove background first" in the sheet: cut the mark out and continue with the cutout.
    func cutOutMark(for draft: BrandKitDraft) {
        draft.removingBackground = true
        Task {
            if let out = await cutOut(draft.markPath) {
                draft.markPath = out
                draft.isTransparent = true
                loadPalette(for: draft)
            } else {
                draft.error = turns.last { $0.action?.source == draft.markPath }?.action?.error
                    ?? "Couldn't remove the background."
            }
            draft.removingBackground = false
        }
    }

    func createBrandKit(_ draft: BrandKitDraft) {
        guard draft.canCreate, canUseBrandServer else { NSSound.beep(); return }
        draft.creating = true
        draft.error = nil
        let name = draft.trimmedName
        var palette: [String] = []
        for c in Array(draft.palette.prefix(3)) + [draft.background] where !palette.contains(c) { palette.append(c) }
        let req = BrandKitRequest(name: name, mark: draft.markPath, background: draft.background,
                                  dark_background: draft.darkBackground, palette: palette,
                                  padding: (draft.padding * 100).rounded() / 100)
        Task {
            do {
                let r = try await api.brandKit(req)
                BrandMemory.save(.init(background: draft.background, dark: draft.darkBackground,
                                       padding: draft.padding), for: name)
                draft.creating = false
                brandKitDraft = nil
                let files = r.files.map { " · \($0.count) files" } ?? ""
                if let preview = r.preview {
                    let action = FeedAction(kind: .brandKit, source: draft.markPath)
                    action.detail = "\(name)\(files)"
                    action.revealPath = r.dir
                    action.result = preview
                    withAnimation(.smooth(duration: 0.35)) { turns.append(Turn(action: action)) }
                    viewer = ImageRecord(path: preview, prompt: nil, model_name: "Brand kit · \(name)")
                }
                showToast(Toast(style: .done, title: "Brand kit ready", detail: "\(name)\(files)", revealPath: r.dir))
            } catch {
                draft.creating = false
                draft.error = Self.message(error)
            }
        }
    }

    // MARK: Prompt guide

    /// Menu bar: copies the guide and confirms with a toast.
    func copyPromptGuide() {
        if PromptGuide.copy() {
            showToast(Toast(style: .done, title: "Prompt guide copied", detail: "Paste it into Claude with your project"))
        } else {
            showToast(Toast(style: .error, title: "Prompt guide not found",
                            detail: "Expected ~/Atelier/Brand-Brief.md or the app's resources"))
        }
    }

    // MARK: Toast

    func showToast(_ t: Toast) {
        toastTask?.cancel()
        withAnimation(.smooth(duration: 0.3)) { toast = t }
        guard t.style != .busy else { return }
        let id = t.id
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(t.style == .error ? 9 : 6))
            guard !Task.isCancelled, let self, self.toast?.id == id else { return }
            withAnimation(.smooth(duration: 0.3)) { self.toast = nil }
        }
    }

    func dismissToast() {
        toastTask?.cancel()
        withAnimation(.smooth(duration: 0.25)) { toast = nil }
    }

    nonisolated static func message(_ error: Error) -> String {
        (error as? APIError)?.errorDescription ?? "Couldn't reach the server. \(error.localizedDescription)"
    }
}

// MARK: - Draft (the sheet's state)

@MainActor @Observable
final class BrandKitDraft: Identifiable {
    let id = UUID()
    var markPath: String
    var name: String { didSet { if name != oldValue { recallColors() } } }
    var background = "#1F1E1D"
    var darkBackground = "#0E0E0D"
    var padding = 0.18
    var palette: [String] = []
    var loadingPalette = false
    var isTransparent: Bool
    var removingBackground = false
    var creating = false
    var error: String?
    /// The colours came from the user or a remembered brand, so palette suggestions don't overwrite them.
    var colorsChosen = false

    init(markPath: String) {
        self.markPath = markPath
        self.isTransparent = BackgroundRemover.hasTransparency(markPath)
        self.name = BrandMemory.lastName ?? ""
        recallColors()
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canCreate: Bool { !trimmedName.isEmpty && !creating && !removingBackground }

    func setBackground(_ hex: String) {
        background = hex
        colorsChosen = true
    }

    func setDark(_ hex: String) {
        darkBackground = hex
        colorsChosen = true
    }

    private func recallColors() {
        guard let e = BrandMemory.entry(for: trimmedName) else { return }
        background = e.background
        darkBackground = e.dark
        padding = e.padding
        colorsChosen = true
    }

    /// Background: the palette colour that contrasts most with the mark's main colour (if it contrasts
    /// enough), else a deep version of the mark's hue (light marks) or cream (dark marks).
    /// Dark background: a much deeper version of the background.
    func applySuggestedColors() {
        guard let main = palette.first.flatMap(NSColor.init(hexString:)) else { return }
        let best = palette.dropFirst()
            .compactMap { hex in NSColor(hexString: hex).map { (hex, main.contrastRatio(with: $0)) } }
            .max { $0.1 < $1.1 }
        if let best, best.1 >= 3 {
            background = best.0
        } else {
            background = main.luminance > 0.25 ? main.deepened(to: 0.2).hexString : "#FAF9F5"
        }
        darkBackground = Self.darkVariant(of: background)
    }

    static func darkVariant(of hex: String) -> String {
        guard let c = NSColor(hexString: hex) else { return hex }
        return c.deepened(to: c.luminance < 0.03 ? c.srgb.brightnessComponent * 0.6 : 0.16).hexString
    }

    /// Palette colours plus a deep version of the mark's main colour, white and charcoal.
    var backgroundSuggestions: [String] {
        guard let main = palette.first.flatMap(NSColor.init(hexString:)) else { return [] }
        return Self.distinct(palette + [main.deepened(to: 0.2).hexString, "#FFFFFF", "#141413"], limit: 7)
    }

    /// Deep versions of the background and palette colours, plus black.
    var darkSuggestions: [String] {
        Self.distinct(([background] + palette).map(Self.darkVariant) + ["#000000"], limit: 7)
    }

    /// Drops colours that look nearly the same as an earlier one.
    static func distinct(_ hexes: [String], limit: Int) -> [String] {
        var out: [(String, (Double, Double, Double))] = []
        for hex in hexes {
            guard let c = NSColor(hexString: hex)?.srgb else { continue }
            let v = (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
            let close = out.contains { o in
                abs(o.1.0 - v.0) + abs(o.1.1 - v.1) + abs(o.1.2 - v.2) < 0.09
            }
            if !close { out.append((hex, v)) }
        }
        return Array(out.prefix(limit).map(\.0))
    }
}

/// Last colours used per brand name (case-insensitive), and the last brand name.
enum BrandMemory {
    struct Entry: Codable {
        var background: String
        var dark: String
        var padding: Double
    }

    private static let key = "brandKits"
    private static let lastKey = "lastBrandName"

    static var lastName: String? { UserDefaults.standard.string(forKey: lastKey) }

    static func entry(for name: String) -> Entry? {
        guard !name.isEmpty, let data = UserDefaults.standard.data(forKey: key),
              let all = try? JSONDecoder().decode([String: Entry].self, from: data) else { return nil }
        return all[name.lowercased()]
    }

    static func save(_ e: Entry, for name: String) {
        let d = UserDefaults.standard
        var all = d.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        all[name.lowercased()] = e
        if let data = try? JSONEncoder().encode(all) { d.set(data, forKey: key) }
        d.set(name, forKey: lastKey)
    }
}

// MARK: - Colour helpers

extension NSColor {
    convenience init?(hexString: String) {
        var s = hexString.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(hex: v)
    }

    var srgb: NSColor { usingColorSpace(.sRGB) ?? self }

    var hexString: String {
        let c = srgb
        let r = Int((c.redComponent * 255).rounded()), g = Int((c.greenComponent * 255).rounded())
        let b = Int((c.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b)))
    }

    /// WCAG relative luminance.
    var luminance: Double {
        let c = srgb
        func lin(_ v: CGFloat) -> Double {
            let v = Double(v)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(c.redComponent) + 0.7152 * lin(c.greenComponent) + 0.0722 * lin(c.blueComponent)
    }

    func contrastRatio(with other: NSColor) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Same hue, a little less saturated, at HSB brightness `brightness` (or lower if already darker).
    func deepened(to brightness: CGFloat) -> NSColor {
        let c = srgb
        return NSColor(hue: c.hueComponent, saturation: min(c.saturationComponent, 0.75),
                       brightness: min(c.brightnessComponent, brightness), alpha: 1)
    }
}

extension Color {
    init(hexString: String) {
        self.init(nsColor: NSColor(hexString: hexString) ?? .black)
    }
}

// MARK: - Menus

/// "Remove Background" / "Export SVG" / "Make Brand Kit…" — shared by the context menus and the hover bar.
struct BrandMenuItems: View {
    @Environment(AppModel.self) private var model
    let path: String

    var body: some View {
        Button("Remove Background") { model.removeBackground(path) }
            .disabled(model.cutoutsInFlight.contains(path))
        Button("Export SVG") { model.exportSVG(path) }
            .disabled(!model.canUseBrandServer)
            .help(model.brandServerHelp ?? "Trace the image into an SVG next to it")
        Button("Make Brand Kit…") { model.openBrandKit(path) }
            .disabled(!model.canUseBrandServer)
            .help(model.brandServerHelp ?? "Icons, favicons and a brand folder from this mark")
    }
}

// MARK: - Checkerboard

/// Subtle checkerboard shown behind transparent images so cutouts are legible.
struct Checkerboard: View {
    var cell: CGFloat = 8

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Theme.checkerLight))
            var p = Path()
            let cols = Int((size.width / cell).rounded(.up)), rows = Int((size.height / cell).rounded(.up))
            for r in 0..<rows {
                for c in 0..<cols where (r + c) % 2 == 1 {
                    p.addRect(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell))
                }
            }
            ctx.fill(p, with: .color(Theme.checkerDark))
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Toast

struct ToastView: View {
    @Environment(AppModel.self) private var model
    let toast: Toast

    var body: some View {
        HStack(spacing: 10) {
            switch toast.style {
            case .busy: ProgressView().controlSize(.small)
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.accent)
            case .error:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.errorText)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(toast.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                if let d = toast.detail {
                    Text(d)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 300, alignment: .leading)
                }
            }
            if let path = toast.revealPath {
                Button("Show in Finder") { model.showInFinder(path) }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.leading, 6)
            }
            if toast.style != .busy {
                Button { model.dismissToast() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Theme.tertiary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(SoftButtonStyle(radius: 9, padding: EdgeInsets()))
                .help("Dismiss")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .fixedSize()
        .background(Theme.menuFill, in: Capsule())
        .glassEffect(.regular, in: .capsule)
        .shadow(color: Theme.shadow, radius: 10, y: 3)
    }
}

// MARK: - Sheet

struct BrandKitSheet: View {
    @Environment(AppModel.self) private var model
    @Bindable var draft: BrandKitDraft
    @State private var mark: NSImage?

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Sparkle(size: 20)
                Text("Make a brand kit")
                    .font(Theme.serif(26))
                    .foregroundStyle(Theme.text)
                Spacer()
                CopyGuideButton(compact: false)
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 18)

            HStack(alignment: .top, spacing: 24) {
                previewPanel
                form
            }
            .padding(.horizontal, 24)

            HStack(spacing: 10) {
                if let err = draft.error {
                    Label(err, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.errorText)
                        .lineLimit(2)
                        .textSelection(.enabled)
                } else {
                    Text("Saved to \(abbreviated(model.brandsDir.path))/\(draft.trimmedName.isEmpty ? "…" : draft.trimmedName)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 12)
                Button("Cancel") { model.brandKitDraft = nil }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button {
                    model.createBrandKit(draft)
                } label: {
                    HStack(spacing: 6) {
                        if draft.creating { ProgressView().controlSize(.mini) }
                        Text(draft.creating ? "Creating…" : "Create Kit")
                    }
                    .padding(.horizontal, 4)
                }
                .buttonStyle(.glassProminent)
                .tint(draft.canCreate ? Theme.accent : Theme.accentDisabled)
                .allowsHitTesting(draft.canCreate)
                .keyboardShortcut(.defaultAction)
                .help(draft.trimmedName.isEmpty ? "Enter a brand name first" : "Create the brand kit")
            }
            .font(.system(size: 13, weight: .medium))
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 20)
        }
        .frame(width: 720)
        .background(Theme.background)
        .task(id: draft.markPath) {
            let path = draft.markPath
            let cg = await Task.detached(priority: .userInitiated) {
                BackgroundRemover.trimmedThumbnail(path, maxPixel: 640)
            }.value
            mark = cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        }
    }

    // MARK: Preview

    private var previewPanel: some View {
        VStack(spacing: 16) {
            IconTile(mark: mark, background: draft.background, padding: draft.padding, size: 208)
                .shadow(color: Theme.shadow, radius: 12, y: 5)
                .animation(.smooth(duration: 0.2), value: draft.background)
            HStack(alignment: .top, spacing: 14) {
                labeled("Light") { IconTile(mark: mark, background: draft.background, padding: draft.padding, size: 52) }
                labeled("Dark") { IconTile(mark: mark, background: draft.darkBackground, padding: draft.padding, size: 52) }
                labeled("Tinted") { IconTile(mark: mark, background: "#111111", padding: draft.padding, size: 52, tinted: true) }
                labeled("Favicon") {
                    HStack(alignment: .bottom, spacing: 6) {
                        IconTile(mark: mark, background: draft.background, padding: draft.padding * 0.6, size: 32)
                        IconTile(mark: mark, background: draft.background, padding: draft.padding * 0.6, size: 16)
                    }
                    .frame(height: 52, alignment: .bottom)
                }
            }
            Text(URL(fileURLWithPath: draft.markPath).lastPathComponent)
                .font(.system(size: 11))
                .foregroundStyle(Theme.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(20)
        .frame(width: 300)
        .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.border, lineWidth: 0.75))
    }

    private func labeled<V: View>(_ title: String, @ViewBuilder _ content: () -> V) -> some View {
        VStack(spacing: 6) {
            content()
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Theme.tertiary)
        }
    }

    // MARK: Form

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("Name")
                TextField("Your brand or app name", text: $draft.name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.border))
            }
            colorField("Background", hex: draft.background, set: draft.setBackground,
                       swatches: draft.backgroundSuggestions, loading: draft.loadingPalette)
            colorField("Dark background", hex: draft.darkBackground, set: draft.setDark,
                       swatches: draft.palette.isEmpty ? [] : draft.darkSuggestions, loading: false)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    fieldLabel("Padding")
                    Spacer()
                    Text("\(Int((draft.padding * 100).rounded()))%")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Theme.accent)
                        .contentTransition(.numericText())
                }
                Slider(value: $draft.padding, in: 0.05...0.35)
                    .tint(Theme.accent)
                    .controlSize(.small)
                HStack {
                    Text("Bold")
                    Spacer()
                    Text("Airy")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(Theme.tertiary)
            }
            if !draft.isTransparent {
                solidBackgroundHint
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var solidBackgroundHint: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "square.dashed")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.accent)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text("This image has a solid background, so the icon would use it as-is. A cutout lets the kit place the mark on your colours.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    model.cutOutMark(for: draft)
                } label: {
                    HStack(spacing: 6) {
                        if draft.removingBackground { ProgressView().controlSize(.mini) }
                        Text(draft.removingBackground ? "Removing…" : "Remove background first")
                    }
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .font(.system(size: 12, weight: .medium))
                .disabled(draft.removingBackground)
            }
        }
        .padding(12)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func colorField(_ title: String, hex: String, set: @escaping (String) -> Void,
                            swatches: [String], loading: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            fieldLabel(title)
            HStack(spacing: 10) {
                ColorPicker(title, selection: Binding(
                    get: { Color(hexString: hex) },
                    set: { set(NSColor($0).hexString) }), supportsOpacity: false)
                    .labelsHidden()
                Text(hex)
                    .font(.system(size: 12.5).monospaced())
                    .foregroundStyle(Theme.secondary)
                    .textSelection(.enabled)
                    .frame(width: 66, alignment: .leading)
                Spacer(minLength: 4)
                if loading {
                    ProgressView().controlSize(.mini)
                }
                HStack(spacing: 5) {
                    ForEach(swatches, id: \.self) { s in
                        Swatch(hex: s, selected: s.caseInsensitiveCompare(hex) == .orderedSame) { set(s) }
                    }
                }
            }
        }
    }

    private func fieldLabel(_ s: String) -> some View {
        Text(s).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.secondary)
    }

    private func abbreviated(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}

/// A clickable colour suggestion.
struct Swatch: View {
    let hex: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(Color(hexString: hex))
                .overlay(Circle().strokeBorder(Theme.borderStrong, lineWidth: 0.75))
                .frame(width: 20, height: 20)
                .padding(2.5)
                .overlay(Circle().strokeBorder(selected ? Theme.accent : hovering ? Theme.borderStrong : .clear,
                                               lineWidth: 1.75))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(hex)
    }
}

/// The 1024 icon composite, drawn locally so it follows every change instantly: the mark centred on the
/// background with `padding` (fraction of the side) on each edge, in the iOS squircle.
struct IconTile: View {
    let mark: NSImage?
    let background: String
    let padding: Double
    let size: CGFloat
    var tinted = false

    var body: some View {
        ZStack {
            if tinted {
                LinearGradient(colors: [Color(white: 0.2), Color(white: 0.06)], startPoint: .top, endPoint: .bottom)
            } else {
                Color(hexString: background)
            }
            if let mark {
                Image(nsImage: mark)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .padding(size * padding)
                    .modifier(TintedMark(on: tinted))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
            .strokeBorder(Theme.border, lineWidth: size > 40 ? 0.75 : 0.5))
    }

    private struct TintedMark: ViewModifier {
        let on: Bool
        func body(content: Content) -> some View {
            if on { content.grayscale(1).brightness(0.12) } else { content }
        }
    }
}

/// "Copy Prompt Guide for Claude" — copies the guide that teaches Claude to write Atelier brand prompts.
struct CopyGuideButton: View {
    /// Chip style (composer suggestions) vs. sheet header button.
    var compact: Bool
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            guard PromptGuide.copy() else { NSSound.beep(); return }
            withAnimation(.smooth(duration: 0.2)) { copied = true }
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                withAnimation(.smooth(duration: 0.2)) { copied = false }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: copied ? "checkmark" : "doc.on.clipboard")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .contentTransition(.symbolEffect(.replace))
                Text(copied ? "Copied" : "Copy Prompt Guide for Claude")
                    .font(.system(size: compact ? 13 : 12.5, weight: .medium))
                    .foregroundStyle(Theme.text.opacity(0.85))
                    .contentTransition(.opacity)
            }
            .lineLimit(1)
            .padding(.horizontal, 2)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .help("Copies a guide that teaches Claude to design your brand and write Atelier prompts — paste it into a chat about your project")
    }
}
