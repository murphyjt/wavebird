import CoreHID
import Foundation
import IOKit.hidsystem

final class VirtualHIDDevice: Sendable {
    private let handle: NativeDevice
    private let outputTask: Task<Void, Never>

    typealias SendInput = @Sendable (Data) -> Void
    // Numbered reports are passed through with their report ID in byte zero.
    typealias SetReportHandler = @Sendable (SendInput, HIDReportType, HIDReportID?, Data) async -> Void
    typealias GetReportHandler = @Sendable (HIDReportType, HIDReportID?, Int) -> Data?
    private typealias HostReport = (HIDReportType, HIDReportID?, Data)

    // IOKit owns the callback queue. Serialize report injection and cancel
    // separately so no input write races native device destruction.
    private final class NativeDevice: @unchecked Sendable {
        private let lock = NSLock()
        private let device: IOHIDUserDevice
        private var cancelled = false

        init(_ device: IOHIDUserDevice) { self.device = device }

        func cancel() {
            lock.withLock {
                guard !cancelled else { return }
                cancelled = true
                IOHIDUserDeviceCancel(device)
            }
        }

        func send(_ report: Data) -> IOReturn {
            lock.withLock {
                guard !cancelled else { return kIOReturnNotOpen }
                return report.withUnsafeBytes { buffer in
                    guard let bytes = buffer.bindMemory(to: UInt8.self).baseAddress else { return kIOReturnBadArgument }
                    return IOHIDUserDeviceHandleReportWithTimeStamp(device, mach_absolute_time(), bytes, buffer.count)
                }
            }
        }
    }

    init?(
        descriptor: Data,
        vendorID: UInt16,
        productID: UInt16,
        productName: String,
        manufacturer: String? = "Nintendo",
        versionNumber: UInt16 = 0x0001,
        serialNumber: String? = nil,
        transport: String,
        onSetReport: SetReportHandler? = nil,
        onGetReport: GetReportHandler? = nil
    ) {
        var properties: [String: Any] = [
            kIOHIDReportDescriptorKey: descriptor,
            kIOHIDVendorIDKey: Int(vendorID),
            kIOHIDProductIDKey: Int(productID),
            kIOHIDTransportKey: transport,
            kIOHIDProductKey: productName,
            kIOHIDVersionNumberKey: Int(versionNumber),
        ]
        properties[kIOHIDManufacturerKey] = manufacturer
        properties[kIOHIDSerialNumberKey] = serialNumber
        guard let device = IOHIDUserDeviceCreateWithProperties(kCFAllocatorDefault, properties as CFDictionary, IOHIDUserDeviceOptions.createOnActivate.rawValue) else {
            stderrLog("[hid] IOHIDUserDevice creation failed for \(productName) (\(vendorID):\(productID))")
            return nil
        }
        let handle = NativeDevice(device)
        self.handle = handle
        let (reports, input) = AsyncStream.makeStream(of: HostReport.self, bufferingPolicy: .bufferingOldest(128))
        IOHIDUserDeviceSetDispatchQueue(device, DispatchQueue(label: "WaveBird.HID.callbacks"))
        IOHIDUserDeviceRegisterSetReportBlock(device) { type, reportID, bytes, count in
            guard let type = Self.reportType(type), count >= 0 else { return kIOReturnBadArgument }
            let id = UInt8(exactly: reportID).flatMap(HIDReportID.init(rawValue:))
            switch input.yield((type, id, Data(bytes: bytes, count: count))) {
            case .enqueued: return kIOReturnSuccess
            case .dropped: return kIOReturnNoResources
            case .terminated: return kIOReturnNotOpen
            @unknown default: return kIOReturnError
            }
        }
        IOHIDUserDeviceRegisterGetReportBlock(device) { type, reportID, bytes, count in
            guard let type = Self.reportType(type), count.pointee >= 0 else { return kIOReturnBadArgument }
            let id = UInt8(exactly: reportID).flatMap(HIDReportID.init(rawValue:))
            let answer = onGetReport?(type, id, count.pointee) ?? Data()
            let length = min(answer.count, count.pointee)
            if length > 0 {
                _ = answer.copyBytes(to: UnsafeMutableBufferPointer(start: bytes, count: length))
            }
            count.pointee = length
            return kIOReturnSuccess
        }
        // Keep the native device alive until IOKit has drained its callbacks.
        // No callback retains this Swift wrapper or calls CoreHID's deinit.
        IOHIDUserDeviceSetCancelHandler(device) { withExtendedLifetime(device) {} }
        outputTask = Task.detached {
            for await (type, id, data) in reports {
                guard !Task.isCancelled else { break }
                await onSetReport?({ reply in
                    guard !Task.isCancelled else { return }
                    let result = handle.send(reply)
                    if result != kIOReturnSuccess {
                        stderrLog("[hid] failed to send handshake reply: \(result)")
                    }
                }, type, id, data)
            }
        }
        IOHIDUserDeviceActivate(device)
    }

