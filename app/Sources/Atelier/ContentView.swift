import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(264)
        } detail: {
            DetailView()
                .navigationTitle("")
        }
        .background(Theme.background)
        .overlay {
            if let rec = model.viewer {
                ViewerOverlay(record: rec)
                    .transition(.opacity.combined(with: .scale(scale: 0.985)))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.viewer)
        .overlay(alignment: .top) {
            if let t = model.toast {
                ToastView(toast: t)
                    .id(t.id)
                    .padding(.top, 12)
                    .padding(.horizontal, 20)
                    .transition(.opacity.combined(with: .offset(y: -10)))
            }
        }
        .sheet(item: Binding(get: { model.brandKitDraft }, set: { model.brandKitDraft = $0 })) { draft in
            BrandKitSheet(draft: draft)
                .environment(model)
        }
        // Image files or data dropped anywhere in the window become composer attachments.
        .onDrop(of: [.fileURL, .image], isTargeted: Binding(get: { model.isDropTargeted },
                                                            set: { model.isDropTargeted = $0 })) { providers in
            model.handleDrop(providers)
        }
        .overlay {
            if model.isDropTargeted {
                DropHighlight()
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: model.isDropTargeted)
    }
}

/// Soft green wash + outline shown while image files are dragged over the window.
struct DropHighlight: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.accentSoft)
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.accent.opacity(0.7), style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
            Label(model.hasAttachments ? "Drop to add images" : "Drop images to restyle or edit",
                  systemImage: "photo.badge.plus")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Theme.menuFill, in: Capsule())
                .glassEffect(.regular, in: .capsule)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 64)
        }
        .padding(8)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

struct DetailView: View {
    @Environment(AppModel.self) private var model
    @Namespace private var glass

    var body: some View {
        ZStack {
            // Cream/charcoal lives only on the detail canvas; it extends (mirrored + blurred)
            // under the floating Liquid Glass sidebar and toolbar.
            Theme.background
                .backgroundExtensionEffect()
                .ignoresSafeArea()
            GlassEffectContainer(spacing: 2) {
                if model.hasActivity {
                    VStack(spacing: 0) {
                        FeedView()
                        ComposerView(glassNamespace: glass)
                            .padding(.horizontal, 32)
                            .padding(.bottom, 20)
                            .padding(.top, 4)
                    }
                    .transition(.opacity)
                } else {
                    EmptyStateView(glassNamespace: glass)
                        .transition(.opacity)
                }
            }
        }
        .animation(.smooth(duration: 0.4), value: model.hasActivity)
        .animation(.smooth(duration: 0.25), value: model.hasAttachments)
        .modifier(DropdownHost())
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { model.openImagesFolder() } label: {
                    Label("Open Images Folder", systemImage: "photo.on.rectangle")
                }
                .help("Open Images Folder")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button { model.newCanvas() } label: {
                    Label("New Canvas", systemImage: "square.and.pencil")
                }
                .help("New canvas (⌘N)")
            }
        }
    }
}

struct EmptyStateView: View {
    @Environment(AppModel.self) private var model
    var glassNamespace: Namespace.ID?

    static let suggestions: [(icon: String, title: String, prompt: String)] = [
        ("person.crop.square", "Cinematic portrait",
         "Cinematic portrait of a woman in a rain-soaked neon alley, shallow depth of field, 85mm lens, moody teal and amber light"),
        ("cube", "Product shot",
         "Minimal product shot of a matte ceramic coffee cup on a travertine pedestal, soft studio light, warm beige backdrop"),
        ("paintbrush.pointed", "Watercolor landscape",
         "Loose watercolor landscape of rolling hills at golden hour, soft washes, visible paper texture, a winding river"),
        ("house", "Cozy isometric room",
         "Cozy isometric bedroom at night, warm lamp light, plants, bookshelves, a sleeping cat, soft pastel palette, 3D render"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 40)
            HStack(alignment: .center, spacing: 14) {
                Sparkle(size: 30)
                Text(model.greeting)
                    .font(Theme.serif(40))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .padding(.bottom, 34)
            ComposerView(glassNamespace: glassNamespace)
                .padding(.horizontal, 40)
            // Generation ideas don't apply to restyles/edits. (Removed rather than faded:
            // opacity doesn't reach the glass layer.) The logo / app-icon presets get brand templates.
            if !model.hasAttachments {
                SuggestionChips(brand: BrandPresets.templates(for: model.selectedModelID), onPick: { p in
                    model.prompt = p
                    model.composerFocusToken += 1
                })
                .padding(.top, 18)
                .padding(.horizontal, 40)
                .transition(.opacity)
            }
            Spacer(minLength: 40)
            Spacer(minLength: 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SuggestionChips: View {
    /// Brand templates (logo / app-icon presets) replace the general ideas, plus the prompt-guide chip.
    var brand: [BrandPresets.Template]?
    var onPick: (String) -> Void

    var body: some View {
        if let brand {
            CenteredFlow(spacing: 8, lineSpacing: 8) {
                ForEach(brand) { t in
                    chip(icon: t.icon, title: t.title) { onPick(t.prompt) }
                        .help(t.prompt)
                }
                CopyGuideButton(compact: true)
            }
            .frame(maxWidth: 760)
        } else {
            general
        }
    }

    private func chip(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondary)
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.text.opacity(0.85))
            }
            .lineLimit(1)
            .padding(.horizontal, 2)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
    }

    private var general: some View {
        HStack(spacing: 8) {
            ForEach(EmptyStateView.suggestions, id: \.title) { s in
                chip(icon: s.icon, title: s.title) { onPick(s.prompt) }
            }
        }
        .frame(maxWidth: 760)
    }
}

/// Wraps its children into centred rows (the brand suggestion chips).
struct CenteredFlow: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    private func rows(_ subviews: Subviews, width: CGFloat) -> [[(index: Int, size: CGSize)]] {
        var rows: [[(Int, CGSize)]] = [[]]
        var x: CGFloat = 0
        for (i, v) in subviews.enumerated() {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append((i, s))
            x += s.width + spacing
        }
        return rows.map { $0.map { (index: $0.0, size: $0.1) } }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rs = rows(subviews, width: width)
        let h = rs.reduce(CGFloat(0)) { $0 + ($1.map(\.size.height).max() ?? 0) } + lineSpacing * CGFloat(max(0, rs.count - 1))
        let w = rs.map { r in r.reduce(CGFloat(0)) { $0 + $1.size.width } + spacing * CGFloat(max(0, r.count - 1)) }.max() ?? 0
        return CGSize(width: proposal.width ?? w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for r in rows(subviews, width: bounds.width) {
            let rowW = r.reduce(CGFloat(0)) { $0 + $1.size.width } + spacing * CGFloat(max(0, r.count - 1))
            let rowH = r.map(\.size.height).max() ?? 0
            var x = bounds.midX - rowW / 2
            for item in r {
                subviews[item.index].place(at: CGPoint(x: x, y: y + (rowH - item.size.height) / 2),
                                           proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += rowH + lineSpacing
        }
    }
}
