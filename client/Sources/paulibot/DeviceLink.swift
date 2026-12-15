import Foundation

/// Reliable message channel between the device client and server: a replay protocol over a reconnectable WebSocket.
/// Each application frame carries a monotonically increasing sequence number `s`; the receiver sends periodic `ack` frames;
/// frames sent while disconnected are buffered and replayed from the peer's last acknowledged sequence on reconnect.
/// Control frames (`hello`, `ready`, `resumed`, `ack`, `error`) are unsequenced.
///
/// Protocol details are specified in the connect-api documentation and schema; core logic is verified in `paulibot selfcheck`.
/// Not thread-safe: must be used only on the device client's serial queue.
final class DeviceLink {
    /// Protocol API version reported in `hello` on connect. Mismatched versions are rejected by the server (older clients must update).
    static let apiVersion = 2

    typealias Frame = [String: Any]

    struct Stats {
        var sent = 0, received = 0, resent = 0, dupes = 0, bytesOut = 0, bytesIn = 0
        var json: [String: Any] { ["sent": sent, "received": received, "resent": resent, "dupes": dupes, "bytesOut": bytesOut, "bytesIn": bytesIn] }
    }

    private let onFrame: (Frame) -> Void
    /// Schedules a delayed callback and returns a cancellation closure (replaced with manual stepping in selfcheck).
    private let after: (TimeInterval, @escaping () -> Void) -> () -> Void
    private(set) var sendSeq = 0
    private(set) var recvSeq = 0
    private(set) var stats = Stats()
    /// Outbound frames awaiting acknowledgment: sequence number paired with serialized JSON text.
    private var unacked: [(s: Int, text: String)] = []
    /// Active send transport closure, or nil when disconnected.
    private var transport: ((String) -> Void)?
    private var cancelAck: (() -> Void)?
    private var sinceAck = 0

    init(after: @escaping (TimeInterval, @escaping () -> Void) -> () -> Void, onFrame: @escaping (Frame) -> Void) {
        self.after = after
        self.onFrame = onFrame
    }

    var connected: Bool { transport != nil }
    var pending: Int { unacked.count }

    /// Attaches a new transport; `peerRecv` is the last sequence acknowledged by the peer, and all later unacked frames are replayed.
    func attach(peerRecv: Int, send: @escaping (String) -> Void) {
        transport = send
        unacked.removeAll { $0.s <= peerRecv }
        for frame in unacked {
            raw(frame.text)
            stats.resent += 1
        }
    }

    func detach() {
        transport = nil
        cancelAck?()
        cancelAck = nil
    }

    private func raw(_ text: String) {
        stats.bytesOut += text.utf16.count
        transport?(text)
    }

    func send(_ frame: Frame) {
        sendSeq += 1
        var f = frame
        f["s"] = sendSeq
        guard let text = Self.encode(f) else { return }
        unacked.append((sendSeq, text))
        stats.sent += 1
        if connected { raw(text) }
    }

    /// Processes an incoming text frame from the transport.
    func receive(_ text: String) {
        stats.bytesIn += text.utf16.count
        guard let m = Self.decode(text) else { return }
        if m["t"] as? String == "ack" {
            let acked = (m["a"] as? NSNumber)?.intValue ?? 0
            unacked.removeAll { $0.s <= acked }
            return
        }
        if let s = (m["s"] as? NSNumber)?.intValue {
            if s <= recvSeq {
                stats.dupes += 1
                return
            }
            recvSeq = s
            stats.received += 1
            scheduleAck()
        }
        onFrame(m)
    }

    private func scheduleAck() {
        sinceAck += 1
        if sinceAck >= 50 { return flushAck() }
        if cancelAck == nil { cancelAck = after(0.3) { [weak self] in self?.flushAck() } }
    }

    func flushAck() {
        cancelAck?()
        cancelAck = nil
        sinceAck = 0
        if connected, let text = Self.encode(["t": "ack", "a": recvSeq]) { transport?(text) }
    }

    static func encode(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object), let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }
}

/// Splits incoming byte chunks on LF (0x0A) only (avoiding readers that also split on U+2028). Skips empty lines.
struct LineSplitter {
    private var buffer = Data()
    /// Prefix length already scanned without finding LF (avoids rescanning multi-megabyte screenshot lines on every chunk).
    private var scanned = 0

    mutating func feed(_ chunk: Data, onLine: (String) -> Void) {
        buffer.append(chunk)
        var start = 0
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var from = scanned
            while from < raw.count, let found = memchr(base + from, 0x0A, raw.count - from) {
                let nl = base.distance(to: UnsafeRawPointer(found))
                if nl > start { onLine(String(decoding: UnsafeRawBufferPointer(rebasing: raw[start..<nl]), as: UTF8.self)) }
                start = nl + 1
                from = start
            }
        }
        if start > 0 { buffer.removeSubrange(0..<start) }
        scanned = buffer.count
    }
}
