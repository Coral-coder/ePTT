import Foundation
import SwiftUI
import UIKit
import UserNotifications
import EPTTCore

/// One text or picture in a conversation.
struct ChatMessage: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case text, photo }

    var id = UUID()
    var channelID: ChannelID
    var outgoing: Bool
    /// Who sent it (incoming), for group conversations.
    var senderName: String
    var kind: Kind
    var text: String?
    /// The picture's file in the store's folder.
    var photoFile: String?
    var date: Date
    /// Incoming: it has been on screen, so it burns when the conversation closes.
    var read = false
    /// Kept: it does not burn.
    var kept = false
    /// Outgoing: still on its way.
    var sending = false
    /// Outgoing: how it went, in plain words ("Delivered", "Not delivered: …").
    var status: String?
    /// Outgoing: it reached nobody.
    var failed = false
    /// The sender's delete timer, in seconds: 0 or nil = it burns when its conversation is
    /// closed after reading; otherwise that long after `clockStart`.
    var lifetime: Int?
    /// The sender lets it be kept.
    var keepable: Bool?
    /// When its timer started: read (incoming), delivered (outgoing).
    var clockStart: Date?
    /// Who sent it (incoming): their identity ID, so a talk group purge takes only theirs.
    var senderID: String?

    var hasTimer: Bool { (lifetime ?? 0) > 0 }
    var canKeep: Bool { keepable == true }
    var expiresAt: Date? {
        guard hasTimer, !kept, let clockStart else { return nil }
        return clockStart.addingTimeInterval(TimeInterval(lifetime ?? 0))
    }
}

/// How long messages in a conversation last, set per conversation.
enum BurnTimer {
    /// Seconds; 0 = once read, when the conversation is closed.
    static let presets: [Int] = [0, 5, 30, 60, 300, 3_600, 86_400, 604_800]

    static func label(_ seconds: Int) -> String {
        switch seconds {
        case 0: return "When I leave the chat"
        case 5: return "5 seconds"
        case 30: return "30 seconds"
        case 60: return "1 minute"
        case 300: return "5 minutes"
        case 3_600: return "1 hour"
        case 86_400: return "1 day"
        case 604_800: return "1 week"
        default: return "\(seconds) seconds"
        }
    }

    /// The line at the top of a conversation.
    static func banner(_ seconds: Int) -> String {
        (seconds == 0 ? "What you send burns once it's read." : "What you send deletes \(label(seconds).lowercased()) after it's read.")
            + " What you get deletes when its sender set."
    }

    /// Under an incoming message on a timer: the sender's setting, which this phone follows.
    static func incoming(_ seconds: Int) -> String {
        "Sender set: deletes \(label(seconds).lowercased()) after reading"
    }
}

/// Texts and pictures, burn after reading: an incoming message is deleted once it has been
/// read and its conversation is closed (or the app leaves the screen), an outgoing one once it
/// has been delivered and its conversation is closed, unless it was kept. Only what hasn't
/// burned yet is on disk, protected and never backed up.
@MainActor
final class MessageStore: ObservableObject {
    static let shared = MessageStore()

    @Published private(set) var messages: [ChatMessage] = []
    /// The conversation on screen, if any: what arrives there is read at once.
    @Published var openConversation: ChannelID?
    /// A tapped notification's conversation (channel ID, hex), for the Messages screen to open.
    @Published var openRequest: String?

    /// Burst IDs of messages that arrived in the last day: the relay copy of one that came
    /// straight through is not shown twice.
    private var seen: [String: Date] = [:]

    /// Each conversation's delete timer in seconds (channel ID, hex), for what we send.
    @Published private(set) var timers: [String: Int] = [:]

    private struct Saved: Codable {
        var messages: [ChatMessage]
        var seen: [String: Date]
        var timers: [String: Int]?
    }

    private static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = base.appendingPathComponent("Messages", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                     attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        return dir
    }

    private static var file: URL { folder.appendingPathComponent("messages.json") }

