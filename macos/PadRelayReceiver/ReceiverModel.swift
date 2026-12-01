import Foundation
import AppKit

enum ReceiverMode: String, CaseIterable, Identifiable {
    case gamepad = "Gamepad"
    case monitor = "Monitor"

    var id: String { rawValue }

    var detail: String {
        switch self {
        case .gamepad:
            return "Publishes PadRelay Gamepad to macOS games."
        case .monitor:
            return "Pairs phones for live input and the built-in arena."
        }
    }
}

enum ReceiverLogLevel {
    case info
    case success
    case warning
    case error
}

struct ReceiverLogEntry: Identifiable {
    let id = UUID()
    let date: Date
    let level: ReceiverLogLevel
    let message: String
}

struct ReceiverPlayer: Equatable {
    var peer: String?
    var input = GamepadState()
    var stalled = false
    var connected: Bool { peer != nil }
}

@MainActor
final class ReceiverModel: ObservableObject {
    @Published private(set) var selectedMode: ReceiverMode = VirtualGamepad.hasEntitlement ? .gamepad : .monitor
    @Published private(set) var isRunning = false
    @Published private(set) var players = [ReceiverPlayer(), ReceiverPlayer()]
    @Published var selectedSlot = 0
    @Published private(set) var arenaExpanded = false
    private weak var arenaWindow: NSWindow?
    private var enteredWindowFullscreen = false
    var characterNames = ["", ""]
    var isConnected: Bool { players.contains(where: \.connected) }
    var isStalled: Bool { players.filter(\.connected).allSatisfy(\.stalled) }
    var hasGamepad: Bool { !gamepads.isEmpty }
    @Published private(set) var gamepadError: String?
    @Published private(set) var pin = "------"
    @Published private(set) var localAddress = "Unavailable"
    @Published private(set) var logs: [ReceiverLogEntry] = []
    @Published private(set) var lastError: String?

    private var server: ReceiverServer?
    private var gamepads: [Int: VirtualGamepad] = [:]
    private var didAutoStart = false

    var statusText: String {
        if lastError != nil, !isRunning { return "Error" }
        if !isRunning { return "Stopped" }
        if isConnected { return isStalled ? "Controls released" : "\(players.filter(\.connected).count)/2 connected" }
        return "Waiting for phone"
    }

    var statusDetail: String {
        if let lastError, !isRunning { return lastError }
        if !isRunning { return "Receiver is not listening" }
        if isConnected {
            return players.enumerated().compactMap { slot, player in
                player.peer.map { "P\(slot + 1) · \($0)" }
            }.joined(separator: "\n")
        }
        return "Listening on TCP \(ReceiverServer.port)"
    }

    func startIfNeeded() {
        guard !didAutoStart else { return }
        didAutoStart = true
        start()
    }

    func start() {
        guard !isRunning else { return }
        lastError = nil
        gamepadError = nil
        players = [ReceiverPlayer(), ReceiverPlayer()]
        selectedSlot = 0
        pin = String(format: "%06d", Int.random(in: 0..<1_000_000))
        localAddress = LocalNetwork.primaryIPv4Address() ?? "Unavailable"

        if selectedMode == .gamepad {
            createGamepad(for: 0)
        } else {
            log("Starting in Monitor mode; no gamepad will be published.", .info)
        }

        let server = ReceiverServer(pin: pin)
        server.onEvent = { [weak self] event in self?.receive(event) }
        self.server = server
        isRunning = true
        log("Starting receiver on TCP \(ReceiverServer.port)...", .info)
        server.start()
    }

    func stop() {
        guard isRunning else { return }
        closeArena()
        server?.onEvent = nil
        server?.stop()
        server = nil
        isRunning = false
        players = [ReceiverPlayer(), ReceiverPlayer()]
        releaseGamepads()
        log("Receiver stopped.", .info)
    }

    func restart() {
        guard isRunning else {
            start()
            return
        }
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.start()
        }
    }

    func selectMode(_ mode: ReceiverMode) {
        guard selectedMode != mode else { return }
        selectedMode = mode
        if isRunning { restart() }
    }

    func expandArena(in window: NSWindow) {
        guard isConnected, !arenaExpanded else { return }
        arenaExpanded = true
        arenaWindow = window
        enteredWindowFullscreen = !window.styleMask.contains(.fullScreen)
        if enteredWindowFullscreen { window.toggleFullScreen(nil) }
    }

    func closeArena() {
        guard arenaExpanded else { return }
        arenaExpanded = false
        if enteredWindowFullscreen, let window = arenaWindow, window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        }
        arenaWindow = nil
        enteredWindowFullscreen = false
    }

    func windowExitedFullscreen(_ window: NSWindow) {
        if window === arenaWindow {
            arenaExpanded = false
            arenaWindow = nil
            enteredWindowFullscreen = false
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    func copyAddress() {
        guard localAddress != "Unavailable" else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(localAddress, forType: .string)
        log("Copied \(localAddress) to the clipboard.", .info)
    }

    private func createGamepad(for slot: Int) {
        guard gamepads[slot] == nil else { return }
        do {
            gamepads[slot] = try VirtualGamepad(slot: slot)
            log("P\(slot + 1) virtual gamepad created.", .success)
        } catch {
            fallBackToMonitor(error)
        }
    }

    private func releaseGamepads() {
        for device in gamepads.values { try? device.update(.init()) }
        gamepads.removeAll()
    }

    private func fallBackToMonitor(_ error: Error) {
        releaseGamepads()
        gamepadError = error.localizedDescription
        selectedMode = .monitor
        log(error.localizedDescription, .warning)
        log("Continuing in Monitor mode.", .warning)
    }

    private func apply(_ state: GamepadState, to slot: Int) {
        if players[slot].input != state { players[slot].input = state }
        do { try gamepads[slot]?.update(state) }
        catch { fallBackToMonitor(error) }
    }

    private func receive(_ event: ReceiverEvent) {
        switch event {
        case .listening:
            log("Pairing code \(pin).", .success)
        case .failed(let message):
            stop()
            lastError = message
            log(message, .error)
        case .connected(let slot, let peer):
            if !isConnected { selectedSlot = slot }
            players[slot] = ReceiverPlayer(peer: peer)
            if selectedMode == .gamepad { createGamepad(for: slot) }
            log("P\(slot + 1) connected from \(peer).", .success)
        case .disconnected(let slot, let reason, let paired):
            if paired {
                apply(.init(), to: slot)
                gamepads[slot] = nil
                players[slot] = ReceiverPlayer()
                if !isConnected { closeArena() }
                if selectedSlot == slot { selectedSlot = players.firstIndex(where: \.connected) ?? 0 }
            }
            log(paired ? "P\(slot + 1) disconnected: \(reason)" : "Pairing failed: \(reason)", .warning)
        case .stalled(let slot):
            players[slot].stalled = true
            apply(.init(), to: slot)
            log("P\(slot + 1) controls released; waiting for input.", .warning)
        case .report(let slot, let state):
            if players[slot].stalled { players[slot].stalled = false }
            apply(state, to: slot)
        case .log(let message):
            log(message)
        }
    }

    private func log(_ message: String, _ level: ReceiverLogLevel = .info) {
        logs.append(ReceiverLogEntry(date: Date(), level: level, message: message))
        if logs.count > 400 {
            logs.removeFirst(logs.count - 400)
        }
    }
}
