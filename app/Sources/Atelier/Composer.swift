import SwiftUI

// MARK: - Dropdown anchoring

struct DropdownAnchorKey: PreferenceKey {
    static let defaultValue: [Dropdown: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Dropdown: Anchor<CGRect>], nextValue: () -> [Dropdown: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

extension EnvironmentValues {
    /// Vertical room the open dropdown has between its chip and the window edge.
    @Entry var dropdownMaxHeight: CGFloat = .infinity
    /// Narrow composer: 1 = "×1" count, 2 = also "60%" strength, 3 = also icon-only aspect and a
    /// truncating model name.
    @Entry var chipCompaction = 0
}

/// Renders the open dropdown above everything, anchored to its chip; click outside or Esc closes.
struct DropdownHost: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(DropdownAnchorKey.self) { anchors in
            GeometryReader { proxy in
                if let d = model.openDropdown, let a = anchors[d] {
                    let r = proxy[a]
                    let above = r.midY > proxy.size.height * 0.55
                    let alignRight = d == .model
                    ZStack(alignment: .topLeading) {
                        Color.black.opacity(0.0001)
                            .contentShape(Rectangle())
                            .onTapGesture { model.openDropdown = nil }
                        Button("") { model.openDropdown = nil }
                            .keyboardShortcut(.cancelAction)
                            .opacity(0)
                            .frame(width: 0, height: 0)
                        DropdownContent(dropdown: d)
                            .environment(\.dropdownMaxHeight, max(160, (above ? r.minY : proxy.size.height - r.maxY) - 24))
                            .fixedSize()
                            .alignmentGuide(.leading) { dim in
                                alignRight ? dim[.trailing] - r.maxX : -r.minX
                            }
                            .alignmentGuide(.top) { dim in
                                above ? dim[.bottom] - (r.minY - 8) : -(r.maxY + 8)
                            }
                            .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: above ? .bottom : .top)))
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                }
            }
            .animation(.easeOut(duration: 0.14), value: model.openDropdown)
        }
    }
}

// MARK: - Composer

struct ComposerView: View {
    @Environment(AppModel.self) private var model
    @State private var editorHeight: CGFloat = 24
    /// Shared with the detail view so the composer's glass morphs between the
    /// centered empty state and the bottom of the feed.
    var glassNamespace: Namespace.ID?

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            if model.hasAttachments {
                AttachmentTray()
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
            }
            PromptEditor(text: $model.prompt, height: $editorHeight,
                         placeholder: model.composerPlaceholder,
                         focusToken: model.composerFocusToken,
                         onSubmit: { model.submit() },
                         onImages: { model.attachFromPasteboard($0) },
                         onDragTargeted: { model.isDropTargeted = $0 })
                .frame(height: editorHeight)
                .padding(.horizontal, 4)
            // Full labels when they fit, else compact chips (narrow windows with attachments).
            ViewThatFits(in: .horizontal) {
                ForEach(0..<4) { level in
                    GlassEffectContainer(spacing: 2) { ChipRow() }
                        .environment(\.chipCompaction, level)
                }
            }
        }
        .padding(.top, 16)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .glassEffect(.regular.tint(Theme.composerTint), in: .rect(cornerRadius: 22))
        .modifier(OptionalGlassID(id: "composer", namespace: glassNamespace))
        .frame(maxWidth: 760)
        .animation(.smooth(duration: 0.25), value: model.attachments)
        .animation(.smooth(duration: 0.2), value: model.inputMode)
    }
}

// MARK: - Attachments

/// Thumbnails of the images the next generation restyles or edits, with quiet hints on the right.
struct AttachmentTray: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let used = model.usableInputCount
        HStack(alignment: .center, spacing: 10) {
            HStack(spacing: 8) {
                ForEach(Array(model.attachments.enumerated()), id: \.element.id) { i, a in
                    AttachmentThumb(attachment: a, dimmed: i >= used)
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                ForEach(model.trayHints, id: \.self) { hint in
                    Text(hint)
                }
            }
            .font(.system(size: 11.5))
            .foregroundStyle(Theme.tertiary)
            .multilineTextAlignment(.trailing)
            .lineLimit(1)
            .contentTransition(.opacity)
        }
        .padding(.top, 2)
        .padding(.horizontal, 4)
    }
}

struct AttachmentThumb: View {
    @Environment(AppModel.self) private var model
    let attachment: Attachment
    var dimmed = false

