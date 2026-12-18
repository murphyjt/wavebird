import Foundation

// Pure byte-level framing helpers for NS2 USB transport. Kept free of IOKit
// types so every rule is covered by unit tests in WaveBirdTests.
enum USBReportFraming {
    static let usbOutputReportSize = 64

    // IOHIDDeviceRegisterInputReportCallback hands us the raw HID packet
    // starting with the 1-byte Report ID whenever the descriptor declares
    // Report IDs (true for NS2 controllers: Report 0x05 / 0x09). Strip that
    // leading byte so the 63-byte payload matches NS2Report0x05.decode — the
    // exact same unprefixed slice BLE notifications deliver.
    static func stripReportIDPrefix(_ report: Data, reportID: UInt8) -> Data {
        guard report.first == reportID else { return report }
        return Data(report.dropFirst())
    }

    // Re-frame a profile's BLE-layout rumble packet (byte 0 = 0x00, 42 bytes)
    // as a 64-byte USB HID Output Report carrying the controller's USB rumble
    // Report ID at byte 0 (Pro = 0x02, GameCube = 0x03, Joy-Con = 0x01).
    // Source: SDL_hidapi_switch2.c::UpdateRumble (libsdl-org/SDL, zlib).
    static func encodeUSBRumbleReport(
        blePayload: Data,
        reportID: UInt8,
        reportLength: Int = usbOutputReportSize
    ) -> Data {
        var packet = Data(count: reportLength)
        packet[0] = reportID
        if blePayload.count > 1 {
            let copyCount = min(blePayload.count - 1, reportLength - 1)
            let srcStart = blePayload.index(after: blePayload.startIndex)
            let srcEnd = blePayload.index(srcStart, offsetBy: copyCount)
            packet.replaceSubrange(1..<(1 + copyCount), with: blePayload[srcStart..<srcEnd])
        }
        return packet
    }

    // USB bulk command responses echo cmdID (byte 0) and subcmdID (byte 3),
    // identical to BLE (byte 1 is 0x01 or 0x04; byte 5 is 0xF8 on USB).
    static func responseMatches(request: Data, response: Data) -> Bool {
        guard request.count >= 4, response.count >= 4 else { return false }
        let r = request.startIndex
        let s = response.startIndex
        return request[r] == response[s] && request[r + 3] == response[s + 3]
    }

    // Expected bulk IN read length for a USB command. Flash reads (cmd 0x02)
    // return 0x50 bytes (16-byte header + 0x40-byte flash block, split across
    // two 64-byte FS bulk packets); all other commands fit in a single 64-byte
    // packet. Source: SDL_hidapi_switch2.c::ReadFlashBlock.
    static func expectedResponseLength(for request: Data) -> Int {
        request.first == 0x02 ? 0x50 : 64
    }

    // Deterministic UUID keyed by USB (vendorID, productID, locationID) so a
    // controller reconnecting on the same port keeps a stable DeviceID while
    // two identical controllers on different ports remain distinct.
    static func deviceUUID(vendorID: UInt16, productID: UInt16, locationID: UInt32) -> UUID {
        // ASCII "WBUSB" prefix + VID (BE) + PID (BE) + locationID (BE) + padding.
        let bytes: uuid_t = (
            0x57, 0x42, 0x55, 0x53, // "WBUS"
            0x42, 0x01,             // "B", version 1
            0x40,                   // RFC 4122 version 4 nibble
            UInt8((vendorID >> 8) & 0xFF),
            0x80 | UInt8(vendorID & 0x3F), // RFC 4122 variant bits
            UInt8(vendorID & 0xFF),
            UInt8((productID >> 8) & 0xFF),
            UInt8(productID & 0xFF),
            UInt8((locationID >> 24) & 0xFF),
            UInt8((locationID >> 16) & 0xFF),
            UInt8((locationID >> 8) & 0xFF),
            UInt8(locationID & 0xFF)
        )
        return UUID(uuid: bytes)
    }
}
