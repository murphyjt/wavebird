import Foundation
import IOKit
import IOKit.hid
import os

enum USBTransportError: Error {
    case wrongTransport
    case unknownDevice
}

// USB transport for Nintendo Switch 2 controllers.
//
// Each NS2 controller exposes two USB interfaces on macOS:
//   - Interface 0 (HID class 3): claimed by AppleUserUSBHostHIDDevice; we read
//     250 Hz Report 0x05 input frames and write Output Report rumble via
//     IOHIDManager / IOHIDDevice.
//   - Interface 1 (Vendor class 0xFF): unclaimed; we open its bulk OUT/IN pipes
//     through IOUSBLib (USBBulkInterface) to run the NS2 init handshake, read
//     serial/calibration/firmware from flash, set LEDs, and start HID output.
//
// Both APIs work inside macOS App Sandbox with com.apple.security.device.usb
// (verified on macOS 26.6.2, 2026-12-18).
actor USBTransport: Transport {
    nonisolated let kind: TransportKind = .usb
    nonisolated let events: AsyncStream<TransportEvent>
    nonisolated let continuation: AsyncStream<TransportEvent>.Continuation

    nonisolated let unownedExecutor: UnownedSerialExecutor
    private let executor: USBSerialExecutor
    private let queue: DispatchQueue

    private var manager: SendableHIDManager?
    private var callbackBridge: USBHIDCallbackBridge?
    private var matchers: [USBMatcher] = []
    private var wantsScan = false

    private struct AttachedDevice: Sendable {
        let id: DeviceID
        let hidDevice: SendableHIDDevice
        let senderKey: UInt
        let matcher: USBMatcher
        let locationID: UInt32
        let productName: String?
        var bulk: USBBulkInterface?
        var isConnected: Bool = false
        var initTask: Task<Void, Never>?
    }

    private var devicesByUUID: [UUID: AttachedDevice] = [:]
    private var uuidBySenderKey: [UInt: UUID] = [:]

    init() {
        // 250 Hz USB input is 3.5x BLE's ~70 Hz rate; 128 events gives ~0.5 s of
        // headroom before bufferingNewest drops stale frames under UI pressure.
        let (stream, cont) = AsyncStream.makeStream(of: TransportEvent.self, bufferingPolicy: .bufferingNewest(128))
        let q = DispatchQueue(label: "WaveBird.USB", qos: .userInteractive)
        let exec = USBSerialExecutor(queue: q)
        self.events = stream
        self.continuation = cont
        self.queue = q
        self.executor = exec
        self.unownedExecutor = exec.asUnownedSerialExecutor()
    }

    deinit {
        for entry in devicesByUUID.values {
            entry.initTask?.cancel()
            entry.bulk?.close()
        }
        callbackBridge?.clearAll()
        if let manager {
            IOHIDManagerCancel(manager.value)
        }
        continuation.finish()
    }

    func startDiscovery(matchers: [TransportMatcher]) async {
        let usb = matchers.compactMap { (m: TransportMatcher) -> USBMatcher? in
            if case .usb(let um) = m { return um } else { return nil }
        }
        self.matchers = usb
        wantsScan = true
        guard !usb.isEmpty else { return }

        if manager == nil {
            startHIDManager(for: usb)
        } else {
            // Re-announce already-attached USB controllers that aren't connected
            // (covers resumeAfterWake and VHID permission cooldown recovery).
            for entry in devicesByUUID.values where !entry.isConnected && entry.initTask == nil {
                let info = AdvertisementInfo(
                    vendorID: entry.matcher.vendorID,
                    productID: entry.matcher.productID,
                    localName: entry.productName,
                    rssi: nil
                )
                continuation.yield(.discovered(entry.id, info))
            }
        }
    }

    func stopDiscovery() async {
        wantsScan = false
    }

    func connect(_ id: DeviceID) async throws {
        guard id.transport == .usb else { throw USBTransportError.wrongTransport }
        guard var entry = devicesByUUID[id.raw] else { throw USBTransportError.unknownDevice }
        if entry.isConnected || entry.initTask != nil { return }

        continuation.yield(.connecting(id))

        let matcher = entry.matcher
        let locationID = entry.locationID
        let cont = self.continuation

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let bulk = try USBBulkInterface(
                    vendorID: matcher.vendorID,
                    productID: matcher.productID,
                    interfaceNumber: matcher.commandInterfaceNumber,
                    locationID: locationID
                )
                if Task.isCancelled {
                    bulk.close()
                    return
                }
                cont.yield(.connected(id))

                for cmd in matcher.initCommands {
                    if Task.isCancelled {
                        bulk.close()
                        return
                    }
                    let expected = USBReportFraming.expectedResponseLength(for: cmd)
                    let respData = try? bulk.sendAndReceive(cmd, expectedRead: expected)
                    let frame = respData.map { CommandResponseFrame(data: $0, sourceHandle: nil) }
                    cont.yield(.commandResponse(id, request: cmd, response: frame))
                }

                if Task.isCancelled {
                    bulk.close()
                    return
                }
                await self?.finishConnect(id: id, bulk: bulk)
            } catch {
                await self?.failConnect(id: id, error: error)
            }
        }

        entry.initTask = task
        devicesByUUID[id.raw] = entry
    }

    private func finishConnect(id: DeviceID, bulk: USBBulkInterface) {
        guard var entry = devicesByUUID[id.raw] else {
            bulk.close()
            return
        }
        entry.initTask = nil
        entry.bulk = bulk
        entry.isConnected = true
        devicesByUUID[id.raw] = entry

        // Open the input-report gate only after bulk init completes so reports
        // arrive cleanly in Unified Report 0x05 format.
        callbackBridge?.enableReports(forSenderKey: entry.senderKey, deviceID: id)
        continuation.yield(.ready(id))
    }

    private func failConnect(id: DeviceID, error: Error) {
        guard var entry = devicesByUUID[id.raw] else { return }
        entry.initTask = nil
        entry.isConnected = false
        entry.bulk?.close()
        entry.bulk = nil
        devicesByUUID[id.raw] = entry
        continuation.yield(.error(id, "[usb] connect failed: \(error)"))
        continuation.yield(.disconnected(id, .error(String(describing: error))))
    }

    func disconnect(_ id: DeviceID) async {
        guard var entry = devicesByUUID[id.raw] else { return }
        let wasActive = entry.isConnected || entry.initTask != nil
        entry.initTask?.cancel()
        entry.initTask = nil
        callbackBridge?.disableReports(forSenderKey: entry.senderKey)
        if let rid = entry.matcher.rumbleReportID, entry.isConnected {
            sendSilentRumbleStop(to: entry.hidDevice.value, reportID: rid)
        }
        entry.bulk?.close()
        entry.bulk = nil
        entry.isConnected = false
        devicesByUUID[id.raw] = entry
        if wasActive {
            continuation.yield(.disconnected(id, .userInitiated))
        }
    }

    func send(_ payload: Data, reportID: UInt8?, to id: DeviceID) async throws {
        guard let entry = devicesByUUID[id.raw] else { throw USBTransportError.unknownDevice }
        if let rid = reportID {
            var bytes = Array(payload)
            let kr = IOHIDDeviceSetReport(entry.hidDevice.value, kIOHIDReportTypeOutput, CFIndex(rid), &bytes, bytes.count)
            if kr != kIOReturnSuccess {
                stderrLog(String(format: "[usb] IOHIDDeviceSetReport(0x%02X) failed: 0x%08X", rid, kr))
            }
            return
        }
        guard let bulk = entry.bulk else { throw USBTransportError.unknownDevice }
        try bulk.send(payload)
    }

    func sendAwaitingResponse(_ payload: Data, to id: DeviceID, timeout: Duration) async throws -> CommandResponseFrame? {
        guard let bulk = devicesByUUID[id.raw]?.bulk else { throw USBTransportError.unknownDevice }
        let ms = UInt32(max(100, min(5000, timeout.components.seconds * 1000 + timeout.components.attoseconds / 1_000_000_000_000_000)))
        let expected = USBReportFraming.expectedResponseLength(for: payload)
        let data = try await Task.detached(priority: .userInitiated) {
            try bulk.sendAndReceive(payload, expectedRead: expected, readTimeoutMs: ms)
        }.value
        return data.map { CommandResponseFrame(data: $0, sourceHandle: nil) }
    }

    func sendVibration(_ payload: Data, to id: DeviceID) async throws {
        guard let entry = devicesByUUID[id.raw],
              entry.isConnected,
              let rid = entry.matcher.rumbleReportID else { return }
        let report = USBReportFraming.encodeUSBRumbleReport(blePayload: payload, reportID: rid)
        let kr = report.withUnsafeBytes { buf -> IOReturn in
            guard let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return kIOReturnBadArgument
            }
            return IOHIDDeviceSetReport(entry.hidDevice.value, kIOHIDReportTypeOutput, CFIndex(rid), ptr, buf.count)
        }
        if kr != kIOReturnSuccess {
            stderrLog(String(format: "[usb] rumble setReport(0x%02X) failed: 0x%08X", rid, kr))
        }
    }

    private func sendSilentRumbleStop(to device: IOHIDDevice, reportID: UInt8) {
        var stop = [UInt8](repeating: 0, count: USBReportFraming.usbOutputReportSize)
        stop[0] = reportID
        stop[1] = 0x10
        stop[17] = 0x10
        _ = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(reportID), &stop, stop.count)
    }

    // MARK: - IOHIDManager setup & callbacks

    private func startHIDManager(for usbMatchers: [USBMatcher]) {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // Filter strictly to Transport == "USB" so WaveBird's own VirtualHIDDevice
        // (Transport == "Virtual") is never matched even in passthrough modes.
        let criteria: [[String: Any]] = usbMatchers.map { m in
            [
                kIOHIDVendorIDKey: Int(m.vendorID),
                kIOHIDProductIDKey: Int(m.productID),
                kIOHIDTransportKey: "USB",
            ]
        }
        IOHIDManagerSetDeviceMatchingMultiple(mgr, criteria as CFArray)

        let bridge = USBHIDCallbackBridge(transport: self, continuation: continuation)
        self.callbackBridge = bridge
        let bridgePtr = Unmanaged.passUnretained(bridge).toOpaque()

        // All Register calls must precede IOHIDManagerActivate when a dispatch
        // queue is attached (IOHIDManager.h); registering the input-report
        // callback at the manager level avoids mutating already-activated
        // IOHIDDevice instances later.
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, usbHIDMatchingCallback, bridgePtr)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, usbHIDRemovalCallback, bridgePtr)
        IOHIDManagerRegisterInputReportCallback(mgr, usbHIDInputReportCallback, bridgePtr)
        IOHIDManagerSetDispatchQueue(mgr, queue)

        // Retain the manager and bridge until cancellation finishes on `queue`,
        // per IOHIDManagerSetCancelHandler's lifecycle contract.
        let retainedManager = SendableHIDManager(value: mgr)
        IOHIDManagerSetCancelHandler(mgr) {
            _ = retainedManager
            _ = bridge
        }

        let openRes = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        if openRes != kIOReturnSuccess {
            continuation.yield(.error(nil, String(format: "[usb] IOHIDManagerOpen failed: 0x%08X", openRes)))
            return
        }
        IOHIDManagerActivate(mgr)
        self.manager = retainedManager
    }

    fileprivate func handleHIDMatched(_ wrapped: SendableHIDDevice) {
        let hidDevice = wrapped.value
        let vid = uintProperty(hidDevice, key: kIOHIDVendorIDKey).map(UInt16.init(truncatingIfNeeded:)) ?? 0
        let pid = uintProperty(hidDevice, key: kIOHIDProductIDKey).map(UInt16.init(truncatingIfNeeded:)) ?? 0
        guard let matcher = matchers.first(where: { $0.vendorID == vid && $0.productID == pid }) else { return }

        let locationID = uintProperty(hidDevice, key: kIOHIDLocationIDKey) ?? 0
        let productName = IOHIDDeviceGetProperty(hidDevice, kIOHIDProductKey as CFString) as? String
        let uuid = USBReportFraming.deviceUUID(vendorID: vid, productID: pid, locationID: locationID)
        let id = DeviceID(transport: .usb, raw: uuid)
        let senderKey = UInt(bitPattern: Unmanaged.passUnretained(hidDevice).toOpaque())

        uuidBySenderKey[senderKey] = uuid
        if devicesByUUID[uuid] == nil {
            devicesByUUID[uuid] = AttachedDevice(
                id: id,
                hidDevice: wrapped,
                senderKey: senderKey,
                matcher: matcher,
                locationID: locationID,
                productName: productName
            )
        }

        if wantsScan {
            let info = AdvertisementInfo(vendorID: vid, productID: pid, localName: productName, rssi: nil)
            continuation.yield(.discovered(id, info))
        }
    }

    fileprivate func handleHIDRemoved(_ wrapped: SendableHIDDevice) {
        let hidDevice = wrapped.value
        let senderKey = UInt(bitPattern: Unmanaged.passUnretained(hidDevice).toOpaque())
        callbackBridge?.disableReports(forSenderKey: senderKey)
        guard let uuid = uuidBySenderKey.removeValue(forKey: senderKey),
              let entry = devicesByUUID.removeValue(forKey: uuid) else { return }
        entry.initTask?.cancel()
        entry.bulk?.close()
        continuation.yield(.disconnected(entry.id, .linkLoss))
    }

    private func uintProperty(_ device: IOHIDDevice, key: String) -> UInt32? {
        guard let raw = IOHIDDeviceGetProperty(device, key as CFString),
              let num = raw as? NSNumber else { return nil }
        return num.uint32Value
    }
}

