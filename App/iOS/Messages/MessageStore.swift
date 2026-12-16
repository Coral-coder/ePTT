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

    private struct Saved: Codable {
        var messages: [ChatMessage]
        var seen: [String: Date]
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
        }
        // Anything that was mid-send when the app stopped never finished.
        for i in messages.indices where messages[i].sending {
            messages[i].sending = false
            messages[i].failed = true
            messages[i].status = "Not delivered: the app closed before it was sent"
        }
        burnRead(in: nil)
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

    func sendText(_ raw: String, to channel: ChannelID, engine: PTTEngine) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var message = ChatMessage(channelID: channel, outgoing: true, senderName: "", kind: .text, text: text, date: Date())
        message.sending = true
        guard Data(text.utf8).count <= ContentBurst.maxTextBytes else {
            message.sending = false
            message.failed = true
            message.status = "Not sent: too long (up to about \(ContentBurst.maxTextBytes / 1024) KB of text)"
            append(message)
            return
        }
        append(message)
        engine.sendContent(Data(text.utf8), codec: .text, on: channel, id: message.id)
    }

    /// A picture already made small enough to send by `PhotoPrep` (nil: it couldn't be read).
    func sendPhoto(jpeg: Data?, to channel: ChannelID, engine: PTTEngine) {
        var message = ChatMessage(channelID: channel, outgoing: true, senderName: "", kind: .photo, date: Date())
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
        engine.sendContent(jpeg, codec: .jpeg, on: channel, id: message.id)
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
        var message = ChatMessage(channelID: item.channelID, outgoing: false, senderName: item.fromName,
                                  kind: item.codec == .jpeg ? .photo : .text, date: item.date)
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
        case .opus, .pcm16:
            return
        }
        // Arriving in the conversation on screen: it is read now, and needs no pop-up.
        let onScreen = openConversation == item.channelID && UIApplication.shared.applicationState == .active
        if onScreen { message.read = true }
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
        // Delivered while its conversation is closed: nothing left to see, it burns now.
        if !messages[i].failed, !messages[i].kept, openConversation != messages[i].channelID {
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
        save()
    }

    func toggleKeep(_ id: UUID) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[i].kept.toggle()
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
            guard channel == nil || m.channelID == channel, !m.kept else { return false }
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
        guard let data = try? JSONEncoder().encode(Saved(messages: messages, seen: seen)) else { return }
        try? data.write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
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
