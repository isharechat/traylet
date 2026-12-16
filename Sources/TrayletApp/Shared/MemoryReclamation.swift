import Darwin
import Foundation

@MainActor enum MemoryReclaimer {
    private static var pendingWorkItem: DispatchWorkItem?

    static func reclaimDeferred() {
        pendingWorkItem?.cancel()
        let item = DispatchWorkItem {
            MainActor.assumeIsolated {
                pendingWorkItem = nil
                reclaimNow()
            }
        }
        pendingWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150), execute: item)
    }

    static func reclaimNow() {
        malloc_zone_pressure_relief(nil, 0)
    }
}
