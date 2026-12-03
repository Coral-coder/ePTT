# Padlink app side: work in progress (not part of the build)

These files are **not compiled**. They hold the app-side half of Padlink 1 (docs/PADLINK.md)
as patches, kept here so the work is not lost while the engine half is still to be written.
The core package half (pad store, one-time authenticator, pad text, pad-mixed ratchet, optical
exchange, entropy pool) is merged and tested under Packages/EPTTCore.

| File | What it is | State |
|---|---|---|
| `contact-page-ui.patch` | Contact page "One-time pad" section, compose sheet, opened-message card (App/iOS/UI/PadViews.swift, PairView.swift, TalkView.swift, AppModel.swift) | Written and self-checked on Linux; never compiled by Xcode |
| `pairing-screen.patch` | The pad phase of the pairing screen: option and explainer, exchange driver, entropy feed, haptics, result panel (OrbitPairView.swift, PadPairing*.swift, project.yml) | First coherent state plus a small follow-up; simulated on Linux; never compiled by Xcode; not reviewed |

Neither patch compiles on its own: both call engine types and methods that do not exist yet.

## Still to do

1. **Engine half** (not started): the pad vault (one file per contact, install marker), the
   pairing callbacks, pad-mixed offers and accepts in the rekey functions with the write order
   session file, pad file, send; the established rules; pad text send and receive; the
   notification-extension hand-over. Specification sections 6, 7 and 8.
2. Apply the two patches on top of it (`git am wip/padlink-app/*.patch`), then review all three
   against each other and against the specification, and let macOS CI compile them.
3. Finish the two core reviews that were cut short (pad ratchet; optical exchange).
4. On two real phones: the optical pad phase, the entropy pool's numbers, one erase-and-restore.

## The contract the three parts were written against

```swift
// ---- defined by the ENGINE agent in App/iOS/Engine/PTTEngine.swift (types at file scope, next to EngineSnapshot) ----
/// What the UI may know about one contact's pad. No secrets.
struct PadStatus: Equatable {
    var hasPad = false            // this phone holds pad blocks for the contact
    var lost = false              // the contact is flagged as having a pad, but no readable pad file is on this phone
    var established = false       // docs/PADLINK.md section 7.3
    var seeded = false            // the session is pad-seeded (section 7.1)
    var blocks = 0                // blocks held
    var restartsLeft = 0          // fresh link cells this phone may still take
    var messagesLeft = 0          // fresh text cells this phone may still take
    var refusedRestarts = 0       // pad-less restarts from them that were refused
    var refusedAt: Date?
    var peerHoldsPad = false      // we hold no pad, but they sent pad fields: their phone still has one
    var made: Date?               // when the first block was stored
}
/// One pad-sealed text that was opened (or could not be). Kept in memory only.
struct PadMessage: Identifiable, Equatable {
    let id: String                // the message ID as hex
    let from: IdentityID
    let name: String
    let text: String?             // nil when it could not be opened
    let sent: Date                // the authenticated send time
}
enum PadSendResult: Equatable { case sent, tooLong, empty, noCells, linkNotReady, noRoute, failed }
struct PadExchangeStart: Equatable { let startRound: UInt16; let floor: UInt16 }

// EngineSnapshot gains:
//     var pad: [IdentityID: PadStatus] = [:]
//     var padMessages: [PadMessage] = []      // opened, not yet dismissed, oldest first
//     var padWaiting = 0                      // pad texts kept but not yet opened (opened when the app is on screen)

// PTTEngine gains (all callable from the main thread; each hops to the engine queue; completions are called on the MAIN thread):
//     func padBegin(with id: IdentityID, completion: @escaping (PadExchangeStart?) -> Void)
//         nil when the contact is unknown or blocked, or its pad file exists but cannot be read.
//     func padStore(block index: UInt16, bytes: Data, with id: IdentityID, completion: @escaping (Bool) -> Void)
//         true only when the block is in the pad file on disk (write checked). Never overwrites an index.
//     func padMarkSendUsable(block index: UInt16, with id: IdentityID)
//     func padMarkDead(block index: UInt16, with id: IdentityID)
//     func padDrop(below floor: UInt16, with id: IdentityID)
//     func padExchangeEnded(with id: IdentityID)          // the pairing screen is done: establish if possible, start the first mix
//     func sendPadText(_ text: String, to id: IdentityID, completion: @escaping (PadSendResult) -> Void)
//     func dismissPadMessage(_ id: String)
//     func removePad(with id: IdentityID)
//     func resetLink(with id: IdentityID)                 // exists today; for an established contact it costs one link cell (the UI asks first)

// ---- defined by the PAIRING-SCREEN agent in App/iOS/UI/OrbitPairView.swift ----
//     struct FacePairView: View { init(group: Channel? = nil, makePad: Bool = false) }
//         makePad: true opens the screen with "Also make a one-time pad" already switched on (after the explainer was shown by the caller).
//     The existing call sites FacePairView() and FacePairView(group: channel) keep compiling.

// ---- AppModel (App/iOS/App/AppModel.swift) is edited ONLY by the contact-page agent ----
//     The engine's snapshot is already published by AppModel; read how (the property the views use today) and use the new snapshot fields through it. The pairing-screen agent reaches the engine as existing code in OrbitPairView.swift does (model.engine...).
```
