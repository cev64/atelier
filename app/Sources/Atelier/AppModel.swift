import AppKit
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum AspectRatio: String, CaseIterable, Identifiable, Sendable {
    case square, portrait, landscape, wide, tall
    var id: String { rawValue }
    var label: String {
        switch self {
        case .square: "Square"
        case .portrait: "Portrait"
        case .landscape: "Landscape"
        case .wide: "Wide"
        case .tall: "Tall"
        }
    }
    var ratioText: String {
        switch self {
        case .square: "1:1"
        case .portrait: "3:4"
        case .landscape: "4:3"
        case .wide: "16:9"
        case .tall: "9:16"
        }
    }
    var size: (w: Int, h: Int) {
        switch self {
        case .square: (1024, 1024)
        case .portrait: (896, 1184)
        case .landscape: (1184, 896)
        case .wide: (1344, 768)
        case .tall: (768, 1344)
        }
    }
    static func closest(width: Int, height: Int) -> AspectRatio {
        let r = Double(width) / Double(max(height, 1))
        return allCases.min { abs(log(Double($0.size.w) / Double($0.size.h)) - log(r)) <
                              abs(log(Double($1.size.w) / Double($1.size.h)) - log(r)) } ?? .square
    }
}

enum ConnectionState: Equatable {
    case connecting
    case online
    case offline(String?)
}

enum Dropdown: Hashable { case model, aspect, count, advanced, strength }

/// How attached images are used (API 2). No attachments = plain generation.
enum InputMode: String, CaseIterable, Identifiable, Sendable {
    case restyle, edit
    var id: String { rawValue }
    var label: String { self == .restyle ? "Restyle" : "Edit" }
    var verb: String { self == .restyle ? "Restyling" : "Editing" }
}

/// An image attached to the composer.
struct Attachment: Identifiable, Equatable, Sendable {
    let id = UUID()
    var path: String
}

/// Output size the server picks for "Match input": the first input's aspect at ~1 MP, multiples of 16.
func matchedSize(forInput size: CGSize?) -> (w: Int, h: Int) {
    guard let size, size.width > 0, size.height > 0 else { return (1024, 1024) }
    let r = size.width / size.height
    let h = (1_048_576 / r).squareRoot()
    let round16 = { (v: CGFloat) in max(128, min(2048, Int((v / 16).rounded()) * 16)) }
    return (round16(h * r), round16(h))
}

// MARK: - Turn

@MainActor @Observable
final class Turn: Identifiable {
    enum Slot: Identifiable {
        case image(index: Int, JobImage)
        case active(index: Int, status: String, progress: Double?)
        case waiting(index: Int, status: String)
        case cancelled(index: Int)
        var id: Int {
            switch self {
            case .image(let i, _), .active(let i, _, _), .waiting(let i, _), .cancelled(let i): i
            }
        }
    }

    let id = UUID()
    let request: GenerateRequest
    let modelName: String
    /// Set for app-side image actions (Remove Background, Brand Kit) shown as small feed turns.
    let action: FeedAction?
    var jobID: String?
    var job: JobStatus?
    var error: String?
    var reconnecting = false
    var locallyCancelled = false
    var task: Task<Void, Never>?
    /// Image paths the user moved to the Trash; hidden from this turn's grid.
    var trashedPaths: Set<String> = []

    /// Pixel size of the first input, for sizing the placeholder before the server reports one.
    let inputSize: CGSize?

    init(request: GenerateRequest, modelName: String) {
        self.request = request
        self.modelName = modelName
        self.action = nil
        self.inputSize = request.usesInputs ? request.images?.first.flatMap(ImageCache.pixelSize) : nil
    }

    init(action: FeedAction) {
        self.request = GenerateRequest(prompt: action.title, model: "", width: nil, height: nil, steps: nil,
                                       seed: nil, count: 1, negative_prompt: nil, guidance: nil)
        self.modelName = ""
        self.action = action
        self.inputSize = nil
    }

