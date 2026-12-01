import SwiftUI
import Combine
import WebKit

/// The page renders locally. Only files discovered in the character directories
/// can be requested by the model picker.
@MainActor struct CharacterPreview: NSViewRepresentable {
    let model: ReceiverModel

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "characters")
        let view = WKWebView(frame: .zero, configuration: config)
        context.coordinator.attach(view, model: model)
        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Preview") {
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "characters")
        coordinator.subscription?.cancel()
    }

    @MainActor final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var view: WKWebView?
        var subscription: AnyCancellable?
        weak var model: ReceiverModel?
        private var ready = false
        private var files: [String: URL] = [:]

        func attach(_ view: WKWebView, model: ReceiverModel) {
            self.view = view
            view.navigationDelegate = self
            self.model = model
            subscription = model.$players.combineLatest(model.$selectedSlot, model.$arenaExpanded).sink { [weak self] players, selected, expanded in
                self?.send(players, selected: selected, expanded: expanded)
            }
        }

        private func send(_ players: [ReceiverPlayer], selected: Int, expanded: Bool) {
            guard ready else { return }
            let reports = players.map { player -> String in
                let s = player.input
                return "[\(player.connected),\(s.thumbLX),\(s.thumbLY),\(s.thumbRX),\(s.thumbRY),\(s.flags),\(s.rightTrigger)]"
            }
            view?.evaluateJavaScript("preview.update([\(reports.joined(separator: ","))], \(selected), \(expanded))")
        }

        private func listModels() {
            var result: [String: URL] = [:]
            let fm = FileManager.default
            var folders = [Bundle.main.resourceURL?.appendingPathComponent("Characters")]
            let applicationSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            // Read legacy custom models too, with PadRelay files taking precedence.
            folders.append(applicationSupport?.appendingPathComponent("Kishi Receiver/Characters", isDirectory: true))
            let support = applicationSupport?.appendingPathComponent("PadRelay/Characters", isDirectory: true)
            if let support {
                try? fm.createDirectory(at: support, withIntermediateDirectories: true)
                folders.append(support)
            }
            for folder in folders.compactMap({ $0 }) {
                let urls = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
                for url in urls where url.pathExtension.lowercased() == "glb" {
                    if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                        result[url.lastPathComponent] = url
                    }
                }
            }
            files = result
            view?.callAsyncJavaScript("preview.catalog(names, choices)", arguments: ["names": result.keys.sorted(), "choices": model?.characterNames ?? []], in: nil, in: .page, completionHandler: nil)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.webView === view,
                  let request = message.body as? [String: String] else { return }
            switch request["action"] {
            case "ready":
                ready = true
                if let ground = Bundle.main.url(forResource: "arena-ground", withExtension: "jpg", subdirectory: "Preview") {
                    Task {
                        let bytes = await Task.detached { (try? Data(contentsOf: ground))?.base64EncodedString() }.value
                        if let bytes {
                            view?.callAsyncJavaScript("preview.terrain(url)", arguments: ["url": "data:image/jpeg;base64," + bytes],
                                                      in: nil, in: .page, completionHandler: nil)
                        }
                    }
                }
                listModels()
                if let model { send(model.players, selected: model.selectedSlot, expanded: model.arenaExpanded) }
            case "fullscreen":
                if let model, let window = view?.window {
                    if model.arenaExpanded { model.closeArena() }
                    else { model.expandArena(in: window) }
                }
            case "list": listModels()
            case "load":
                guard let slot = Int(request["slot"] ?? ""), (0..<2).contains(slot),
                      let name = request["name"], let url = files[name] else { return }
                model?.characterNames[slot] = name
                Task {
                    let encoded = await Task.detached(priority: .userInitiated) {
                        (try? Data(contentsOf: url))?.base64EncodedString()
                    }.value
                    view?.callAsyncJavaScript("preview.loaded(slot, name, bytes)", arguments: ["slot": slot, "name": name, "bytes": encoded ?? ""], in: nil, in: .page, completionHandler: nil)
                }
            default: break
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.isFileURL == true ? .allow : .cancel)
        }
    }
}
