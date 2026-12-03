import Foundation

// MARK: - Wire types (see SPEC.md)

struct Health: Decodable, Sendable, Equatable {
    var ok: Bool
    var api: Int?
    var state: String
    var loaded_model: String?
    var queue: Int?
    var models_dir: String?
    var images_dir: String?
    var inputs_dir: String?  // API 2
    var brands_dir: String?  // API 3

    /// Brand Kit endpoints (`/vectorize`, `/palette`, `/brandkit`) exist from API 3.
    var hasBrandKit: Bool { (api ?? 1) >= 3 }
}

struct ModelInfo: Decodable, Sendable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String
    var family: String?
    var description: String?
    var source: String?
    var downloaded: Bool
    var download_gb: Double?
    var default_steps: Int?
    var default_quantize: Int?
    var default_guidance: Double?
    var supports_negative_prompt: Bool?
    var loaded: Bool?
    // API 2 (absent on older servers → treated as unsupported)
    var supports_restyle: Bool?
    var supports_edit: Bool?
    var max_edit_images: Int?

    var familyName: String { (family?.isEmpty == false ? family! : (source == "custom" ? "Custom" : "Other")) }
    var supportsNegative: Bool { supports_negative_prompt ?? false }
    var canRestyle: Bool { supports_restyle ?? false }
    var canEdit: Bool { supports_edit ?? false }
    /// Reference images an edit accepts (assumes 3 when an edit model doesn't say).
    var maxEditImages: Int { max(1, max_edit_images ?? 3) }
    var sizeText: String? {
        guard let gb = download_gb else { return nil }
        return gb >= 10 ? "\(Int(gb.rounded())) GB" : String(format: "%.1f GB", gb)
    }
}

struct GenerateRequest: Encodable, Sendable, Equatable {
    var prompt: String
    var model: String
    /// `nil` with input images = follow the first input's aspect ratio.
    var width: Int?
    var height: Int?
    var steps: Int?
    var seed: Int?
    var count: Int
    var negative_prompt: String?
    var guidance: Double?
    // API 2 — image input
    var mode: String = "generate"
    var images: [String]? = nil
    var strength: Double? = nil

    var usesInputs: Bool { mode != "generate" && !(images?.isEmpty ?? true) }

    private enum CodingKeys: String, CodingKey {
        case prompt, model, width, height, steps, seed, count, negative_prompt, guidance, mode, images, strength
    }

    // Encode nulls explicitly so the server sees "use model default".
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(prompt, forKey: .prompt)
        try c.encode(model, forKey: .model)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode(steps, forKey: .steps)
        try c.encode(seed, forKey: .seed)
        try c.encode(count, forKey: .count)
        try c.encode(negative_prompt, forKey: .negative_prompt)
        try c.encode(guidance, forKey: .guidance)
        // Plain generation sends exactly the API 1 body.
        if usesInputs {
            try c.encode(mode, forKey: .mode)
            try c.encode(images, forKey: .images)
            try c.encode(strength, forKey: .strength)
        }
    }
}

struct JobImage: Decodable, Sendable, Equatable, Hashable {
    var path: String
    var seed: Int?
    var width: Int?
    var height: Int?
}

struct JobStatus: Decodable, Sendable, Equatable {
    var id: String
    var status: String
    var model: String?
    var prompt: String?
    var width: Int?
    var height: Int?
    var count: Int?
    var image_index: Int?
    var step: Int?
    var total_steps: Int?
    var download_progress: Double?
    var images: [JobImage]?
    var error: String?
    // API 2
    var mode: String?
    var inputs: [String]?
    var strength: Double?

    var isTerminal: Bool { ["done", "error", "cancelled"].contains(status) }
}

/// Sidecar record from `GET /images` (or read straight from disk).
struct ImageRecord: Decodable, Sendable, Identifiable, Equatable, Hashable {
    var path: String
    var prompt: String?
    var negative_prompt: String?
    var model: String?
    var model_name: String?
    var seed: Int?
    var width: Int?
    var height: Int?
    var steps: Int?
    var guidance: Double?
    var quantize: Int?
    var created: Double?
    var duration_s: Double?
    // API 2
    var mode: String?
    var inputs: [String]?
    var strength: Double?
    // API 3 — cutouts written by the app ("mode": "cutout")
    var method: String?

    var id: String { path }
    var isCutout: Bool { mode == "cutout" }
    /// The image a cutout was made from (if it still exists).
    var cutoutSource: String? {
        guard isCutout, let p = inputs?.first, FileManager.default.fileExists(atPath: p) else { return nil }
        return p
    }
    /// "restyle" / "edit" with at least one recorded input; nil for plain generations.
    var inputMode: InputMode? {
        guard let m = mode.flatMap(InputMode.init(rawValue:)), !(inputs?.isEmpty ?? true) else { return nil }
        return m
    }
    var url: URL { URL(fileURLWithPath: path) }
    var firstLine: String {
        let line = prompt?.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? url.deletingPathExtension().lastPathComponent : line
    }
}

// MARK: Brand Kit (API 3)

