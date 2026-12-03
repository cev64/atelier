import SwiftUI

/// Large in-app image viewer shown over the window.
struct ViewerOverlay: View {
    @Environment(AppModel.self) private var model
    let record: ImageRecord

    var body: some View {
        let full = AppModel.readSidecar(for: record.path) ?? record
        ZStack {
            Rectangle()
                .fill(.black.opacity(0.55))
                .ignoresSafeArea()
                .onTapGesture { close() }
            HStack(spacing: 0) {
                DiskImage(path: full.path, maxPixel: 2400, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.background.opacity(0.0001))
                    .onTapGesture(count: 2) { model.openInPreview(full.path) }
                ViewerInfo(record: full)
                    .frame(width: 300)
                    .background(Theme.surface)
            }
            .background(Theme.background)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.border, lineWidth: 0.75))
            .shadow(color: .black.opacity(0.3), radius: 30, y: 10)
            .padding(36)
            .overlay(alignment: .topLeading) {
                Button { close() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 18, height: 20)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .keyboardShortcut(.cancelAction)
                .help("Close (Esc)")
                .padding(48)
            }
        }
    }

    func close() {
        withAnimation(.easeOut(duration: 0.18)) { model.viewer = nil }
    }
}

struct ViewerInfo: View {
    @Environment(AppModel.self) private var model
    let record: ImageRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Prompt")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.tertiary)
                        .padding(.bottom, -10)
                    Text(record.prompt ?? "No prompt recorded")
                        .font(Theme.serif(16))
                        .foregroundStyle(record.prompt == nil ? Theme.secondary : Theme.text)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let neg = record.negative_prompt, !neg.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Negative").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.tertiary)
                            Text(neg).font(.system(size: 12.5)).foregroundStyle(Theme.secondary).textSelection(.enabled)
                        }
                    }
                    Divider()
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 9) {
                        if let m = record.model_name ?? record.model { row("Model", m) }
                        if let mode = record.inputMode { row("Mode", mode.label) }
                        if record.isCutout {
                            row("Mode", "Cutout")
                            if let m = record.method.flatMap(BackgroundRemover.Method.init(rawValue:)) {
                                row("Method", m.label)
                            }
                        }
                        if record.inputMode == .restyle, let st = record.strength {
                            row("Strength", "\(Int((st * 100).rounded()))%")
                        }
                        if let s = record.seed { row("Seed", String(s)) }
                        if let w = record.width, let h = record.height { row("Size", "\(w) × \(h)") }
                        if let st = record.steps { row("Steps", String(st)) }
                        if let g = record.guidance { row("Guidance", String(format: "%.1f", g)) }
                        if let q = record.quantize { row("Quantize", "\(q)-bit") }
                        if let d = record.duration_s { row("Time", String(format: "%.1f s", d)) }
                        if let c = record.created {
                            row("Created", Date(timeIntervalSince1970: c).formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                    if record.inputMode != nil || record.isCutout, let inputs = record.inputs, !inputs.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(record.isCutout ? "Source" : inputs.count == 1 ? "Input" : "Inputs")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Theme.tertiary)
                            HStack(spacing: 8) {
                                ForEach(Array(inputs.enumerated()), id: \.offset) { _, path in
                                    InputThumb(path: path, size: 56)
                                }
                            }
                        }
                    }
                }
                .padding(20)
                .padding(.top, 28)
            }
            GlassEffectContainer(spacing: 8) {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        glassLabel("Edit", "Edit This Image") {
                            model.useImage(record.path, as: .edit)
                        }
                        glassLabel("Restyle", "Restyle This Image") {
                            model.useImage(record.path, as: .restyle)
                        }
                        glassLabel("Reference", "Add as Reference") {
                            model.addReference(record.path)
                        }
                        .disabled(model.attachments.contains { $0.path == record.path })
                    }
                    HStack(spacing: 8) {
                        glassLabel("Cut Out", "Remove Background") { model.removeBackground(record.path) }
                            .disabled(model.cutoutsInFlight.contains(record.path))
                        glassLabel("SVG", model.brandServerHelp ?? "Export SVG") { model.exportSVG(record.path) }
                            .disabled(!model.canUseBrandServer)
                        glassLabel("Brand Kit", model.brandServerHelp ?? "Make Brand Kit…") {
                            model.openBrandKit(record.path)
                        }
                        .disabled(!model.canUseBrandServer)
                    }
                    HStack(spacing: 8) {
                        glassIcon("eye", "Open in Preview") { model.openInPreview(record.path) }
                        glassIcon("folder", "Show in Finder") { model.showInFinder(record.path) }
                        glassIcon("doc.on.doc", "Copy Image") { model.copyImage(record.path) }
                        glassIcon("trash", "Move to Trash (⌘⌫)") { model.moveToTrash(record.path) }
                            .keyboardShortcut(.delete, modifiers: .command)
                    }
                    HStack(spacing: 8) {
                        Button { model.reusePrompt(record) } label: {
                            Label("Reuse Prompt", systemImage: "text.cursor").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .disabled(record.prompt == nil)
                        Button { model.rerunSameSeed(record) } label: {
                            Label("Same Seed", systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(Theme.accent)
                        .disabled(record.prompt == nil || record.seed == nil)
                        .help("Run again with the same seed")
                    }
                }
                .font(.system(size: 12.5, weight: .medium))
                .controlSize(.large)
            }
            .padding(14)
        }
    }

    @ViewBuilder func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).font(.system(size: 12)).foregroundStyle(Theme.tertiary)
            Text(v).font(.system(size: 12.5).monospacedDigit()).foregroundStyle(Theme.text).textSelection(.enabled)
        }
    }

    func glassLabel(_ title: String, _ help: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .help(help)
    }

    func glassIcon(_ symbol: String, _ help: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .help(help)
    }
}
