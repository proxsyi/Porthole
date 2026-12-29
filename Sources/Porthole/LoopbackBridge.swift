import Foundation
import Combine
import Network
import Security
import CoreFoundation

/// JPEG and accessibility geometry are ephemeral, never written to disk.
struct BridgeFrame: Sendable {
    let jpeg: Data
    let width: Int
    let height: Int
    let elements: [BridgeElement]
}

/// Coordinates are normalized relative to the captured window, not the desktop.
struct BridgeElement: Codable, Sendable {
    let role: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

enum BridgeAction: Sendable {
    case click(x: Double, y: Double)
    case text(String)
    case key(String)
    case scroll(x: Double, y: Double, dx: Int, dy: Int)
    case resize(width: Int, height: Int)
}

/// A bootstrap nonce is not the session bearer. It is short-lived, single-use,
/// and can only be exchanged by the same-origin local preview.
struct GuiBootstrapGrant {
    private let code: String
    private let expires: ContinuousClock.Instant
    private var consumed = false
    init(code: String, expires: ContinuousClock.Instant) { self.code = code; self.expires = expires }
    mutating func consume(_ proposed: String, now: ContinuousClock.Instant) -> Bool {
        guard !consumed, now < expires else { return false }
        let a = Array(code.utf8), b = Array(proposed.utf8)
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for i in a.indices { difference |= a[i] ^ b[i] }
        guard difference == 0 else { return false }
        consumed = true
        return true
    }
}

/// Origin-tab reconnect tickets are bounded, rotated on redemption, and are
/// never the session bearer. Their lifetime cannot survive native Stop.
struct ReconnectGrantStore {
    private var grants: [String: ContinuousClock.Instant] = [:]
    mutating func insert(_ code: String, now: ContinuousClock.Instant) {
        grants = grants.filter { $0.value > now }
        if grants.count >= 8, let oldest = grants.min(by: { $0.value < $1.value }) { grants[oldest.key] = nil }
        grants[code] = now.advanced(by: .seconds(300))
    }
    mutating func consume(_ code: String, now: ContinuousClock.Instant) -> Bool {
        guard let expiry = grants.removeValue(forKey: code), expiry > now else { return false }
        return true
    }
    mutating func remove(_ code: String) { grants[code] = nil }
    mutating func revokeAll() { grants.removeAll() }
}

/// Loopback-only, single-session HTTP bridge. Browser input is restricted to a
/// fixed action vocabulary; the native driver must independently authorize it.
@MainActor
final class LoopbackBridge: ObservableObject {
    @Published private(set) var url: URL?
    @Published private(set) var status = "Stopped"

    private var listener: NWListener?
    private var session: UUID?
    private var token: String?
    private var guiBootstrap: GuiBootstrapGrant?
    // Same-origin, tab-scoped one-use grants survive a reload; unlike cookies,
    // they cannot leak to an unrelated server on a different localhost port.
    private var reconnectGrants = ReconnectGrantStore()
    private var port: UInt16?
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var startTimeout: Task<Void, Never>?
    private var handler: (@MainActor (BridgeAction) async throws -> Void)?
    private var frameProvider: (@MainActor () -> BridgeFrame?)?
    private var inputInFlight = false
    private var peers: [UUID: Peer] = [:]
    private static let maxPeers = 24
    private static let maxHeader = 8192
    private static let maxBody = 8192
    private static let maxFrame = 8 * 1024 * 1024

    private final class Peer {
        let connection: NWConnection
        var buffer = Data()
        var timeout: Task<Void, Never>?
        var action: Task<Void, Never>?
        var responding = false
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private enum Failure: LocalizedError {
        case random, bind, stopped, timeout
        var errorDescription: String? {
            switch self {
            case .random: "Could not create a secure local session token."
            case .bind: "Could not start a loopback-only HTTP listener."
            case .stopped: "The session stopped before startup completed."
            case .timeout: "The local listener did not become ready."
            }
        }
    }

    func start(handler: @escaping @MainActor (BridgeAction) async throws -> Void,
               frame: @escaping @MainActor () -> BridgeFrame?) async throws {
        stop()
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw Failure.random }
        let value = random.map { String(format: "%02x", $0) }.joined()
        let id = UUID()
        let parameters = NWParameters.tcp
        // Do not use an unrestricted listener and merely filter remote clients.
        // The kernel must bind this socket to IPv4 loopback itself.
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = false
        let localListener: NWListener
        do { localListener = try NWListener(using: parameters) }
        catch { status = "Local listener failed"; throw Failure.bind }
        self.listener = localListener
        self.session = id
        self.token = value
        self.handler = handler
        self.frameProvider = frame
        status = "Starting local bridge…"

