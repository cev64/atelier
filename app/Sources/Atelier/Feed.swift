import SwiftUI

struct FeedView: View {
    @Environment(AppModel.self) private var model
    @State private var width: CGFloat = 700

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 36) {
                    ForEach(model.turns) { turn in
                        TurnView(turn: turn, contentWidth: width)
                            .id(turn.id)
                            .transition(.opacity.combined(with: .offset(y: 12)))
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: 760)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                .padding(.horizontal, 32)
                .padding(.top, 28)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .scrollIndicators(.automatic)
            .onChange(of: model.turns.count) { _, _ in
                withAnimation(.smooth(duration: 0.35)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }
}

struct TurnView: View {
    @Environment(AppModel.self) private var model
    let turn: Turn
    let contentWidth: CGFloat

    var body: some View {
        if let action = turn.action {
            ActionTurnView(action: action)
        } else {
            generationBody
        }
    }

    private var generationBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Prompt bubble (right)
            VStack(alignment: .trailing, spacing: 6) {
                let inputs = turn.inputPaths
                if !inputs.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(inputs.enumerated()), id: \.offset) { _, path in
                            InputThumb(path: path, size: 48)
                        }
                    }
                    .padding(.bottom, 2)
                }
                Text(turn.request.prompt)
                    .font(.system(size: 14.5))
                    .foregroundStyle(Theme.text)
                    .lineSpacing(2.5)
                    .textSelection(.enabled)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(Theme.userBubble, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .frame(maxWidth: min(560, contentWidth * 0.8), alignment: .trailing)
                Text(captionText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.tertiary)
                    .padding(.trailing, 6)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

            // Result (left)
            HStack(alignment: .top, spacing: 12) {
                Sparkle(size: 16, color: Theme.accent)
                    .padding(.top, 2)
                    .opacity(turn.isActive ? 1 : 0.9)
                    .symbolPulse(turn.isActive)
                VStack(alignment: .leading, spacing: 12) {
                    let slots = turn.slots
                    if !slots.isEmpty {
                        ResultGrid(turn: turn, slots: slots, width: contentWidth - 28)
                    }
                    if let err = turn.errorMessage {
                        ErrorCard(message: err) { model.launch(turn.request, clearsComposer: false) }
                            .frame(maxWidth: 520)
                    }
                    if turn.job?.status == "cancelled" || turn.locallyCancelled {
                        Text("Stopped")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.tertiary)
                    }
                }
            }
        }
    }

    var captionText: String {
        var parts = [turn.modelName]
        switch turn.inputMode {
        case .restyle:
            parts.append("Restyle \(Int(((turn.request.strength ?? 0.6) * 100).rounded()))%")
        case .edit:
            let n = turn.inputPaths.count
            parts.append("Edit · \(n == 1 ? "1 image" : "\(n) images")")
        case nil: break
        }
        if turn.hasKnownSize { parts.append("\(turn.width)×\(turn.height)") }
        if turn.request.count > 1 { parts.append("×\(turn.request.count)") }
        if let s = turn.request.seed { parts.append("seed \(s)") }
        return parts.joined(separator: " · ")
    }
}

private extension View {
    @ViewBuilder func symbolPulse(_ on: Bool) -> some View {
        if on { modifier(PulseModifier()) } else { self }
    }
}

private struct PulseModifier: ViewModifier {
    @State private var phase = false
    func body(content: Content) -> some View {
        content
            .scaleEffect(phase ? 1.0 : 0.82)
            .rotationEffect(.degrees(phase ? 45 : 0))
            .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: phase)
            .onAppear { phase = true }
    }
}

struct ResultGrid: View {
    let turn: Turn
    let slots: [Turn.Slot]
    let width: CGFloat

    var body: some View {
        let n = slots.count
        let ar = CGFloat(turn.width) / CGFloat(max(turn.height, 1))
        let cols = n == 1 ? 1 : 2
        let spacing: CGFloat = 10
        let box = cols == 1
            ? CGSize(width: min(width, 500), height: 400)
            : n > 2
                ? CGSize(width: (min(width, 560) - spacing) / 2, height: 230)
                : CGSize(width: (min(width, 700) - spacing) / 2, height: 320)
        let cell = fit(ar: ar, in: box)
        let rows = stride(from: 0, to: n, by: cols).map { Array(slots[$0..<min($0 + cols, n)]) }
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(rows.indices, id: \.self) { r in
                HStack(spacing: spacing) {
                    ForEach(rows[r]) { slot in
                        SlotCard(turn: turn, slot: slot)
                            .frame(width: cell.width, height: cell.height)
                    }
                }
            }
        }
    }

    func fit(ar: CGFloat, in box: CGSize) -> CGSize {
        var w = box.width
        var h = w / ar
        if h > box.height { h = box.height; w = h * ar }
        return CGSize(width: w.rounded(), height: h.rounded())
    }
}

