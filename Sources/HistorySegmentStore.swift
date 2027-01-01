import Foundation

/// The months that the server sealed outside the event log snapshot, one file
/// per segment. The timer state file, which every action writes again, holds
/// only the history rows that Core projects from them.
struct HistorySegmentStore: Sendable {
    private let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// The store that belongs to a timer state file. Without such a file the
    /// segments go to a folder that only this instance knows.
    init(besides stateFile: URL?) {
        directory = stateFile?.deletingPathExtension().appendingPathExtension("history-segments")
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("history-segments-\(UUID().uuidString)", isDirectory: true)
    }

    /// The server names the file, so only `YYYY-MM:<16 hex digits>` is accepted.
    static func isSegmentID(_ id: String) -> Bool {
        id.wholeMatch(of: /[0-9]{4}-[0-9]{2}:[0-9a-f]{16}/) != nil
    }

    func segmentIDs() throws -> Set<String> {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return Set(names.compactMap { name in
            let id = name.replacingOccurrences(of: "_", with: ":").replacingOccurrences(of: ".json", with: "")
            return Self.isSegmentID(id) ? id : nil
        })
    }

    func body(_ id: String) throws -> Data? {
        try file(id).read()
    }

    func insert(_ id: String, body: Data) throws {
        try file(id).write(body)
    }

    func remove(_ id: String) throws {
        try file(id).remove()
    }

    func removeAll() throws {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    private func file(_ id: String) throws -> AtomicDurableFileStore {
        guard Self.isSegmentID(id) else { throw AppError.invalidResponse }
        let name = id.replacingOccurrences(of: ":", with: "_") + ".json"
        return AtomicDurableFileStore(fileURL: directory.appendingPathComponent(name))
    }
}
