import Foundation

// Stubs only the DeviceClient boundary so tests can deterministically sequence
// queued main-queue messages against BackendClient stop/replace operations.
// Compiles directly against the real BackendClient.swift source.
func L(_ key: String) -> String { key }
func L(_ key: String, _ args: CustomStringConvertible...) -> String { key }

final class DeviceClient {
    struct Config {
        init(environment: [String: String], cwd: String, inProcess: Bool) throws {}
    }
    struct Host {
        var line: (String) -> Void
        var errorOutput: (Data) -> Void
        var ended: (Int32, String?) -> Void
        var linkChanged: (Bool) -> Void
    }
    static var latest: DeviceClient!
    let host: Host
    var isRunning = true
    var sent: [[String: Any]] = []
    init(config: Config, host: Host) { self.host = host; Self.latest = self }
    func start() {}
    // Intentionally uncooperative on shutdown: BackendClient must never wait on an old device to release requests or drop late events.
    func terminate() {}
    func shutDown(after: Double) {}
    func send(lines: [String]) {
        sent += lines.map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }
    func emit(_ object: [String: Any]) {
        host.line(String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
    }
    func reply() {
        emit(["type": "response", "id": sent.last!["id"]!, "success": true])
    }
}

let backend = BackendClient()
var replies: [String: [Bool]] = [:]
var records: [String] = []
var exits: [Int32] = []
var links: [Bool] = []
backend.onRecord = { records.append($0["type"] as! String) }
backend.onExit = { exits.append($0) }
backend.onLink = { links.append($0) }
func start() { try! backend.start(environment: [:], cwd: "/tmp", stderrLog: "/dev/null") }
func ask(_ tag: String) {
    backend.send(["type": "get_state"]) { replies[tag, default: []].append($0["success"] as? Bool == true) }
}
func result() {
    let data = try! JSONSerialization.data(withJSONObject: ["replies": replies, "records": records, "exits": exits, "links": links])
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}
// Wait two main-queue turns instead of sleeping to drain any re-dispatched callbacks deterministically.
func drained(_ body: @escaping () -> Void) {
    DispatchQueue.main.async { DispatchQueue.main.async(execute: body) }
}

start()
let old = DeviceClient.latest!
switch CommandLine.arguments[1] {
case "replace-pending":
    ask("old")
    start()
    ask("new")
    old.reply()
    old.host.ended(7, nil)
    drained { DeviceClient.latest.reply(); drained(result) }
case "stop-restart":
    ask("old")
    backend.stop()
    backend.stop()
    start()
    ask("new")
    drained { DeviceClient.latest.reply(); drained(result) }
case "stopped-records", "replaced-records":
    old.emit(["type": "queued-old"])
    if CommandLine.arguments[1] == "stopped-records" { backend.stop() } else { start() }
    old.emit(["type": "late-old"])
    drained(result)
case "queued-response":
    ask("old")
    old.reply()
    backend.stop()
    drained(result)
case "current-events":
    backend.stop()
    start()
    ask("new")
    drained {
        old.emit(["type": "late-old"])
        old.host.linkChanged(false)
        old.host.ended(7, nil)
        DeviceClient.latest.reply()
        DeviceClient.latest.emit(["type": "current"])
        DeviceClient.latest.host.linkChanged(true)
        drained(result)
    }
default: fatalError("Unknown test scenario")
}
dispatchMain()
