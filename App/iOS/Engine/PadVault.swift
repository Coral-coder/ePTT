import Foundation
import EPTTCore

/// Where the one-time pads live (docs/PADLINK.md §6.1): one file per contact, in a folder of
/// the app's own container that is in no backup. The notification extension cannot reach it
/// (it is not the app group container), and nothing in it is ever sent to the Apple Watch.
///
/// The engine's queue is the only owner. It holds every pad in memory and is the only code
/// that reads or writes one; the pairing screen hands blocks to the engine.
///
/// The one rule everything else rests on: **memory is what is on disk.** A pad changes here
/// only through `commit`, which writes the new copy first (atomically, flushed, every step
/// checked) and replaces the copy in memory only if that worked. So a caller that gets
/// `false` sends nothing derived from the change it tried to make, and nothing it reads back
/// later can be ahead of the file.
final class PadVault {
    /// Pads by contact, as last written.
    private var books: [IdentityID: PadBook] = [:]
    /// Contacts whose pad file is there but could not be read or decoded in this run. Such a
    /// pad is never treated as empty, never written over and never used.
    private(set) var unavailable: Set<IdentityID> = []
    /// The install marker, once it is known. Without it no pad is made, written or deleted.
    private var marker: Data?
    /// The Keychain said there is no marker yet (as opposed to not answering).
    private var markerMissing = false
    private let mayCreate: Bool
    private let directory: URL?

    private static let fileExtension = "pad"
    private static let temporarySuffix = ".tmp"

    /// Loads every pad. `mayCreate`: the identity and the saved state were readable at launch,
    /// so this is a normal run and not one before the phone's first unlock. Only then is a
    /// missing install marker made (and files with another marker deleted): a run that cannot
    /// read its own keys must not decide that pads are foreign.
    ///
    /// On a phone that has never held a pad this makes nothing: no folder, no Keychain item.
    /// Both come with the first pad.
    init(mayCreate: Bool) {
        self.mayCreate = mayCreate
        directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Pad", isDirectory: true)
        switch PadMarkerKeychain.load() {
        case .found(let stored): marker = stored
        case .missing: markerMissing = true
        case .unreadable: break
        }
        load()
    }

    /// The install marker. Made now if this install has none yet and may make one; nil if the
    /// Keychain could not give or keep one, and then pads are unavailable for this run.
    private func installMarker() -> Data? {
        if marker == nil, markerMissing, mayCreate, let made = PadMarkerKeychain.create() {
            marker = made
            markerMissing = false
        }
        return marker
    }

    /// Application Support/Pad: made if it is not there, and marked out of backups every time
    /// (at each launch that finds it, and before each write: a mark can be lost; on a folder
    /// it covers everything inside). False if there is no such folder afterwards.
    private func prepareDirectory(create: Bool) -> Bool {
        guard var dir = directory else { return false }
        if !FileManager.default.fileExists(atPath: dir.path) {
            guard create, (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
                return false
            }
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return true
    }

    private func url(for id: IdentityID) -> URL? {
        directory?.appendingPathComponent(id.bytes.hex + "." + PadVault.fileExtension)
    }

    private func load() {
        guard prepareDirectory(create: false), let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        for file in files {
            // A write that never finished: a copy of pad bytes that is not the pad. It goes.
            if file.lastPathComponent.hasSuffix(PadVault.temporarySuffix) {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            guard file.pathExtension == PadVault.fileExtension,
                  let raw = Data(hex: file.deletingPathExtension().lastPathComponent),
                  let id = try? IdentityID(bytes: raw) else { continue }
            // Without the marker nothing can be told about a file: unavailable, and left alone.
            // (An install with pad files and no marker at all gets its marker here, and the
            // files, which cannot carry it, go below.)
            guard let marker = installMarker(), let data = try? Data(contentsOf: file),
                  let book = try? JSONDecoder().decode(PadBook.self, from: data) else {
                unavailable.insert(id)
                continue
            }
            guard book.marker == marker else {
                // Made by another install, or copied from another phone (§6.1): deleted before
                // any use. If it cannot be deleted it is still never used.
                if !mayCreate || (try? FileManager.default.removeItem(at: file)) == nil { unavailable.insert(id) }
                continue
            }
            books[id] = book
        }
    }

    /// The contact's pad as it is on disk. Nil if there is none, or it is unavailable.
    func book(for id: IdentityID) -> PadBook? { books[id] }

    /// The contact's pad file is there but cannot be used in this run.
    func isUnavailable(_ id: IdentityID) -> Bool { unavailable.contains(id) }

    /// Every contact that has a readable pad.
    var contacts: [IdentityID] { Array(books.keys) }

    /// An empty pad for a contact that has none, carrying the install marker. Memory only:
    /// it exists once it has been committed. Nil when pads cannot be made in this run, or the
    /// contact already has a pad file (readable or not: that file is never replaced).
    func newBook(local: IdentityID, peer: IdentityID) -> PadBook? {
        guard directory != nil, books[peer] == nil, !unavailable.contains(peer), let marker = installMarker() else {
            return nil
        }
        return PadBook(localIsLow: PadBook.isLow(local: local, peer: peer), marker: marker)
    }

    /// Writes `book` as the contact's pad and, only if every step worked, makes it the copy in
    /// memory. False: nothing changed here, and the caller sends nothing made with `book`.
    func commit(_ book: PadBook, for id: IdentityID) -> Bool {
        guard let marker, book.marker == marker, !unavailable.contains(id), let url = url(for: id),
              prepareDirectory(create: true),
              let data = try? JSONEncoder().encode(book), PadVault.write(data, to: url) else { return false }
        books[id] = book
        return true
    }

    /// Deletes the contact's pad, readable or not (§6.5). True when no file is left.
    @discardableResult
    func delete(for id: IdentityID) -> Bool {
        guard let url = url(for: id) else { return books[id] == nil && !unavailable.contains(id) }
        // A copy left behind by a write that never finished holds pad bytes too: it goes now,
        // not at the next launch.
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + PadVault.temporarySuffix))
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                return false
            }
        }
        books[id] = nil
        unavailable.remove(id)
        return true
    }

    /// The whole file or none of it, and on the disk before this returns: written beside the
    /// target, flushed, moved over it in one step, and the folder flushed. Readable after the
    /// first unlock, like the rest of the app's state, so that a pad offer arriving while the
    /// phone is locked can be answered. Any step that fails makes the result false.
    private static func write(_ data: Data, to url: URL) -> Bool {
        let temporary = URL(fileURLWithPath: url.path + temporarySuffix)
        do {
            try data.write(to: temporary, options: [.completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // Whatever part of it was written is pad bytes outside the pad file.
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        guard flush(temporary.path), rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            return false
        }
        return flush(url.deletingLastPathComponent().path)
    }

    /// Forces a file, or a folder's list of names, to the storage itself.
    private static func flush(_ path: String) -> Bool {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        #if canImport(Darwin)
        // On Apple storage only F_FULLFSYNC asks the drive to write out its own cache.
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return true }
        #endif
        return fsync(descriptor) == 0
    }
}
