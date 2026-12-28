import AppKit
import Darwin

private typealias RawMultitouchFrameCallback = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeRawPointer?,
    Int32,
    Double,
    Int32
) -> Void

nonisolated(unsafe) private weak var rawMultitouchCallbackTarget: GlobalMultitouchGestureMonitor?

nonisolated private final class RawFrameCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: (ids: [Int32], points: [CGPoint])?
    private var deliveryScheduled = false

    func submit(ids: [Int32], points: [CGPoint]) {
        lock.lock()
        latest = (ids, points)
        guard !deliveryScheduled else {
            lock.unlock()
            return
        }
        deliveryScheduled = true
        lock.unlock()

        DispatchQueue.main.async { [self] in
            lock.lock()
            let frame = latest
            latest = nil
            deliveryScheduled = false
            lock.unlock()
            if let frame {
                rawMultitouchCallbackTarget?.receiveRawFrame(ids: frame.ids, points: frame.points)
            }
        }
    }
}

nonisolated private let rawFrameCoalescer = RawFrameCoalescer()

nonisolated private func rawMultitouchContactFrameCallback(
    _ device: UnsafeMutableRawPointer?,
    _ rawTouches: UnsafeRawPointer?,
    _ count: Int32,
    _ timestamp: Double,
    _ frame: Int32
) {
    guard count >= 0 else { return }
    guard count > 0 else {
        updateDesktopSwipeRawTouchCount(0)
        rawFrameCoalescer.submit(ids: [], points: [])
        return
    }
    guard let rawTouches else { return }

    var ids: [Int32] = []
    var points: [CGPoint] = []
    ids.reserveCapacity(Int(count))
    points.reserveCapacity(Int(count))

    for index in 0..<Int(count) {
        let record = rawTouches.advanced(by: index * 96)
        let state = record.load(fromByteOffset: 20, as: Int32.self)
        guard state == 1 || state == 3 || state == 4 || state == 5 || state == 6 else {
            continue
        }

        ids.append(record.load(fromByteOffset: 16, as: Int32.self))
        let x = record.load(fromByteOffset: 32, as: Float.self)
        let y = record.load(fromByteOffset: 36, as: Float.self)
        points.append(CGPoint(x: CGFloat(x), y: CGFloat(y)))
    }

    // The private callback can outrun the main thread. Keep only its newest
    // sample so stale touch frames never build up behind rendering work.
    updateDesktopSwipeRawTouchCount(ids.count)
    rawFrameCoalescer.submit(ids: ids, points: points)
}

/// Reads raw trackpad contacts from Apple's private MultitouchSupport.framework.
/// This is intentionally loaded at runtime so the app fails gracefully if Apple
/// removes or changes the private framework on a future macOS release.
@MainActor
final class GlobalMultitouchGestureMonitor {
    enum Direction: Equatable {
        case opening
        case closing
    }

    var onBegin: ((Direction, TimeInterval) -> Bool)?
    var onUpdate: ((CGFloat, TimeInterval) -> Void)?
    var onEnd: ((Bool) -> Void)?
    var onUnclaimedPinch: ((Direction) -> Void)?

    private struct TouchSample: Sendable {
        let id: Int32
        let point: CGPoint
    }

    private enum RecognitionState {
        case idle
        case tracking(
            ids: Set<Int32>,
            baselineScale: CGFloat,
            baselineCentroid: CGPoint,
            startedAt: TimeInterval
        )
        case interactive(ids: Set<Int32>, baselineScale: CGFloat, direction: Direction)
        case unclaimedPinch(ids: Set<Int32>, baselineScale: CGFloat, direction: Direction, peakTravel: CGFloat)
        case waitingForRelease
    }

    private typealias DeviceCreateFunction = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias DeviceStartFunction = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    private typealias DeviceStopFunction = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private typealias DeviceReleaseFunction = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias RegisterCallbackFunction = @convention(c) (
        UnsafeMutableRawPointer?,
        RawMultitouchFrameCallback
    ) -> Void

    private var recognitionState: RecognitionState = .idle
    private var frameworkHandle: UnsafeMutableRawPointer?
    private var device: UnsafeMutableRawPointer?
    private var stopDevice: DeviceStopFunction?
    private var releaseDevice: DeviceReleaseFunction?
    private var unregisterCallback: RegisterCallbackFunction?

    @discardableResult
    func start() -> Bool {
        guard device == nil else { return true }

        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { return false }

        guard
            let createDevice: DeviceCreateFunction = symbol("MTDeviceCreateDefault", in: handle),
            let registerCallback: RegisterCallbackFunction = symbol("MTRegisterContactFrameCallback", in: handle),
            let startDevice: DeviceStartFunction = symbol("MTDeviceStart", in: handle),
            let stopDevice: DeviceStopFunction = symbol("MTDeviceStop", in: handle),
            let unregisterCallback: RegisterCallbackFunction = symbol("MTUnregisterContactFrameCallback", in: handle)
        else {
            dlclose(handle)
            return false
        }

        guard let device = createDevice() else {
            dlclose(handle)
            return false
        }

        frameworkHandle = handle
        self.device = device
        self.stopDevice = stopDevice
        self.unregisterCallback = unregisterCallback
        releaseDevice = symbol("MTDeviceRelease", in: handle)
        rawMultitouchCallbackTarget = self

        registerCallback(device, rawMultitouchContactFrameCallback)
        let status = startDevice(device, 0)
        if status != 0 {
            stop()
            return false
        }
        return true
    }

