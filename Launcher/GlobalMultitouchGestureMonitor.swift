import AppKit
import Darwin
import CoreFoundation

private typealias RawMultitouchFrameCallback = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32

nonisolated(unsafe) private weak var rawMultitouchCallbackTarget: GlobalMultitouchGestureMonitor?

nonisolated private final class RawFrameCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private struct Frame {
        let device: UInt
        let ids: [Int32]
        let points: [CGPoint]
        let timestamp: TimeInterval
    }
    private var pending: [Frame] = []
    private var deliveryScheduled = false

    func clear() {
        lock.lock()
        pending.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func submit(device: UInt, ids: [Int32], points: [CGPoint], timestamp: TimeInterval) {
        lock.lock()
        // 同じ指の移動だけをまとめ、指離れと次の接触の境界を残す。
        let frame = Frame(device: device, ids: ids, points: points, timestamp: timestamp)
        if let last = pending.last, last.device == device, last.ids == ids {
            pending[pending.count - 1] = frame
        } else {
            pending.append(frame)
        }
        guard !deliveryScheduled else {
            lock.unlock()
            return
        }
        deliveryScheduled = true
        lock.unlock()

        DispatchQueue.main.async { [self] in
            lock.lock()
            let frames = pending
            pending.removeAll(keepingCapacity: true)
            deliveryScheduled = false
            lock.unlock()
            for frame in frames {
                rawMultitouchCallbackTarget?.receiveRawFrame(device: frame.device, ids: frame.ids, points: frame.points, timestamp: frame.timestamp)
            }
        }
    }
}

nonisolated private let rawFrameCoalescer = RawFrameCoalescer()

// macOS 27 ではシステム側でもジェスチャを認識できるよう、常に 0 を返す。
nonisolated private func rawMultitouchContactFrameCallback(
    _ device: UnsafeMutableRawPointer?,
    _ rawTouches: UnsafeRawPointer?,
    _ count: Int32,
    _: Double,
    _ frame: Int32
) -> Int32 {
    guard let device, count >= 0 else { return 0 }
    let deviceKey = UInt(bitPattern: device)
    let sampleTime = ProcessInfo.processInfo.systemUptime
    guard count > 0 else {
        updateDesktopSwipeContacts(device: deviceKey, ids: [], points: [])
        rawFrameCoalescer.submit(device: deviceKey, ids: [], points: [], timestamp: sampleTime)
        return 0
    }
    guard let rawTouches else { return 0 }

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

    updateDesktopSwipeContacts(device: deviceKey, ids: ids, points: points)
    rawFrameCoalescer.submit(device: deviceKey, ids: ids, points: points, timestamp: sampleTime)
    return 0
}

/// Reads raw trackpad contacts from Apple's private MultitouchSupport.framework.
/// This is intentionally loaded at runtime so the app fails gracefully if Apple
/// removes or changes the private framework on a future macOS release.
@MainActor
final class GlobalMultitouchGestureMonitor {
    static let openingDistanceKey = "gestureOpeningTravelPercent"
    static let closingDistanceKey = "gestureClosingTravelPercent"
    static let defaultOpeningDistance = 20.0
    static let defaultClosingDistance = 20.0
    static let distanceRange = 4.0...40.0

