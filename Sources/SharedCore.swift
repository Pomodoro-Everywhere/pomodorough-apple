import CryptoKit
import Foundation
import WasmKit

final class SharedCore: @unchecked Sendable {
    // No pinned core version/commit/sha here. CI and Release resolve the
    // latest pomodorough-core release at build time, attestation-verify it,
    // and record provenance into Resources/SharedCore (see
    // scripts/fetch_shared_core.sh).
    private static let maxTransferBytes = 16 * 1024 * 1024
    private static let moduleCache = ParsedModuleCache()
    private static let bundledCache = BundledCoreCache()

    private final class BundledCoreCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [URL: SharedCore] = [:]

        func core(for moduleURL: URL) -> SharedCore {
            let key = moduleURL.standardizedFileURL
            lock.lock()
            defer { lock.unlock() }
            if let cached = entries[key] {
                return cached
            }
            let created = SharedCore(moduleURL: moduleURL)
            entries[key] = created
            return created
        }

        func releaseMemoryPressure() {
            lock.lock()
            let cached = Array(entries.values)
            entries.removeAll()
            lock.unlock()
            for core in cached {
                core.releaseRuntimeForMemoryPressure()
            }
        }
    }

    private final class ParsedModuleCache: @unchecked Sendable {
        private struct FileIdentity: Hashable {
            let url: URL
            let size: Int
            let modifiedAt: TimeInterval
        }

        private let lock = NSLock()
        private var entries: [Data: Module] = [:]
        private var byFile: [FileIdentity: Module] = [:]

        func module(at url: URL) throws -> Module {
            let identity = Self.fileIdentity(for: url)
            if let identity {
                lock.lock()
                let cached = byFile[identity]
                lock.unlock()
                if let cached { return cached }
            }
            let moduleData = try Data(contentsOf: url, options: [.mappedIfSafe])
            let parsed = try module(for: moduleData)
            if let identity {
                lock.lock()
                byFile[identity] = parsed
                lock.unlock()
            }
            return parsed
        }

        private func module(for moduleData: Data) throws -> Module {
            let digest = Data(SHA256.hash(data: moduleData))
            lock.lock()
            if let cached = entries[digest] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let parsed = try parseWasm(bytes: Array(moduleData))
            lock.lock()
            defer { lock.unlock() }
            if let cached = entries[digest] {
                return cached
            }
            entries[digest] = parsed
            return parsed
        }

        private static func fileIdentity(for url: URL) -> FileIdentity? {
            let standardized = url.standardizedFileURL
            guard let values = try? standardized.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let modifiedAt = values.contentModificationDate?.timeIntervalSinceReferenceDate else {
                return nil
            }
            return FileIdentity(url: standardized, size: size, modifiedAt: modifiedAt)
        }
    }

    private static func parsedModule(at url: URL) throws -> Module {
        try moduleCache.module(at: url)
    }

    private struct Runtime {
        let store: Store
        let memory: Memory
        let allocate: Function
        let free: Function
        let dispatch: Function
    }

    private struct ResponseEnvelope<Output: Decodable>: Decodable {
        private enum CodingKeys: String, CodingKey { case ok, error, value }
        let ok: Bool
        let error: String?
        let hasValue: Bool
        let value: Output?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            ok = try container.decode(Bool.self, forKey: .ok)
            error = try container.decodeIfPresent(String.self, forKey: .error)
            if ok {
                hasValue = container.contains(.value)
                value = hasValue ? try container.decode(Output.self, forKey: .value) : nil
            } else {
                hasValue = false
                value = nil
            }
        }
    }

    private struct InvocationBuffers {
        var operationPointer: UInt32 = 0
        var inputPointer: UInt32 = 0
        var resultPointer: UInt32 = 0
        let operationLength: UInt32
        let inputLength: UInt32
        var resultLength: UInt32 = 0
    }

    private let moduleURL: URL
    private let freeResultValidator: @Sendable ([Value]) throws -> Void
    private let lock = NSRecursiveLock()
    private var runtime: Runtime?

    init(
        moduleURL: URL,
        freeResultValidator: @escaping @Sendable ([Value]) throws -> Void = SharedCore.validateFreeResult
    ) {
        self.moduleURL = moduleURL
        self.freeResultValidator = freeResultValidator
    }

    static func bundled(in bundle: Bundle = .main) throws -> SharedCore {
        bundledCache.core(for: try bundledModuleURL(in: bundle))
    }

    /// S1 OOM relief (R56-AP01): clears the process-wide bundled core cache
    /// and releases every cached WasmKit Store/Memory runtime. Subsequent
    /// `bundled(in:)` calls lazily recreate a fresh core; in-flight dispatches
    /// finish under their own lock and are unaffected.
    static func releaseBundledCacheForMemoryPressure() {
        bundledCache.releaseMemoryPressure()
    }

    static func bundledModuleURL(in bundle: Bundle = .main) throws -> URL {
        if let url = moduleURL(in: bundle) { return url }
        // S5 (POMODOROUGH-C, 1162 dev events): unit-test and preview hosts
        // run with Bundle.main pointing at the runner, not the app, while
        // the app bundle on disk still carries the wasm. Search the other
        // loaded bundles before failing so dev/test noise does not mask a
        // real prod packaging regression.
        for candidate in Bundle.allBundles where candidate != bundle {
            if let url = moduleURL(in: candidate) { return url }
        }
        throw SharedCoreError.resourceMissing
    }

    private static func moduleURL(in bundle: Bundle) -> URL? {
        bundle.url(
            forResource: "pomodorough_core",
            withExtension: "wasm",
            subdirectory: "SharedCore"
        ) ?? bundle.url(forResource: "pomodorough_core", withExtension: "wasm")
    }

    /// S1 OOM relief: drops the cached WasmKit Store/Memory so the next
    /// dispatch lazily reloads the 1.2MB module. Call on memory warning;
    /// in-flight dispatches hold their own Runtime value and are unaffected.
    func releaseRuntimeForMemoryPressure() {
        lock.lock()
        defer { lock.unlock() }
        runtime = nil
    }

    var hasLoadedRuntime: Bool {
        lock.lock()
        defer { lock.unlock() }
        return runtime != nil
    }

    func dispatch<Output: Decodable & Sendable>(
        _ operation: String,
        inputJSON: Data,
        as outputType: Output.Type
    ) throws -> Output {
        let response: Data
        lock.lock()
        do {
            response = try invoke(operation: operation, inputJSON: inputJSON)
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        let decoder = JSONDecoder.api

        let envelope: ResponseEnvelope<Output>
        do {
            envelope = try decoder.decode(ResponseEnvelope<Output>.self, from: response)
        } catch {
            throw SharedCoreError.invalidResponse(String(describing: error))
        }
        guard envelope.ok else {
            throw SharedCoreError.core(envelope.error ?? "missing error message")
        }
        guard envelope.hasValue, let value = envelope.value else {
            throw SharedCoreError.invalidResponse("successful envelope is missing value")
        }
        return value
    }

    func dispatch<Input: Encodable & Sendable, Output: Decodable & Sendable>(
        _ operation: String,
        input: Input,
        as outputType: Output.Type
    ) throws -> Output {
        let inputJSON: Data
        do {
            inputJSON = try JSONEncoder.sharedCore.encode(input)
        } catch {
            throw SharedCoreError.invalidInput("encoding failed: \(error)")
        }
        return try dispatch(operation, inputJSON: inputJSON, as: outputType)
    }

    func dispatchRawJSON(_ operation: String, inputJSON: String) throws -> String {
        let response: Data
        lock.lock()
        do {
            response = try invoke(operation: operation, inputJSON: Data(inputJSON.utf8))
            lock.unlock()
        } catch {
            lock.unlock()
            throw error
        }
        guard let envelope = try JSONSerialization.jsonObject(with: response) as? [String: Any] else {
            throw SharedCoreError.invalidResponse("envelope is not an object")
        }
        guard (envelope["ok"] as? Bool) == true else {
            throw SharedCoreError.core((envelope["error"] as? String) ?? "missing error message")
        }
        guard let value = envelope["value"] else {
            throw SharedCoreError.invalidResponse("successful envelope is missing value")
        }
        if JSONSerialization.isValidJSONObject(value) {
            let encoded = try JSONSerialization.data(withJSONObject: value, options: [])
            return String(decoding: encoded, as: UTF8.self)
        }
        if value is String || value is NSNumber || value is NSNull {
            let encoded = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
            return String(decoding: encoded, as: UTF8.self)
        }
        throw SharedCoreError.invalidResponse("envelope value is not valid JSON")
    }

    func applyProjection(_ input: CoreProjectionInput) throws -> CoreProjectionOutput {
        let output: CoreProjectionOutput = try dispatch(
            "projection.apply.v2",
            input: input,
            as: CoreProjectionOutput.self
        )
        return try output.validated(for: input)
    }

    func completionPlan(_ input: CoreCompletionPlanInput) throws -> CoreCompletionPlanOutput {
        let output: CoreCompletionPlanOutput = try dispatch(
            "timer.completionPlan.v1",
            input: input,
            as: CoreCompletionPlanOutput.self
        )
        return try output.validated(for: input)
    }

    func skipPlan(_ input: CoreSkipInput) throws -> CoreSkipOutput {
        let output: CoreSkipOutput = try dispatch(
            "timer.completionState.v1",
            input: input,
            as: CoreSkipOutput.self
        )
        return try output.validated(for: input)
    }

    func tickHLC(_ input: CoreHLCTickInput) throws -> CoreHLCTickOutput {
        let output: CoreHLCTickOutput = try dispatch(
            "hlc.tick.v1",
            input: input,
            as: CoreHLCTickOutput.self
        )
        return try output.validated(for: input)
    }

    func headHLC(_ input: CoreHLCHeadInput) throws -> CoreHLC {
        let output: CoreHLC = try dispatch(
            "hlc.head.v1",
            input: input,
            as: CoreHLC.self
        )
        return try output.validatedHead(for: input)
    }

    func planBootstrap(_ input: CoreBootstrapPlanInput) throws -> CoreBootstrapPlanOutput {
        let output: CoreBootstrapPlanOutput = try dispatch(
            "bootstrap.plan.v1",
            input: input,
            as: CoreBootstrapPlanOutput.self
        )
        return try output.validated()
    }

    func reconcileRebase(_ input: CoreReconcileInput) throws -> CoreReconcileOutput {
        let output: CoreReconcileOutput = try dispatch(
            "reconcile.rebase.v2",
            input: input,
            as: CoreReconcileOutput.self
        )
        return try output.validated(for: input)
    }

    private func invoke(operation: String, inputJSON: Data) throws -> Data {
        let runtime = try loadedRuntime()
        let operationBytes = Data(operation.utf8)
        guard !operationBytes.isEmpty else {
            throw SharedCoreError.invalidInput("operation must not be empty")
        }
        guard !inputJSON.isEmpty else {
            throw SharedCoreError.invalidInput("input JSON must not be empty")
        }
        var buffers = InvocationBuffers(
            operationLength: try abiLength(operationBytes.count),
            inputLength: try abiLength(inputJSON.count)
        )
        do {
            buffers.operationPointer = try write(operationBytes, using: runtime)
            buffers.inputPointer = try write(inputJSON, using: runtime)
            let response = try dispatchAndRead(using: runtime, buffers: &buffers)
            try cleanupBuffers(&buffers, using: runtime)
            return response
        } catch {
            try recoverFromInvocationFailure(error, buffers: &buffers, runtime: runtime)
        }
    }

    private func dispatchAndRead(
        using runtime: Runtime,
        buffers: inout InvocationBuffers
    ) throws -> Data {
        let results: [Value]
        do {
            results = try runtime.dispatch([
                .i32(buffers.operationPointer),
                .i32(buffers.operationLength),
                .i32(buffers.inputPointer),
                .i32(buffers.inputLength),
            ])
        } catch {
            throw SharedCoreError.invalidABIResult(String(describing: error))
        }
        guard results.count == 1, case .i64(let packed) = results[0] else {
            throw SharedCoreError.invalidABIResult("pomodorough_dispatch must return one i64")
        }
        buffers.resultPointer = UInt32(truncatingIfNeeded: packed)
        buffers.resultLength = UInt32(truncatingIfNeeded: packed >> 32)
        guard buffers.resultPointer != 0, buffers.resultLength != 0 else {
            throw SharedCoreError.invalidABIResult("dispatch returned an empty result buffer")
        }
        guard buffers.resultLength <= UInt32(Self.maxTransferBytes) else {
            throw SharedCoreError.invalidABIResult("dispatch result exceeds the transfer limit")
        }
        return try read(
            pointer: buffers.resultPointer,
            length: buffers.resultLength,
            from: runtime.memory
        )
    }

    private func cleanupBuffers(_ buffers: inout InvocationBuffers, using runtime: Runtime) throws {
        try cleanup(pointer: &buffers.resultPointer, length: buffers.resultLength, using: runtime)
        try cleanup(pointer: &buffers.inputPointer, length: buffers.inputLength, using: runtime)
        try cleanup(pointer: &buffers.operationPointer, length: buffers.operationLength, using: runtime)
    }

    private func recoverFromInvocationFailure(
        _ primary: Error,
        buffers: inout InvocationBuffers,
        runtime: Runtime
    ) throws -> Never {
        let failures = [
            cleanupFailure(pointer: &buffers.resultPointer, length: buffers.resultLength, runtime: runtime),
            cleanupFailure(pointer: &buffers.inputPointer, length: buffers.inputLength, runtime: runtime),
            cleanupFailure(pointer: &buffers.operationPointer, length: buffers.operationLength, runtime: runtime),
        ].compactMap { $0 }
        guard failures.isEmpty else {
            self.runtime = nil
            throw SharedCoreError.invalidABIResult(
                "operation failed: \(primary); cleanup failed: \(failures.joined(separator: "; "))"
            )
        }
        throw primary
    }

    private func cleanupFailure(
        pointer: inout UInt32,
        length: UInt32,
        runtime: Runtime
    ) -> String? {
        do {
            try cleanup(pointer: &pointer, length: length, using: runtime)
            return nil
        } catch {
            return String(describing: error)
        }
    }

    private func loadedRuntime() throws -> Runtime {
        if let runtime {
            return runtime
        }

        do {
            let module = try Self.parsedModule(at: moduleURL)
            let store = Store(engine: Engine(configuration: EngineConfiguration(threadingModel: .token)))
            let instance = try module.instantiate(store: store)
            guard let memory = instance.exports[memory: "memory"] else {
                throw SharedCoreError.missingExport("memory")
            }
            let allocate = try function(named: "pomodorough_alloc", in: instance)
            let free = try function(named: "pomodorough_free_v2", in: instance)
            let dispatch = try function(named: "pomodorough_dispatch", in: instance)
            guard allocate.type.parameters == [.i32], allocate.type.results == [.i32] else {
                throw SharedCoreError.invalidExportSignature("pomodorough_alloc")
            }
            guard free.type.parameters == [.i32, .i32], free.type.results == [.i32] else {
                throw SharedCoreError.invalidExportSignature("pomodorough_free_v2")
            }
            guard dispatch.type.parameters == [.i32, .i32, .i32, .i32], dispatch.type.results == [.i64] else {
                throw SharedCoreError.invalidExportSignature("pomodorough_dispatch")
            }

            let loaded = Runtime(
                store: store,
                memory: memory,
                allocate: allocate,
                free: free,
                dispatch: dispatch
            )
            runtime = loaded
            return loaded
        } catch let error as SharedCoreError {
            throw error
        } catch {
            throw SharedCoreError.runtimeInitializationFailed(String(describing: error))
        }
    }

    private func function(named name: String, in instance: Instance) throws -> Function {
        guard let function = instance.exports[function: name] else {
            throw SharedCoreError.missingExport(name)
        }
        return function
    }

    private func abiLength(_ length: Int) throws -> UInt32 {
        guard length <= Self.maxTransferBytes, let length = UInt32(exactly: length) else {
            throw SharedCoreError.inputTooLarge(length)
        }
        return length
    }

    private func write(_ data: Data, using runtime: Runtime) throws -> UInt32 {
        guard !data.isEmpty else {
            return 0
        }
        let length = try abiLength(data.count)
        let results: [Value]
        do {
            results = try runtime.allocate([.i32(length)])
        } catch {
            throw SharedCoreError.invalidABIResult(String(describing: error))
        }
        guard results.count == 1, case .i32(let pointer) = results[0] else {
            throw SharedCoreError.invalidABIResult("pomodorough_alloc must return one i32")
        }
        guard pointer != 0 else {
            throw SharedCoreError.allocationFailed(length: data.count)
        }
        do {
            try validate(pointer: pointer, length: length, in: runtime.memory)
            runtime.memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: data.count) { destination in
                data.withUnsafeBytes { source in
                    destination.copyMemory(from: source)
                }
            }
        } catch {
            let primary = error
            do {
                try release(pointer, length: length, using: runtime)
            } catch {
                self.runtime = nil
                throw SharedCoreError.invalidABIResult(
                    "input write failed: \(primary); cleanup failed: \(error)"
                )
            }
            throw primary
        }
        return pointer
    }

    private func read(pointer: UInt32, length: UInt32, from memory: Memory) throws -> Data {
        try validate(pointer: pointer, length: length, in: memory)
        return memory.withUnsafeBufferPointer(offset: UInt(pointer), count: Int(length)) { buffer in
            Data(buffer)
        }
    }

    private func cleanup(pointer: inout UInt32, length: UInt32, using runtime: Runtime) throws {
        guard pointer != 0, length != 0 else {
            pointer = 0
            return
        }
        let ownedPointer = pointer
        pointer = 0
        do {
            try release(ownedPointer, length: length, using: runtime)
        } catch {
            self.runtime = nil
            throw error
        }
    }

    private func release(_ pointer: UInt32, length: UInt32, using runtime: Runtime) throws {
        guard pointer != 0, length != 0 else {
            return
        }
        do {
            let results = try runtime.free([.i32(pointer), .i32(length)])
            try freeResultValidator(results)
        } catch let error as SharedCoreError {
            throw error
        } catch {
            throw SharedCoreError.invalidABIResult(String(describing: error))
        }
    }

    private static func validateFreeResult(_ results: [Value]) throws {
        guard results.count == 1, case .i32(let status) = results[0], status == 1 else {
            throw SharedCoreError.invalidABIResult(
                "pomodorough_free_v2 rejected buffer with result \(results)"
            )
        }
    }

    private func validate(pointer: UInt32, length: UInt32, in memory: Memory) throws {
        let start = UInt64(pointer)
        let count = UInt64(length)
        let byteCount = UInt64(memory.byteCount)
        guard start <= byteCount, count <= byteCount - start else {
            throw SharedCoreError.memoryOutOfBounds(
                pointer: pointer,
                length: length,
                byteCount: memory.byteCount
            )
        }
    }
}

