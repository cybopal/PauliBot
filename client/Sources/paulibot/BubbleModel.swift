import AppKit
import Foundation

// Data model and pure layout/visibility rules for conversation bubbles (touches neither UI nor screen):
// transforms transcript entries into bubbles, determines pinning, and computes panel placement relative to the mascot.
// Tested directly by `selftest`. Rendering lives in BubbleViews.swift; window management in Companion.swift.
//
// Pinned bubbles stay visible until handled or explicitly dismissed (x):
//   - Backend disconnect interrupting a task (shows which step stopped and preserves partial reply)
//   - Errors
//   - Prompts waiting on the user: assistant ending with a question, confirm/handoff/select dialogs,
//     or backend startup errors
// Completed tasks (server result or concluding assistant message) auto-close after `doneHoldSeconds` (5 s)
// alongside the rest of the turn (`Bubble.autoCloses`, see `holdSeconds`).
// User-initiated stops (stop button, stop shortcut, context menu, or voice stop) also auto-close after
// `doneHoldSeconds`, showing where the task stopped; backend-disconnect interruptions remain pinned.
// All other bubbles collapse once reading time elapses.

/// A single execution step (UI step, adjustment, or tool call) folded into the Steps disclosure rather than shown as its own bubble.
struct BubbleStep: Identifiable, Equatable {
    enum Tone: Equatable { case step, adjust, tool, allowed, other }
    var id: String
    var tone: Tone
    var tag: String
    var text: String
    var detail: String = ""
}

/// Action triggered by a button on a notice, dialog, or status bubble.
enum BubbleAction: Equatable {
    case answer(String)
    case stop
    case restartBackend
    case confirmCustomServer
    case openSettings
    /// Open settings and navigate to a specific section (e.g., "account" for sign-in).
    case showSettings(String)
}

struct BubbleButton: Identifiable, Equatable {
    var title: String
    var action: BubbleAction
    var prominent = false
    var id: String { title }
}

struct Bubble: Identifiable, Equatable {
    enum Kind: Equatable {
        /// User message.
        case user
        /// Assistant message.
        case assistant
        /// Task completion result reported by the server.
        case result
        case error
        /// Task interrupted by the user or a backend disconnect.
        case interrupted
        /// Lightweight pill note (e.g., setting toggled).
        case note
        /// Live status while a task is running.
        case status
        /// Waiting for user input: confirmation, handoff, or selection.
        case dialog
        /// System notice: missing permissions, backend not connected, etc.
        case notice
    }

    var id: String
    var kind: Kind
    var text: String = ""
    /// Secondary line (status detail, dialog description, or step where the task stopped).
    var detail: String = ""
    /// Amber warning banner at the top of the status bubble (slow connection); hidden when empty.
    var warning: String = ""
    var warningDetail: String = ""
    /// Internal tag identifier (e.g., supplement, done, interrupted), localized when rendered.
    var tag: String = ""
    var steps: [BubbleStep] = []
    var buttons: [BubbleButton] = []
    /// Pinned: stays visible until handled or dismissed via x.
    var pinned = false
    /// Auto-closing outcome (done / user-stopped): collapses with the rest of the turn after `doneHoldSeconds`, or earlier via x.
    var autoCloses = false
    /// Whether the bubble can be dismissed with x. Dialogs and system notices stay until resolved.
    var dismissible = false
    /// 1-based task turn number (mid-task steer/supplement messages stay in the same turn).
    var turn = 0
    /// Original user prompt for this turn, shown on pinned/completed bubbles so standalone cards keep context.
    var context = ""
    /// Timestamp shown on pinned and completed bubbles.
    var time: Date?
    /// Whether this bubble belongs to the user side (controls alignment and styling).
    var fromUser: Bool { kind == .user }
}

/// Slow-network warning reported by the server (`net_slow` event): `text` is the headline and `detail` explains latency.
struct NetNote: Equatable {
    var text: String
    var detail: String
}

/// Snapshot of panel state extracted for pure bubble-building logic.
struct ConversationSnapshot {
    var entries: [TranscriptEntry] = []
    var busy = false
    var statusTitle = ""
    var statusDetail = ""
    var goal = ""
    var dialog: PendingDialog?
    var backendError: String?
    var backendFix = ConnectionFix.reconnect
    /// Slow-network banner shown only on the active status bubble so stale warnings never linger while idle.
    var netNote: NetNote?
    /// Unofficial custom server (`host:port`) awaiting confirmation; displays a confirmation card when non-nil.
    var pendingCustomServer: String?
    /// Active or configured unofficial custom server hostname; displays a persistent badge when non-nil.
    var activeCustomServerHost: String?
}

