/// One session restore that several callers can wait for.
///
/// A cancelled caller gives up its own wait. The work itself stops only when
/// every caller has given up, so an expired background refresh cannot stop a
/// restore that the open app still waits for.
@MainActor
final class SharedRestore {
    private let work: Task<Void, Never>
    private var waiting = 0

    init(_ restore: @escaping @MainActor () async -> Void) {
        work = Task { await restore() }
    }

    var isAbandoned: Bool { work.isCancelled }

    func join() async {
        waiting += 1
        await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            Task { @MainActor in self.leave() }
        }
    }

    func waitUntilEnded() async {
        await work.value
    }

    private func leave() {
        waiting -= 1
        if waiting == 0 { work.cancel() }
    }
}
