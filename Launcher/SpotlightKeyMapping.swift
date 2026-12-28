import Foundation
import IOKit.hidsystem

/// Converts the physical Spotlight key to F20 (outside the media key row) while Launcher runs.
@MainActor
final class SpotlightKeyMapping {
    private let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    private let property = "UserKeyMapping" as CFString
    private let source = "HIDKeyboardModifierMappingSrc"
    private let destination = "HIDKeyboardModifierMappingDst"
    private let relay: UInt64 = 0x0007_0000_006F // F20
    // Some drivers report the physical key before Fn translation, others send Search.
    private var reports: [String: String] = [:]
    private let spotlightUsages: [UInt64] = [0x0007_0000_003D, 0x000C_0000_0221, 0xFF01_0000_0001, 0xFF01_0000_0004]
    private typealias Mapping = [String: UInt64]
    private struct Changes {
        let service: IOHIDServiceClient
        var added: [Mapping]
        var replaced: [Mapping]
    }
    private var installed: [String: Changes] = [:]
    private var refreshTimer: Timer?

    func start() {
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func refresh() {
        guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] else {
            report("services", "cannot enumerate HID services")
            return
        }

        var count = 0
        for service in services {
            guard IOHIDServiceClientConformsTo(service, 0x01, 0x06) != 0
                || IOHIDServiceClientConformsTo(service, 0x0C, 0x01) != 0
                || IOHIDServiceClientConformsTo(service, 0xFF01, 0x01) != 0
            else { continue }
            count += 1
            guard let registry = IOHIDServiceClientGetRegistryID(service) as? NSNumber else { continue }
            let id = String(registry.uint64Value, radix: 16)
            guard let old = mappings(for: service) else {
                report(id, "unexpected mapping format, skipped")
                continue
            }

            // Only migrate the complete pair installed by the previous build.
            let legacy = [UInt64(0x000C_0000_0221), 0xFF01_0000_0001].map {
                [source: $0, destination: UInt64(0x0007_0000_003D)]
            }
            let replaced = legacy.allSatisfy { old.contains($0) } ? legacy : []
            let base = old.filter { !replaced.contains($0) }
            let additions = spotlightUsages.filter { usage in
                !base.contains { $0[source] == usage }
            }.map { [source: $0, destination: relay] }

            let wrote = !additions.isEmpty && IOHIDServiceClientSetProperty(service, property, (base + additions) as CFArray)
            let actual = mappings(for: service) ?? []
            let verified = spotlightUsages.filter { usage in
                actual.contains { $0[source] == usage && $0[destination] == relay }
            }
            let missing = spotlightUsages.filter { !verified.contains($0) }.map { String($0, radix: 16) }
            let result = additions.isEmpty ? "unchanged" : (wrote ? "ok" : "failed")
            report(id, "write=\(result) readback F20=\(verified.count)/\(spotlightUsages.count) missing/conflict=\(missing)")

            if wrote {
                var changes = installed[id] ?? Changes(service: service, added: [], replaced: [])
                changes.added += additions.filter { !changes.added.contains($0) }
                changes.replaced += replaced.filter { !changes.replaced.contains($0) }
                installed[id] = changes
                if !replaced.isEmpty { NSLog("[F4] %@ migrated legacy pair", id) }
            }
        }
        report("services", "matched=\(count)")
    }

    private func report(_ id: String, _ message: String) {
        guard reports[id] != message else { return }
        reports[id] = message
        NSLog("[F4] %@ %@", id, message)
    }

    func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        for changes in installed.values {
            let service = changes.service
            guard let current = mappings(for: service) else { continue }
            var remaining = current.filter { !changes.added.contains($0) }

            for prior in changes.replaced {
                guard let key = prior[source],
                      current.contains([source: key, destination: relay]),
                      !remaining.contains(where: { $0[source] == key }) else { continue }
                remaining.append(prior)
            }

            if remaining != current {
                let ok = IOHIDServiceClientSetProperty(service, property, remaining as CFArray)
                NSLog("[F4] restore=%@", ok && mappings(for: service) == remaining ? "ok" : "failed")
            }
        }

        installed.removeAll()
    }

    private func mappings(for service: IOHIDServiceClient) -> [[String: UInt64]]? {
        guard let value = IOHIDServiceClientCopyProperty(service, property) else { return [] }
        return value as? [[String: UInt64]]
    }
}
