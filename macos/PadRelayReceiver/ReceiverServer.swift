import Foundation
import Network

enum ReceiverEvent {
    case listening
    case failed(String)
    case connected(Int, String)
    case disconnected(Int, String, Bool)
    case report(Int, GamepadState)
    case stalled(Int)
    case log(String)
}

/// TCP receiver for the PadRelay protocol.
///
/// The phone sends a 10-byte `KSH1` + six-digit pairing code handshake, expects
/// `OKR` back, then streams 12-byte big-endian input reports. Reports with the
/// acknowledgement flag set receive a one-byte `A` response.
final class ReceiverServer {
    static let port: UInt16 = 26760
    let pin: String
    var onEvent: (@MainActor (ReceiverEvent) -> Void)?

    private let queue = DispatchQueue(label: "com.kishiwifi.receiver.network")
    private var listener: NWListener?
    private var sessions: [Int: PhoneSession] = [:]
    private var stopped = false

    private func emit(_ event: ReceiverEvent) {
        DispatchQueue.main.async { self.onEvent?(event) }
    }

    init(pin: String) {
        self.pin = pin
    }

    func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            for session in Array(self.sessions.values) { session.close("Receiver stopped") }
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func startLocked() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(
                using: parameters,
                on: NWEndpoint.Port(rawValue: Self.port)!
            )
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                self?.acceptLocked(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.emit(.listening)
                case .waiting(let error):
                    self.emit(.log("Listener waiting: \(error.localizedDescription)"))
                case .failed(let error):
                    guard !self.stopped else { return }
                    self.listener?.cancel()
                    self.listener = nil
                    self.fail("Cannot listen on TCP \(Self.port): \(error.localizedDescription)")
                case .cancelled:
                    if !self.stopped {
                        self.fail("The TCP listener stopped.")
                    }
                case .setup:
                    break
                @unknown default:
                    break
                }
            }
            listener.start(queue: queue)
        } catch {
            fail("Cannot listen on TCP \(Self.port): \(error.localizedDescription)")
        }
    }

    private func fail(_ message: String) {
        stopped = true
        for session in Array(sessions.values) { session.close(message) }
        emit(.failed(message))
    }

    private func acceptLocked(_ connection: NWConnection) {
        guard !stopped, let slot = (0..<2).first(where: { sessions[$0] == nil }) else {
            connection.cancel()
            return
        }
        let session = PhoneSession(connection: connection, slot: slot, pin: pin) { [weak self] event in
            if case .disconnected = event { self?.sessions[slot] = nil }
            self?.emit(event)
        }
        sessions[slot] = session
        session.start(on: queue)
    }
}

// Each phone owns its handshake, report framing, acknowledgements and timeout.
private final class PhoneSession {
    let connection: NWConnection
    let slot: Int
    let pin: String
    let emit: (ReceiverEvent) -> Void
    var handshakeBuffer = Data()
    var reportBuffer = Data()
    var paired = false
    var closed = false
    var stalled = false
    var lastReport = DispatchTime.now()
    var watchdog: DispatchSourceTimer?

    init(connection: NWConnection, slot: Int, pin: String, emit: @escaping (ReceiverEvent) -> Void) {
        self.connection = connection
        self.slot = slot
        self.pin = pin
        self.emit = emit
    }

    func start(on queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.close(error.localizedDescription) }
        }
        connection.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.checkTimeout() }
        watchdog = timer
        timer.resume()
        receive()
    }

    private func checkTimeout() {
        let silence = Double(DispatchTime.now().uptimeNanoseconds - lastReport.uptimeNanoseconds) / 1e9
        if !paired && silence >= 2 { close("Pairing timed out") }
        else if paired && silence >= 4 { close("No complete input report for 4 seconds") }
        else if paired && !stalled && silence >= 0.75 {
            stalled = true
            emit(.stalled(slot))
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: paired ? 4096 : 10 - handshakeBuffer.count) {
            [weak self] data, _, finished, error in
            guard let self, !self.closed else { return }
            if let error { self.close(error.localizedDescription); return }
            if let data {
                if self.paired { self.consume(data) }
                else { self.handshake(data) }
            }
            if finished { self.close("Connection closed") }
            else if !self.closed { self.receive() }
        }
    }

    private func handshake(_ data: Data) {
        handshakeBuffer.append(data)
        guard handshakeBuffer.count == 10 else { return }
        guard handshakeBuffer == Data("KSH1\(pin)".utf8) else {
            close("Incorrect pairing code or protocol")
            return
        }
        paired = true
        lastReport = .now()
        send("OKR")
        emit(.connected(slot, String(describing: connection.endpoint)))
    }

    private func consume(_ data: Data) {
        reportBuffer.append(data)
        while reportBuffer.count >= 12 {
            let bytes = Array(reportBuffer.prefix(12))
            reportBuffer.removeFirst(12)
            guard let state = GamepadState.parse(bytes) else { continue }
            lastReport = .now()
            stalled = false
            emit(.report(slot, state))
            if state.flags & GamepadState.ackRequest != 0 { send("A") }
        }
    }

    private func send(_ text: String) {
        connection.send(content: Data(text.utf8), completion: .contentProcessed { [weak self] error in
            if let error { self?.close(error.localizedDescription) }
        })
    }

    func close(_ reason: String) {
        guard !closed else { return }
        closed = true
        watchdog?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        emit(.disconnected(slot, reason, paired))
    }
}