    /// Generation in progress (action turns never count: they can't be stopped and finish quickly).
    var isActive: Bool {
        action == nil && error == nil && !locallyCancelled && !(job?.isTerminal ?? false)
    }
    var wasCancelled: Bool { locallyCancelled || job?.status == "cancelled" }
    var images: [JobImage] { job?.images ?? [] }
    var width: Int { job?.width ?? request.width ?? matchedSize(forInput: inputSize).w }
    var height: Int { job?.height ?? request.height ?? matchedSize(forInput: inputSize).h }
    /// Known once the user picked a size or the server reported the matched one.
    var hasKnownSize: Bool { request.width != nil || job?.width != nil }

    var inputMode: InputMode? { request.usesInputs ? InputMode(rawValue: request.mode) : nil }
    /// The server's copies once the job reports them, else the paths that were sent.
    var inputPaths: [String] {
        guard request.usesInputs else { return [] }
        return job?.inputs ?? request.images ?? []
    }

    /// The live status line for the image currently being worked on.
    var activeStatus: (String, Double?) {
        if reconnecting { return ("Reconnecting to server…", nil) }
        guard let job else { return ("Starting…", nil) }
        switch job.status {
        case "queued": return ("Waiting in queue", nil)
        case "downloading":
            let p = job.download_progress ?? 0
            return ("Downloading \(modelName) · \(Int((p * 100).rounded()))%", p)
        case "loading": return ("Loading model — first run takes a minute", nil)
        case "generating":
            if let s = job.step, let t = job.total_steps, t > 0 {
                return ("Step \(min(s + 1, t)) of \(t)", Double(s) / Double(t))
            }
            return ("Generating…", nil)
        case "decoding": return ("Finishing up…", 1)
        default: return (job.status.capitalized, nil)
        }
    }

    var slots: [Slot] {
        let n = max(1, job?.count ?? request.count)
        let done = images
        var out: [Slot] = []
        let currentIndex = done.count
        for i in 0..<n {
            if i < done.count {
                out.append(.image(index: i, done[i]))
            } else if errorMessage != nil {
                continue  // the error card replaces unfinished slots
            } else if locallyCancelled || job?.status == "cancelled" || job?.status == "done" {
                out.append(.cancelled(index: i))
            } else if i == currentIndex && (job?.status == "queued") && !reconnecting {
                out.append(.waiting(index: i, status: "Waiting in queue"))
            } else if i == currentIndex {
                let (text, p) = activeStatus
                out.append(.active(index: i, status: text, progress: p))
            } else {
                out.append(.waiting(index: i, status: "Up next"))
            }
        }
        return out.filter {
            if case .image(_, let img) = $0 { return !trashedPaths.contains(img.path) }
            return true
        }
    }

    var errorMessage: String? { error ?? (job?.status == "error" ? (job?.error ?? "Generation failed.") : nil) }
}

/// An app-side action on an image, shown in the feed as source → result.
@MainActor @Observable
final class FeedAction {
    enum Kind { case cutout, brandKit }
    let kind: Kind
    let source: String
    var result: String?
    /// e.g. "Colour key" or "Uprights · 24 files".
    var detail: String?
    /// Folder that "Show in Finder" reveals (brand kits), else the result itself.
    var revealPath: String?
    var error: String?

    init(kind: Kind, source: String) {
        self.kind = kind
        self.source = source
    }

    var isRunning: Bool { result == nil && error == nil }
    var title: String {
        switch kind {
        case .cutout: isRunning ? "Removing background…" : error == nil ? "Removed background" : "Remove background"
        case .brandKit: isRunning ? "Making brand kit…" : error == nil ? "Made a brand kit" : "Brand kit"
        }
    }
}

/// Small non-blocking confirmation shown at the top of the window.
struct Toast: Identifiable, Equatable {
    enum Style { case done, busy, error }
    let id = UUID()
    var style: Style
    var title: String
    var detail: String? = nil
    /// Adds a "Show in Finder" button that reveals this path.
    var revealPath: String? = nil
}

// MARK: - App model

