import Darwin
import Foundation

/// Starts the local server exactly as SPEC.md describes ("Starting the server").
enum ServerLauncher {
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }
    static var python: URL { home.appendingPathComponent(".local/share/uv/tools/mflux/bin/python") }
    static var script: URL { home.appendingPathComponent(".local/share/atelier/server.py") }
    static var logFile: URL { home.appendingPathComponent("Library/Logs/Atelier/server.log") }

    enum LaunchError: LocalizedError {
        case notInstalled(String)
        case spawnFailed(Int32)
        var errorDescription: String? {
            switch self {
            case .notInstalled(let what): return "Server not installed (\(what) missing)."
            case .spawnFailed(let code): return "Could not start the server (error \(code))."
            }
        }
    }

    /// Spawns `python -I server.py` in a new session, stdout/stderr appended to the log.
    static func spawnDetached() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: python.path) else { throw LaunchError.notInstalled(python.path) }
        guard fm.fileExists(atPath: script.path) else { throw LaunchError.notInstalled(script.path) }
        try? fm.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, logFile.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let args = [python.path, "-I", script.path]
        var cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        defer { cargs.forEach { free($0) } }

        // Inherit the environment minus anything pointing the server at a test URL.
        let env = ProcessInfo.processInfo.environment
            .filter { $0.key != "ATELIER_SERVER_URL" }
            .map { "\($0.key)=\($0.value)" }
        var cenv: [UnsafeMutablePointer<CChar>?] = env.map { strdup($0) } + [nil]
        defer { cenv.forEach { free($0) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, python.path, &actions, &attr, &cargs, &cenv)
        guard rc == 0 else { throw LaunchError.spawnFailed(rc) }
    }
}
