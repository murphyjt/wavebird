import Foundation
import IOKit
import IOKit.usb
import IOKit.usb.IOUSBLib

enum USBBulkError: Error, CustomStringConvertible {
    case interfaceNotFound
    case pluginCreationFailed(kern_return_t)
    case queryInterfaceFailed(HRESULT)
    case openFailed(kern_return_t)
    case endpointsNotFound
    case writeFailed(kern_return_t)
    case readFailed(kern_return_t)

    var description: String {
        switch self {
        case .interfaceNotFound: "USB bulk interface not found"
        case .pluginCreationFailed(let kr): String(format: "IOCreatePlugInInterfaceForService failed (0x%08X)", kr)
        case .queryInterfaceFailed(let hr): String(format: "QueryInterface(IOUSBInterfaceInterface300) failed (0x%08X)", UInt32(bitPattern: hr))
        case .openFailed(let kr): String(format: "USBInterfaceOpen failed (0x%08X)", kr)
        case .endpointsNotFound: "USB bulk OUT/IN endpoints not found on command interface"
        case .writeFailed(let kr): String(format: "USB bulk write failed (0x%08X)", kr)
        case .readFailed(let kr): String(format: "USB bulk read failed (0x%08X)", kr)
        }
    }
}

// Synchronous IOUSBLib wrapper around an NS2 controller's vendor bulk command
// interface (Interface 1, bulk OUT 0x02 / bulk IN 0x82).
//
// Why IOUSBLib instead of IOUSBHost.framework:
// Verified on macOS 26.6.2 (2026-12-18) that IOUSBHostInterface fails inside
// App Sandbox with IOUSBHostErrorDomain -536870199 even when
// com.apple.security.device.usb is present, whereas IOUSBLib
// (IOUSBInterfaceInterface300) succeeds inside the exact same sandbox with no
// extra entitlements.
final class USBBulkInterface: @unchecked Sendable {
    private var interfacePtr: UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface300>?>?
    private let outPipeRef: UInt8
    private let inPipeRef: UInt8
    private let lock = NSLock()
    private var isClosed = false

    // Standard Apple IOKit COM UUIDs from <IOKit/usb/IOUSBLib.h> and <IOKit/IOCFPlugIn.h>.
    // Computed properties (not stored statics) so Swift 6 strict concurrency doesn't
    // flag non-Sendable CFUUID singletons; CFUUIDGetConstantUUIDWithBytes returns a
    // constant process-wide instance.
    private static var usbInterfaceUserClientTypeID: CFUUID {
        CFUUIDGetConstantUUIDWithBytes(
            nil,
            0x2D, 0x97, 0x86, 0xC6, 0x9E, 0xF3, 0x11, 0xD4,
            0xAD, 0x51, 0x00, 0x0A, 0x27, 0x05, 0x28, 0x61
        )
    }
    private static var cfPlugInInterfaceID: CFUUID {
        CFUUIDGetConstantUUIDWithBytes(
            nil,
            0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4,
            0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F
        )
    }
    private static var usbInterfaceInterfaceID300: CFUUID {
        CFUUIDGetConstantUUIDWithBytes(
            nil,
            0xBC, 0xEA, 0xAD, 0xDC, 0x88, 0x4D, 0x4F, 0x27,
            0x83, 0x40, 0x36, 0xD6, 0x9F, 0xAB, 0x90, 0xF6
        )
    }

