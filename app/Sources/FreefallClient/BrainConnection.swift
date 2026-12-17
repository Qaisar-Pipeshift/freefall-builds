import Foundation
import FreefallCore

/// One WebSocket to the brain (`/v1/session`). Text frames are JSON
/// envelopes, binary frames are media. Callbacks arrive on the main queue.
public final class BrainConnection: NSObject, URLSessionWebSocketDelegate {
    public let url: URL
    public var onEvent: ((Envelope) -> Void)?
    public var onMedia: ((MediaFrame) -> Void)?
    public var onOpen: (() -> Void)?
    public var onClose: ((String) -> Void)?
    /// The socket and its session. A URLSession keeps its delegate (this
    /// object) alive until it is invalidated, so every end of a connection
    /// invalidates it: without that, each reconnect left one behind. Written
    /// on the main thread and on the session's queue, read by the microphone's
    /// thread: one lock.
    private let lock = NSLock()
    private var socket: URLSessionWebSocketTask?
    private var session: URLSession?
    private var opened = false
    var task: URLSessionWebSocketTask? { lock.withLock { socket } }
    public var isOpen: Bool { lock.withLock { opened } }
    /// Screen frames on their way. A brain that stops reading must not fill
    /// this Mac's memory with them: past the cap a frame is skipped, and the
    /// next one shows the newer screen anyway. Audio is never skipped.
    private var framesInFlight = 0
    static let maxFramesInFlight = 8
    public private(set) var sentFrames = 0
    public private(set) var sentEvents = 0

    public init(url: URL) { self.url = url }

    public func connect() {
        let s = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        let t = s.webSocketTask(with: url)
        t.maximumMessageSize = 16 << 20
        let old = lock.withLock { () -> URLSession? in
            defer {
                session = s
                socket = t
                framesInFlight = 0
            }
            return session
        }
        old?.invalidateAndCancel()
        t.resume()
        receive(t)
    }

    public func close() {
        let (t, s) = drop()
        t?.cancel(with: .normalClosure, reason: nil)
        s?.finishTasksAndInvalidate()
    }

    /// Lets go of the socket and its session; the caller ends them.
    private func drop() -> (URLSessionWebSocketTask?, URLSession?) {
        lock.withLock {
            defer {
                socket = nil
                session = nil
                opened = false
            }
            return (socket, session)
        }
    }

    /// Tests read outgoing events here (no socket needed).
    var sentTap: ((Envelope) -> Void)?

    public func send(_ env: Envelope) {
        guard let text = try? env.encoded() else { return }
        sentEvents += 1
        sentTap?(env)
        guard let t = task else { return }
        t.send(.string(text)) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)", t) }
        }
    }

    public func send(media: MediaFrame) {
        guard let t = task else { return }
        let isFrame = media.kind != .pcm16
        if isFrame {
            let room = lock.withLock { () -> Bool in
                guard framesInFlight < Self.maxFramesInFlight else { return false }
                framesInFlight += 1
                return true
            }
            guard room else { return }
        }
        sentFrames += 1
        t.send(.data(media.encoded())) { [weak self] err in
            guard let self else { return }
            if isFrame { self.lock.withLock { self.framesInFlight = max(0, self.framesInFlight - 1) } }
            if let err { self.closed("send failed: \(err.localizedDescription)", t) }
        }
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                self.closed(e.localizedDescription, t)
            case .success(let msg):
                if case .string(let s) = msg, let env = try? Envelope.decode(s) {
                    DispatchQueue.main.async { self.onEvent?(env) }
                } else if case .data(let d) = msg, let m = try? MediaFrame.decode(d) {
                    DispatchQueue.main.async { self.onMedia?(m) }
                }
                self.receive(t)
            }
        }
    }

    /// `t` ended. Only the socket in use counts: an older one that fails late
    /// must not take the new connection down with it.
    private func closed(_ why: String, _ t: URLSessionWebSocketTask) {
        guard task === t else { return }  // already closed, by us or by an earlier error
        let (_, s) = drop()
        s?.finishTasksAndInvalidate()
        DispatchQueue.main.async { self.onClose?(why) }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        lock.withLock { if socket === webSocketTask { opened = true } }
        DispatchQueue.main.async { self.onOpen?() }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    {
        let r = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        closed("closed (\(closeCode.rawValue))\(r.isEmpty ? "" : ": " + r)", webSocketTask)
    }
}
