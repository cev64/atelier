import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { model.newCanvas() } label: {
                HStack(spacing: 10) {
                    ZStack {
                        Circle().fill(Theme.accent)
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 22, height: 22)
                    Text("New canvas")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.text)
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(SoftButtonStyle(radius: 9, padding: EdgeInsets(top: 7, leading: 8, bottom: 7, trailing: 8)))
            .help("New canvas (⌘N)")
            .padding(.horizontal, 10)
            .padding(.top, 6)

            Text("Recents")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.tertiary)
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 6)

            if model.recents.isEmpty {
                Text("Images you create will show up here.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.tertiary)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(model.recents) { r in
                            RecentRow(record: r)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
                .scrollIndicators(.never)
            }

            SidebarFooter()
        }
        .frame(minWidth: 0, idealWidth: 264, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct RecentRow: View {
    @Environment(AppModel.self) private var model
    let record: ImageRecord
    @State private var hovering = false

    var body: some View {
        Button { model.viewer = record } label: {
            HStack(spacing: 10) {
                DiskImage(path: record.path, maxPixel: 96)
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.border, lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.firstLine)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SoftButtonStyle(radius: 9, padding: EdgeInsets(top: 5, leading: 6, bottom: 5, trailing: 6),
                                     active: model.viewer?.path == record.path))
        .overlay(alignment: .trailing) {
            if hovering {
                Button { model.moveToTrash(record.path) } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Theme.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .help("Move to Trash")
                .padding(.trailing, 6)
                .transition(.opacity)
            }
        }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .contextMenu { ImageContextMenu(record: record) }
        .help(record.prompt ?? record.url.lastPathComponent)
    }

    var subtitle: String {
        var name = record.model_name ?? record.model.map { model.prettyName($0) } ?? "Unknown model"
        if record.isCutout { name = "Cutout · \(name)" }
        guard let c = record.created else { return name }
        let date = Date(timeIntervalSince1970: c)
        return "\(name) · \(date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))"
    }
}

struct SidebarFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let status = model.statusLine
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                StatusDot(kind: status.kind)
                Text(status.text)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentTransition(.opacity)
                if let q = model.health?.queue, q > 0, status.kind == .busy {
                    Text("+\(q)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Theme.accent)
                        .help("\(q) more queued")
                }
                if status.kind == .offline {
                    Button("Retry") { model.retryConnection() }
                        .buttonStyle(.glassProminent)
                        .tint(Theme.accent)
                        .controlSize(.small)
                        .font(.system(size: 11.5, weight: .semibold))
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, status.kind == .offline ? 3 : 12)
            .padding(.vertical, 5)
            .glassEffect(.regular, in: .capsule)
            .help(offlineDetail ?? status.text)
            .padding(.bottom, 2)
            Button { model.openModelsFolder() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5))
                        .frame(width: 14)
                    Text("Open Models Folder")
                        .font(.system(size: 12))
                    Spacer()
                }
                .foregroundStyle(Theme.secondary)
            }
            .buttonStyle(SoftButtonStyle(radius: 7, padding: EdgeInsets(top: 5, leading: 6, bottom: 5, trailing: 6)))
            .padding(.horizontal, 4)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    var offlineDetail: String? {
        if case .offline(let msg) = model.connection { return msg }
        return nil
    }
}

struct StatusDot: View {
    let kind: AppModel.StatusKind
    @State private var pulse = false

    var color: Color {
        switch kind {
        case .ready: Theme.ready
        case .busy: Theme.accent
        case .idle: Theme.tertiary
        case .offline: Theme.errorText
        }
    }

    var body: some View {
        ZStack {
            if kind == .busy {
                Circle().fill(color.opacity(0.35))
                    .frame(width: 13, height: 13)
                    .scaleEffect(pulse ? 1 : 0.5)
                    .opacity(pulse ? 0 : 1)
                    .animation(.easeOut(duration: 1.3).repeatForever(autoreverses: false), value: pulse)
                    .onAppear { pulse = true }
                    .onDisappear { pulse = false }
            }
            Circle().fill(color).frame(width: 7, height: 7)
        }
        .frame(width: 14, height: 14)
    }
}