    init(vendorID: UInt16, productID: UInt16, interfaceNumber: UInt8, locationID: UInt32) throws {
        guard let service = Self.findService(
            vendorID: vendorID,
            productID: productID,
            interfaceNumber: interfaceNumber,
            locationID: locationID
        ) else {
            throw USBBulkError.interfaceNotFound
        }
        defer { IOObjectRelease(service) }

        var plugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let plugKR = IOCreatePlugInInterfaceForService(
            service,
            Self.usbInterfaceUserClientTypeID,
            Self.cfPlugInInterfaceID,
            &plugIn,
            &score
        )
        guard plugKR == KERN_SUCCESS, let plugIn, let plugVTable = plugIn.pointee?.pointee else {
            throw USBBulkError.pluginCreationFailed(plugKR)
        }

        var rawInterface: UnsafeMutableRawPointer?
        let hr = plugVTable.QueryInterface(
            plugIn,
            CFUUIDGetUUIDBytes(Self.usbInterfaceInterfaceID300),
            &rawInterface
        )
        _ = plugVTable.Release(plugIn)
        guard hr == 0, let rawInterface else {
            throw USBBulkError.queryInterfaceFailed(hr)
        }

        let usbIf = rawInterface.assumingMemoryBound(
            to: UnsafeMutablePointer<IOUSBInterfaceInterface300>?.self
        )
        guard let vtable = usbIf.pointee?.pointee else {
            throw USBBulkError.queryInterfaceFailed(-1)
        }

        let openKR = vtable.USBInterfaceOpen(usbIf)
        guard openKR == KERN_SUCCESS else {
            _ = vtable.Release(usbIf)
            throw USBBulkError.openFailed(openKR)
        }

        var numEndpoints: UInt8 = 0
        _ = vtable.GetNumEndpoints(usbIf, &numEndpoints)
        var foundOut: UInt8?
        var foundIn: UInt8?
        if numEndpoints > 0 {
            for pipeRef in UInt8(1)...numEndpoints {
                var direction: UInt8 = 0
                var number: UInt8 = 0
                var transferType: UInt8 = 0
                var maxPacketSize: UInt16 = 0
                var interval: UInt8 = 0
                let propKR = vtable.GetPipeProperties(
                    usbIf, pipeRef, &direction, &number, &transferType, &maxPacketSize, &interval
                )
                guard propKR == KERN_SUCCESS, transferType == UInt8(kUSBBulk) else { continue }
                if direction == UInt8(kUSBOut) { foundOut = pipeRef }
                if direction == UInt8(kUSBIn) { foundIn = pipeRef }
            }
        }

        guard let outPipe = foundOut, let inPipe = foundIn else {
            _ = vtable.USBInterfaceClose(usbIf)
            _ = vtable.Release(usbIf)
            throw USBBulkError.endpointsNotFound
        }

        self.interfacePtr = usbIf
        self.outPipeRef = outPipe
        self.inPipeRef = inPipe
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, let usbIf = interfacePtr else { return }
        isClosed = true
        interfacePtr = nil
        if let vtable = usbIf.pointee?.pointee {
            _ = vtable.USBInterfaceClose(usbIf)
            _ = vtable.Release(usbIf)
        }
    }

    func send(_ payload: Data, timeoutMs: UInt32 = 1000) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, let usbIf = interfacePtr, let vtable = usbIf.pointee?.pointee else {
            throw USBBulkError.interfaceNotFound
        }
        var copy = Array(payload)
        let kr = copy.withUnsafeMutableBytes { buf in
            vtable.WritePipeTO(usbIf, outPipeRef, buf.baseAddress, UInt32(buf.count), timeoutMs, timeoutMs)
        }
        guard kr == KERN_SUCCESS else { throw USBBulkError.writeFailed(kr) }
    }

    // Write a command and read its bulk reply (looping in 64-byte full-speed
    // chunks until expectedRead bytes arrive or a short packet ends the transfer,
    // matching SDL_hidapi_switch2.c::RecvBulkData).
    func sendAndReceive(
        _ payload: Data,
        expectedRead: Int,
        writeTimeoutMs: UInt32 = 1000,
        readTimeoutMs: UInt32 = 500
    ) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, let usbIf = interfacePtr, let vtable = usbIf.pointee?.pointee else {
            throw USBBulkError.interfaceNotFound
        }

        var outBytes = Array(payload)
        let wkr = outBytes.withUnsafeMutableBytes { buf in
            vtable.WritePipeTO(usbIf, outPipeRef, buf.baseAddress, UInt32(buf.count), writeTimeoutMs, writeTimeoutMs)
        }
        guard wkr == KERN_SUCCESS else { throw USBBulkError.writeFailed(wkr) }

        var result = Data()
        var remaining = expectedRead
        var chunk = [UInt8](repeating: 0, count: 64)
        while remaining > 0 {
            let want = min(remaining, chunk.count)
            var got = UInt32(want)
            let rkr = chunk.withUnsafeMutableBytes { buf in
                vtable.ReadPipeTO(usbIf, inPipeRef, buf.baseAddress, &got, readTimeoutMs, readTimeoutMs)
            }
            if rkr != KERN_SUCCESS {
                if !result.isEmpty { break }
                return nil
            }
            let n = Int(got)
            if n > 0 {
                result.append(contentsOf: chunk[0..<n])
                remaining -= n
            }
            if n < want { break }
        }
        return result.isEmpty ? nil : result
    }

    private static func findService(
        vendorID: UInt16,
        productID: UInt16,
        interfaceNumber: UInt8,
        locationID: UInt32
    ) -> io_service_t? {
        let matching: [String: Any] = [
            kIOProviderClassKey: "IOUSBHostInterface",
            kIOPropertyMatchKey: [
                "idVendor": Int(vendorID),
                "idProduct": Int(productID),
                "bInterfaceNumber": Int(interfaceNumber),
                "locationID": Int(locationID),
            ],
        ]
        var iter: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching as CFDictionary, &iter)
        guard kr == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        let svc = IOIteratorNext(iter)
        return svc != 0 ? svc : nil
    }
}