@MainActor @Observable
final class AppModel {
    let api = APIClient()
    /// When the URL is overridden (testing), never spawn the real server.
    let managesServer = APIClient.overrideURL == nil

    var connection: ConnectionState = .connecting
    var health: Health?
    var models: [ModelInfo] = []
    var recents: [ImageRecord] = []
    var turns: [Turn] = []

    // Composer state
    var prompt = ""
    var selectedModelID: String {
        // A model picked only because the input mode needs it isn't remembered as the user's choice.
        didSet { if stashedModelID == nil { defaults.set(selectedModelID, forKey: "model") } }
    }
    var aspect: AspectRatio { didSet { defaults.set(aspect.rawValue, forKey: "aspect") } }
    var count: Int { didSet { defaults.set(count, forKey: "count") } }
    var steps: Int?
    var fixedSeed: Int?
    var negativePrompt = ""

    // Image input (API 2)
    var attachments: [Attachment] = [] { didSet { attachmentsChanged(from: oldValue) } }
    var inputMode: InputMode {
        didSet {
            defaults.set(inputMode.rawValue, forKey: "inputMode")
            if inputMode != .restyle && openDropdown == .strength { openDropdown = nil }
            reconcileModel()
        }
    }
    var strength: Double { didSet { defaults.set(strength, forKey: "strength") } }
    /// "Match input" in the aspect menu; only applies while images are attached.
    var matchInputSize = true
    var isDropTargeted = false
    /// The user's own model while an input mode temporarily needs a different one.
    private(set) var stashedModelID: String?
    static let trayLimit = 6

    // Presentation
    var openDropdown: Dropdown?
    var viewer: ImageRecord?
    var composerFocusToken = 0
    var debugForceHover = false

    // Brand Kit (API 3)
    var toast: Toast?
    var toastTask: Task<Void, Never>?
    /// The open "Make Brand Kit…" sheet.
    var brandKitDraft: BrandKitDraft?
    /// Sources currently being cut out (their menu items are disabled meanwhile).
    var cutoutsInFlight: Set<String> = []

    private let defaults = UserDefaults.standard
    private var healthLoop: Task<Void, Never>?
    /// Submissions are chained so jobs reach the server's FIFO queue in the order they were sent.
    private var submitChain: Task<Void, Never>?
    private var ensuring = false

    init() {
        selectedModelID = defaults.string(forKey: "model") ?? "z-image-turbo"
        aspect = AspectRatio(rawValue: defaults.string(forKey: "aspect") ?? "") ?? .square
        let c = defaults.integer(forKey: "count")
        count = [1, 2, 4].contains(c) ? c : 1
        inputMode = InputMode(rawValue: defaults.string(forKey: "inputMode") ?? "") ?? .edit
        let st = defaults.double(forKey: "strength")
        strength = st == 0 ? 0.6 : min(max(st, 0.05), 0.95)
    }

    // MARK: Derived

    var currentModel: ModelInfo? { models.first { $0.id == selectedModelID } }
    var currentModelName: String { currentModel?.name ?? prettyName(selectedModelID) }
    var hasActivity: Bool { !turns.isEmpty }
    var isGenerating: Bool { turns.contains { $0.isActive } }
    var imagesDir: URL { health?.images_dir.map { URL(fileURLWithPath: $0) } ?? LocalLibrary.defaultImagesDir }
    var modelsDir: URL { health?.models_dir.map { URL(fileURLWithPath: $0) } ?? LocalLibrary.defaultModelsDir }
    var inputsDir: URL {
        health?.inputs_dir.map { URL(fileURLWithPath: $0) } ?? LocalLibrary.root.appendingPathComponent("Inputs")
    }
    var brandsDir: URL { health?.brands_dir.map { URL(fileURLWithPath: $0) } ?? LocalLibrary.defaultBrandsDir }

    /// Models that can generate right now: fully downloaded catalog models and custom folders.
    var readyModels: [ModelInfo] { models.filter(\.downloaded) }

