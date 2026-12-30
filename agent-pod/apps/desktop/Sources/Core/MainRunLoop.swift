import Foundation

/// Runs work on the main thread through the run loop instead of the main dispatch queue.
/// Quitting and modal alerts wait inside a nested run loop. Started from a block of the main
/// queue, they would keep that queue, and every main actor task with it, waiting until they return.
enum MainRunLoop {
    static func perform(_ work: @escaping @MainActor @Sendable () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { work() }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

/// Turns a Unix signal into a call on the main thread.
enum SignalWatcher {
    /// Switches the default action of the signal off and calls `handler` instead.
    /// The returned source has to be kept alive.
    ///
    /// This lives outside the main actor on purpose. The event handler runs on a background
    /// queue, and a closure written inside main actor code is checked at run time to be on the
    /// main thread, which would end the process right here.
    static func watch(_ number: Int32, handler: @escaping @MainActor @Sendable () -> Void) -> DispatchSourceSignal {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            MainRunLoop.perform(handler)
        }
        source.resume()
        return source
    }
}