enum BubbleBuilder {
    struct Result: Equatable {
        /// Conversation bubbles in chronological order across all turns (filtered by BubbleVisibility).
        var messages: [Bubble] = []
        /// Live status bubble while a task is in progress.
        var status: Bubble?
        var dialog: Bubble?
        var notices: [Bubble] = []
        var isEmpty: Bool { messages.isEmpty && status == nil && dialog == nil && notices.isEmpty }
        /// Index of the most recent task turn (0 if none).
        var latestTurn: Int { messages.map(\.turn).max() ?? 0 }
    }

    /// Prefixes attached to mid-task steer entries (from text submit or voice steer) and their corresponding internal bubble tags.
    static let supplementPrefixes: [(prefix: String, tag: String)] = [("（补充）", "补充"), ("（语音插话）", "语音插话")]

    /// Parses a mid-task steer entry (typed or spoken); stays in the current turn with a tag instead of starting a new turn.
    static func supplement(_ e: TranscriptEntry) -> (text: String, tag: String)? {
        guard e.kind == .user else { return nil }
        for (prefix, tag) in supplementPrefixes where e.text.hasPrefix(prefix) { return (String(e.text.dropFirst(prefix.count)), tag) }
        return nil
    }

    static func isSupplement(_ e: TranscriptEntry) -> Bool { supplement(e) != nil }

    /// Internal tags remain canonical strings for styling, visibility rules, and self-tests, and are localized here for display.
    static func tagLabel(_ tag: String) -> String {
        switch tag {
        case "补充": return L("bubble.tag.supplement")
        case "语音插话": return L("bubble.tag.voice_steer")
        case "完成": return L("bubble.tag.done")
        case "被打断": return L("bubble.tag.interrupted")
        case "等你回复": return L("bubble.tag.waiting_reply")
        case "出错": return L("bubble.tag.error")
        case "换办法": return L("bubble.tag.adjust")
        case "工具": return L("bubble.tag.tool")
        case "放行": return L("bubble.tag.allowed")
        case "照做": return L("bubble.tag.follow")
        default: return tag
        }
    }

    /// Default internal tag for UI action steps (hides internal server-side model routing).
    static let stepTag = "照做"

    static func step(from entry: TranscriptEntry) -> BubbleStep? {
        switch entry.kind {
        case .step: return BubbleStep(id: entry.id.uuidString, tone: .step, tag: entry.tag ?? stepTag, text: entry.text, detail: entry.detail)
        case .adjust: return BubbleStep(id: entry.id.uuidString, tone: .adjust, tag: "换办法", text: entry.text, detail: entry.detail)
        case .tool: return BubbleStep(id: entry.id.uuidString, tone: .tool, tag: "工具", text: entry.text, detail: entry.detail)
        case .allowed: return BubbleStep(id: entry.id.uuidString, tone: .allowed, tag: "放行", text: entry.text, detail: entry.detail)
        default: return nil
        }
    }