    var body: some View {
        DiskImage(path: attachment.path, maxPixel: 168)
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Theme.border, lineWidth: 0.75))
            .saturation(dimmed ? 0.15 : 1)
            .opacity(dimmed ? 0.4 : 1)
            .overlay(alignment: .topTrailing) {
                Button { model.removeAttachment(attachment.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 7.5, weight: .heavy))
                        .foregroundStyle(Theme.text.opacity(0.8))
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .offset(x: 6, y: -6)
                .help("Remove")
            }
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .onTapGesture(count: 2) { model.openInPreview(attachment.path) }
            .help(URL(fileURLWithPath: attachment.path).lastPathComponent)
    }
}

/// "+" — attach images from disk (they can also be dropped or pasted).
struct AttachChip: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Button { model.chooseAttachments() } label: {
            Image(systemName: "plus")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.chipText)
                .padding(.horizontal, 1)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .help("Add images to restyle or edit — or drop or paste them")
    }
}

/// Compact glass segmented control: Restyle | Edit.
struct InputModeChip: View {
    @Environment(AppModel.self) private var model
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 0) {
            ForEach(InputMode.allCases) { m in
                let on = model.inputMode == m
                Button {
                    withAnimation(.smooth(duration: 0.25)) { model.inputMode = m }
                } label: {
                    Text(m.label)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(on ? Theme.accent : Theme.chipText)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background {
                            if on {
                                Capsule().fill(Theme.accentSoft)
                                    .matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(m == .restyle ? "Restyle — redraw the first image in a new look"
                                    : "Edit — change the images with an instruction")
            }
        }
        .padding(2)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

struct StrengthChip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.chipCompaction) private var compaction
    var body: some View {
        let compact = compaction >= 2
        ChipButton(dropdown: .strength, help: "Strength — how much the restyle changes the image") {
            HStack(spacing: 5) {
                if !compact { Text("Strength") }
                Text("\(Int((model.strength * 100).rounded()))%")
                    .monospacedDigit()
                    .foregroundStyle(model.openDropdown == .strength ? Theme.accent : Theme.secondary)
            }
        }
    }
}

private struct ChipRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.chipCompaction) private var compaction

    var body: some View {
        HStack(spacing: 6) {
            Group {
                AttachChip()
                if model.hasAttachments {
                    InputModeChip()
                    if model.inputMode == .restyle {
                        StrengthChip()
                    }
                }
                AspectChip()
                CountChip()
                AdvancedChip()
            }
            .fixedSize()
            Spacer(minLength: 8)
            ModelChip()
                .fixedSize(horizontal: compaction < 3, vertical: false)
            SendButton()
                .fixedSize()
        }
    }
}

private struct OptionalGlassID: ViewModifier {
    let id: String
    let namespace: Namespace.ID?
    func body(content: Content) -> some View {
        if let namespace {
            content.glassEffectID(id, in: namespace)
        } else {
            content
        }
    }
}

/// Chip-style trigger that toggles a dropdown.
struct ChipButton<Label: View>: View {
    @Environment(AppModel.self) private var model
    let dropdown: Dropdown
    var help: String
    @ViewBuilder var label: () -> Label

    var body: some View {
        let active = model.openDropdown == dropdown
        Button {
            model.openDropdown = active ? nil : dropdown
        } label: {
            label()
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(active ? Theme.accent : Theme.chipText)
                .lineLimit(1)
                .padding(.horizontal, 2)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .help(help)
        .anchorPreference(key: DropdownAnchorKey.self, value: .bounds) { [dropdown: $0] }
    }
}

struct AspectGlyph: View {
    let aspect: AspectRatio
    var box: CGFloat = 13
    var body: some View {
        let s = aspect.size
        let scale = box / CGFloat(max(s.w, s.h))
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .strokeBorder(lineWidth: 1.4)
            .frame(width: CGFloat(s.w) * scale, height: CGFloat(s.h) * scale)
            .frame(width: box, height: box)
    }
}

struct AspectChip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.chipCompaction) private var compaction
    var body: some View {
        let compact = compaction >= 3
        let match = model.hasAttachments && model.matchInputSize
        let label = match ? "Match input" : model.aspect.label
        ChipButton(dropdown: .aspect, help: compact ? "Aspect ratio · \(label)" : "Aspect ratio") {
            HStack(spacing: 6) {
                Image(systemName: "aspectratio")
                    .font(.system(size: 12, weight: .medium))
                if !compact { Text(label) }
            }
        }
    }
}

struct CountChip: View {
    @Environment(AppModel.self) private var model
    @Environment(\.chipCompaction) private var compaction
    var body: some View {
        let compact = compaction >= 1
        ChipButton(dropdown: .count, help: "Number of images") {
            HStack(spacing: 5) {
                Image(systemName: model.count == 1 ? "photo" : "photo.stack")
                    .font(.system(size: 12, weight: .medium))
                Text(compact ? "×\(model.count)" : model.count == 1 ? "1 image" : "\(model.count) images")
            }
        }
    }
}