    func stop() {
        if let device {
            unregisterCallback?(device, rawMultitouchContactFrameCallback)
            _ = stopDevice?(device)
            releaseDevice?(device)
        }

        if rawMultitouchCallbackTarget === self {
            rawMultitouchCallbackTarget = nil
        }
        device = nil
        stopDevice = nil
        releaseDevice = nil
        unregisterCallback = nil
        recognitionState = .idle

        if let frameworkHandle {
            dlclose(frameworkHandle)
        }
        frameworkHandle = nil
    }

    fileprivate func receiveRawFrame(ids: [Int32], points: [CGPoint]) {
        let timestamp = ProcessInfo.processInfo.systemUptime
        consume(ids: ids, points: points, at: timestamp)
    }

    private func consume(ids: [Int32], points: [CGPoint], at timestamp: TimeInterval) {
        let unsortedSamples = zip(ids, points).map { TouchSample(id: $0.0, point: $0.1) }
        let samples = unsortedSamples.sorted { $0.id < $1.id }

        switch recognitionState {
            case .idle:
                guard samples.count == 4 || samples.count == 5 else { return }
                recognitionState = .tracking(
                    ids: Set(samples.map(\.id)),
                    baselineScale: scale(of: samples),
                    baselineCentroid: centroid(of: samples),
                    startedAt: timestamp
                )

            case let .tracking(ids, baselineScale, baselineCentroid, startedAt):
                guard samples.count == 4 || samples.count == 5 else {
                    recognitionState = samples.isEmpty ? .idle : .waitingForRelease
                    return
                }
                let currentIDs = Set(samples.map(\.id))
                guard currentIDs == ids else {
                    recognitionState = .tracking(
                        ids: currentIDs,
                        baselineScale: scale(of: samples),
                        baselineCentroid: centroid(of: samples),
                        startedAt: timestamp
                    )
                    return
                }
                guard timestamp - startedAt >= 0.035 else { return }

                let ratio = scale(of: samples) / max(0.0001, baselineScale)
                let currentCentroid = centroid(of: samples)
                let centroidTravel = hypot(
                    currentCentroid.x - baselineCentroid.x,
                    currentCentroid.y - baselineCentroid.y
                )
                let scaleTravel = abs(ratio - 1)

                // A four-finger vertical/horizontal swipe moves all contacts in
                // the same direction. Reject it before tiny spacing noise can be
                // mistaken for a pinch. A real pinch changes spacing much more
                // than it moves the gesture's center of mass.
                if centroidTravel > 0.02, centroidTravel > scaleTravel * 1.2 {
                    recognitionState = .waitingForRelease
                    return
                }

                let direction: Direction
                // Start opening after finger spacing shrinks by 2%.
                if ratio <= 0.98 {
                    direction = .opening
                } else if ratio >= 1.015 {
                    direction = .closing
                } else {
                    return
                }

                if onBegin?(direction, timestamp) == true {
                    recognitionState = .interactive(
                        ids: ids, baselineScale: baselineScale, direction: direction
                    )
                    onUpdate?(progress(for: ratio, direction: direction), timestamp)
                } else {
                    recognitionState = .unclaimedPinch(
                        ids: ids, baselineScale: baselineScale, direction: direction, peakTravel: scaleTravel
                    )
                }

            case let .unclaimedPinch(ids, baselineScale, direction, peakTravel):
                guard samples.count == ids.count, Set(samples.map(\.id)) == ids else {
                    // Wait for a deliberate spread before reserving its return pinch for macOS.
                    if peakTravel >= 0.12 { onUnclaimedPinch?(direction) }
                    recognitionState = samples.isEmpty ? .idle : .waitingForRelease
                    return
                }
                let ratio = scale(of: samples) / max(0.0001, baselineScale)
                let travel = direction == .closing ? ratio - 1 : 1 - ratio
                recognitionState = .unclaimedPinch(
                    ids: ids, baselineScale: baselineScale, direction: direction,
                    peakTravel: max(peakTravel, travel)
                )

            case let .interactive(ids, baselineScale, direction):
                guard samples.count == ids.count, Set(samples.map(\.id)) == ids
                else {
                    onEnd?(false)
                    recognitionState = samples.isEmpty ? .idle : .waitingForRelease
                    return
                }

                let ratio = scale(of: samples) / max(0.0001, baselineScale)
                onUpdate?(progress(for: ratio, direction: direction), timestamp)

            case .waitingForRelease:
                if samples.isEmpty {
                    recognitionState = .idle
                }
        }
    }

    private func progress(for ratio: CGFloat, direction: Direction) -> CGFloat {
        switch direction {
            case .opening:
                // A roughly 32% reduction in median finger spacing completes open.
                return min(1, max(0, (1 - ratio) / 0.32))
            case .closing:
                // Match opening: a roughly 32% expansion completes close.
                return 1 - min(1, max(0, (ratio - 1) / 0.32))
        }
    }

    private func scale(of samples: [TouchSample]) -> CGFloat {
        guard samples.count > 1 else { return 0 }
        var distances: [CGFloat] = []

        for index in samples.indices {
            for otherIndex in samples.indices where otherIndex > index {
                let dx = samples[index].point.x - samples[otherIndex].point.x
                let dy = samples[index].point.y - samples[otherIndex].point.y
                distances.append(sqrt((dx * dx) + (dy * dy)))
            }
        }

        let sorted = distances.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private func centroid(of samples: [TouchSample]) -> CGPoint {
        guard !samples.isEmpty else { return .zero }
        let total = samples.reduce(into: CGPoint.zero) { result, sample in
            result.x += sample.point.x
            result.y += sample.point.y
        }
        return CGPoint(
            x: total.x / CGFloat(samples.count),
            y: total.y / CGFloat(samples.count)
        )
    }

    private func symbol<T>(_ name: String, in handle: UnsafeMutableRawPointer) -> T? {
        guard let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}