    /// Splits a structured server completion report ("<headline>\n1. ...\n2. ...") into a bubble headline and folded steps.
    static func splitResult(_ text: String) -> (headline: String, steps: [BubbleStep]) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count > 1 else { return (clean(text), []) }
        var steps: [BubbleStep] = []
        var head: [String] = []
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let dot = trimmed.firstIndex(of: "."), dot != trimmed.startIndex, trimmed[trimmed.startIndex..<dot].allSatisfy(\.isNumber) {
                let body = trimmed[trimmed.index(after: dot)...].trimmingCharacters(in: .whitespaces)
                steps.append(BubbleStep(id: "result.\(i)", tone: .step, tag: stepTag, text: body))
            } else if steps.isEmpty {
                head.append(line)
            } else if !trimmed.isEmpty {
                // Append continuation lines after a numbered step to that step's detail.
                steps[steps.count - 1].detail += (steps[steps.count - 1].detail.isEmpty ? "" : "\n") + trimmed
            }
        }
        return (clean(head.joined(separator: "\n")), steps)
    }

    private static func clean(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("✓") { t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces) }
        return t
    }

    static func build(_ s: ConversationSnapshot) -> Result {
        var out = Result()
        var turn: [Bubble] = []        // Bubbles accumulated in the current turn.
        var turnSteps: [BubbleStep] = []
        var turnIndex = 0              // First task is 1; stray entries before any task are 0.
        var task = ""                  // Current turn's user prompt collapsed to one line.
        var turnLastAt = Date.distantPast   // Timestamp of the last entry in this turn (used as completion time if no server result).

        /// Finalizes a turn (when the next task begins or entries end): attaches steps, pins errors/interrupts,
        /// and marks completed outcomes as auto-closing. When `live` is true, steps stay in the status bubble.
        func closeTurn(live: Bool) {
            defer { out.messages += turn; turn = []; turnSteps = [] }
            guard !turn.isEmpty || !turnSteps.isEmpty else { return }
            if !live, !turnSteps.isEmpty {
                // Attach steps to the last reply/outcome bubble, or emit a standalone note if none exists.
                if let i = turn.lastIndex(where: { [.assistant, .result, .error, .interrupted].contains($0.kind) }) {
                    turn[i].steps = turnSteps
                } else {
                    turn.append(Bubble(id: "steps.\(turnIndex)", kind: .note, text: L("bubble.steps_done", turnSteps.count), steps: turnSteps))
                }
            }
            // Errors and backend-disconnect interrupts stay pinned (dismissible via x); user-stopped ones auto-close after `doneHoldSeconds`.
            for i in turn.indices where [.error, .interrupted].contains(turn[i].kind) {
                turn[i].pinned = !turn[i].autoCloses
                turn[i].dismissible = true
            }
            // Server completion results auto-close after `doneHoldSeconds` (and can be dismissed early via x).
            for i in turn.indices where turn[i].kind == .result {
                turn[i].autoCloses = true
                turn[i].dismissible = true
            }
            // If finished without a server result, error, or interrupt, the final assistant message is the outcome:
            // pin as waiting-for-reply if it ends with a question mark, otherwise auto-close as done.
            let concluded = turn.contains { [.result, .error, .interrupted].contains($0.kind) }
            if !live, !concluded, let i = turn.lastIndex(where: { $0.kind == .assistant }) {
                let asking = turn[i].text.hasSuffix("？") || turn[i].text.hasSuffix("?")
                turn[i].pinned = asking
                turn[i].autoCloses = !asking
                turn[i].dismissible = true
                turn[i].tag = asking ? "等你回复" : "完成"
                turn[i].time = turnLastAt
            }
            for i in turn.indices {
                turn[i].turn = turnIndex
                if turn[i].pinned || turn[i].autoCloses { turn[i].context = task }
            }
        }

        for e in s.entries {
            // The opening prompt of a new task starts the next turn; close the prior turn before recording its timestamp.
            if !(e.kind == .user && !isSupplement(e)) { turnLastAt = max(turnLastAt, e.at) }
            switch e.kind {
            case .user:
                var text = e.text
                var tag = ""
                if let extra = supplement(e) {
                    text = extra.text
                    tag = extra.tag
                } else {
                    closeTurn(live: false)
                    turnIndex += 1
                    task = text.oneLine(40)
                    turnLastAt = e.at
                }
                turn.append(Bubble(id: e.id.uuidString, kind: .user, text: text, tag: tag, time: e.at))
            case .reply:
                let text = e.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                turn.append(Bubble(id: e.id.uuidString, kind: .assistant, text: text, time: e.at))
            case .result:
                let (headline, steps) = splitResult(e.text)
                // Deduplicate when the server emits both a stepped report and a short task_end summary: keep the richer text/steps.
                if let last = turn.last, last.kind == .result {
                    if headline.count > last.text.count { turn[turn.count - 1].text = headline }
                    if !steps.isEmpty, last.steps.isEmpty { turnSteps = steps + turnSteps }
                    continue
                }
                // Suppress redundant server "Task stopped." result when an interrupted/stopped entry is already present.
                if ["任务已停止。", "Task stopped."].contains(headline), turn.contains(where: { $0.kind == .interrupted || ($0.kind == .note && ["已停止", "Stopped"].contains($0.text)) }) { continue }
                turnSteps = steps + turnSteps
                turn.append(Bubble(id: e.id.uuidString, kind: .result, text: headline,
                                   detail: e.detail.trimmingCharacters(in: .whitespacesAndNewlines), tag: "完成", time: e.at))
            case .error:
                turn.append(Bubble(id: e.id.uuidString, kind: .error, text: e.text, time: e.at))
            case .interrupted:
                // Keep any partial assistant reply in progress when interrupted, tagged with the same auto-close/pin policy.
                if let i = turn.indices.last, turn[i].kind == .assistant {
                    turn[i].pinned = !e.byUser
                    turn[i].autoCloses = e.byUser
                    turn[i].dismissible = true
                    turn[i].tag = "被打断"
                }
                var stopped = Bubble(id: e.id.uuidString, kind: .interrupted, text: e.text, detail: e.detail, tag: "被打断", time: e.at)
                stopped.autoCloses = e.byUser
                turn.append(stopped)
            case .info:
                turn.append(Bubble(id: e.id.uuidString, kind: .note, text: e.text, time: e.at))
            case .step, .adjust, .tool, .allowed:
                if let step = step(from: e) { turnSteps.append(step) }
            }
        }
        // While running, current-turn steps appear inside the live status bubble.
        let currentSteps = turnSteps
        closeTurn(live: s.busy)
        // Hide the animated "working" status bubble while a dialog is waiting on the user.
        if s.busy, s.dialog == nil {
            let detail = s.statusDetail.isEmpty ? s.goal : s.statusDetail
            out.status = Bubble(id: "status", kind: .status, text: s.statusTitle, detail: detail, warning: s.netNote?.text ?? "", warningDetail: s.netNote?.detail ?? "",
                                steps: currentSteps, buttons: [BubbleButton(title: L("common.stop"), action: .stop)], pinned: true)
        }
        if let d = s.dialog {
            out.dialog = Bubble(id: "dialog", kind: .dialog, text: d.title, detail: d.message,
                                buttons: d.options.enumerated().map { BubbleButton(title: $1, action: .answer($1), prominent: $0 == 0) }, pinned: true)
        }
        func notice(_ id: String, _ text: String, _ buttons: [BubbleButton] = []) {
            out.notices.append(Bubble(id: id, kind: .notice, text: text, buttons: buttons, pinned: true))
        }
        if let pending = s.pendingCustomServer {
            notice("notice.customServerConfirm",
                   L("bubble.custom_server.confirm_message", pending),
                   [BubbleButton(title: L("bubble.custom_server.confirm_connect"), action: .confirmCustomServer, prominent: true),
                    BubbleButton(title: L("bubble.custom_server.open_settings"), action: .showSettings("server"))])
        } else if let customHost = s.activeCustomServerHost {
            notice("notice.customServerActive",
                   L("bubble.custom_server.badge", customHost))
        }
        if let e = s.backendError {
            // Match the primary action button to the recovery fix (e.g., "Sign in" when signed out instead of "Reconnect").
            let button: BubbleButton
            switch s.backendFix {
            case .reconnect: button = BubbleButton(title: L("common.reconnect"), action: .restartBackend, prominent: true)
            case .signIn: button = BubbleButton(title: L("bubble.action.go_sign_in"), action: .showSettings("account"), prominent: true)
            case .serverSettings: button = BubbleButton(title: L("common.open_settings"), action: .showSettings("server"), prominent: true)
            }
            notice("notice.backend", e, [button])
        }
        return out
    }

    /// Duration (in seconds) before a completed or user-stopped turn auto-closes.
    static let doneHoldSeconds: Double = 5

    /// Reading-time hold duration (in seconds) before intermediate bubbles collapse: ~0.07 s per character, clamped to [8, 45].
    /// Turns containing an auto-closing completion or user-stopped bubble use a fixed `doneHoldSeconds`.
    static func holdSeconds(_ result: Result) -> Double {
        if result.messages.contains(where: { $0.turn == result.latestTurn && $0.autoCloses }) { return doneHoldSeconds }
        let chars = result.messages.suffix(3).reduce(0) { $0 + $1.text.count + $1.detail.count }
        return min(45, max(8, 5 + 0.07 * Double(chars)))
    }
}

