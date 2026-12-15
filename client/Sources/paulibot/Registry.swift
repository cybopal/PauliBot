import ApplicationServices
import Foundation

/// Stable ID registry for actionable UI elements. Keeps the same ID across snapshots for `CFEqual` elements
/// so references like `e12` stay consistent across consecutive turns and change diffs.
final class Registry {
    private var idsByKey: [ElementKey: String] = [:]
    private var handles: [String: AXUIElement] = [:]
    private var lastSeen: [String: Int] = [:]
    private var counter = 0
    private(set) var generation = 0

    /// Most recent snapshot, used to verify targets during action execution.
    private(set) var last: Snapshot?
    private var lastById: [String: Actionable] = [:]
    private var ocrById: [String: OCRText] = [:]

    func begin() { generation += 1 }

    func id(for element: AXUIElement) -> String {
        let key = ElementKey(element: element)
        if let id = idsByKey[key] {
            lastSeen[id] = generation
            handles[id] = element
            return id
        }
        counter += 1
        let id = "e\(counter)"
        idsByKey[key] = id
        handles[id] = element
        lastSeen[id] = generation
        return id
    }

    /// Looks up an existing ID without assigning a new one.
    func existingId(for element: AXUIElement) -> String? { idsByKey[ElementKey(element: element)] }

    func handle(_ id: String) -> AXUIElement? { handles[id] }

    func commit(_ snapshot: Snapshot) {
        last = snapshot
        lastById = Dictionary(snapshot.actionables.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        ocrById = Dictionary(snapshot.ocr.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Evict handles unseen for > 20 generations to bound memory; numeric IDs are never recycled so stale IDs cannot alias new elements.
        let stale = lastSeen.filter { generation - $0.value > 20 }.map(\.key)
        for id in stale {
            if let handle = handles[id] { idsByKey.removeValue(forKey: ElementKey(element: handle)) }
            handles.removeValue(forKey: id)
            lastSeen.removeValue(forKey: id)
        }
    }

    func actionable(_ id: String) -> Actionable? { lastById[id] }
    func ocr(_ id: String) -> OCRText? { ocrById[id] }
}