struct SlotCard: View {
    @Environment(AppModel.self) private var model
    let turn: Turn
    let slot: Turn.Slot

    var body: some View {
        switch slot {
        case .image(_, let img):
            ImageCard(record: model.record(for: img, in: turn))
        case .active(_, let status, let progress):
            PendingCard(status: status, progress: progress, active: true)
        case .waiting(_, let status):
            PendingCard(status: status, progress: nil, active: false)
        case .cancelled:
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .overlay(Text("Cancelled").font(.system(size: 12)).foregroundStyle(Theme.tertiary))
        }
    }
}

// MARK: - Cards

struct ImageCard: View {
    @Environment(AppModel.self) private var model
    let record: ImageRecord
    @State private var hovering = false

    var body: some View {
        let showActions = hovering || model.debugForceHover
        DiskImage(path: record.path, maxPixel: 1200)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.border, lineWidth: 0.75))
            .overlay(alignment: .top) {
                LinearGradient(colors: [.black.opacity(0.28), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 64)
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 14, topTrailingRadius: 14, style: .continuous))
                    .opacity(showActions ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                if showActions {
                    ImageActionBar(record: record)
                        .padding(8)
                        .transition(.opacity)
                }
            }
            .shadow(color: Theme.shadow, radius: hovering ? 10 : 4, y: hovering ? 4 : 2)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .onHover { hovering = $0 }
            .onTapGesture { model.viewer = record }
            .animation(.easeOut(duration: 0.15), value: showActions)
            .contextMenu { ImageContextMenu(record: record) }
            .help(record.prompt ?? "")
    }
}

/// Small thumbnail of an input image (feed bubbles, viewer); click opens it in the viewer.
struct InputThumb: View {
    @Environment(AppModel.self) private var model
    let path: String
    var size: CGFloat = 48

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.18)) {
                model.viewer = AppModel.readSidecar(for: path) ?? ImageRecord(path: path)
            }
        } label: {
            DiskImage(path: path, maxPixel: Int(size * 3))
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.border, lineWidth: 0.75))
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Input · \(URL(fileURLWithPath: path).lastPathComponent)")
        .contextMenu {
            Button("Open in Preview") { model.openInPreview(path) }
            Button("Show in Finder") { model.showInFinder(path) }
            Divider()
            ImageInputMenuItems(path: path)
        }
    }
}

struct ImageActionBar: View {
    @Environment(AppModel.self) private var model
    let record: ImageRecord

    var body: some View {
        HStack(spacing: 0) {
            Menu {
                ImageInputMenuItems(path: record.path)
            } label: {
                Image(systemName: "wand.and.sparkles")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text.opacity(0.85))
                    .frame(width: 28, height: 26)
            }
            .menuStyle(.button)
            .buttonStyle(SoftButtonStyle(radius: 13, padding: EdgeInsets()))
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Edit, restyle or use as a reference")
            Menu {
                BrandMenuItems(path: record.path)
            } label: {
                Image(systemName: "seal")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text.opacity(0.85))
                    .frame(width: 28, height: 26)
            }
            .menuStyle(.button)
            .buttonStyle(SoftButtonStyle(radius: 13, padding: EdgeInsets()))
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Brand — remove background, export SVG, make a brand kit")
            iconButton("eye", "Open in Preview") { model.openInPreview(record.path) }
            iconButton("folder", "Show in Finder") { model.showInFinder(record.path) }
            iconButton("doc.on.doc", "Copy image") { model.copyImage(record.path) }
            iconButton("text.cursor", "Reuse prompt") { model.reusePrompt(record) }
                .disabled(record.prompt == nil)
            iconButton("arrow.triangle.2.circlepath", "Same seed — run again") { model.rerunSameSeed(record) }
                .disabled(record.prompt == nil || record.seed == nil)
            iconButton("trash", "Move to Trash") { model.moveToTrash(record.path) }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.text.opacity(0.85))
                .frame(width: 28, height: 26)
        }
        .buttonStyle(SoftButtonStyle(radius: 13, padding: EdgeInsets()))
        .help(help)
    }
}

struct ImageContextMenu: View {
    @Environment(AppModel.self) private var model
    let record: ImageRecord
    var body: some View {
        Button("Open in Preview") { model.openInPreview(record.path) }
        Button("Show in Finder") { model.showInFinder(record.path) }
        Button("Copy Image") { model.copyImage(record.path) }
        Divider()
        ImageInputMenuItems(path: record.path)
        Divider()
        BrandMenuItems(path: record.path)
        Divider()
        Button("Reuse Prompt") { model.reusePrompt(record) }.disabled(record.prompt == nil)
        Button("Run Again with Same Seed") { model.rerunSameSeed(record) }
            .disabled(record.prompt == nil || record.seed == nil)
        Divider()
        Button("Move to Trash", role: .destructive) { model.moveToTrash(record.path) }
    }
}