/// Filters which conversation bubbles are currently visible (only the latest turn is shown; earlier turns are history):
///   - While active (task running, input open, pointer hovering, or within hold time): show all bubbles in the latest turn;
///   - Once inactive: show only pinned bubbles (disconnect interrupts, errors, pending questions). Completed/user-stopped turns
///     remain active for `doneHoldSeconds` and then collapse together;
///   - Dismissed bubbles (x clicked) stay hidden.
enum BubbleVisibility {
    static func visible(_ messages: [Bubble], active: Bool, dismissed: Set<String>) -> [Bubble] {
        let latest = messages.map(\.turn).max() ?? 0
        return messages.filter { $0.turn == latest && !dismissed.contains($0.id) && (active || $0.pinned) }
    }
}

// MARK: - Window Placement

/// Positions the conversation window (bubbles + input) anchored to the mascot and expanding inward on screen.
/// Pure function using AppKit coordinates (bottom-left origin):
///   - Vertically: placed above the mascot when space permits (newest bubble closest to the mascot), otherwise below;
///   - Horizontally: right-aligned when the mascot is on the right half of the screen, left-aligned otherwise;
///     the mascot's head aligns at `tailInset` from the column edge with the speech tail pointing to it.
enum CompanionGeometry {
    static let columnWidth: CGFloat = 320
    /// Outer margin reserved around the column for drop shadows.
    static let inset: CGFloat = 26
    static var windowWidth: CGFloat { columnWidth + 2 * inset }
    static let tailInset: CGFloat = 44
    static let maxWindowHeight: CGFloat = 840
    static let gap: CGFloat = 8
    static let screenMargin: CGFloat = 8
    /// Minimum vertical height considered usable above or below the mascot.
    static let minUseful: CGFloat = 180