struct AdvancedChip: View {
    @Environment(AppModel.self) private var model
    var customized: Bool {
        model.steps != nil || model.fixedSeed != nil
            || (!model.negativePrompt.isEmpty && (model.currentModel?.supportsNegative ?? false))
    }
    var body: some View {
        ChipButton(dropdown: .advanced, help: "Steps, seed and negative prompt") {
            HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11.5, weight: .medium))
                if customized {
                    Circle().fill(Theme.accent).frame(width: 5, height: 5)
                }
            }
        }
    }
}

struct ModelChip: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        ChipButton(dropdown: .model, help: "Choose a model") {
            HStack(spacing: 4) {
                Text(model.currentModelName)
                    .foregroundStyle(Theme.text.opacity(0.85))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
            }
        }
    }
}

struct SendButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let hasText = !model.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let stopMode = model.isGenerating && !hasText
        let enabled = model.canSubmit || stopMode
        Button {
            if stopMode { model.stopAll() } else if enabled { model.submit() }
        } label: {
            Image(systemName: stopMode ? "stop.fill" : "arrow.up")
                .font(.system(size: stopMode ? 11 : 13.5, weight: .bold))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 18, height: 20)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.circle)
        // Kept enabled (a disabled prominent glass button drops its tint); dimmed via the tint
        // instead, since opacity doesn't reach the glass layer.
        .tint(enabled ? Theme.accent : Theme.accentDisabled)
        .allowsHitTesting(enabled)
        .help(stopMode ? "Stop generating" : "Generate (Return)")
        .animation(.smooth(duration: 0.2), value: stopMode)
    }
}

// MARK: - Dropdown contents

struct DropdownContent: View {
    let dropdown: Dropdown
    var body: some View {
        Group {
            switch dropdown {
            case .model: ModelMenu()
            case .aspect: AspectMenu()
            case .count: CountMenu()
            case .advanced: AdvancedPanel()
            case .strength: StrengthPanel()
            }
        }
        .padding(6)
        // A frosted fill under the glass keeps menu text readable over colorful images.
        .background(Theme.menuFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}

struct MenuRow<Content: View>: View {
    var selected: Bool = false
    var action: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                content()
                Spacer(minLength: 12)
                Image(systemName: "checkmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .opacity(selected ? 1 : 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SoftButtonStyle(radius: 9, padding: EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10)))
    }
}

struct MenuSectionHeader: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.tertiary)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ModelMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dropdownMaxHeight) private var maxHeight
    @State private var listHeight: CGFloat = 0

    /// Height of the pinned "Open Models Folder…" footer plus the menu's padding.
    private let footerHeight: CGFloat = 56

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if model.pickerModels.isEmpty {
                Text(emptyText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
            } else {
                ScrollView {
                    modelList
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(listHeight, max(120, maxHeight - footerHeight)))
            }
            Divider().padding(.vertical, 4).padding(.horizontal, 8)
            MenuRow(action: { model.openDropdown = nil; model.openModelsFolder() }) {
                Label("Open Models Folder…", systemImage: "folder")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.text)
            }
        }
        .frame(width: 320)
    }

    var emptyText: String {
        guard model.connection == .online else { return "Server offline — models unavailable" }
        if model.hasAttachments, !model.readyModels.isEmpty {
            return model.inputMode == .edit
                ? "None of your downloaded models can edit images. Qwen-Image 2.1 can."
                : "None of your downloaded models can restyle images."
        }
        return model.models.isEmpty ? "No models found" : "No models are set up yet. Add one to the Models folder."
    }

    var modelList: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(model.modelsByFamily, id: \.family) { group in
                MenuSectionHeader(title: group.family)
                ForEach(group.models) { m in
                    MenuRow(selected: m.id == model.selectedModelID, action: { model.selectModel(m) }) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(m.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Theme.text)
                                if m.loaded == true {
                                    Text("Loaded")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Theme.accent)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(Theme.accentSoft, in: Capsule())
                                }
                            }
                            if let d = m.description, !d.isEmpty {
                                Text(d)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Theme.secondary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if m.source == "custom" {
                                Text("Custom model")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.tertiary)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct AspectMenu: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let match = model.hasAttachments && model.matchInputSize
        VStack(alignment: .leading, spacing: 1) {
            if model.hasAttachments {
                MenuRow(selected: match, action: { model.matchInputSize = true; model.openDropdown = nil }) {
                    HStack(spacing: 10) {
                        Image(systemName: "photo")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.secondary)
                            .frame(width: 15)
                        Text("Match input")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.text)
                        Text(matchDetail)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(Theme.tertiary)
                    }
                }
                Divider().padding(.vertical, 4).padding(.horizontal, 8)
            }
            ForEach(AspectRatio.allCases) { a in
                MenuRow(selected: a == model.aspect && !match,
                        action: { model.aspect = a; model.matchInputSize = false; model.openDropdown = nil }) {
                    HStack(spacing: 10) {
                        AspectGlyph(aspect: a, box: 15)
                            .foregroundStyle(Theme.secondary)
                        Text(a.label)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.text)
                        Text("\(a.ratioText) · \(a.size.w)×\(a.size.h)")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(Theme.tertiary)
                    }
                }
            }
        }
        .frame(width: 260)
    }

    /// "≈ 1248×832" for the first attachment, or a plain description if it can't be read.
    var matchDetail: String {
        guard let first = model.attachments.first, let size = ImageCache.pixelSize(first.path) else {
            return "first image"
        }
        let s = matchedSize(forInput: size)
        return "\(s.w)×\(s.h)"
    }
}