    deinit {
        close()
    }

    // Stop the old device immediately on profile changes, even if an input
    // dispatch task still holds a reference to the wrapper.
    func close() {
        outputTask.cancel()
        handle.cancel()
    }

    func dispatch(_ report: Data) async throws {
        guard !report.isEmpty else { return }
        let result = handle.send(report)
        guard result == kIOReturnSuccess else {
            throw NSError(domain: NSMachErrorDomain, code: Int(result))
        }
    }

    private static func reportType(_ type: IOHIDReportType) -> HIDReportType? {
        switch type {
        case kIOHIDReportTypeInput: .input
        case kIOHIDReportTypeOutput: .output
        case kIOHIDReportTypeFeature: .feature
        default: nil
        }
    }
}

extension VirtualHIDDevice {
    // Vendor passthrough descriptor: single input report, report ID `reportID`,
    // `byteCount` unsigned bytes, usage page 0xFF00. Used for ns2Passthrough mode.
    static func ns2VendorDescriptor(reportID: UInt8, byteCount: Int) -> Data {
        Data([
            0x06, 0x00, 0xFF,        // Usage Page (Vendor 0xFF00)
            0x09, 0x01,              // Usage (Vendor 0x01)
            0xA1, 0x01,              // Collection (Application)
            0x85, reportID,          //   Report ID
            0x09, 0x01,              //   Usage (Vendor)
            0x15, 0x00,              //   Logical Minimum (0)
            0x26, 0xFF, 0x00,        //   Logical Maximum (255)
            0x75, 0x08,              //   Report Size (8)
            0x95, UInt8(byteCount),  //   Report Count
            0x81, 0x02,              //   Input (Data, Var, Abs)
            0xC0,                    // End Collection
        ])
    }

}

extension VirtualHIDDevice {
    // gamecontrollerd persists its per-device record keyed on the HID serial
    // number ALONE — the entries in com.apple.GameController.plist are
    // identified as `LOGICAL_DEVICE(<serial>)`, with no VID/PID component.
    // Handing every output mode the same controller serial therefore collides
    // all of WaveBird's presentations onto one record: publish the Switch Pro
    // VHID after the DualSense one and the cached record still reads
    // PRODUCT_CATEGORY_DUALSENSE, so a Nintendo 0x057E/0x2009 device is
    // classified and drawn as a PlayStation pad. Scoping the serial by output
    // mode gives each presentation its own record.
    //
    // Observed on macOS 27.0 (26A5421a) 2026-08-30: one live "Pro Controller"
    // VHID, no DualSense HID device on the system, and a plist entry
    // `LOGICAL_DEVICE(HEW80007222278)` / name "Pro Controller" /
    // PRODUCT_CATEGORY_DUALSENSE left over from the DualSense mode.
    //
    // Nothing reads this value back — it is only ever handed to CoreHID. The
    // Switch-protocol serial the Pro presentation serves from emulated SPI
    // flash is a separate value and is not affected.
    static func hidSerialNumber(deviceSerial: String?, modeID: String) -> String? {
        deviceSerial.map { "\($0)-\(modeID)" }
    }
}