    struct Placement: Equatable {
        var frame: NSRect
        var above: Bool
        var trailing: Bool
        /// X coordinate of the mascot's head center in window coordinates (measured from the left edge), where the tail points.
        var tailX: CGFloat
        /// Maximum content height inside the window (excluding shadow insets).
        var contentHeight: CGFloat
    }

    /// `art` is the visible mascot bounds in screen coordinates; `screen` is the visible frame of its display.
    static func place(art: NSRect, screen: NSRect) -> Placement {
        let availAbove = screen.maxY - screenMargin - (art.maxY + gap)
        let availBelow = (art.minY - gap) - (screen.minY + screenMargin)
        let above = availAbove >= minUseful || availAbove >= availBelow
        let avail = max(above ? availAbove : availBelow, 60)
        let content = min(avail, maxWindowHeight - 2 * inset)
        let height = content + 2 * inset
        let y = above ? art.maxY + gap - inset : art.minY - gap - content - inset

        let trailing = art.midX > screen.midX
        var columnLeft = trailing ? art.midX + tailInset - columnWidth : art.midX - tailInset
        let lowest = screen.minX + screenMargin
        let highest = max(screen.maxX - screenMargin - columnWidth, lowest)
        columnLeft = min(max(columnLeft, lowest), highest)
        let x = columnLeft - inset
        let tailX = min(max(art.midX - x, inset + 22), inset + columnWidth - 22)
        return Placement(frame: NSRect(x: x, y: y, width: windowWidth, height: height), above: above, trailing: trailing, tailX: tailX, contentHeight: content)
    }

    /// Picks the screen visible frame that overlaps most with the mascot.
    static func screen(for art: NSRect, in screens: [NSRect]) -> NSRect? {
        func overlap(_ s: NSRect) -> CGFloat { let i = s.intersection(art); return i.isNull ? 0 : i.width * i.height }
        guard let best = screens.max(by: { overlap($0) < overlap($1) }) else { return nil }
        return overlap(best) > 0 ? best : screens.first
    }

    /// Default mascot origin when no saved position exists: bottom-right corner of the primary display's visible area (above the Dock).
    static func defaultOrigin(windowSize: CGSize, artRectInWindow: CGRect, screen: NSRect) -> NSPoint {
        // artRectInWindow uses a top-left origin: distance from visible art bottom to window bottom is height - maxY.
        NSPoint(x: screen.maxX - 24 - artRectInWindow.maxX,
                y: screen.minY + 20 - (windowSize.height - artRectInWindow.maxY))
    }

    /// Restores a saved window origin: returns nil if the visible mascot lies completely off all screens (e.g., disconnected monitor), or clamps partially off-screen positions back inside.
    static func restoredOrigin(saved: NSPoint, windowSize: CGSize, artRectInWindow: CGRect, screens: [NSRect]) -> NSPoint? {
        // Window bottom-left origin -> visible mascot rect in screen coordinates.
        let art = NSRect(x: saved.x + artRectInWindow.minX, y: saved.y + windowSize.height - artRectInWindow.maxY,
                         width: artRectInWindow.width, height: artRectInWindow.height)
        guard let screen = self.screen(for: art, in: screens), !screen.intersection(art).isNull else { return nil }
        var origin = saved
        origin.x += art.minX < screen.minX ? screen.minX - art.minX : (art.maxX > screen.maxX ? screen.maxX - art.maxX : 0)
        origin.y += art.minY < screen.minY ? screen.minY - art.minY : (art.maxY > screen.maxY ? screen.maxY - art.maxY : 0)
        return origin
    }
}
