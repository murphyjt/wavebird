import Foundation
import Testing
@testable import WaveBird

struct USBTransportTests {

    // Real 64-byte Report 0x05 frame captured over USB from a Switch 2 Pro
    // Controller (057E:2069, fw 1.1.5) resting flat on a desk, 2026-12-18.
    private static let capturedProUSBReport05 = Data([
        0x05, 0x5A, 0xCD, 0x09, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0xE5, 0x17, 0x8B, 0x99, 0xA8,
        0x84, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x5B, 0x0D, 0x34, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x01, 0x69, 0x64, 0xB9, 0x01, 0xDF,
        0xFF, 0x4F, 0x00, 0xD5, 0xFB, 0x98, 0x0F, 0x02,
        0x00, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00,
    ])

    @Test func stripReportIDPrefixRemovesLeadingID() {
        let stripped = USBReportFraming.stripReportIDPrefix(Self.capturedProUSBReport05, reportID: 0x05)
        #expect(stripped.count == 63)
        #expect(stripped.first == 0x5A)
    }

    @Test func stripReportIDPrefixLeavesUnprefixedDataAlone() {
        let raw = Data([0x5A, 0xCD, 0x09])
        #expect(USBReportFraming.stripReportIDPrefix(raw, reportID: 0x05) == raw)
        #expect(USBReportFraming.stripReportIDPrefix(Data(), reportID: 0x05).isEmpty)
    }

    @Test func capturedUSBReport05DecodesSticksAndIMU() {
        let payload = USBReportFraming.stripReportIDPrefix(Self.capturedProUSBReport05, reportID: 0x05)
        let cal = ControllerCalibration(
            left: StickCalibration(neutralX: 2004, neutralY: 2159, maxX: 1611, maxY: 1565, minX: 1618, minY: 1551),
            right: StickCalibration(neutralX: 2144, neutralY: 2110, maxX: 1537, maxY: 1562, minX: 1573, minY: 1669)
        )
        let state = ProControllerProfile().parseUSBReport(payload, reportID: 0x05, calibration: cal)
        #expect(state != nil)
        guard let state else { return }

        #expect(state.buttons.isEmpty)
        // Resting sticks sit close to neutral (within ~5% of full scale ±2047).
        #expect(abs(Int(state.leftStick.x)) < 100)
        #expect(abs(Int(state.leftStick.y)) < 100)
        #expect(abs(Int(state.rightStick.x)) < 100)
        #expect(abs(Int(state.rightStick.y)) < 100)

        // IMU resting flat: ~1g (~4096 LSB/g) along Z, near-zero gyro.
        #expect(state.imu != nil)
        if let imu = state.imu {
            #expect(imu.accelZ == 3992)
            #expect(abs(Int(imu.gyroX)) < 10)
            #expect(abs(Int(imu.gyroY)) < 10)
            #expect(abs(Int(imu.gyroZ)) < 10)
        }
    }

    @Test func parseUSBReportRejectsNon05ReportID() {
        let payload = USBReportFraming.stripReportIDPrefix(Self.capturedProUSBReport05, reportID: 0x05)
        let state = ProControllerProfile().parseUSBReport(payload, reportID: 0x09, calibration: ControllerCalibration())
        #expect(state == nil)
    }

    @Test func encodeUSBRumbleReportReplacesReportIDAndPadsTo64Bytes() {
        let settings = RumbleSettings(serial: "usb-test", productID: 0x2069)
        let cmd = RumbleCommand(leftAmp: 0x8000, rightAmp: 0x4000)
        let ble = ProControllerProfile().encodeRumble(cmd, sequence: 7, settings: settings.snapshot())
        #expect(ble != nil)
        guard let ble else { return }
        #expect(ble[0] == 0x00)

        let usb = USBReportFraming.encodeUSBRumbleReport(blePayload: ble, reportID: 0x02)
        #expect(usb.count == 64)
        #expect(usb[0] == 0x02)
        #expect(usb[1..<42] == ble[1..<42])
        #expect(usb[42..<64].allSatisfy { $0 == 0 })
    }

    @Test func usbCommandFlashReadAndFirmwareResponsesParseThroughStandardParsers() {
        #expect(NS2Responses.flashReadAddress(of: NS2USBCommands.factoryDataRead) == 0x13000)
        #expect(NS2Responses.flashReadAddress(of: NS2USBCommands.leftStickCalibrationRead) == 0x13080)
        #expect(NS2Responses.flashReadAddress(of: NS2USBCommands.rightStickCalibrationRead) == 0x130C0)

        // Real firmware response captured over USB (fw 1.1.5, Pro = 0x02, BT 12.0.0).
        let fwResp = Data([
            0x10, 0x01, 0x00, 0x01, 0x00, 0xF8, 0x00, 0x00,
            0x01, 0x01, 0x05, 0x02, 0x0C, 0x00, 0x00, 0x00,
            0xFF, 0xFF, 0xFF, 0xFF,
        ])
        let meta = NS2Responses.parseStandard(request: NS2USBCommands.firmwareInfo, response: fwResp)
        #expect(meta?.firmware != nil)
        if let fw = meta?.firmware {
            #expect(fw.controllerVersion == (1, 1, 5))
            #expect(fw.controllerType == 0x02)
            #expect(fw.bluetoothPatch == (12, 0, 0))
        }
    }

    @Test func responseMatchingCoversStandardAnd04USBReplies() {
        let enableRumbleAck = Data([0x01, 0x04, 0x00, 0x01, 0x00, 0xF8, 0x00, 0x00])
        let startOutAck = Data([0x03, 0x01, 0x00, 0x0D, 0x00, 0xF8, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00])
        #expect(USBReportFraming.responseMatches(request: NS2USBCommands.enableRumble, response: enableRumbleAck))
        #expect(USBReportFraming.responseMatches(request: NS2USBCommands.startOutput, response: startOutAck))
        #expect(!USBReportFraming.responseMatches(request: NS2USBCommands.startOutput, response: enableRumbleAck))
    }

    @Test func expectedResponseLengthMatchesFlashVsShortCommands() {
        #expect(USBReportFraming.expectedResponseLength(for: NS2USBCommands.factoryDataRead) == 0x50)
        #expect(USBReportFraming.expectedResponseLength(for: NS2USBCommands.handshake) == 64)
        #expect(USBReportFraming.expectedResponseLength(for: NS2USBCommands.startOutput) == 64)
    }

    @Test func deviceUUIDIsDeterministicPerPortAndDistinctAcrossPorts() {
        let a1 = USBReportFraming.deviceUUID(vendorID: 0x057E, productID: 0x2069, locationID: 0x0014_0000)
        let a2 = USBReportFraming.deviceUUID(vendorID: 0x057E, productID: 0x2069, locationID: 0x0014_0000)
        let b  = USBReportFraming.deviceUUID(vendorID: 0x057E, productID: 0x2069, locationID: 0x0024_0000)
        #expect(a1 == a2)
        #expect(a1 != b)
    }
}