    var hasAttachments: Bool { !attachments.isEmpty }
    /// Ready models that support the current input mode.
    var compatibleModels: [ModelInfo] {
        readyModels.filter { inputMode == .edit ? $0.canEdit : $0.canRestyle }
    }
    /// What the model picker offers: everything, or only models that can restyle/edit the attachments.
    var pickerModels: [ModelInfo] { hasAttachments ? compatibleModels : readyModels }

    /// How many attachments the current mode sends (the rest are shown dimmed).
    var usableInputCount: Int {
        switch inputMode {
        case .restyle: 1
        case .edit: (currentModel?.canEdit == true ? currentModel : compatibleModels.first)?.maxEditImages ?? 3
        }
    }
    var usedAttachments: [Attachment] { Array(attachments.prefix(usableInputCount)) }

    var composerPlaceholder: String {
        guard hasAttachments else { return "Describe an image…" }
        return inputMode == .edit ? "Describe the change… e.g. make the sky purple" : "Describe the new look…"
    }

    /// Quiet notes shown beside the attachment tray.
    var trayHints: [String] {
        guard hasAttachments else { return [] }
        var out: [String] = []
        let n = usableInputCount
        if inputMode == .restyle, attachments.count > 1 { out.append("Restyle uses the first image") }
        if inputMode == .edit, attachments.count >= n {
            out.append(n == 1 ? "Edit uses one image" : "Edit uses up to \(n) images")
        }
        if let note = modelNote { out.append(note) }
        return out
    }

    var modelNote: String? {
        guard hasAttachments, !models.isEmpty else { return nil }
        if compatibleModels.isEmpty {
            return "No downloaded model can \(inputMode == .edit ? "edit" : "restyle") images"
        }
        return stashedModelID == nil ? nil : "\(inputMode.verb) uses \(currentModelName)"
    }