// MARK: - C callback bridge (all callbacks run on USBTransport's serial queue)

private struct SendableHIDManager: @unchecked Sendable {
    let value: IOHIDManager
}

private struct SendableHIDDevice: @unchecked Sendable {
    let value: IOHIDDevice
}

private final class USBHIDCallbackBridge: @unchecked Sendable {
    weak var transport: USBTransport?
    let continuation: AsyncStream<TransportEvent>.Continuation
    private let activeSenders = OSAllocatedUnfairLock<[UInt: DeviceID]>(initialState: [:])

    init(transport: USBTransport, continuation: AsyncStream<TransportEvent>.Continuation) {
        self.transport = transport
        self.continuation = continuation
    }

    func enableReports(forSenderKey key: UInt, deviceID: DeviceID) {
        activeSenders.withLock { $0[key] = deviceID }
    }

    func disableReports(forSenderKey key: UInt) {
        activeSenders.withLock { _ = $0.removeValue(forKey: key) }
    }

    func clearAll() {
        activeSenders.withLock { $0.removeAll() }
    }

    func handleInputReport(
        sender: UnsafeMutableRawPointer?,
        reportID: UInt32,
        bytes: UnsafeMutablePointer<UInt8>,
        length: CFIndex
    ) {
        guard let sender, length > 0 else { return }
        let key = UInt(bitPattern: sender)
        guard let id = activeSenders.withLock({ $0[key] }) else { return }
        let rid = UInt8(truncatingIfNeeded: reportID)
        let raw = Data(bytes: bytes, count: Int(length))
        let payload = USBReportFraming.stripReportIDPrefix(raw, reportID: rid)
        continuation.yield(.reportReceived(id, reportID: rid, payload))
    }
}

