//
//  FilterUpdateXPC.swift
//  wBlockCoreService
//
//  Defines the XPC interface and a lightweight client to talk to a future
//  macOS XPC service that performs background filter updates.
//

import Foundation
import os.log

#if os(macOS)
import XPC

/// Detached service work must own a transaction, not borrow the caller's connection.
public enum FilterUpdateWorkLifetime {
    public static func start(
        acknowledge: () -> Void = {},
        begin: () -> Void = { xpc_transaction_begin() },
        end: @escaping @Sendable () -> Void = { xpc_transaction_end() },
        operation: @escaping @Sendable () async -> Void
    ) {
        begin()
        acknowledge()
        Task {
            defer { end() }
            await operation()
        }
    }
}

@objc public protocol FilterUpdateProtocol {
    func updateFilters(_ reply: @escaping (Bool) -> Void)
    func startFilterUpdate(_ reply: @escaping (Bool) -> Void)
}

public enum FilterUpdateClientResult: Sendable {
    case succeeded
    case unavailable
    case timedOut
}

public final class FilterUpdateClient {
    public static let shared = FilterUpdateClient()
    private init() {}

    // Adopt a bundle-identifier-like service name for the XPC service target
    // When you add the XPC Service target, set its bundle identifier to this value.
    public let serviceName = "skula.wBlock.FilterUpdateService"

    /// Calls the XPC service to run an update.
    /// A timeout is distinct from an unavailable service because the remote
    /// update may still be running after the client stops waiting.
    public enum FilterUpdateStartResult: Sendable {
        case started
        case alreadyRunning
        case unavailable
        case timedOut
    }

    public func startFilterUpdate(timeout seconds: TimeInterval = 10.0) async -> FilterUpdateStartResult {
        await call(
            timeout: seconds,
            label: "start",
            timeoutValue: .timedOut,
            unavailableValue: .unavailable
        ) { proxy, reply in
            proxy.startFilterUpdate { accepted in
                reply(accepted ? .started : .alreadyRunning)
            }
        }
    }

    /// Calls the XPC service to run an update.
    /// A timeout is distinct from an unavailable service because the remote
    /// update may still be running after the client stops waiting.
    public func updateFilters(timeout seconds: TimeInterval = 180.0) async -> FilterUpdateClientResult {
        await call(
            timeout: seconds,
            label: "update",
            timeoutValue: .timedOut,
            unavailableValue: .unavailable
        ) { proxy, reply in
            proxy.updateFilters { success in
                reply(success ? .succeeded : .unavailable)
            }
        }
    }

    private func call<Result: Sendable>(
        timeout seconds: TimeInterval,
        label: String,
        timeoutValue: Result,
        unavailableValue: Result,
        invoke: (FilterUpdateProtocol, @escaping (Result) -> Void) -> Void
    ) async -> Result {
        let log = OSLog(subsystem: "wBlockCoreService", category: "FilterUpdateXPC")
        guard seconds.isFinite, seconds >= 0 else {
            os_log("Invalid XPC %{public}@ timeout: %.2fs", log: log, type: .error, label, seconds)
            return unavailableValue
        }

        let nanos = (seconds * 1_000_000_000).rounded()
        let timeoutNanoseconds = nanos < Double(UInt64.max) ? UInt64(nanos) : UInt64.max

        return await withCheckedContinuation { (cont: CheckedContinuation<Result, Never>) in
            let connection = NSXPCConnection(serviceName: serviceName)
            connection.remoteObjectInterface = NSXPCInterface(with: FilterUpdateProtocol.self)
            let stateLock = NSLock()
            var timeoutTask: Task<Void, Never>?
            var finished = false

            func markFinished() -> Bool {
                stateLock.lock()
                defer { stateLock.unlock() }
                if finished { return false }
                finished = true
                timeoutTask?.cancel()
                timeoutTask = nil
                return true
            }

            connection.invalidationHandler = {
                if markFinished() {
                    os_log("XPC %{public}@ connection invalidated", log: log, type: .error, label)
                    cont.resume(returning: unavailableValue)
                }
            }
            connection.interruptionHandler = {
                if markFinished() {
                    os_log("XPC %{public}@ connection interrupted", log: log, type: .error, label)
                    cont.resume(returning: unavailableValue)
                }
            }
            connection.resume()
            stateLock.lock()
            guard !finished else { stateLock.unlock(); return }
            timeoutTask = Task { [weak connection] in
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                if markFinished() {
                    os_log("XPC %{public}@ request timed out after %.2fs", log: log, type: .error, label, seconds)
                    connection?.invalidate()
                    cont.resume(returning: timeoutValue)
                }
            }

            stateLock.unlock()
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                if markFinished() {
                    os_log("XPC %{public}@ proxy error: %{public}@", log: log, type: .error, label, error.localizedDescription)
                    connection.invalidate()
                    cont.resume(returning: unavailableValue)
                }
            }
            guard let filterProxy = proxy as? FilterUpdateProtocol else {
                if markFinished() {
                    os_log("Failed to cast remoteObjectProxy for XPC %{public}@", log: log, type: .error, label)
                    connection.invalidate()
                    cont.resume(returning: unavailableValue)
                }
                return
            }
            invoke(filterProxy) { result in
                if markFinished() {
                    connection.invalidate()
                    cont.resume(returning: result)
                }
            }
        }
    }
}
#endif
