import SwiftUI
import PhotosUI
import EPTTCore

/// iMessage's colours, for the Messages screens.
enum IM {
    static let blue = Color(hex: 0x0A84FF)
    static let gray = Color(hex: 0x26252A)
    static let secondary = Color(hex: 0x8D8D93)
    static let separator = Color(hex: 0x38383A)
    static let field = Color(hex: 0x1C1C1E)
    static let green = Color(hex: 0x30D158)
    static let red = Color(hex: 0xFF453A)
}

/// Home when nobody is talking: every contact and talk group as a conversation, newest first.
struct MessagesView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = MessageStore.shared
    @State private var path: [ChannelID] = []

    private struct Row: Identifiable {
        let recent: RecentChannel
        let last: ChatMessage?
        let unread: Int
        let date: Date?
        var id: ChannelID { recent.channel.id }
    }

    private var rows: [Row] {
        model.recent.map { recent in
            let last = store.last(in: recent.channel.id)
            let dates = [last?.date, recent.last?.date].compactMap { $0 }
            return Row(recent: recent, last: last, unread: store.unread(in: recent.channel.id), date: dates.max())
        }
        .sorted { a, b in
            if (a.recent.live != nil) != (b.recent.live != nil) { return a.recent.live != nil }
            switch (a.date, b.date) {
            case let (x?, y?): return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.recent.name.localizedCaseInsensitiveCompare(b.recent.name) == .orderedAscending
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if rows.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No conversations yet")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("Add someone in Contacts. Then text, send pictures or hold to talk, all from here.")
                            .font(.subheadline)
                            .foregroundStyle(IM.secondary)
                    }
                    .padding(.vertical, 12)
                    .listRowBackground(Color.black)
                }
                ForEach(rows) { row in
                    NavigationLink(value: row.id) {
                        ConversationRow(name: row.recent.name, isGroup: row.recent.channel.kind == .group,
                                        online: model.isOnline(row.recent.channel), live: row.recent.live,
                                        preview: preview(row), date: row.date, unread: row.unread)
                    }
                    .listRowBackground(Color.black)
                    .listRowSeparatorTint(IM.separator)
                    .contextMenu {
                        if store.last(in: row.id) != nil {
                            Button("Clear conversation", systemImage: "trash", role: .destructive) { store.clear(row.id) }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .navigationTitle("Messages")
            .navigationDestination(for: ChannelID.self) { id in
                ConversationView(channelID: id)
            }
            .clearsTabBar()
        }
        // A tapped message notification opens its conversation.
        .onAppear { openRequested() }
        .onChange(of: store.openRequest) { openRequested() }
    }

    private func openRequested() {
        guard let request = store.openRequest else { return }
        store.openRequest = nil
        if let id = model.snapshot.channels.first(where: { $0.id.description == request })?.id {
            path = [id]
        }
    }

    private func preview(_ row: Row) -> String {
        if let live = row.recent.live { return live == "You" ? "Talking…" : "\(live) is talking…" }
        if let last = row.last {
            let who = row.recent.channel.kind == .group && !last.outgoing ? "\(last.senderName): " : ""
            switch last.kind {
            case .text: return who + (last.text ?? "")
            case .photo: return who + "Photo"
            }
        }
        if let voice = row.recent.last {
            return voice.outgoing ? "You talked" : "Voice message"
        }
        return "Hold to talk, or send a message"
    }
}

/// One conversation in the list, laid out like iMessage.
struct ConversationRow: View {
    let name: String
    let isGroup: Bool
    let online: Bool
    let live: String?
    let preview: String
    let date: Date?
    let unread: Int

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(unread > 0 ? IM.blue : .clear)
                .frame(width: 10, height: 10)
            Avatar(name: name, isGroup: isGroup, online: online, size: 46)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(name.isEmpty ? "Unnamed" : name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let date {
                        Text(Self.stamp(date))
                            .font(.subheadline)
                            .foregroundStyle(IM.secondary)
                    }
                }
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(live != nil ? IM.green : IM.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityValue(unread > 0 ? "\(unread) unread" : "")
    }

    /// "9:41", "Yesterday", "Tuesday" or "12/3/26", as iMessage does.
    static func stamp(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }
}

struct Avatar: View {
    let name: String
    let isGroup: Bool
    let online: Bool
    let size: CGFloat

    private var initials: String {
        let parts = name.split(separator: " ").prefix(2)
        let letters = parts.compactMap { $0.first.map(String.init) }.joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [Color(hex: 0xA5A9B4), Color(hex: 0x858994)],
                                         startPoint: .top, endPoint: .bottom))
            if isGroup {
                Image(systemName: "person.2.fill")
                    .font(.system(size: size * 0.38, weight: .medium))
                    .foregroundStyle(.white)
            } else {
                Text(initials)
                    .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .bottomTrailing) {
            if online {
                Circle().fill(IM.green)
                    .frame(width: size * 0.28, height: size * 0.28)
                    .overlay(Circle().strokeBorder(Color.black, lineWidth: 2))
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - A conversation

struct ConversationView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = MessageStore.shared
    let channelID: ChannelID

    @State private var draft = ""
    @State private var pick: PhotosPickerItem?
    @State private var preparing = false
    @State private var talking = false
    @State private var width: CGFloat = 390
    @State private var viewing: ChatMessage?
    /// The next message may be kept by whoever gets it (per message, off after each send).
    @State private var keepNext = false
    /// A picked photo, made ready to send, waiting for Send.
    @State private var pending: (jpeg: Data?, preview: UIImage?)?
    @State private var showingSettings = false
    @FocusState private var typing: Bool
    @Environment(\.dismiss) private var dismiss

    private var channel: Channel? { model.snapshot.channels.first { $0.id == channelID } }
    private var name: String { channel.map { model.displayName(of: $0) } ?? "Conversation" }
    private var thread: [ChatMessage] { store.messages(in: channelID) }

    private enum Live: Equatable { case none, talking, hearing(String) }
    private var live: Live {
        switch model.snapshot.talk {
        case .transmitting(let id) where id == channelID: return .talking
        case .receiving(let id, let talker) where id == channelID: return .hearing(AppModel.talkerName(talker))
        default: return .none
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        Text(BurnTimer.banner(store.timer(for: channelID)))
                            .font(.caption)
                            .foregroundStyle(IM.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 12)
                        ForEach(Array(thread.enumerated()), id: \.element.id) { index, message in
                            let previous = index > 0 ? thread[index - 1] : nil
                            if previous.map({ message.date.timeIntervalSince($0.date) > 3600 }) ?? true {
                                Text(message.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(IM.secondary)
                                    .padding(.top, 10)
                                    .padding(.bottom, 2)
                            }
                            MessageBubble(message: message,
                                          showName: channel?.kind == .group && !message.outgoing
                                            && previous?.senderName != message.senderName,
                                          showStatus: message.outgoing && (message.failed || message.sending
                                            || message.id == thread.last(where: { $0.outgoing })?.id),
                                          onOpen: { viewing = message },
                                          onResend: { resend(message) })
                                .id(message.id)
                                .onAppear {
                                    if UIApplication.shared.applicationState == .active { store.markRead(message.id) }
                                }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear { scrollToEnd(proxy, animated: false) }
                .onChange(of: thread.count) { scrollToEnd(proxy, animated: true) }
            }
            liveBar
            composer
        }
        .background(Color.black)
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .toolbar(.hidden, for: .navigationBar)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .onAppear { store.openConversation = channelID }
        .onDisappear {
            if store.openConversation == channelID { store.openConversation = nil }
            store.burnRead(in: channelID)
        }
        .onChange(of: pick) { _, item in
            guard let item else { return }
            pick = nil
            preparePhoto(item)
        }
        .sheet(isPresented: $showingSettings) {
            ConversationSettings(channelID: channelID, name: name, isGroup: channel?.kind == .group)
                .presentationDetents([.medium, .large])
                .statusBarHidden(true)
        }
        .fullScreenCover(item: $viewing) { message in
            PhotoViewer(image: store.image(message)) { viewing = nil }.statusBarHidden(true)
        }
    }

    @ViewBuilder private var liveBar: some View {
        switch live {
        case .none:
            EmptyView()
        case .talking:
            Label("Talking… release to send", systemImage: "mic.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(IM.red)
        case .hearing(let who):
            Label("\(who) is talking", systemImage: "speaker.wave.2.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(IM.green)
        }
    }

    private var canSend: Bool {
        pending != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 6) {
            PhotosPicker(selection: $pick, matching: .images) {
                Image(systemName: preparing ? "hourglass" : "photo.on.rectangle")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(IM.secondary)
                    .frame(width: 34, height: 36)
            }
            .disabled(preparing)
            .accessibilityLabel("Add a photo")

            Button { keepNext.toggle() } label: {
                Image(systemName: keepNext ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 19, weight: .regular))
                    .foregroundStyle(keepNext ? IM.blue : IM.secondary)
                    .frame(width: 30, height: 36)
            }
            .accessibilityLabel("Let them keep this message")
            .accessibilityValue(keepNext ? "On" : "Off")

            VStack(alignment: .leading, spacing: 6) {
                if let pending {
                    ZStack(alignment: .topTrailing) {
                        if let preview = pending.preview {
                            Image(uiImage: preview)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 96, height: 96)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(IM.gray)
                                .frame(width: 96, height: 96)
                                .overlay(Text("Can't read it").font(.caption2).foregroundStyle(IM.secondary))
                        }
                        Button { self.pending = nil } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 22))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.7))
                        }
                        .padding(4)
                        .accessibilityLabel("Remove the photo")
                    }
                    .padding(.top, 8)
                    .padding(.leading, 8)
                }
                HStack(alignment: .bottom, spacing: 4) {
                    TextField(keepNext ? "Message · can be kept" : "Message", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .focused($typing)
                        .foregroundStyle(.white)
                        .padding(.vertical, 8)
                        .padding(.leading, 12)
                    if canSend {
                        Button(action: send) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(IM.blue)
                        }
                        .padding(.trailing, 3)
                        .padding(.bottom, 3)
                        .accessibilityLabel("Send")
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 19, style: .continuous).fill(IM.field))
            .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).strokeBorder(IM.separator, lineWidth: 1))
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(Color.black)
    }

    /// Name, channel and the round push-to-talk button, always on screen at the top.
    private var header: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(IM.blue)
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Back")

            if let channel, width >= 360 {
                Avatar(name: name, isGroup: channel.kind == .group, online: model.isOnline(channel), size: 40)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if let channel {
                    Text(model.channelSubtitle(channel))
                        .font(.caption)
                        .foregroundStyle(model.isOnline(channel) ? IM.green : IM.secondary)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            Button { showingSettings = true } label: {
                Image(systemName: store.timer(for: channelID) == 0 ? "gearshape" : "timer")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(IM.blue)
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Conversation settings")
            .accessibilityValue("Delete: \(BurnTimer.label(store.timer(for: channelID)))")

            talkOrb
        }
        .padding(.leading, 6)
        .padding(.trailing, 12)
        .padding(.vertical, 6)
        .background(Color.black)
        .overlay(alignment: .bottom) { IM.separator.frame(height: 1) }
    }

    /// At least a fifth of the screen width, the same orb as the Talk screen.
    private var orbDiameter: CGFloat { min(max(width / 3.6, 84), 130) }

    private var orbMode: TalkOrb.Mode {
        switch live {
        case .talking: return .transmitting
        case .hearing: return .receiving
        case .none: return channel == nil ? .disabled : .idle
        }
    }

    /// The walkie-talkie: hold to talk to this conversation, release to send.
    /// Same press path as the Talk screen's orb.
    private var talkOrb: some View {
        TalkOrb(mode: orbMode, diameter: orbDiameter, pressed: talking,
                quantumSafe: channel.map(model.isQuantumSafe) ?? false,
                showsCaption: false)
            .frame(width: orbDiameter, height: orbDiameter)
            .contentShape(Circle())
            .modifier(HoldToTalk(onPress: {
                guard channel != nil else { return }
                talking = true
                UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                model.engine.pressTalk(on: channelID)
            }, onRelease: { _ in
                guard talking else { return }
                talking = false
                model.engine.releaseTalk()
            }))
            .accessibilityElement()
            .accessibilityLabel("Push to talk")
            .accessibilityValue(orbMode == .transmitting ? "Transmitting" : orbMode == .receiving ? "Receiving" : "Ready")
            .accessibilityHint("Touch and hold to talk to \(name)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Start talking") { model.engine.pressTalk(on: channelID) }
            .accessibilityAction(named: "Stop talking") { model.engine.releaseTalk() }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let last = thread.last?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last, anchor: .bottom) }
        } else {
            proxy.scrollTo(last, anchor: .bottom)
        }
    }

    /// The waiting photo, then the text, each with the keep choice; then keep goes off again.
    private func send() {
        let keep = keepNext
        if let pending {
            store.sendPhoto(jpeg: pending.jpeg, to: channelID, keepable: keep, engine: model.engine)
            self.pending = nil
        }
        let text = draft
        draft = ""
        store.sendText(text, to: channelID, keepable: keep, engine: model.engine)
        keepNext = false
    }

    private func resend(_ message: ChatMessage) {
        switch message.kind {
        case .text:
            guard let text = message.text else { return }
            store.delete(message.id)
            store.sendText(text, to: channelID, keepable: message.canKeep, engine: model.engine)
        case .photo:
            guard let url = store.photoURL(message), let data = try? Data(contentsOf: url) else { return }
            store.delete(message.id)
            store.sendPhoto(jpeg: data, to: channelID, keepable: message.canKeep, engine: model.engine)
        }
    }

    /// Readies a picked photo and leaves it in the message box: nothing goes until Send.
    private func preparePhoto(_ item: PhotosPickerItem) {
        preparing = true
        Task {
            let original = try? await item.loadTransferable(type: Data.self)
            let jpeg = await Task.detached(priority: .userInitiated) { original.flatMap(PhotoPrep.jpeg(from:)) }.value
            pending = (jpeg, jpeg.flatMap(UIImage.init(data:)))
            preparing = false
        }
    }
}