/// "Edit This Image" / "Restyle This Image" / "Add as Reference" — shared by menus.
struct ImageInputMenuItems: View {
    @Environment(AppModel.self) private var model
    let path: String
    var body: some View {
        Button("Edit This Image") { model.useImage(path, as: .edit) }
        Button("Restyle This Image") { model.useImage(path, as: .restyle) }
        Button("Add as Reference") { model.addReference(path) }
            .disabled(model.attachments.contains { $0.path == path })
    }
}

struct PendingCard: View {
    let status: String
    let progress: Double?
    let active: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Theme.placeholder)
            if active {
                Shimmer()
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            VStack(spacing: 10) {
                if active {
                    Sparkle(size: 18, color: Theme.accent.opacity(0.85))
                        .modifier(BreathingModifier())
                }
                Text(status)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(active ? Theme.secondary : Theme.tertiary)
                    .multilineTextAlignment(.center)
                    .monospacedDigit()
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.2), value: status)
                    .padding(.horizontal, 16)
            }
            if active {
                VStack {
                    Spacer()
                    ProgressTrack(progress: progress)
                        .frame(height: 3)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 16)
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.border, lineWidth: 0.75))
    }
}

struct ProgressTrack: View {
    let progress: Double?
    @State private var slide = false

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.border)
                if let p = progress {
                    Capsule().fill(Theme.accent)
                        .frame(width: max(3, g.size.width * min(max(p, 0), 1)))
                        .animation(.easeOut(duration: 0.35), value: p)
                } else {
                    Capsule().fill(Theme.accent)
                        .frame(width: g.size.width * 0.28)
                        .offset(x: slide ? g.size.width * 0.72 : 0)
                        .animation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: slide)
                        .onAppear { slide = true }
                }
            }
        }
    }
}

struct Shimmer: View {
    @State private var phase: CGFloat = -1

    var body: some View {
        GeometryReader { g in
            LinearGradient(colors: [.clear, Theme.shimmer, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: g.size.width * 0.6, height: g.size.height * 1.6)
                .rotationEffect(.degrees(12))
                .offset(x: phase * g.size.width * 1.2)
                .frame(width: g.size.width, height: g.size.height, alignment: .leading)
                .clipped()
                .onAppear {
                    withAnimation(.linear(duration: 1.8).repeatForever(autoreverses: false)) { phase = 1.2 }
                }
        }
        .allowsHitTesting(false)
    }
}

private struct BreathingModifier: ViewModifier {
    @State private var on = false
    func body(content: Content) -> some View {
        content
            .scaleEffect(on ? 1 : 0.8)
            .opacity(on ? 1 : 0.6)
            .animation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true), value: on)
            .onAppear { on = true }
    }
}

struct ErrorCard: View {
    var title = "Couldn't generate this image"
    let message: String
    var retry: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.errorText)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let retry {
                    Button("Try again", action: retry)
                        .buttonStyle(SoftButtonStyle(radius: 7, padding: EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.errorText)
                        .padding(.leading, -8)
                        .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Theme.errorFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.errorBorder, lineWidth: 0.75))
    }
}

/// A small feed turn for an app-side image action: "Removed background" with source → result.
struct ActionTurnView: View {
    @Environment(AppModel.self) private var model
    let action: FeedAction

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Sparkle(size: 16, color: Theme.accent)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(action.title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.text)
                    if let d = action.detail {
                        Text("· \(d)")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.tertiary)
                    }
                    if action.result != nil, let reveal = action.revealPath ?? action.result {
                        Button("Show in Finder") { model.showInFinder(reveal) }
                            .buttonStyle(SoftButtonStyle(radius: 7, padding: EdgeInsets(top: 3, leading: 7, bottom: 3, trailing: 7)))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.accent)
                    }
                }
                .contentTransition(.opacity)
                if let err = action.error {
                    ErrorCard(title: "Couldn't remove the background", message: err)
                        .frame(maxWidth: 520)
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        InputThumb(path: action.source, size: 72)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.tertiary)
                        Group {
                            if let r = action.result {
                                ImageCard(record: model.recents.first { $0.path == r }
                                          ?? AppModel.readSidecar(for: r) ?? ImageRecord(path: r))
                                    .transition(.opacity)
                            } else {
                                PendingCard(status: action.title, progress: nil, active: true)
                            }
                        }
                        .frame(width: size.width, height: size.height)
                    }
                }
            }
        }
        .animation(.smooth(duration: 0.3), value: action.result)
    }

    /// Result card size: the source's aspect inside 260 × 260 (brand-kit previews get a little wider).
    private var size: CGSize {
        let box: CGFloat = action.kind == .brandKit ? 320 : 260
        let px = ImageCache.pixelSize(action.result ?? action.source) ?? CGSize(width: 1, height: 1)
        let ar = px.width / max(px.height, 1)
        return ar >= 1 ? CGSize(width: box, height: (box / ar).rounded()) : CGSize(width: (box * ar).rounded(), height: box)
    }
}