struct VectorizeResult: Decodable, Sendable { var svg: String; var bytes: Int? }
struct PaletteResult: Decodable, Sendable { var colors: [String] }

struct BrandKitRequest: Encodable, Sendable {
    var name: String
    var mark: String
    var background: String
    var dark_background: String
    var palette: [String]
    var icon: String? = nil
    var padding: Double
}

struct BrandKitResult: Decodable, Sendable {
    var dir: String
    var files: [String]?
    var preview: String?
}

private struct JobCreated: Decodable { var job_id: String }
private struct ServerError: Decodable { var error: String? ; var detail: String? }

enum APIError: LocalizedError {
    case badStatus(Int, String?)
    var errorDescription: String? {
        switch self {
        case .badStatus(let code, let msg): return msg ?? "Server returned HTTP \(code)."
        }
    }
}

// MARK: - Client

struct APIClient: Sendable {
    static let defaultURL = URL(string: "http://127.0.0.1:7861")!

    /// `ATELIER_SERVER_URL` overrides the base URL (used for testing against a mock).
    static let overrideURL: URL? = ProcessInfo.processInfo.environment["ATELIER_SERVER_URL"]
        .flatMap { $0.isEmpty ? nil : URL(string: $0) }

    let base: URL
    private let session: URLSession

    init(base: URL = APIClient.overrideURL ?? APIClient.defaultURL) {
        self.base = base
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil,
                         timeout: TimeInterval = 10) async throws -> Data {
        var req = URLRequest(url: URL(string: path, relativeTo: base)!)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let msg = (try? JSONDecoder().decode(ServerError.self, from: data)).flatMap { $0.error ?? $0.detail }
            throw APIError.badStatus(code, msg)
        }
        return data
    }

    func health(timeout: TimeInterval = 2) async throws -> Health {
        try JSONDecoder().decode(Health.self, from: await request("/health", timeout: timeout))
    }

    func models() async throws -> [ModelInfo] {
        try JSONDecoder().decode([ModelInfo].self, from: await request("/models"))
    }

    func generate(_ r: GenerateRequest) async throws -> String {
        let body = try JSONEncoder().encode(r)
        return try JSONDecoder().decode(JobCreated.self,
                                        from: await request("/generate", method: "POST", body: body)).job_id
    }

    func job(_ id: String) async throws -> JobStatus {
        try JSONDecoder().decode(JobStatus.self, from: await request("/jobs/\(id)", timeout: 5))
    }

    func cancel(_ id: String) async throws {
        _ = try await request("/jobs/\(id)/cancel", method: "POST", body: Data("{}".utf8))
    }

    func images(limit: Int = 100) async throws -> [ImageRecord] {
        try JSONDecoder().decode([ImageRecord].self, from: await request("/images?limit=\(limit)"))
    }

    /// Traces a PNG into an SVG next to it (vtracer on the server; can take a few seconds).
    func vectorize(_ path: String, preset: String = "logo") async throws -> VectorizeResult {
        let body = try JSONEncoder().encode(["path": path, "preset": preset])
        return try JSONDecoder().decode(VectorizeResult.self,
                                        from: await request("/vectorize", method: "POST", body: body, timeout: 120))
    }

    func palette(_ path: String, count: Int = 6) async throws -> [String] {
        let body = try JSONSerialization.data(withJSONObject: ["path": path, "count": count])
        return try JSONDecoder().decode(PaletteResult.self,
                                        from: await request("/palette", method: "POST", body: body, timeout: 30)).colors
    }

    func brandKit(_ r: BrandKitRequest) async throws -> BrandKitResult {
        try JSONDecoder().decode(BrandKitResult.self,
                                 from: await request("/brandkit", method: "POST", body: try JSONEncoder().encode(r),
                                                     timeout: 180))
    }

    func unload() async throws {
        _ = try await request("/unload", method: "POST", body: Data("{}".utf8))
    }
}

// MARK: - Offline fallback: scan the images folder directly

enum LocalLibrary {
    static let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Atelier")
    static let defaultImagesDir = root.appendingPathComponent("Images")
    static let defaultModelsDir = root.appendingPathComponent("Models")
    static let defaultBrandsDir = root.appendingPathComponent("Brands")

    static func scan(dir: URL, limit: Int = 100) -> [ImageRecord] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [ImageRecord] = []
        let decoder = JSONDecoder()
        for name in names where name.lowercased().hasSuffix(".png") {
            let png = dir.appendingPathComponent(name)
            let side = png.deletingPathExtension().appendingPathExtension("json")
            if let data = try? Data(contentsOf: side), var rec = try? decoder.decode(ImageRecord.self, from: data) {
                rec.path = png.path
                out.append(rec)
            } else {
                let mtime = (try? fm.attributesOfItem(atPath: png.path)[.modificationDate] as? Date)?
                    .timeIntervalSince1970
                out.append(ImageRecord(path: png.path, created: mtime))
            }
        }
        out.sort { ($0.created ?? 0) > ($1.created ?? 0) }
        return Array(out.prefix(limit))
    }
}