/// A text or picture, as iMessage draws it.
struct MessageBubble: View {
    @ObservedObject private var store = MessageStore.shared
    let message: ChatMessage
    let showName: Bool
    let showStatus: Bool
    let onOpen: () -> Void
    let onResend: () -> Void

    var body: some View {
        VStack(alignment: message.outgoing ? .trailing : .leading, spacing: 2) {
            if showName {
                Text(message.senderName)
                    .font(.caption2)
                    .foregroundStyle(IM.secondary)
                    .padding(.leading, 12)
                    .padding(.top, 4)
            }
            HStack(alignment: .bottom, spacing: 6) {
                if message.outgoing { Spacer(minLength: 48) }
                if message.outgoing && message.failed {
                    Button(action: onResend) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(IM.red)
                    }
                    .accessibilityLabel("Not delivered. Send again")
                }
                content
                    .contextMenu {
                        if message.canKeep || message.kept {
                            Button(message.kept ? "Don't keep" : "Keep", systemImage: message.kept ? "bookmark.slash" : "bookmark") {
                                store.toggleKeep(message.id)
                            }
                        }
                        if message.kind == .text, let text = message.text {
                            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                        }
                        if message.outgoing && message.failed {
                            Button("Send again", systemImage: "arrow.clockwise") { onResend() }
                        }
                        Button("Delete", systemImage: "trash", role: .destructive) { store.delete(message.id) }
                    }
                if !message.outgoing { Spacer(minLength: 48) }
            }
            if !message.outgoing, message.hasTimer, !message.kept {
                Label(BurnTimer.incoming(message.lifetime ?? 0), systemImage: "timer")
                    .font(.caption2)
                    .foregroundStyle(IM.secondary)
                    .padding(.horizontal, 6)
            }
            if message.kept || showStatus {
                HStack(spacing: 4) {
                    if message.kept {
                        Image(systemName: "bookmark.fill").font(.system(size: 9))
                        Text("Kept")
                    }
                    if showStatus, let line = statusLine {
                        if message.kept { Text("·") }
                        Text(line)
                    }
                }
                .font(.caption2)
                .foregroundStyle(message.failed ? IM.red : IM.secondary)
                .multilineTextAlignment(message.outgoing ? .trailing : .leading)
                .padding(.horizontal, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.outgoing ? .trailing : .leading)
    }

    private var statusLine: String? {
        if message.sending { return "Sending…" }
        return message.status
    }

    @ViewBuilder private var content: some View {
        switch message.kind {
        case .text:
            Text(message.text ?? "")
                .font(.body)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(message.outgoing ? (message.failed ? IM.gray : IM.blue) : IM.gray))
                .textSelection(.enabled)
        case .photo:
            if let image = store.image(message) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 240, maxHeight: 320)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .opacity(message.sending ? 0.6 : 1)
                    .onTapGesture(perform: onOpen)
                    .accessibilityLabel("Photo")
                    .accessibilityAddTraits(.isButton)
            } else {
                Label("Photo unavailable", systemImage: "photo")
                    .font(.footnote)
                    .foregroundStyle(IM.secondary)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(IM.gray))
            }
        }
    }
}