    var canSubmit: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!hasAttachments || !compatibleModels.isEmpty)
    }

    var modelsByFamily: [(family: String, models: [ModelInfo])] {
        var order: [String] = []
        var groups: [String: [ModelInfo]] = [:]
        for m in pickerModels {
            if groups[m.familyName] == nil { order.append(m.familyName) }
            groups[m.familyName, default: []].append(m)
        }
        // Custom models last.
        order.sort { ($0 == "Custom" ? 1 : 0) < ($1 == "Custom" ? 1 : 0) }
        return order.map { ($0, groups[$0]!) }
    }

    func prettyName(_ id: String?) -> String {
        guard let id else { return "No model" }
        return models.first { $0.id == id }?.name ?? id.replacingOccurrences(of: "custom/", with: "")
    }

    var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        let part = switch hour {
        case 5..<12: "Good morning"
        case 12..<17: "Good afternoon"
        default: "Good evening"
        }
        let first = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty ? part : "\(part), \(first)"
    }

    /// Footer status text + whether something is in progress.
    var statusLine: (text: String, kind: StatusKind) {
        switch connection {
        case .connecting: return ("Starting server…", .busy)
        case .offline: return ("Server offline", .offline)
        case .online: break
        }
        guard let h = health else { return ("Connecting…", .busy) }
        let runningTurn = turns.last { t in ["downloading", "loading", "generating", "decoding"].contains(t.job?.status ?? "") }
        let busyName = runningTurn?.modelName ?? prettyName(h.loaded_model ?? selectedModelID)
        // Prefer the running job's status (polled every 0.4 s) over the 3 s health poll.
        let state = runningTurn?.job?.status ?? h.state
        switch state {
        case "downloading":
            if let p = runningTurn?.job?.download_progress {
                return ("Downloading \(busyName) · \(Int((p * 100).rounded()))%", .busy)
            }
            return ("Downloading \(busyName)…", .busy)
        case "loading": return ("Loading \(busyName)…", .busy)
        case "generating", "decoding":
            return ("\(busyName) · generating", .busy)
        default:
            if let loaded = h.loaded_model { return ("\(prettyName(loaded)) · ready", .ready) }
            return ("Idle — model unloaded", .idle)
        }
    }

    enum StatusKind { case ready, busy, idle, offline }

    // MARK: Server lifecycle

    func start() {
        guard healthLoop == nil else { return }
        recents = LocalLibrary.scan(dir: imagesDir)
        healthLoop = Task { [weak self] in
            await self?.ensureServer()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await self?.pollHealth()
            }
        }
    }

    func retryConnection() {
        Task { await ensureServer() }
    }

    func ensureServer() async {
        guard !ensuring else { return }
        ensuring = true
        defer { ensuring = false }
        if let h = try? await api.health(timeout: 1) {
            await becameOnline(h)
            return
        }
        guard managesServer else {
            connection = .offline("Can't reach \(api.base.absoluteString)")
            return
        }
        connection = .connecting
        do {
            try ServerLauncher.spawnDetached()
        } catch {
            connection = .offline(error.localizedDescription)
            return
        }
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(500))
            if let h = try? await api.health(timeout: 1) {
                await becameOnline(h)
                return
            }
        }
        connection = .offline("The server didn't start. See ~/Library/Logs/Atelier/server.log")
    }

    private func becameOnline(_ h: Health) async {
        let wasOnline = connection == .online
        health = h
        connection = .online
        if !wasOnline {
            await refreshModels()
            await refreshRecents()
        }
    }

    func pollHealth() async {
        do {
            let h = try await api.health(timeout: 2)
            let old = health
            if connection != .online {
                await becameOnline(h)
            } else {
                health = h
            }
            if old?.loaded_model != h.loaded_model || old?.state != h.state {
                await refreshModels()
            }
        } catch {
            if connection == .online {
                connection = .offline(nil)
                recents = LocalLibrary.scan(dir: imagesDir)
            } else if case .connecting = connection {
                // ensureServer is still waiting; leave it alone.
            }
        }
    }

    func refreshModels() async {
        guard let list = try? await api.models() else { return }
        models = list
        if !readyModels.contains(where: { $0.id == selectedModelID }), let first = readyModels.first {
            selectedModelID = first.id
        }
        reconcileModel()
    }

    func refreshRecents() async {
        if let list = try? await api.images(limit: 100) {
            recents = list
        } else {
            recents = LocalLibrary.scan(dir: imagesDir)
        }
    }

    // MARK: Generation

    func newCanvas() {
        for t in turns where t.isActive { t.task?.cancel() }
        turns.removeAll()
        prompt = ""
        attachments = []
        viewer = nil
        openDropdown = nil
        composerFocusToken += 1
    }

    func selectModel(_ m: ModelInfo) {
        selectedModelID = m.id
        openDropdown = nil
    }

    /// Return in the composer.
    func submit() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard canSubmit else { NSSound.beep(); return }
        let model = currentModel
        var req = GenerateRequest(
            prompt: text, model: selectedModelID,
            width: aspect.size.w, height: aspect.size.h,
            steps: steps, seed: fixedSeed, count: count,
            negative_prompt: (model?.supportsNegative ?? false) && !negativePrompt.trimmingCharacters(in: .whitespaces).isEmpty
                ? negativePrompt : nil,
            guidance: nil)
        if hasAttachments {
            req.mode = inputMode.rawValue
            req.images = usedAttachments.map(\.path)
            req.strength = inputMode == .restyle ? strength : nil
            if matchInputSize { req.width = nil; req.height = nil }
        }
        launch(req, clearsComposer: true)
    }

    func launch(_ req: GenerateRequest, clearsComposer: Bool) {
        openDropdown = nil
        // Not-downloaded models just start: the pending card shows download progress.
        if clearsComposer {
            prompt = ""
            attachments = []
        }
        let turn = Turn(request: req, modelName: prettyName(req.model))
        withAnimation(.smooth(duration: 0.35)) { turns.append(turn) }
        turn.task = Task { [weak self] in await self?.run(turn) }
    }

    private func run(_ turn: Turn) async {
        let previous = submitChain
        let api = self.api
        let request = turn.request
        let submit = Task<Result<String, Error>, Never> {
            await previous?.value
            do { return .success(try await api.generate(request)) } catch { return .failure(error) }
        }
        submitChain = Task { _ = await submit.value }
        switch await submit.value {
        case .success(let id):
            turn.jobID = id
        case .failure(let error):
            turn.error = (error as? APIError)?.errorDescription
                ?? "Couldn't reach the server. \(error.localizedDescription)"
            return
        }
        if turn.locallyCancelled, let id = turn.jobID {
            try? await api.cancel(id)
        }
        guard let id = turn.jobID else { return }
        var failures = 0
        var lastImageCount = 0
        while !Task.isCancelled {
            do {
                let j = try await api.job(id)
                failures = 0
                turn.reconnecting = false
                if turn.job != j { turn.job = j }
                if (j.images?.count ?? 0) != lastImageCount {
                    lastImageCount = j.images?.count ?? 0
                    await refreshRecents()
                }
                if j.isTerminal { break }
            } catch {
                failures += 1
                turn.reconnecting = true
                if failures >= 40 {
                    turn.reconnecting = false
                    turn.error = "Lost connection to the server."
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
        await refreshModels()
        await refreshRecents()
    }

    /// Stop button: cancel everything running or queued.
    func stopAll() {
        for t in turns where t.isActive {
            if let id = t.jobID {
                Task { try? await api.cancel(id) }
            } else {
                // Not submitted yet: run() cancels it on the server as soon as it has an id.
                t.locallyCancelled = true
            }
        }
    }

    // MARK: Image actions

    func record(for image: JobImage, in turn: Turn) -> ImageRecord {
        if let r = recents.first(where: { $0.path == image.path }) { return r }
        if let r = Self.readSidecar(for: image.path) { return r }
        return ImageRecord(path: image.path, prompt: turn.request.prompt,
                           negative_prompt: turn.request.negative_prompt, model: turn.request.model,
                           model_name: turn.modelName, seed: image.seed,
                           width: image.width ?? turn.width, height: image.height ?? turn.height,
                           steps: turn.job?.total_steps ?? turn.request.steps,
                           mode: turn.inputMode?.rawValue, inputs: turn.inputMode == nil ? nil : turn.inputPaths,
                           strength: turn.request.strength)
    }

    static func readSidecar(for path: String) -> ImageRecord? {
        let side = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("json")
        guard let data = try? Data(contentsOf: side),
              var rec = try? JSONDecoder().decode(ImageRecord.self, from: data) else { return nil }
        rec.path = path
        return rec
    }

    func openInPreview(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") {
            NSWorkspace.shared.open([url], withApplicationAt: preview, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Moves the image and its JSON sidecar to the Trash (recoverable) and drops it from the UI.
    func moveToTrash(_ path: String) {
        let url = URL(fileURLWithPath: path)
        let sidecar = url.deletingPathExtension().appendingPathExtension("json")
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            NSSound.beep()
            return
        }
        if FileManager.default.fileExists(atPath: sidecar.path) {
            try? FileManager.default.trashItem(at: sidecar, resultingItemURL: nil)
        }
        recents.removeAll { $0.path == path }
        for t in turns where t.images.contains(where: { $0.path == path }) { t.trashedPaths.insert(path) }
        turns.removeAll { $0.action?.result == path }
        if viewer?.path == path { viewer = nil }
        Task { await refreshRecents() }
    }

    func showInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func copyImage(_ path: String) {
        let url = URL(fileURLWithPath: path)
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        if let data = try? Data(contentsOf: url) {
            item.setData(data, forType: .png)
            if let tiff = NSImage(data: data)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        }
        item.setString(url.absoluteString, forType: .fileURL)
        pb.writeObjects([item])
    }

    func reusePrompt(_ r: ImageRecord) {
        prompt = r.prompt ?? ""
        restoreInputs(of: r)
        if let m = r.model, models.contains(where: { $0.id == m }) { selectedModelID = m }
        if let w = r.width, let h = r.height { aspect = AspectRatio.closest(width: w, height: h) }
        negativePrompt = r.negative_prompt ?? ""
        viewer = nil
        composerFocusToken += 1
    }

    func rerunSameSeed(_ r: ImageRecord) {
        guard let p = r.prompt, !p.isEmpty else { return }
        let ar = AspectRatio.closest(width: r.width ?? 1024, height: r.height ?? 1024)
        var req = GenerateRequest(prompt: p, model: r.model ?? selectedModelID,
                                  width: r.width ?? ar.size.w, height: r.height ?? ar.size.h,
                                  steps: r.steps, seed: r.seed, count: 1,
                                  negative_prompt: r.negative_prompt, guidance: r.guidance)
        if let mode = r.inputMode {
            req.mode = mode.rawValue
            req.images = r.inputs
            req.strength = mode == .restyle ? (r.strength ?? strength) : nil
        }
        viewer = nil
        launch(req, clearsComposer: false)
    }

    // MARK: Image input

    /// Keeps the selected model compatible with the input mode: switches to the first model that can
    /// restyle/edit when needed, and restores the user's own model once it fits again (or the
    /// attachments are gone).
    func reconcileModel() {
        guard !models.isEmpty else { return }
        guard hasAttachments else {
            if let s = stashedModelID {
                stashedModelID = nil
                if readyModels.contains(where: { $0.id == s }) { selectedModelID = s }
            }
            return
        }
        let fits = compatibleModels
        if let s = stashedModelID, fits.contains(where: { $0.id == s }) {
            stashedModelID = nil
            selectedModelID = s
        } else if !fits.contains(where: { $0.id == selectedModelID }), let first = fits.first {
            if stashedModelID == nil { stashedModelID = selectedModelID }
            selectedModelID = first.id
        }
    }

    private func attachmentsChanged(from old: [Attachment]) {
        if old.isEmpty && !attachments.isEmpty {
            matchInputSize = true
            // Start in a mode some downloaded model supports.
            if !models.isEmpty, compatibleModels.isEmpty {
                let other: InputMode = inputMode == .edit ? .restyle : .edit
                if readyModels.contains(where: { other == .edit ? $0.canEdit : $0.canRestyle }) { inputMode = other }
            }
        }
        if attachments.isEmpty && openDropdown == .strength { openDropdown = nil }
        reconcileModel()
    }

    private var attachmentLimit: Int { inputMode == .edit ? usableInputCount : Self.trayLimit }
    var canAddAttachment: Bool { attachments.count < attachmentLimit }

    /// Appends image files (skipping duplicates and non-images), up to what the mode accepts;
    /// beeps if some didn't fit.
    func addAttachments(_ paths: [String]) {
        var list = attachments
        var refused = false
        for p in paths where !list.contains(where: { $0.path == p }) {
            let isImage = UTType(filenameExtension: (p as NSString).pathExtension)?.conforms(to: .image) ?? false
            guard isImage, FileManager.default.isReadableFile(atPath: p) else { refused = true; continue }
            if list.count >= attachmentLimit { refused = true; continue }
            list.append(Attachment(path: p))
        }
        if refused { NSSound.beep() }
        if list != attachments { attachments = list }
    }

    func removeAttachment(_ id: Attachment.ID) {
        attachments.removeAll { $0.id == id }
    }

    /// "Edit This Image" / "Restyle This Image": the image becomes the only attachment.
    func useImage(_ path: String, as mode: InputMode) {
        inputMode = mode
        attachments = [Attachment(path: path)]
        focusComposer()
    }

    /// "Add as Reference": appends to the attachments and keeps the mode.
    func addReference(_ path: String) {
        addAttachments([path])
        focusComposer()
    }

    private func focusComposer() {
        viewer = nil
        openDropdown = nil
        composerFocusToken += 1
    }

    /// Puts a record's input images (if it had any that still exist) back into the composer.
    private func restoreInputs(of r: ImageRecord) {
        let paths = (r.inputs ?? []).filter { FileManager.default.fileExists(atPath: $0) }
        guard let mode = r.inputMode, !paths.isEmpty else {
            attachments = []
            return
        }
        inputMode = mode
        if let s = r.strength { strength = min(max(s, 0.05), 0.95) }
        attachments = paths.map { Attachment(path: $0) }
        matchInputSize = true
    }

    func chooseAttachments() {
        openDropdown = nil
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        panel.message = "Choose images to restyle or edit"
        Task {
            let response: NSApplication.ModalResponse
            if let w = NSApp.keyWindow ?? NSApp.mainWindow {
                response = await panel.beginSheetModal(for: w)
            } else {
                response = panel.runModal()
            }
            guard response == .OK else { return }
            addAttachments(panel.urls.map(\.path))
            composerFocusToken += 1
        }
    }

    /// ⌘V / drops onto the prompt: image files or raw image data become attachments. Returns false
    /// when the pasteboard holds text (or nothing usable), so the text view handles it normally.
    @discardableResult
    func attachFromPasteboard(_ pb: NSPasteboard) -> Bool {
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: opts) as? [URL], !urls.isEmpty {
            addAttachments(urls.map(\.path))
            return true
        }
        guard pb.string(forType: .string) == nil,
              let data = pb.data(forType: .png) ?? pb.data(forType: .tiff) else { return false }
        if canAddAttachment, let path = storeImageData(data) {
            addAttachments([path])
        } else {
            NSSound.beep()
        }
        return true
    }

    static func pasteboardHasImage(_ pb: NSPasteboard) -> Bool {
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: [UTType.image.identifier],
        ]
        return pb.canReadObject(forClasses: [NSURL.self], options: opts)
            || (pb.string(forType: .string) == nil && pb.availableType(from: [.png, .tiff]) != nil)
    }

    /// Window-wide drop of image files (Finder) or image data (e.g. dragged out of a browser).
    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let batch = DropBatch(count: providers.count) { [weak self] paths in
            guard let self, !paths.isEmpty else { return }
            addAttachments(paths)
            focusComposer()
        }
        var accepted = false
        for (i, p) in providers.enumerated() {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                _ = p.loadDataRepresentation(for: .fileURL) { data, _ in
                    let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    let isImage = url.flatMap { UTType(filenameExtension: $0.pathExtension) }?.conforms(to: .image) ?? false
                    Task { @MainActor in batch.finish(i, isImage ? url?.path : nil) }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                _ = p.loadDataRepresentation(for: .image) { [weak self] data, _ in
                    Task { @MainActor in
                        let canAdd = self?.canAddAttachment ?? false
                        batch.finish(i, canAdd ? data.flatMap { self?.storeImageData($0) } : nil)
                    }
                }
            } else {
                batch.finish(i, nil)
            }
        }
        return accepted
    }

    /// Writes pasted/dropped image data to `Inputs/pasted-<uuid>.png` (the server copies inputs anyway).
    func storeImageData(_ data: Data) -> String? {
        guard let rep = NSBitmapImageRep(data: data),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let dir = inputsDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("pasted-\(UUID().uuidString.lowercased()).png")
        do { try png.write(to: url) } catch { return nil }
        return url.path
    }

    func unloadModel() {
        Task {
            try? await api.unload()
            await pollHealth()
            await refreshModels()
        }
    }

    func openImagesFolder() { openFolder(imagesDir) }
    func openModelsFolder() { openFolder(modelsDir) }
    func openBrandsFolder() { openFolder(brandsDir) }

    func openFolder(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }
}

/// Collects the results of several async item-provider loads and reports them once, in drop order.
@MainActor
private final class DropBatch {
    private var results: [String?]
    private var remaining: Int
    private let done: ([String]) -> Void

    init(count: Int, done: @escaping ([String]) -> Void) {
        results = Array(repeating: nil, count: count)
        remaining = count
        self.done = done
    }

    func finish(_ index: Int, _ path: String?) {
        results[index] = path
        remaining -= 1
        if remaining == 0 { done(results.compactMap { $0 }) }
    }
}