        localListener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in self?.listenerChanged(state, session: id) }
        }
        localListener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                guard let self else { connection.cancel(); return }
                self.accept(connection, session: id)
            }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                startContinuation = continuation
                startTimeout = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled, let self, self.session == id, self.port == nil else { return }
                    self.end(error: Failure.timeout, status: "Local listener timed out")
                }
                localListener.start(queue: .main)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.session == id else { return }
                self.stop()
            }
        }
    }

    func stop() { end(error: Failure.stopped, status: "Stopped") }

    private func end(error: Error, status newStatus: String) {
        // Invalidate authorization before closing sockets or resuming callers.
        session = nil; token = nil; port = nil; url = nil
        handler = nil; frameProvider = nil; inputInFlight = false; guiBootstrap = nil; reconnectGrants.revokeAll()
        startTimeout?.cancel(); startTimeout = nil
        let continuation = startContinuation; startContinuation = nil
        listener?.cancel(); listener = nil
        for peer in peers.values {
            peer.timeout?.cancel(); peer.action?.cancel(); peer.connection.cancel()
        }
        peers.removeAll()
        status = newStatus
        continuation?.resume(throwing: error)
    }

    /// Mint a fresh one-use nonce only in response to the native Open in Gui UI.
    /// The CLI never receives the session bearer and an expired/used URL is inert.
    func makeGuiBootstrapURL() throws -> URL {
        guard session != nil, token != nil, let port else { throw Failure.stopped }
        let code = try Self.randomSecret()
        guard let address = URL(string: "http://127.0.0.1:\(port)/#connect-\(code)") else { throw Failure.bind }
        guiBootstrap = GuiBootstrapGrant(code: code, expires: .now.advanced(by: .seconds(30)))
        return address
    }

    func revokeGuiBootstrap() { guiBootstrap = nil }

    // Only the isolated --fixture-server entry uses a disposable bearer for
    // HTTP boundary regression tests. No real native session exposes one in a URL.
    func fixtureAuthorizationForTest() -> String? { token }

    private static func randomSecret() throws -> String {
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw Failure.random }
        return random.map { String(format: "%02x", $0) }.joined()
    }

    private func mintReconnectGrant() throws -> String {
        let ticket = try Self.randomSecret()
        reconnectGrants.insert(ticket, now: .now)
        return ticket
    }

    private func consumeReconnectGrant(_ ticket: String) -> Bool {
        reconnectGrants.consume(ticket, now: .now)
    }

    private func respondWithCredential(_ peer: UUID, token: String) {
        do {
            let ticket = try mintReconnectGrant()
            let data = try JSONSerialization.data(withJSONObject: ["token": token, "reconnect": ticket])
            respond(peer, status: 200, type: "application/json; charset=utf-8", body: data)
        } catch { respond(peer, status: 503) }
    }

    private func listenerChanged(_ state: NWListener.State, session id: UUID) {
        guard session == id else { return }
        switch state {
        case .ready:
            guard let localPort = listener?.port?.rawValue, localPort > 0,
                  token != nil, let localURL = URL(string: "http://127.0.0.1:\(localPort)/") else {
                end(error: Failure.bind, status: "Local listener failed"); return
            }
            port = localPort; url = localURL; status = "Local bridge ready on 127.0.0.1"
            startTimeout?.cancel(); startTimeout = nil
            let continuation = startContinuation; startContinuation = nil
            continuation?.resume()
        case .failed:
            end(error: Failure.bind, status: "Local listener failed")
        case .cancelled:
            end(error: Failure.stopped, status: "Stopped")
        default: break
        }
    }

    private func accept(_ connection: NWConnection, session id: UUID) {
        guard session == id, port != nil, peers.count < Self.maxPeers,
              case .hostPort(let host, _) = connection.endpoint, host == NWEndpoint.Host("127.0.0.1") else {
            connection.cancel(); return
        }
        let peerID = UUID()
        let peer = Peer(connection)
        peers[peerID] = peer
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor [weak self] in self?.close(peerID) }
            default: break
            }
        }
        peer.timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.close(peerID)
        }
        connection.start(queue: .main)
        read(peerID: peerID, session: id)
    }

    private func close(_ peerID: UUID) {
        guard let peer = peers.removeValue(forKey: peerID) else { return }
        peer.timeout?.cancel(); peer.action?.cancel(); peer.connection.cancel()
    }

    private func read(peerID: UUID, session id: UUID) {
        guard session == id, let peer = peers[peerID], !peer.responding else { return }
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self, self.session == id, let peer = self.peers[peerID] else { return }
                guard error == nil else { self.close(peerID); return }
                if let data { peer.buffer.append(data) }
                guard peer.buffer.count <= Self.maxHeader + Self.maxBody + 4 else {
                    self.respond(peerID, status: 413); return
                }
                switch self.parse(peer.buffer) {
                case .incomplete:
                    if complete { self.close(peerID) }
                    else { self.read(peerID: peerID, session: id) }
                case .invalid(let code): self.respond(peerID, status: code)
                case .request(let request): self.route(request, peerID: peerID, session: id)
                }
            }
        }
    }

    private struct Request {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }
    private enum ParseResult { case incomplete, invalid(Int), request(Request) }

    private func parse(_ data: Data) -> ParseResult {
        let delimiter = Data([13, 10, 13, 10])
        guard let boundary = data.range(of: delimiter) else {
            return data.count > Self.maxHeader ? .invalid(431) : .incomplete
        }
        guard boundary.lowerBound <= Self.maxHeader,
              let text = String(data: data.prefix(boundary.lowerBound), encoding: .ascii) else { return .invalid(400) }
        let lines = text.components(separatedBy: "\r\n")
        guard let line = lines.first else { return .invalid(400) }
        let pieces = line.split(separator: " ", omittingEmptySubsequences: false)
        guard pieces.count == 3, pieces[2] == "HTTP/1.1", ["GET", "POST"].contains(pieces[0]),
              pieces[1].hasPrefix("/"), !pieces[1].contains("?") && !pieces[1].contains("#"),
              pieces[1].utf8.count <= 64 else { return .invalid(400) }
        var headers: [String: String] = [:]
        for header in lines.dropFirst() {
            guard let colon = header.firstIndex(of: ":") else { return .invalid(400) }
            let name = String(header[..<colon]).lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  headers[name] == nil else { return .invalid(400) }
            let value = String(header[header.index(after: colon)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard value.utf8.allSatisfy({ $0 >= 32 && $0 <= 126 || $0 == 9 }) else { return .invalid(400) }
            headers[name] = value
        }
        guard headers["transfer-encoding"] == nil, headers["expect"] == nil else { return .invalid(400) }
        let size: Int
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.count <= 6, raw.utf8.allSatisfy({ (48...57).contains($0) }),
                  let amount = Int(raw), amount >= 0 else { return .invalid(400) }
            guard amount <= Self.maxBody else { return .invalid(413) }
            size = amount
        } else { size = 0 }
        guard pieces[0] != "GET" || size == 0, pieces[0] != "POST" || headers["content-length"] != nil else { return .invalid(400) }
        let bodyStart = boundary.upperBound
        let expected = bodyStart + size
        guard data.count >= expected else { return .incomplete }
        // One request per connection; reject pipelined or trailing bytes.
        guard data.count == expected else { return .invalid(400) }
        return .request(Request(method: String(pieces[0]), path: String(pieces[1]), headers: headers,
                                 body: data.subdata(in: bodyStart..<expected)))
    }

    private func route(_ request: Request, peerID: UUID, session id: UUID) {
        guard session == id, let port, let token else { close(peerID); return }
        let host = "127.0.0.1:\(port)", origin = "http://\(host)"
        guard request.headers["host"] == host,
              request.headers["origin"] == nil || request.headers["origin"] == origin,
              request.headers["sec-fetch-site"] == nil || ["same-origin", "none"].contains(request.headers["sec-fetch-site"] ?? "") else {
            respond(peerID, status: 403); return
        }
        if request.method == "GET" {
            switch request.path {
            case "/": respond(peerID, status: 200, type: "text/html; charset=utf-8", body: Data(Self.html.utf8)); return
            case "/app.js": respond(peerID, status: 200, type: "text/javascript; charset=utf-8", body: Data(Self.javascript.utf8)); return
            case "/style.css": respond(peerID, status: 200, type: "text/css; charset=utf-8", body: Data(Self.css.utf8)); return
            default: break
            }
        }
        if request.method == "POST", request.path == "/bootstrap" {
            guard request.headers["origin"] == origin,
                  request.headers["content-type"]?.lowercased() == "application/json",
                  let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  Set(payload.keys) == ["code"], let code = payload["code"] as? String,
                  code.utf8.count == 64, var grant = guiBootstrap,
                  grant.consume(code, now: .now) else { respond(peerID, status: 403); return }
            guiBootstrap = nil
            respondWithCredential(peerID, token: token)
            return
        }
        if request.method == "POST", request.path == "/resume" {
            guard request.headers["origin"] == origin,
                  request.headers["content-type"]?.lowercased() == "application/json",
                  let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  Set(payload.keys) == ["code"], let code = payload["code"] as? String,
                  code.utf8.count == 64, consumeReconnectGrant(code) else { respond(peerID, status: 403); return }
            respondWithCredential(peerID, token: token)
            return
        }
        guard Self.constantEqual(request.headers["authorization"] ?? "", "Bearer \(token)") else {
            respond(peerID, status: 401); return
        }
        switch (request.method, request.path) {
        case ("POST", "/renew"):
            guard request.headers["origin"] == origin, request.headers["content-type"]?.lowercased() == "application/json",
                  let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  Set(payload.keys) == ["previous"], let previous = payload["previous"] as? String,
                  previous.isEmpty || previous.utf8.count == 64 else { respond(peerID, status: 403); return }
            reconnectGrants.remove(previous)
            do {
                let next = try mintReconnectGrant()
                let data = try JSONSerialization.data(withJSONObject: ["reconnect": next])
                respond(peerID, status: 200, type: "application/json; charset=utf-8", body: data)
            } catch { respond(peerID, status: 503) }
        case ("GET", "/frame"):
            guard let frame = validFrame() else { respond(peerID, status: 503); return }
            respond(peerID, status: 200, type: "image/jpeg", body: frame.jpeg)
        case ("GET", "/state"):
            guard let frame = validFrame() else { respond(peerID, status: 503); return }
            let elements = frame.elements.prefix(400).filter { Self.validElement($0) }.map {
                BridgeElement(role: String($0.role.prefix(48)), x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            }
            let info = FrameInfo(width: frame.width, height: frame.height, elements: elements)
            guard let data = try? JSONEncoder().encode(info) else { respond(peerID, status: 503); return }
            respond(peerID, status: 200, type: "application/json; charset=utf-8", body: data)
        case ("POST", "/input"):
            guard request.headers["origin"] == origin,
                  request.headers["content-type"]?.lowercased() == "application/json" else { respond(peerID, status: 403); return }
            guard let action = Self.decodeAction(request.body) else { respond(peerID, status: 400); return }
            guard !inputInFlight, let handler, let peer = peers[peerID], validFrame() != nil else {
                respond(peerID, status: 409); return
            }
            inputInFlight = true
            peer.action = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { if self.session == id { self.inputInFlight = false } }
                guard self.session == id, !Task.isCancelled else { return }
                do {
                    try await handler(action)
                    guard self.session == id, !Task.isCancelled else { return }
                    self.respond(peerID, status: 204)
                } catch {
                    // Native errors can contain sensitive app titles or paths. Never return them.
                    guard self.session == id, !Task.isCancelled else { return }
                    self.respond(peerID, status: 409)
                }
            }
        default: respond(peerID, status: 404)
        }
    }

    private struct FrameInfo: Codable { let width: Int; let height: Int; let elements: [BridgeElement] }
    private func validFrame() -> BridgeFrame? {
        guard let value = frameProvider?(), (1...8192).contains(value.width), (1...8192).contains(value.height),
              (4...Self.maxFrame).contains(value.jpeg.count), value.jpeg.starts(with: [0xFF, 0xD8]) else { return nil }
        return value
    }

    private static func validElement(_ element: BridgeElement) -> Bool {
        // Only geometry and a conventional AX role; never relay values or labels.
        element.role.utf8.count <= 48 && element.role.utf8.allSatisfy { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 95 || $0 == 32 } &&
        [element.x, element.y, element.width, element.height].allSatisfy { $0.isFinite && (0...1).contains($0) } &&
        element.width > 0 && element.height > 0 && element.x + element.width <= 1.00001 && element.y + element.height <= 1.00001
    }

    private static func constantEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for i in a.indices { difference |= a[i] ^ b[i] }
        return difference == 0
    }

    private static func decodeAction(_ data: Data) -> BridgeAction? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        func keys(_ expected: Set<String>) -> Bool { Set(object.keys) == expected.union(["type"]) }
        func number(_ name: String, _ range: ClosedRange<Double>) -> Double? {
            guard let value = object[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            let number = value.doubleValue
            return number.isFinite && range.contains(number) ? number : nil
        }
        func integer(_ name: String, _ range: ClosedRange<Int>) -> Int? {
            guard let n = number(name, Double(range.lowerBound)...Double(range.upperBound)), n.rounded(.towardZero) == n else { return nil }
            return Int(n)
        }
        switch type {
        case "click":
            guard keys(["x", "y"]), let x = number("x", 0...1), let y = number("y", 0...1) else { return nil }
            return .click(x: x, y: y)
        case "text":
            guard keys(["text"]), let value = object["text"] as? String, !value.isEmpty, value.utf8.count <= 256,
                  value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            return .text(value)
        case "key":
            guard keys(["key"]), let key = object["key"] as? String,
                  ["Backspace", "Delete", "Enter", "Tab", "Escape", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End", "PageUp", "PageDown"].contains(key) else { return nil }
            return .key(key)
        case "scroll":
            guard keys(["x", "y", "dx", "dy"]), let x = number("x", 0...1), let y = number("y", 0...1),
                  let dx = integer("dx", -240...240), let dy = integer("dy", -240...240), dx != 0 || dy != 0 else { return nil }
            return .scroll(x: x, y: y, dx: dx, dy: dy)
        case "resize":
            guard keys(["width", "height"]), let width = integer("width", 320...2400), let height = integer("height", 240...1600) else { return nil }
            return .resize(width: width, height: height)
        default: return nil
        }
    }

    private func respond(_ peerID: UUID, status code: Int, type: String = "text/plain; charset=utf-8", body: Data? = nil) {
        guard let peer = peers[peerID], !peer.responding else { return }
        peer.responding = true
        let phrase: String
        switch code {
        case 200: phrase = "OK"
        case 204: phrase = "No Content"
        case 400: phrase = "Bad Request"
        case 401: phrase = "Unauthorized"
        case 403: phrase = "Forbidden"
        case 404: phrase = "Not Found"
        case 409: phrase = "Input unavailable"
        case 413: phrase = "Payload Too Large"
        case 431: phrase = "Request Header Fields Too Large"
        case 503: phrase = "Frame unavailable"
        default: phrase = "Error"
        }
        let payload = body ?? (code == 204 ? Data() : Data(phrase.utf8))
        let header = ["HTTP/1.1 \(code) \(phrase)", "Content-Type: \(type)", "Content-Length: \(payload.count)", "Connection: close",
                      "Cache-Control: no-store, max-age=0", "Pragma: no-cache", "X-Content-Type-Options: nosniff", "Referrer-Policy: no-referrer",
                      "Cross-Origin-Resource-Policy: same-origin", "Cross-Origin-Opener-Policy: same-origin", "X-Frame-Options: DENY",
                      "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src blob:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
                      "Permissions-Policy: camera=(), microphone=(), geolocation=(), display-capture=()", "", ""].joined(separator: "\r\n")
        var output = Data(header.utf8); output.append(payload)
        peer.connection.send(content: output, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor [weak self] in self?.close(peerID) }
        })
    }

    private static let html = #"""
    <!doctype html>
    <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Porthole — Native preview</title><link rel="stylesheet" href="/style.css"><script src="/app.js" defer></script></head>
    <body><header><h1>Porthole</h1><section class="toolbar" aria-label="Preview controls">
    <label class="overlay-control" title="Show measured native accessibility regions"><input id="overlayToggle" type="checkbox"> Overlay</label>
    <div class="dimensions" aria-label="Window dimensions"><label class="sr-only" for="width">Width</label><input id="width" type="number" min="320" max="2400" value="900" title="Window width"><span aria-hidden="true">×</span><label class="sr-only" for="height">Height</label><input id="height" type="number" min="240" max="1600" value="640" title="Window height"><button id="resize" type="button">Resize</button></div>
    <details class="typing" id="typing"><summary title="Send plain text to the selected window">Text</summary><div class="popover"><label for="text" class="sr-only">Plain text</label><input id="text" type="text" autocomplete="off" spellcheck="false" maxlength="128" placeholder="Plain text"><button id="send" type="button">Send</button></div></details>
    <details class="help"><summary aria-label="Preview help" title="Preview help">?</summary><div class="popover help-popover">Click the preview to type or scroll. Never enter credentials or private data. Stop the session in Porthole.</div></details>
    </section><div class="status"><span id="indicator" aria-hidden="true"></span><strong id="status" role="status">Connecting…</strong></div></header>
    <main><div id="stage" tabindex="0" role="group" aria-label="Native window input area"><p id="empty">Waiting for window…</p><div id="window"><img id="frame" alt="Live native window" draggable="false" hidden><div id="overlay" hidden aria-hidden="true"></div></div></div><p id="actionStatus" role="status"></p></main></body></html>
    """#
    private static let css = #"""
    :root{color-scheme:light dark;font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;background:#f5f5f6;color:#202124}
    *{box-sizing:border-box}body{margin:0}header{display:flex;align-items:center;gap:16px;flex-wrap:wrap;padding:9px 14px;border-bottom:1px solid #d6d7db;background:#fff}
    h1{font-size:15px;margin:0;font-weight:650}.toolbar,.dimensions,.status{display:flex;align-items:center;gap:8px}.toolbar{margin-left:auto;flex-wrap:wrap}.status{font-size:12px;white-space:nowrap;margin-left:auto}#indicator{height:7px;width:7px;background:#999;border-radius:50%}#indicator.live{background:#25834d}
    label,summary{font-size:12px;font-weight:500}.overlay-control{display:flex;align-items:center;gap:4px;white-space:nowrap;margin-right:6px}
    input,button,summary{font:inherit;font-size:12px;padding:6px 8px;border:1px solid #c5c7cc;border-radius:5px;background:#fff;color:inherit}
    input[type=checkbox]{margin:0;padding:0;accent-color:#3778e5}input[type=number]{width:62px}button,summary{cursor:pointer;white-space:nowrap}button:disabled{opacity:.45;cursor:default}summary{list-style:none}summary::-webkit-details-marker{display:none}details{position:relative}
    .popover{position:absolute;right:0;top:calc(100% + 6px);z-index:8;display:flex;align-items:center;gap:6px;padding:8px;background:#fff;border:1px solid #d6d7db;border-radius:7px;box-shadow:0 5px 20px #0002;width:max-content;max-width:calc(100vw - 24px)}
    .popover input{width:180px}.help-popover{display:block;width:240px;font-size:12px;line-height:1.5;white-space:normal}
    input:focus-visible,button:focus-visible,summary:focus-visible,#stage:focus-visible{outline:2px solid #3778e5;outline-offset:2px}
    main{margin:0 auto;padding:8px;display:grid;gap:0}#stage{display:grid;place-items:center;min-height:calc(100dvh - 70px);background:#e7e7eb;border:1px solid #d0d1d5;border-radius:5px;padding:8px;overflow:auto;position:relative}
    #window{position:relative;max-width:100%;line-height:0;display:inline-block}#frame{display:block;max-width:100%;max-height:calc(100dvh - 84px);width:auto;height:auto;user-select:none;cursor:default}#frame[hidden],#overlay[hidden]{display:none}
    #overlay{position:absolute;inset:0;pointer-events:none}.element{position:absolute;border:1px solid #228de3;background:#2084d312;overflow:hidden;color:#1372b8;font:10px/12px system-ui}.element span{position:absolute;left:0;top:0;padding:1px 2px;background:#e6f5ff;white-space:nowrap}
    #empty{color:#686b72;font-size:13px}#actionStatus{font-size:12px;color:#805800;margin:6px 0 0}#actionStatus:empty{display:none}.sr-only{position:absolute;width:1px;height:1px;padding:0;margin:-1px;overflow:hidden;clip:rect(0,0,0,0);white-space:nowrap;border:0}
    @media(prefers-color-scheme:dark){:root{background:#161719;color:#e5e6e9}header,.popover{background:#212225;border-color:#383a40}#empty{color:#b4b6bd}#actionStatus{color:#edc46b}#stage{background:#1d1e20;border-color:#383a40}input,button,summary{background:#27282c;border-color:#45474d}.element span{background:#18374c;color:#bde3ff}}
    @media(max-width:640px){header{gap:8px;padding:8px}.toolbar{margin-left:0;gap:6px}.status{margin-left:auto}#stage{min-height:calc(100dvh - 110px)}#frame{max-height:calc(100dvh - 124px)}main{padding:5px}}
    """#
    private static let javascript = #"""
    (()=>{'use strict';
    const $=id=>document.getElementById(id), status=$('status'), indicator=$('indicator'), frame=$('frame'), overlay=$('overlay'), stage=$('stage'), empty=$('empty'), actionStatus=$('actionStatus');
    const fragment=location.hash.slice(1);history.replaceState(null,'',location.pathname);
    // Bearer stays only in memory. A rotated one-use grant is scoped by the
    // browser to this exact origin and tab, allowing ordinary reloads without
    // cookies, persistent bearer storage, or a manual copy/paste flow.
    const ticketKey='porthole-reconnect-v1';
    const validSecret=value=>typeof value==='string'&&/^[0-9a-f]{64}$/.test(value);
    const readTicket=()=>{try{return sessionStorage.getItem(ticketKey)||'';}catch{return '';}};
    const clearTicket=()=>{try{sessionStorage.removeItem(ticketKey);}catch{}};
    const saveTicket=value=>{if(!validSecret(value))return;try{sessionStorage.setItem(ticketKey,value);}catch{}};
    let started=false,replaceAuthorization=null;
    function disconnected(){status.textContent='Not connected';empty.hidden=false;empty.textContent='Open the preview from Porthole.';$('resize').disabled=true;$('send').disabled=true;}
    function begin(token){if(!validSecret(token))return;if(started){replaceAuthorization?.(token);return;}started=true;empty.hidden=false;
    const auth={'Authorization':'Bearer '+token}; let live=false, halted=false, currentURL=null, pollCount=0, busy=false, inputEpoch=0, overlayGeneration=0, queuedScroll=null;const inputQueue=[];
    const mark=(connected,message)=>{live=connected;indicator.classList.toggle('live',connected);status.textContent=message;$('resize').disabled=!connected;$('send').disabled=!connected;};
    const clear=()=>{inputEpoch++; overlayGeneration++;queuedScroll=null;for(const item of inputQueue.splice(0))item.resolve(false);frame.hidden=true;frame.removeAttribute('src');overlay.replaceChildren();overlay.hidden=true;empty.hidden=false;empty.textContent='No frame available.';if(currentURL){URL.revokeObjectURL(currentURL);currentURL=null;}};
    const request=(path,options={})=>fetch(path,{cache:'no-store',credentials:'omit',redirect:'error',signal:AbortSignal.timeout(7000),...options,headers:{...auth,...(options.headers||{})}});
    let nextRenew=Date.now()+120000, renewalInProgress=false;
    async function renew(){if(renewalInProgress||Date.now()<nextRenew||halted)return;renewalInProgress=true;nextRenew=Date.now()+120000;try{const response=await request('/renew',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({previous:readTicket()})});if(response.ok){const result=await response.json();if(validSecret(result.reconnect))saveTicket(result.reconnect);}else if(response.status===401||response.status===403){clearTicket();}}catch{}finally{renewalInProgress=false;}}
    replaceAuthorization=next=>{auth.Authorization='Bearer '+next;if(halted){halted=false;clear();mark(false,'Connecting…');void poll();}};
    const coordinates=e=>{const r=frame.getBoundingClientRect();if(frame.hidden||!r.width||!r.height)return null;let x=(e.clientX-r.left)/r.width,y=(e.clientY-r.top)/r.height;return x>=0&&x<=1&&y>=0&&y<=1?{x,y}:null;};
    function send(action){if(!live||halted)return Promise.resolve(false);if(inputQueue.length>=32){actionStatus.textContent='Input queue is full; pause briefly.';return Promise.resolve(false);}return new Promise(resolve=>{inputQueue.push({action,resolve,epoch:inputEpoch});void pump();});}
    async function pump(){if(busy||!live||halted)return;const item=inputQueue.shift();if(!item)return;if(item.epoch!==inputEpoch){item.resolve(false);void pump();return;}busy=true;try{const result=await request('/input',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(item.action)});if(result.status===401||result.status===403){halted=true;clearTicket();clear();mark(false,'Session ended');empty.textContent='Open the preview from Porthole.';item.resolve(false);}else if(!result.ok){actionStatus.textContent='Input not confirmed. Check preview.';for(const pending of inputQueue.splice(0))pending.resolve(false);item.resolve(false);}else{if(item.epoch===inputEpoch)actionStatus.textContent='';item.resolve(item.epoch===inputEpoch);}}catch{actionStatus.textContent='Input unavailable.';for(const pending of inputQueue.splice(0))pending.resolve(false);item.resolve(false);}finally{busy=false;void pump();}}
    async function updateOverlay(){const generation=++overlayGeneration;if(!$('overlayToggle').checked||!live){overlay.hidden=true;overlay.replaceChildren();return;}try{const response=await request('/state');if(!response.ok||generation!==overlayGeneration||!live)return;const data=await response.json();if(generation!==overlayGeneration||!live)return;const nodes=document.createDocumentFragment();for(const e of Array.isArray(data.elements)?data.elements.slice(0,400):[]){if(!e||!['x','y','width','height'].every(k=>Number.isFinite(e[k])&&e[k]>=0&&e[k]<=1))continue;const div=document.createElement('div');div.className='element';div.dataset.axRole=String(e.role||'');div.style.left=(e.x*100)+'%';div.style.top=(e.y*100)+'%';div.style.width=(e.width*100)+'%';div.style.height=(e.height*100)+'%';const label=document.createElement('span');label.textContent=String(e.role||'');div.appendChild(label);nodes.appendChild(div);}overlay.replaceChildren(nodes);overlay.hidden=false;}catch{overlay.hidden=true;}}
    async function poll(){if(halted)return;void renew();if(document.visibilityState==='hidden'){setTimeout(poll,750);return;}try{const response=await request('/frame');if(response.status===401||response.status===403){halted=true;clearTicket();clear();mark(false,'Session ended');empty.textContent='Open the preview from Porthole.';return;}if(!response.ok){clear();empty.textContent='Waiting for the selected window. Check Porthole for its status.';mark(false,'Waiting for window');setTimeout(poll,1000);return;}const jpeg=await response.blob();if(document.visibilityState==='hidden'){clear();mark(false,'Preview paused');setTimeout(poll,750);return;}if(jpeg.size>8388608||jpeg.type!=='image/jpeg')throw Error('Invalid frame');const url=URL.createObjectURL(jpeg);const prior=currentURL;currentURL=url;frame.src=url;frame.hidden=false;empty.hidden=true;mark(true,'Live · localhost');if(prior)URL.revokeObjectURL(prior);if(++pollCount%5===1&&$('overlayToggle').checked)await updateOverlay();setTimeout(poll,180);}catch{clear();mark(false,'Disconnected');setTimeout(poll,750);}}
    frame.addEventListener('click',e=>{if(e.button!==0)return;const p=coordinates(e);if(p&&live){stage.focus({preventScroll:true});void send({type:'click',...p});}});
    stage.addEventListener('keydown',e=>{if(!live||e.isComposing||e.metaKey||e.ctrlKey||e.altKey||e.target!==stage)return;const allowed=['Backspace','Delete','Enter','Tab','Escape','ArrowLeft','ArrowRight','ArrowUp','ArrowDown','Home','End','PageUp','PageDown'];if(allowed.includes(e.key)){if(e.key==='Escape'){stage.blur();return;}if(e.key==='Tab'&&e.shiftKey){return;}e.preventDefault();void send({type:'key',key:e.key});}else if([...e.key].length===1){e.preventDefault();void send({type:'text',text:e.key});}});
    frame.addEventListener('wheel',e=>{if(!live||document.activeElement!==stage)return;const p=coordinates(e);if(!p)return;e.preventDefault();const cap=n=>Math.max(-240,Math.min(240,Math.round(n)));queuedScroll={type:'scroll',...p,dx:cap((queuedScroll?.dx||0)+e.deltaX),dy:cap((queuedScroll?.dy||0)+e.deltaY)};},{passive:false});
    setInterval(()=>{if(queuedScroll&&!busy&&!inputQueue.length&&live){const item=queuedScroll;queuedScroll=null;if(item.dx||item.dy)void send(item);}},75);
    $('overlayToggle').addEventListener('change',()=>void updateOverlay());
    $('resize').addEventListener('click',()=>{const width=Number($('width').value),height=Number($('height').value);if(Number.isInteger(width)&&Number.isInteger(height)&&width>=320&&width<=2400&&height>=240&&height<=1600)void send({type:'resize',width,height});else actionStatus.textContent='Choose a supported window size.';});
    $('send').addEventListener('click',async()=>{const input=$('text'),text=input.value;if(text&&await send({type:'text',text})){input.value='';$('typing').open=false;stage.focus({preventScroll:true});}});
    $('text').addEventListener('keydown',e=>{if(e.key==='Enter'&&!e.isComposing){e.preventDefault();$('send').click();}});
    frame.addEventListener('error',()=>{clear();mark(false,'Frame unavailable');});document.addEventListener('visibilitychange',()=>{if(document.visibilityState==='hidden'){clear();mark(false,'Preview paused');}});window.addEventListener('pagehide',()=>{halted=true;clear();});
    mark(false,'Connecting…');void poll();}
    async function exchangeCredential(path,code){
        if(!validSecret(code)){if(!started)disconnected();return;}
        if(!started){status.textContent='Connecting…';$('resize').disabled=true;$('send').disabled=true;}
        try{const response=await fetch(path,{method:'POST',cache:'no-store',credentials:'omit',redirect:'error',signal:AbortSignal.timeout(7000),headers:{'Content-Type':'application/json'},body:JSON.stringify({code})});if(!response.ok)throw Error();const body=await response.json();if(!validSecret(body.token)||!validSecret(body.reconnect))throw Error();saveTicket(body.reconnect);begin(body.token);}catch{if(!started){clearTicket();disconnected();}}
    }
    function connectBootstrap(value){if(/^connect-[0-9a-f]{64}$/.test(value))void exchangeCredential('/bootstrap',value.slice(8));}
    window.addEventListener('hashchange',()=>{const value=location.hash.slice(1);history.replaceState(null,'',location.pathname);connectBootstrap(value);});
    if(/^connect-[0-9a-f]{64}$/.test(fragment)){connectBootstrap(fragment);}else{const ticket=readTicket();clearTicket();if(validSecret(ticket))void exchangeCredential('/resume',ticket);else disconnected();}
    })();
    """#
}
