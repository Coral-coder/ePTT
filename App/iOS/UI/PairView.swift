import AVFoundation
import CoreImage.CIFilterBuiltins
import SwiftUI
import EPTTCore

/// Contacts, with a + menu to add someone: optical handshake (both phones add each other in
/// one go), your share link, or a talk group's code. Contact QR codes are off: they needed a
/// scan each way.
struct PairView: View {
    @EnvironmentObject private var model: AppModel
    @State private var uri: String?
    @State private var scanning = false
    @State private var facePairing = false
    @State private var creatingGroup = false

    var body: some View {
        NavigationStack {
            ZStack {
                GridBackground(horizon: 0.92, energy: 0.8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .center) {
                            ScreenTitle(text: "Contacts")
                            Spacer()
                            addMenu
                        }

                        if model.snapshot.contacts.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Nobody yet.")
                                    .font(NX.label(17, .semibold))
                                    .foregroundStyle(NX.text)
                                Text("Tap + and choose Optical handshake on both phones, then hold them screen to screen. They swap keys, addresses and forward-secrecy keys in one go. Not together? Tap + and send your link.")
                                    .font(NX.body(14))
                                    .foregroundStyle(NX.textMuted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.top, 8)
                        }
                        VStack(spacing: 10) {
                            ForEach(model.snapshot.contacts) { contact in
                                NavigationLink {
                                    ContactDetailView(contact: contact)
                                } label: {
                                    ContactRow(contact: contact)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .sheet(isPresented: $scanning) { AddContactView() }
        .fullScreenCover(isPresented: $facePairing) { FacePairView() }
        .sheet(isPresented: $creatingGroup) { NewGroupView() }
        .onAppear { model.engine.myCardURI { uri = $0 } }
    }

    private var addMenu: some View {
        Menu {
            Button {
                facePairing = true
            } label: {
                Label("Optical handshake", systemImage: "iphone.radiowaves.left.and.right")
            }
            if let uri {
                ShareLink(item: uri, subject: Text("Add me on NXTPTT"),
                          message: Text("Add me on NXTPTT, the encrypted walkie-talkie. Install it, then open this link on your phone.")) {
                    Label("Share my link", systemImage: "square.and.arrow.up")
                }
            }
            Button {
                creatingGroup = true
            } label: {
                Label("New talk group", systemImage: "person.3")
            }
            Button {
                scanning = true
            } label: {
                Label("Join a group", systemImage: "qrcode.viewfinder")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(NX.whiteHot)
                .frame(width: 46, height: 46)
                .background(GlassBackground(shape: Circle(), glow: 0.3))
                .overlay(Circle().strokeBorder(NX.cyan.opacity(0.7), lineWidth: 1))
                .shadow(color: NX.cyan.opacity(0.5), radius: 8)
        }
        .accessibilityLabel("Add")
        .accessibilityHint("Optical handshake, share your link, new talk group, or join a group")
    }
}

/// Your QR code inside a white glass plate with a scanning beam and light-line brackets.
struct QRFrame: View {
    let uri: String?
    @State private var sweep = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(LinearGradient(colors: [.white.opacity(0.96), Color(hex: 0xD6F6FF, opacity: 0.93)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 30, style: .continuous).strokeBorder(Color(hex: 0xC8FAFF), lineWidth: 1))
                .shadow(color: NX.cyan.opacity(0.45), radius: 20)

            if let uri, let image = QRCode.image(for: uri) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(22)
                    .accessibilityLabel("Your contact code")
            } else {
                ProgressView().tint(NX.ink)
            }

            // Scanning beam.
            GeometryReader { geo in
                Capsule()
                    .fill(LinearGradient(colors: [.clear, NX.cyan, .white, NX.cyan, .clear], startPoint: .leading, endPoint: .trailing))
                    .frame(height: 3)
                    .shadow(color: NX.cyan, radius: 8)
                    .padding(.horizontal, 12)
                    .offset(y: sweep ? geo.size.height - 24 : 20)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            Brackets().allowsHitTesting(false).accessibilityHidden(true)
        }
        .frame(width: 280, height: 280)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { sweep = true }
        }
    }

    private struct Brackets: View {
        var body: some View {
            ZStack {
                corner.frame(width: 34, height: 34).position(x: 9, y: 9)
                corner.rotationEffect(.degrees(180)).frame(width: 34, height: 34).position(x: 271, y: 271)
            }
            .frame(width: 280, height: 280)
            .neonGlow(NX.cyan, radius: 6)
        }

        private var corner: some View {
            Path { p in
                p.move(to: CGPoint(x: 0, y: 34))
                p.addLine(to: CGPoint(x: 0, y: 14))
                p.addQuadCurve(to: CGPoint(x: 14, y: 0), control: .zero)
                p.addLine(to: CGPoint(x: 34, y: 0))
            }
            .stroke(NX.cyan, style: StrokeStyle(lineWidth: 3, lineCap: .round))
        }
    }
}

struct ContactRow: View {
    @EnvironmentObject private var model: AppModel
    let contact: Contact

    var body: some View {
        let online = model.snapshot.onlinePeers.contains(contact.id)
        HStack(spacing: 12) {
            InitialsRing(name: contact.name, size: 40, lit: online)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(contact.name).font(NX.label(16, .bold)).foregroundStyle(NX.text)
                    if model.snapshot.legacyContacts.contains(contact.id) {
                        Text("OLDER APP")
                            .font(NX.label(10, .bold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .overlay(Capsule().stroke(.orange.opacity(0.7), lineWidth: 1))
                    } else if !contact.isVerified {
                        Text("UNVERIFIED")
                            .font(NX.label(10, .bold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .overlay(Capsule().stroke(.orange.opacity(0.7), lineWidth: 1))
                    }
                }
                Text((model.snapshot.peerQuiet[contact.id] != nil ? "Do Not Disturb · " : "")
                     + (model.snapshot.peerRoutes[contact.id].map { "Connected · \($0.shortLabel)" } ?? (contact.isWakeable ? "Not connected · wakes by push" : "Not connected")))
                    .font(NX.body(13))
                    .foregroundStyle(NX.textDim)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(NX.frost.opacity(0.7))
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 64)
        .glass(cornerRadius: 18, glow: 0.1)
    }
}

struct ContactDetailView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let contact: Contact
    @State private var showDiagnostics = false
    @State private var confirmingBlock = false
    @State private var confirmingReport = false

    var body: some View {
        Form {
            Section {
                Text(model.engine.safetyNumber(with: contact.id) ?? "—")
                    .font(NX.display(17))
                    .foregroundStyle(NX.text)
                Text("Compare this with \(contact.name)'s screen. If the numbers match, nobody is in the middle.")
                    .font(NX.body(13))
                    .foregroundStyle(NX.textDim)
                if contact.isVerified {
                    Label("Verified", systemImage: "checkmark.seal.fill").foregroundStyle(NX.cyan)
                    Button("Mark as not verified", role: .destructive) { model.engine.setVerified(contact.id, false) }
                } else {
                    Text("Not verified. Added from a link or code that could have been swapped on the way. Compare the numbers in person or on a call before trusting it.")
                        .font(NX.body(13))
                        .foregroundStyle(.orange)
                    Button { model.engine.setVerified(contact.id, true) } label: {
                        Label("The numbers match", systemImage: "checkmark.seal")
                    }
                }
            } header: {
                SectionCaption(text: "Safety number")
            }
            .nxRows()
            Section {
                let session = model.directChannel(for: contact)?.session
                let older = model.snapshot.legacyContacts.contains(contact.id)
                LabeledContent("Link", value: (session?.sendEpoch ?? 0) >= 1 ? "Post-quantum"
                               : older ? "Older app · classical" : "Classical · upgrading…")
                if older {
                    LabeledContent("Protocol", value: "1 · X25519 · ChaCha20-Poly1305")
                } else if let session, session.isQuantumSafe {
                    LabeledContent("Key exchange", value: "ML-KEM-1024 + X25519")
                    LabeledContent("Session key", value: "#\(session.epoch) · \(session.epochStarted.formatted(.relative(presentation: .named)))")
                }
                if !older {
                    LabeledContent("Cipher", value: "AES-256-GCM · HKDF-SHA-384")
                    LabeledContent("Their one-time keys held", value: "\(contact.availableOneTimeKeys)")
                }
            } header: {
                SectionCaption(text: "Encryption")
            } footer: {
                Text(model.snapshot.legacyContacts.contains(contact.id)
                     ? "\(contact.name) is on an older NXTPTT. You can talk, but with the older encryption: end-to-end and forward-secret, not post-quantum, and without hidden packet headers. It upgrades on its own, for good, once they update."
                     : "Until the post-quantum link with \(contact.name) is up, messages use the older encryption (end-to-end and forward-secret, not post-quantum). Once it's up, it's post-quantum for good: session keys renew daily and every message gets its own key, deleted after use.")
                    .font(NX.body(13))
            }
            .nxRows()
            Section {
                Button {
                    if let channel = model.directChannel(for: contact) {
                        model.engine.select(channel.id)
                        model.tab = .talk
                    }
                } label: { Label("Talk privately", systemImage: "mic") }
                Button { model.engine.sendCallAlert(to: contact.id) } label: { Label("Call alert", systemImage: "bell.badge") }
            }
            .nxRows()
            Section {
                Toggle(isOn: Binding(
                    get: { model.snapshot.settings.priorityContacts.contains(contact.id) },
                    set: { model.engine.setPriority(contact.id, $0) }
                )) {
                    Label("Priority", systemImage: "star")
                }
            } header: {
                SectionCaption(text: "Do Not Disturb")
            } footer: {
                Text(model.snapshot.peerQuiet[contact.id].map { $0
                        ? "\(contact.name) is on Do Not Disturb, and you break through."
                        : "\(contact.name) is on Do Not Disturb: your messages are held on their phone until they're done." }
                     ?? "Priority contacts' messages and call alerts play even when you're on Do Not Disturb.")
                    .font(NX.body(13))
            }
            .nxRows()
            if showDiagnostics {
                Section {
                    let session = model.directChannel(for: contact)?.session
                    LabeledContent("Session epoch", value: session.map { "\($0.epoch) · sending \($0.sendEpoch)" } ?? "none")
                    LabeledContent("Key exchange", value: session?.hasPendingOffer == true ? "waiting for their answer" : "idle")
                    LabeledContent("Their prekey", value: contact.reachability.prekey.map { "#\($0.id)" } ?? "none")
                    LabeledContent("Online now", value: model.snapshot.onlinePeers.contains(contact.id) ? "yes" : "no")
                    let log = model.snapshot.linkLog[contact.id] ?? []
                    if log.isEmpty {
                        Text("Nothing logged since the app started.").font(NX.body(13)).foregroundStyle(NX.textDim)
                    } else {
                        ForEach(Array(log.suffix(15).enumerated().reversed()), id: \.offset) { _, line in
                            Text(line).font(.caption2.monospaced()).foregroundStyle(NX.textDim)
                        }
                        Button {
                            UIPasteboard.general.string = (["\(contact.name): epoch \(session?.epoch ?? 0), sending \(session?.sendEpoch ?? 0)"] + log)
                                .joined(separator: "\n")
                        } label: { Label("Copy link details", systemImage: "doc.on.doc") }
                    }
                    Button(role: .destructive) { model.engine.resetLink(with: contact.id) } label: {
                        Label("Reset secure link", systemImage: "arrow.triangle.2.circlepath")
                    }
                } header: {
                    SectionCaption(text: "Link details")
                }
                .nxRows()
                Section {
                    LabeledContent("Background wake", value: contact.isWakeable ? "Yes" : "No")
                    ForEach(contact.reachability.candidates, id: \.self) { candidate in
                        Text(candidate.description).font(.caption.monospaced()).foregroundStyle(NX.textDim)
                    }
                } header: {
                    SectionCaption(text: "Reachability")
                }
                .nxRows()
            } else {
                Section {
                    Button {
                        showDiagnostics = true
                    } label: {
                        Label("Show link diagnostics", systemImage: "waveform.path.ecg")
                    }
                } footer: {
                    Text("Key exchange state, addresses and a log of the link, for when something isn't connecting.")
                }
                .nxRows()
            }
            Section {
                Button(role: .destructive) {
                    confirmingBlock = true
                } label: {
                    Label("Block \(contact.name)", systemImage: "hand.raised")
                }
                Button(role: .destructive) {
                    confirmingReport = true
                } label: {
                    Label("Report \(contact.name)", systemImage: "exclamationmark.bubble")
                }
            } header: {
                SectionCaption(text: "Safety")
            } footer: {
                Text("Blocking drops everything \(contact.name) sends, by every path, and takes them out of the talk groups you share. They aren't told. Undo it in Settings › Blocked people. Reporting blocks them too and opens an email to the developer; NXTPTT keeps no copy of what anyone said, so blocking is what stops them.")
            }
            .nxRows()
            Section {
                Button("Remove contact", role: .destructive) {
                    model.engine.removeContact(contact.id)
                    dismiss()
                }
            } footer: {
                Text("Takes \(contact.name) out of your contacts and the talk groups you share. They can add you again with your link.")
            }
            .nxRows()
        }
        .nxForm()
        .clearsTabBar()
        .navigationTitle(contact.name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Block \(contact.name)?", isPresented: $confirmingBlock, titleVisibility: .visible) {
            Button("Block", role: .destructive) { block() }
        } message: {
            Text("Nothing they send will reach this phone, and they leave the talk groups you share. They aren't told. You can unblock them in Settings.")
        }
        .confirmationDialog("Report \(contact.name)?", isPresented: $confirmingReport, titleVisibility: .visible) {
            Button("Block and email a report", role: .destructive) { report() }
            Button("Block only", role: .destructive) { block() }
        } message: {
            Text("Reporting blocks \(contact.name) and opens an email to \(SupportLinks.email) with their safety number. Describe what happened in your own words: the app keeps no record of it.")
        }
    }

    private func block() {
        model.engine.block(contact.id)
        dismiss()
    }

    /// Block, and an email to the developer with what the app can say about them (their name
    /// and safety number); the rest is for the user to write.
    private func report() {
        if let url = SupportLinks.reportURL(name: contact.name, safetyNumber: model.engine.safetyNumber(with: contact.id)) {
            openURL(url)
        }
        block()
    }
}

struct AddContactView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var pasted = ""
    @State private var cameraDenied = CameraAccessNotice.isDenied

    var body: some View {
        NavigationStack {
            ZStack {
                GridBackground(horizon: 0.9, energy: 0.7, moving: false)
                VStack(spacing: 16) {
                    if cameraDenied {
                        CameraAccessNotice(what: "talk-group codes")
                            .frame(maxHeight: 360)
                    } else {
                        QRScannerView { code in
                            if LinkScheme.normalize(code).hasPrefix(ContactCard.uriPrefix) {
                                // Contacts pair by optical handshake now (or by link); contact QR codes are off.
                                model.banner = "Add contacts with an optical handshake, or open the link they send you"
                            } else {
                                model.open(link: code)
                            }
                            dismiss()
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(NX.cyan, lineWidth: 2))
                        .neonGlow(NX.cyan, radius: 10)
                        .frame(maxHeight: 360)
                    }

                    Text("Scan a talk group's code, or paste an nxtptt:// link")
                        .font(NX.body(14))
                        .foregroundStyle(NX.textDim)
                    TextField("nxtptt://contact/…", text: $pasted, axis: .vertical)
                        .font(NX.body(15))
                        .padding(12)
                        .glass(cornerRadius: 14, glow: 0.1)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("ADD") {
                        model.open(link: pasted)
                        dismiss()
                    }
                    .buttonStyle(NXButtonStyle(kind: .gel))
                    .disabled(pasted.isEmpty)
                    .opacity(pasted.isEmpty ? 0.5 : 1)
                    Spacer()
                }
                .padding()
            }
            .navigationTitle("Join a group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            cameraDenied = CameraAccessNotice.isDenied
        }
        .preferredColorScheme(.dark)
    }
}

enum QRCode {
    static func image(for string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "L"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

/// Camera QR scanner that reports the first `nxtptt://` (or old `eptt://`) code it sees (contact card or push key).
struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var reported = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            focusClose(device)
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            view.layer.addSublayer(layer)
            preview = layer
        }

        /// Group codes are dense and held close. Newer iPhones can't focus the main camera that
        /// close, so zoom in until a code filling the frame is at focusable distance (Apple's
        /// AVCamBarcode approach), and prefer near focus.
        private func focusClose(_ device: AVCaptureDevice) {
            guard (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if device.isAutoFocusRangeRestrictionSupported { device.autoFocusRangeRestriction = .near }
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            let minimumFocus = Float(device.minimumFocusDistance)   // millimetres, -1 if unknown
            guard minimumFocus > 0 else { return }
            let codeWidth: Float = 50   // a code on a phone screen, in millimetres
            let halfField = device.activeFormat.videoFieldOfView / 2 * .pi / 180
            let distance = codeWidth / 0.6 / tan(halfField)   // code fills ~60% of the frame
            guard distance < minimumFocus else { return }
            let zoom = CGFloat(minimumFocus / distance)
            device.videoZoomFactor = min(zoom, device.activeFormat.videoMaxZoomFactor, 4)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            let session = self.session
            DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            session.stopRunning()
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !reported,
                  let code = metadataObjects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue })
                    .first(where: LinkScheme.isLink) else { return }
            reported = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onCode?(code)
        }
    }
}