    private init() {
        if let data = try? Data(contentsOf: Self.file), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            messages = saved.messages
            seen = saved.seen
            timers = saved.timers ?? [:]
        }
        // Anything that was mid-send when the app stopped never finished.
        for i in messages.indices where messages[i].sending {
            messages[i].sending = false
            messages[i].failed = true
            messages[i].status = "Not delivered: the app closed before it was sent"
        }
        burnRead(in: nil)
        expire()
        removeStrayPhotos()
    }

    // MARK: - Reading

    func messages(in channel: ChannelID) -> [ChatMessage] {
        messages.filter { $0.channelID == channel }
    }

    func last(in channel: ChannelID) -> ChatMessage? {
        messages.last { $0.channelID == channel }
    }

    func unread(in channel: ChannelID) -> Int {
        messages.reduce(0) { $0 + ($1.channelID == channel && !$1.outgoing && !$1.read ? 1 : 0) }
    }

    var totalUnread: Int { messages.reduce(0) { $0 + (!$1.outgoing && !$1.read ? 1 : 0) } }

    func photoURL(_ message: ChatMessage) -> URL? {
        message.photoFile.map { Self.folder.appendingPathComponent($0) }
    }

    private let images = NSCache<NSString, UIImage>()

    func image(_ message: ChatMessage) -> UIImage? {
        guard let file = message.photoFile else { return nil }
        if let cached = images.object(forKey: file as NSString) { return cached }
        guard let image = UIImage(contentsOfFile: Self.folder.appendingPathComponent(file).path) else { return nil }
        images.setObject(image, forKey: file as NSString)
        return image
    }

    // MARK: - Sending

    func timer(for channel: ChannelID) -> Int { timers[channel.description] ?? 0 }

    func setTimer(_ seconds: Int, for channel: ChannelID) {
        timers[channel.description] = seconds == 0 ? nil : seconds
        save()
    }

    func sendText(_ raw: String, to channel: ChannelID, keepable: Bool = false, engine: PTTEngine) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var message = ChatMessage(channelID: channel, outgoing: true, senderName: "", kind: .text, text: text, date: Date())
        message.lifetime = timer(for: channel)
        message.keepable = keepable
        message.sending = true
        guard Data(text.utf8).count <= ContentBurst.maxTextBytes else {
            message.sending = false
            message.failed = true
            message.status = "Not sent: too long (up to about \(ContentBurst.maxTextBytes / 1024) KB of text)"
            append(message)
            return
        }
        append(message)
        engine.sendContent(Data(text.utf8), codec: .text, on: channel, id: message.id, options: options(message))
    }

    private func options(_ message: ChatMessage) -> ContentOptions {
        ContentOptions(lifetime: UInt32(max(0, message.lifetime ?? 0)), keepable: message.canKeep)
    }

    /// A picture already made small enough to send by `PhotoPrep` (nil: it couldn't be read).
    func sendPhoto(jpeg: Data?, to channel: ChannelID, keepable: Bool = false, engine: PTTEngine) {
        var message = ChatMessage(channelID: channel, outgoing: true, senderName: "", kind: .photo, date: Date())
        message.lifetime = timer(for: channel)
        message.keepable = keepable
        guard let jpeg, jpeg.count <= ContentBurst.maxImageBytes else {
            message.failed = true
            message.status = "Not sent: that picture couldn't be read"
            append(message)
            return
        }
        let name = message.id.uuidString + ".jpg"
        guard write(jpeg, to: name) else {
            message.failed = true
            message.status = "Not sent: there's no room to keep it"
            append(message)
            return
        }
        message.photoFile = name
        message.sending = true
        append(message)
        engine.sendContent(jpeg, codec: .jpeg, on: channel, id: message.id, options: options(message))
    }

    /// Burn everything: every message in this conversation goes, kept or not, here and on
    /// their phone (on a talk group: what we sent, on everyone's).
    func purge(_ channel: ChannelID, engine: PTTEngine) {
        clear(channel)
        engine.sendContent(Data([ContentOptions.purgeCommand]), codec: .control, on: channel, id: UUID())
    }

    // MARK: - From the engine

    func handle(_ event: ContentEvent) {
        switch event {
        case .received(let item): receive(item)
        case .sent(let id, let legs): settle(id, legs: legs)
        }
    }

    private func receive(_ item: ReceivedContent) {
        let now = Date()
        seen = seen.filter { now.timeIntervalSince($0.value) < Relay.lifetime }
        guard seen[item.burst] == nil else { return }
        seen[item.burst] = now
        if item.codec == .control {
            if item.data.first == ContentOptions.purgeCommand { purged(by: item) } else { save() }
            return
        }
        var message = ChatMessage(channelID: item.channelID, outgoing: false, senderName: item.fromName,
                                  kind: item.codec == .jpeg ? .photo : .text, date: item.date)
        message.lifetime = Int(item.options.lifetime)
        message.keepable = item.options.keepable
        message.senderID = item.from.description
        switch item.codec {
        case .text:
            guard let text = String(data: item.data, encoding: .utf8) else { return save() }
            message.text = text
        case .jpeg:
            // Only something that really is a picture is kept, and shown from our own copy.
            guard UIImage(data: item.data) != nil else { return save() }
            let name = message.id.uuidString + ".jpg"
            guard write(item.data, to: name) else { return save() }
            message.photoFile = name
        case .opus, .pcm16, .control:
            return
        }
        // Arriving in the conversation on screen: it is read now, and needs no pop-up.
        let onScreen = openConversation == item.channelID && UIApplication.shared.applicationState == .active
        if onScreen {
            message.read = true
            message.clockStart = Date()
        }
        append(message)
        if !onScreen && !RelayInbox.wasAnnounced(item.burst) { announce(item) }
    }

    /// A pop-up with a sound (none on Do Not Disturb), without what it says: it burns once
    /// read, and a notification would keep it.
    private func announce(_ item: ReceivedContent) {
        RelayInbox.noteAnnounced(item.burst)
        let note = UNMutableNotificationContent()
        note.title = item.title
        note.body = item.codec == .jpeg ? "Photo" : "Message"
        note.sound = item.quiet ? nil : .default
        note.threadIdentifier = item.channelID.description
        note.userInfo["eptt.messages"] = item.channelID.description
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "message-" + item.burst, content: note, trigger: nil))
    }

    /// The other side burned everything: their whole conversation with us goes (on a talk
    /// group, what they sent), kept or not, with its pop-ups.
    private func purged(by item: ReceivedContent) {
        let sender = item.from.description
        let doomed = messages.indices.filter { i in
            let m = messages[i]
            guard m.channelID == item.channelID else { return false }
            return item.group ? (!m.outgoing && m.senderID == sender) : true
        }
        remove(at: doomed)
        save()
        if !item.group { removePopUps(in: item.channelID) }
    }

    private func removePopUps(in channel: ChannelID) {
        let thread = channel.description
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notes in
            let ids = notes.filter { $0.request.content.threadIdentifier == thread }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// Whether a pop-up for this conversation should show now: not while it is on screen.
    func shouldPresent(channel: String) -> Bool {
        !(openConversation?.description == channel && UIApplication.shared.applicationState == .active)
    }

    private func settle(_ id: UUID, legs: [TransferRecord.Leg]) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[i].sending = false
        let reached = legs.filter { $0.route != .failed }
        messages[i].failed = reached.isEmpty
        messages[i].status = Self.summary(legs)
        if !messages[i].failed, messages[i].hasTimer {
            // On a timer: it counts from delivery.
            messages[i].clockStart = Date()
        } else if !messages[i].failed, !messages[i].kept, openConversation != messages[i].channelID {
            // Delivered while its conversation is closed: nothing left to see, it burns now.
            remove(at: [i])
        }
        save()
    }

    /// "Delivered", "Delivered · iCloud relay", "Not delivered: …", or one line per person in a group.
    static func summary(_ legs: [TransferRecord.Leg]) -> String {
        guard !legs.isEmpty else { return "Not delivered: nobody to send it to" }
        func line(_ leg: TransferRecord.Leg) -> String {
            switch leg.route {
            case .failed: return "Not delivered" + (leg.reason.map { ": \($0)" } ?? "")
            case .relay: return "Delivered · iCloud relay" + (leg.reason.map { " · \($0)" } ?? "")
            default: return "Delivered · \(leg.route.shortLabel)" + (leg.reason.map { " · \($0)" } ?? "")
            }
        }
        if legs.count == 1 { return line(legs[0]) }
        return legs.map { "\($0.peer): " + line($0) }.joined(separator: "\n")
    }

    // MARK: - Burn after reading

    func markRead(_ id: UUID) {
        guard let i = messages.firstIndex(where: { $0.id == id }), !messages[i].read, !messages[i].outgoing else { return }
        messages[i].read = true
        if messages[i].clockStart == nil { messages[i].clockStart = Date() }
        save()
    }

    /// Only a message whose sender allowed it can be kept (one kept before that rule can be let go).
    func toggleKeep(_ id: UUID) {
        guard let i = messages.firstIndex(where: { $0.id == id }), messages[i].canKeep || messages[i].kept else { return }
        messages[i].kept.toggle()
        if !messages[i].kept, messages[i].hasTimer, messages[i].clockStart == nil { messages[i].clockStart = Date() }
        save()
    }

    func delete(_ id: UUID) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        remove(at: [i])
        save()
    }

    /// Burns what has been read in a conversation (nil: in all of them): incoming messages that
    /// were on screen, and outgoing ones that were delivered. Kept ones stay, and so does
    /// anything still sending or that failed (so it can be seen, and sent again).
    func burnRead(in channel: ChannelID?) {
        let doomed = messages.indices.filter { i in
            let m = messages[i]
            guard channel == nil || m.channelID == channel, !m.kept, !m.hasTimer else { return false }
            return m.outgoing ? (!m.sending && !m.failed) : m.read
        }
        guard !doomed.isEmpty else { return }
        remove(at: doomed)
        save()
    }

    /// Everything in a conversation, kept or not.
    func clear(_ channel: ChannelID) {
        remove(at: messages.indices.filter { messages[$0].channelID == channel })
        save()
    }

    // MARK: - Storage

    private func append(_ message: ChatMessage) {
        messages.append(message)
        save()
    }

    private func remove(at indices: [Int]) {
        for i in indices.sorted(by: >) {
            if let file = messages[i].photoFile {
                images.removeObject(forKey: file as NSString)
                try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(file))
            }
            messages.remove(at: i)
        }
    }

    private func write(_ data: Data, to name: String) -> Bool {
        (try? data.write(to: Self.folder.appendingPathComponent(name),
                         options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(Saved(messages: messages, seen: seen, timers: timers)) else { return }
        try? data.write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        scheduleExpiry()
    }

    // MARK: - Timers

    private var expiryTask: Task<Void, Never>?

    /// Deletes every message whose timer has run out. Also called when the app comes back,
    /// since nothing runs while iOS has it suspended.
    func expire() {
        let now = Date()
        let doomed = messages.indices.filter { messages[$0].expiresAt.map { $0 <= now } ?? false }
        guard !doomed.isEmpty else { return scheduleExpiry() }
        remove(at: doomed)
        save()
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let next = messages.compactMap(\.expiresAt).min() else { return }
        let wait = max(0.05, next.timeIntervalSinceNow)
        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.expire()
        }
    }

    /// Pictures whose message is gone (e.g. the app stopped mid-burn).
    private func removeStrayPhotos() {
        let keep = Set(messages.compactMap(\.photoFile))
        let files = (try? FileManager.default.contentsOfDirectory(atPath: Self.folder.path)) ?? []
        for file in files where file.hasSuffix(".jpg") && !keep.contains(file) {
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(file))
        }
    }
}

/// Makes a picture small enough for one message: re-encoded from its pixels (which also drops
/// its metadata, such as where it was taken), longest side 1 600 points or less.
enum PhotoPrep {
    static func jpeg(from original: Data) -> Data? {
        guard let image = UIImage(data: original) else { return nil }
        var side: CGFloat = 1_600
        while side >= 400 {
            let scaled = scale(image, longestSide: side)
            for quality in [0.75, 0.6, 0.45, 0.3] as [CGFloat] {
                if let data = scaled.jpegData(compressionQuality: quality), data.count <= ContentBurst.maxImageBytes {
                    return data
                }
            }
            side *= 0.75
        }
        return nil
    }

    private static func scale(_ image: UIImage, longestSide: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        let factor = longest > longestSide ? longestSide / longest : 1
        let target = CGSize(width: max(1, (size.width * factor).rounded()), height: max(1, (size.height * factor).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