struct CountMenu: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach([1, 2, 4], id: \.self) { n in
                MenuRow(selected: n == model.count, action: { model.count = n; model.openDropdown = nil }) {
                    Text(n == 1 ? "1 image" : "\(n) images")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.text)
                }
            }
        }
        .frame(width: 160)
    }
}

struct AdvancedPanel: View {
    @Environment(AppModel.self) private var model
    @State private var seedText = ""

    var body: some View {
        @Bindable var model = model
        let defaultSteps = model.currentModel?.default_steps ?? 9
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("Steps")
                HStack(spacing: 8) {
                    Segmented(options: ["Auto", "Custom"], selection: model.steps == nil ? 0 : 1) { i in
                        model.steps = i == 0 ? nil : defaultSteps
                    }
                    if let s = model.steps {
                        Stepper(value: Binding(get: { s }, set: { model.steps = $0 }), in: 1...80) {
                            Text("\(s)").font(.system(size: 13).monospacedDigit()).frame(minWidth: 22)
                        }
                        .controlSize(.small)
                    } else {
                        Text("\(defaultSteps) (model default)")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.tertiary)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("Seed")
                HStack(spacing: 8) {
                    Segmented(options: ["Random", "Fixed"], selection: model.fixedSeed == nil ? 0 : 1) { i in
                        if i == 0 {
                            model.fixedSeed = nil
                        } else {
                            let s = Int(seedText) ?? Int.random(in: 0..<2_147_483_647)
                            model.fixedSeed = s
                            seedText = String(s)
                        }
                    }
                    if model.fixedSeed != nil {
                        TextField("Seed", text: $seedText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5).monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Theme.background, in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.border))
                            .frame(width: 110)
                            .onChange(of: seedText) { _, v in
                                if let n = Int(v.filter(\.isNumber)) { model.fixedSeed = n }
                            }
                    }
                }
            }
            if model.currentModel?.supportsNegative ?? false {
                VStack(alignment: .leading, spacing: 7) {
                    fieldLabel("Negative prompt")
                    TextField("Things to avoid…", text: $model.negativePrompt, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .lineLimit(2...4)
                        .padding(8)
                        .background(Theme.background, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
                }
            }
        }
        .padding(10)
        .frame(width: 300, alignment: .leading)
        .onAppear { seedText = model.fixedSeed.map(String.init) ?? "" }
    }

    func fieldLabel(_ s: String) -> some View {
        Text(s).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.secondary)
    }
}

/// Restyle strength: how much the model changes the input (sent as `strength`).
struct StrengthPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Strength")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Theme.secondary)
                Spacer()
                Text("\(Int((model.strength * 100).rounded()))%")
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Theme.accent)
                    .contentTransition(.numericText())
            }
            Slider(value: $model.strength, in: 0.05...0.95)
                .tint(Theme.accent)
                .controlSize(.small)
            HStack {
                Text("Subtle")
                Spacer()
                Text("Reimagine")
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.tertiary)
            Text("How much the model changes your image. Lower keeps its composition and colors.")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
        .padding(10)
        .frame(width: 280, alignment: .leading)
    }
}

/// Small pill segmented control in the app's palette.
struct Segmented: View {
    let options: [String]
    let selection: Int
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { i in
                Button { onSelect(i) } label: {
                    Text(options[i])
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(i == selection ? Theme.text : Theme.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background {
                            if i == selection {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Theme.surface)
                                    .shadow(color: Theme.shadow, radius: 2, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Theme.hoverFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
