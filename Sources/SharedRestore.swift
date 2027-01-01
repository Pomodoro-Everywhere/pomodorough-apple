/// One session restore that several callers can wait for.
///
/// A cancelled caller no longer needs the work. The work stops only when no
/// caller needs it, so an expired background refresh cannot stop a restore that
/// the open app still waits for. `join()` always returns after the work ended,
/// so a cancelled caller must check for its cancellation.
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
