import AppKit
import SwiftUI

@main
struct AtelierApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Atelier", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 620)
                .task {
                    model.start()
                    DebugDriver.startIfRequested(model: model)
                }
        }
        .defaultSize(width: 1240, height: 840)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { AtelierCommands(model: model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let a = ProcessInfo.processInfo.environment["ATELIER_APPEARANCE"] {
            NSApp.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua)
        }
        NSApp.activate()
    }

    /// Quitting Atelier stops its server too, so no model is left holding memory in the background.
    /// Skipped when pointed at another server (ATELIER_SERVER_URL), e.g. the dev mock.
    func applicationWillTerminate(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["ATELIER_SERVER_URL"] == nil,
              let url = URL(string: "http://127.0.0.1:7861/shutdown") else { return }
        var req = URLRequest(url: url, timeoutInterval: 1.5)
        req.httpMethod = "POST"
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in done.signal() }.resume()
        _ = done.wait(timeout: .now() + 2)
    }
}

struct AtelierCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Canvas") { model.newCanvas() }
                .keyboardShortcut("n", modifiers: .command)
            Button("Generate") { model.submit() }
                .keyboardShortcut(.return, modifiers: .command)
            Divider()
            Button("Open Images Folder") { model.openImagesFolder() }
            Button("Open Models Folder") { model.openModelsFolder() }
        }
        CommandMenu("Model") {
            let ready = model.pickerModels
            if ready.isEmpty {
                Text("No models available")
            }
            ForEach(Array(ready.enumerated()), id: \.element.id) { idx, m in
                let toggle = Toggle(isOn: Binding(get: { model.selectedModelID == m.id },
                                                  set: { _ in model.selectModel(m) })) {
                    Text(m.name)
                }
                if idx < 9 {
                    toggle.keyboardShortcut(KeyEquivalent(Character(String(idx + 1))), modifiers: .command)
                } else {
                    toggle
                }
            }
            Divider()
            Button("Unload Model") { model.unloadModel() }
                .disabled(model.health?.loaded_model == nil)
            Button("Open Models Folder…") { model.openModelsFolder() }
        }
        CommandMenu("Brand Kit") {
            // Acts on the open image, else the newest one in the feed or Recents.
            let target = model.brandTarget
            if let target {
                Text(target.firstLine)
            }
            Button("Remove Background") { if let target { model.removeBackground(target.path) } }
                .disabled(target == nil || model.cutoutsInFlight.contains(target?.path ?? ""))
            Button("Export SVG") { if let target { model.exportSVG(target.path) } }
                .disabled(target == nil || !model.canUseBrandServer)
            Button("Make Brand Kit…") { if let target { model.openBrandKit(target.path) } }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(target == nil || !model.canUseBrandServer)
            Divider()
            Button("Copy Prompt Guide for Claude") { model.copyPromptGuide() }
                .keyboardShortcut("b", modifiers: [.command, .shift])
            Button("Open Brands Folder") { model.openBrandsFolder() }
        }
    }
}