/// A conversation's settings: how long messages last, and burn everything.
struct ConversationSettings: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var store = MessageStore.shared
    @Environment(\.dismiss) private var dismiss
    let channelID: ChannelID
    let name: String
    let isGroup: Bool
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(BurnTimer.presets, id: \.self) { seconds in
                        Button {
                            store.setTimer(seconds, for: channelID)
                        } label: {
                            HStack {
                                Text(BurnTimer.label(seconds)).foregroundStyle(.white)
                                Spacer()
                                if store.timer(for: channelID) == seconds {
                                    Image(systemName: "checkmark").foregroundStyle(IM.blue)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Delete what I send, after it's read")
                } footer: {
                    Text("You set this as the sender. It goes with each message, and their phone follows it.")
                }
                Section {
                    Button(role: .destructive) { confirming = true } label: {
                        Label("Burn everything", systemImage: "flame.fill")
                    }
                } footer: {
                    Text(isGroup ? "Deletes this conversation here, and what you sent on everyone's phone."
                                 : "Deletes this conversation here and on their phone, kept messages too.")
                }
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $confirming) {
                PurgeConfirm(question: isGroup ? "Are you sure you want to purge your message history with this group?"
                                               : "Are you sure you want to purge your message history with this user?") {
                    store.purge(channelID, engine: model.engine)
                    confirming = false
                    dismiss()
                }
                .presentationDetents([.height(260)])
                .statusBarHidden(true)
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// "Are you sure?", then a swipe to confirm.
struct PurgeConfirm: View {
    @Environment(\.dismiss) private var dismiss
    let question: String
    let onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 22) {
            Text(question)
                .font(.headline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            SwipeToConfirm(label: "Swipe to purge", onConfirm: onConfirm)
                .padding(.horizontal, 24)
            Button("Cancel") { dismiss() }
                .foregroundStyle(IM.blue)
        }
        .padding(.top, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }
}

/// A knob dragged all the way to the right confirms; let go early and it springs back.
struct SwipeToConfirm: View {
    let label: String
    let onConfirm: () -> Void
    @State private var offset: CGFloat = 0
    @State private var done = false
    private let knob: CGFloat = 52

    var body: some View {
        GeometryReader { geo in
            let travel = max(1, geo.size.width - knob - 8)
            ZStack(alignment: .leading) {
                Capsule().fill(IM.red.opacity(0.25))
                Capsule().fill(IM.red).frame(width: offset + knob + 8)
                Text(label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(1 - Double(offset / travel)))
                    .frame(maxWidth: .infinity)
                Circle()
                    .fill(.white)
                    .frame(width: knob, height: knob)
                    .overlay(Image(systemName: "flame.fill").foregroundStyle(IM.red))
                    .padding(4)
                    .offset(x: offset)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                guard !done else { return }
                                offset = min(max(0, value.translation.width), travel)
                            }
                            .onEnded { _ in
                                guard !done else { return }
                                if offset >= travel * 0.95 {
                                    done = true
                                    offset = travel
                                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                                    onConfirm()
                                } else {
                                    withAnimation(.spring(response: 0.3)) { offset = 0 }
                                }
                            }
                    )
            }
        }
        .frame(height: knob + 8)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onConfirm() }
    }
}

/// A picture full screen; tap to close.
struct PhotoViewer: View {
    let image: UIImage?
    let close: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            }
        }
        .overlay(alignment: .topTrailing) {
            Button(action: close) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
            }
            .padding()
            .accessibilityLabel("Close")
        }
        .onTapGesture(perform: close)
    }
}