    private static func distance(for key: String, defaultValue: Double) -> CGFloat {
        let saved = UserDefaults.standard.object(forKey: key) as? Double
        return CGFloat(saved.flatMap { distanceRange.contains($0) ? $0 : nil } ?? defaultValue) / 100
    }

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
        case interactive(ids: Set<Int32>, baselineScale: CGFloat, direction: Direction, distance: CGFloat)
        case unclaimedPinch(ids: Set<Int32>, baselineScale: CGFloat, direction: Direction, peakTravel: CGFloat)
        case waitingForRelease
    }

    private typealias DeviceListFunction = @convention(c) () -> Unmanaged<CFArray>?
    private typealias DeviceCreateFunction = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias DeviceStartFunction = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    private typealias DeviceStopFunction = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private typealias DeviceReleaseFunction = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias RegisterCallbackFunction = @convention(c) (
        UnsafeMutableRawPointer?,
        RawMultitouchFrameCallback
    ) -> Void

    private var recognitionStates: [UInt: RecognitionState] = [:]
    private var interactiveDevice: UInt?
    private var frameworkHandle: UnsafeMutableRawPointer?
    private var devices: [UnsafeMutableRawPointer] = []
    private var deviceList: CFArray?
    private var fallbackDevice: UnsafeMutableRawPointer?
    private var stopDevice: DeviceStopFunction?
    private var releaseDevice: DeviceReleaseFunction?
    private var unregisterCallback: RegisterCallbackFunction?

    @discardableResult
    func start() -> Bool {
        guard devices.isEmpty else { return true }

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

        frameworkHandle = handle
        self.stopDevice = stopDevice
        self.unregisterCallback = unregisterCallback
        releaseDevice = symbol("MTDeviceRelease", in: handle)
        rawMultitouchCallbackTarget = self

        // 配列を保持し、配列内のデバイスを監視中に解放しない。
        let listFunction: DeviceListFunction? = symbol("MTDeviceCreateList", in: handle)
        deviceList = listFunction?()?.takeRetainedValue()
        if let deviceList {
            for index in 0..<CFArrayGetCount(deviceList) {
                guard let pointer = CFArrayGetValueAtIndex(deviceList, index) else { continue }
                let device = UnsafeMutableRawPointer(mutating: pointer)
                registerCallback(device, rawMultitouchContactFrameCallback)
                if startDevice(device, 0) == 0 { devices.append(device) }
                else { unregisterCallback(device, rawMultitouchContactFrameCallback) }
            }
        }

        if devices.isEmpty, let device = createDevice() {
            fallbackDevice = device
            registerCallback(device, rawMultitouchContactFrameCallback)
            devices.append(device)
            if startDevice(device, 0) != 0 {
                stop()
                return false
            }
        }

        if devices.isEmpty {
            stop()
            return false
        }
        return true
    }

    func resetRecognition() {
        recognitionStates.removeAll()
        interactiveDevice = nil
        rawFrameCoalescer.clear()
        resetDesktopSwipeContacts()
    }

    func stop() {
        for device in devices {
            unregisterCallback?(device, rawMultitouchContactFrameCallback)
            _ = stopDevice?(device)
        }
        devices.removeAll()
        if let fallbackDevice { releaseDevice?(fallbackDevice) }
        fallbackDevice = nil
        deviceList = nil

        if rawMultitouchCallbackTarget === self {
            rawMultitouchCallbackTarget = nil
        }
        stopDevice = nil
        releaseDevice = nil
        unregisterCallback = nil
        resetRecognition()

        if let frameworkHandle {
            dlclose(frameworkHandle)
        }
        frameworkHandle = nil
    }

    fileprivate func receiveRawFrame(device: UInt, ids: [Int32], points: [CGPoint], timestamp: TimeInterval) {
        consume(device: device, ids: ids, points: points, at: timestamp)
    }

    private func consume(device: UInt, ids: [Int32], points: [CGPoint], at timestamp: TimeInterval) {
        let unsortedSamples = zip(ids, points).map { TouchSample(id: $0.0, point: $0.1) }
        let samples = unsortedSamples.sorted { $0.id < $1.id }

        var recognitionState = recognitionStates[device] ?? .idle
        defer {
            if case .idle = recognitionState { recognitionStates.removeValue(forKey: device) }
            else { recognitionStates[device] = recognitionState }
        }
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

                let currentScale = scale(of: samples)
                let ratio = currentScale / max(0.0001, baselineScale)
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
                if centroidTravel >= 0.012, centroidTravel > scaleTravel * 0.9 {
                    recognitionState = .waitingForRelease
                    return
                }

                let direction: Direction
                if ratio <= 0.98 {
                    direction = .opening
                } else if ratio >= 1.015 {
                    direction = .closing
                } else {
                    return
                }

                if interactiveDevice == nil, onBegin?(direction, timestamp) == true {
                    claimDesktopSwipePinch(device: device)
                    interactiveDevice = device
                    let distance = direction == .opening
                        ? Self.distance(for: Self.openingDistanceKey, defaultValue: Self.defaultOpeningDistance)
                        : Self.distance(for: Self.closingDistanceKey, defaultValue: Self.defaultClosingDistance)
                    recognitionState = .interactive(
                        ids: ids, baselineScale: baselineScale, direction: direction, distance: distance
                    )
                    onUpdate?(progress(for: currentScale - baselineScale, direction: direction, distance: distance), timestamp)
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

            case let .interactive(ids, baselineScale, direction, distance):
                guard samples.count == ids.count, Set(samples.map(\.id)) == ids
                else {
                    interactiveDevice = nil
                    onEnd?(false)
                    recognitionState = samples.isEmpty ? .idle : .waitingForRelease
                    return
                }

                let currentScale = scale(of: samples)
                onUpdate?(progress(for: currentScale - baselineScale, direction: direction, distance: distance), timestamp)

            case .waitingForRelease:
                if samples.isEmpty {
                    recognitionState = .idle
                }
        }
    }

    private func progress(for travel: CGFloat, direction: Direction, distance: CGFloat) -> CGFloat {
        switch direction {
            case .opening:
                return min(1, max(0, -travel / distance))
            case .closing:
                return 1 - min(1, max(0, travel / distance))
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