private let usbHIDMatchingCallback: IOHIDDeviceCallback = { context, _, _, device in
    guard let context else { return }
    let bridge = Unmanaged<USBHIDCallbackBridge>.fromOpaque(context).takeUnretainedValue()
    let wrapped = SendableHIDDevice(value: device)
    Task { [weak transport = bridge.transport] in
        await transport?.handleHIDMatched(wrapped)
    }
}

private let usbHIDRemovalCallback: IOHIDDeviceCallback = { context, _, _, device in
    guard let context else { return }
    let bridge = Unmanaged<USBHIDCallbackBridge>.fromOpaque(context).takeUnretainedValue()
    let wrapped = SendableHIDDevice(value: device)
    Task { [weak transport = bridge.transport] in
        await transport?.handleHIDRemoved(wrapped)
    }
}

private let usbHIDInputReportCallback: IOHIDReportCallback = { context, _, sender, _, reportID, report, reportLength in
    guard let context else { return }
    let bridge = Unmanaged<USBHIDCallbackBridge>.fromOpaque(context).takeUnretainedValue()
    bridge.handleInputReport(sender: sender, reportID: reportID, bytes: report, length: reportLength)
}

private final class USBSerialExecutor: SerialExecutor, @unchecked Sendable {
    private let queue: DispatchQueue
    init(queue: DispatchQueue) { self.queue = queue }

    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        let exec = asUnownedSerialExecutor()
        queue.async {
            unowned.runSynchronously(on: exec)
        }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }
}
