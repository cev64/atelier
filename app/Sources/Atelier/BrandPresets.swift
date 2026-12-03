import AppKit
import Foundation

/// Brand-oriented composer suggestions for the logo / app-icon LoRA presets — edit the templates here.
///
/// Each prompt follows the prompt guide (Resources/BrandBrief.md, section 4): a concrete shape, how it's
/// built, colours with hex codes, composition, background, then exclusions. No LoRA trigger words: the
/// presets bake the style in, and Z-Image paints trigger words into the image as visible letters.
/// Marks ask for a plain white background so Remove Background cuts them out cleanly; icons ask for
/// full-bleed artwork (the Icons LoRA otherwise draws its own rounded tile).
enum BrandPresets {
    struct Template: Identifiable {
        let icon: String
        let title: String
        let prompt: String
        var id: String { title }
    }

    static let logoModelID = "custom/z-image-turbo-logo"
    static let iconsModelID = "custom/z-image-turbo-icons"

    /// Brand templates for a model, or nil when it isn't one of the brand presets.
    static func templates(for modelID: String) -> [Template]? {
        switch modelID {
        case logoModelID: logo
        case iconsModelID: icons
        default: nil
        }
    }

    private static let markStyle =
        "flat vector logo mark, bold simple silhouette, centered, generous margin, isolated on a pure flat "
        + "white #FFFFFF background, no gradient, no vignette, no drop shadow"
    private static let iconStyle =
        "app icon, centered composition, simple bold silhouette, full-bleed artwork, edge-to-edge, "
        + "no rounded frame, no border"

    /// Z-Image Turbo · Logo.
    static let logo: [Template] = [
        Template(icon: "circle.hexagongrid", title: "Minimal mark", prompt:
            "A paper crane folded from three clean triangles, sharp geometric facets, deep navy #14234A "
            + "with one warm gold #F0BE1E wing, \(markStyle), no gradients, no text, no letters"),
        // The one template whose subject is a letterform, so it excludes only *other* letters.
        Template(icon: "character", title: "Lettermark", prompt:
            "A single heavy geometric monogram shaped like a capital M whose middle stroke folds into a "
            + "mountain peak, thick even strokes, forest green #1F6B4F, \(markStyle), no text, no other letters"),
        Template(icon: "pawprint", title: "Mascot badge", prompt:
            "A friendly fox head facing forward inside a round badge, thick clean outlines, simple shapes, "
            + "fox orange #E8743B and cream #FAF3E3 with charcoal #2B2A28 outlines, \(markStyle), "
            + "no text, no letters"),
        Template(icon: "shield", title: "Emblem", prompt:
            "A symmetrical shield emblem with a rising sun over two waves, bold flat shapes, ocean blue "
            + "#1D5C8C and sunrise yellow #F6C343, \(markStyle), no banners, no text, no letters"),
        Template(icon: "app", title: "App icon", prompt:
            "A rounded speech bubble whose tail curls into a leaf, one strong silhouette that reads at "
            + "16 px, leaf green #2F8F5B, \(markStyle), no text, no letters"),
    ]

    /// Z-Image Turbo · App Icons.
    static let icons: [Template] = [
        Template(icon: "circle.hexagongrid", title: "Minimal mark", prompt:
            "A single paper crane made of three clean folded triangles, soft studio light, warm gold "
            + "#F0BE1E on a full-bleed deep navy #14234A background, \(iconStyle), no text, no letters"),
        Template(icon: "character", title: "Lettermark", prompt:
            "A chunky rounded monogram shaped like a capital A, carved from glossy enamel, soft top light, "
            + "coral #FF6B57 on a full-bleed cream #FAF3E3 background, \(iconStyle), no text, no other letters"),
        Template(icon: "pawprint", title: "Mascot badge", prompt:
            "A friendly round owl mascot face with big eyes, soft glossy 3D shapes, plum #5B3A8C and amber "
            + "#F2A93B on a full-bleed lavender #E9E1F7 background, \(iconStyle), no text, no letters"),
        Template(icon: "shield", title: "Emblem", prompt:
            "A polished metal shield emblem with a single lightning bolt, subtle bevels, silver and electric "
            + "blue #2F7BFF on a full-bleed midnight #0B1426 background, \(iconStyle), no text, no letters"),
        Template(icon: "app", title: "App icon", prompt:
            "A single glossy leaf curled into a circle, soft studio light, gentle shadow, leaf green "
            + "#2F8F5B on a full-bleed cream #FAF9F5 background, \(iconStyle), no text, no letters"),
    ]
}

/// "Copy Prompt Guide for Claude": the guide that teaches Claude to design a brand and write Atelier
/// prompts. Bundled as `Contents/Resources/BrandBrief.md`; dev runs (no bundle) read the copy in
/// `~/Atelier/Brand-Brief.md`, then the source tree's.
enum PromptGuide {
    static var text: String? {
        var candidates: [URL] = []
        if let url = Bundle.main.url(forResource: "BrandBrief", withExtension: "md") { candidates.append(url) }
        candidates.append(LocalLibrary.root.appendingPathComponent("Brand-Brief.md"))
        candidates.append(URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/BrandBrief.md"))
        for url in candidates {
            if let s = try? String(contentsOf: url, encoding: .utf8), !s.isEmpty { return s }
        }
        return nil
    }

    static var isAvailable: Bool { text != nil }

    /// Puts the guide on the clipboard as plain text. False when it can't be found.
    @MainActor @discardableResult
    static func copy(to pb: NSPasteboard = .general) -> Bool {
        guard let text else { return false }
        pb.clearContents()
        pb.setString(text, forType: .string)
        return true
    }
}