private extension JSONEncoder {
    static var sharedCore: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(try sharedCoreTimestamp(for: date))
        }
        return encoder
    }
}

func sharedCoreTimestamp(for date: Date) throws -> String {
    let seconds = date.timeIntervalSince1970
    let unroundedMilliseconds = seconds * 1_000
    guard seconds.isFinite,
          abs(unroundedMilliseconds) <= Double(WireBounds.maxSafeInteger) else {
        throw EncodingError.invalidValue(
            date,
            .init(codingPath: [], debugDescription: "Shared Core date is out of range")
        )
    }
    // Truncate, never round: the server truncates serverHlcWallMs to the millisecond,
    // and a rounded-up serverTime would put the HLC wall below the parsed server time,
    // failing canonical-response clock-skew validation by one millisecond.
    let milliseconds = truncatedUnixMilliseconds(for: date)
    let wholeSeconds = milliseconds >= 0
        ? milliseconds / 1_000
        : (milliseconds - 999) / 1_000
    let fraction = Int(milliseconds - wholeSeconds * 1_000)
    return APIDateCodec.formatUTC(unixSeconds: wholeSeconds, millisecond: fraction)
}

/// Whole milliseconds since 1970, truncated toward zero, measured on the
/// 2001 reference epoch that `Date` stores. `timeIntervalSince1970` adds
/// 978 307 200 s in floating point first, which loses the bits that tell a
/// stored whole millisecond from the one before it: about 11% of the dates
/// that `APIDateCodec.parse` reads back would reach Core 1 ms early.
/// Flooring against representable millisecond boundaries matches
/// `APIDateCodec.string`, so a stored value round-trips exactly.
private func truncatedUnixMilliseconds(for date: Date) -> Int64 {
    let interval = date.timeIntervalSinceReferenceDate
    let nearest = (interval * 1_000).rounded()
    let isBelowNearest = interval < nearest / 1_000
    let floored = Int64(isBelowNearest ? nearest - 1 : nearest) + 978_307_200_000
    // Before 1970, toward zero is one above the floor unless the date is whole.
    let isWhole = !isBelowNearest && interval == nearest / 1_000
    return floored < 0 && !isWhole ? floored + 1 : floored
}
