import CoreHID
import Foundation
import Testing
@testable import WaveBird

struct SwitchProUSBTests {
    @Test func descriptorAdvertisesUSBReportSizes() {
        var reportID: UInt8 = 0
        var size = 0
        var count = 0
        var inputs: [UInt8: Int] = [:]
        var outputs: [UInt8: Int] = [:]
        let bytes = Array(SwitchProOutput.descriptorBytes)
        var offset = 0
        while offset < bytes.count {
            let item = bytes[offset]
            let length = item & 3 == 3 ? 4 : Int(item & 3)
            let end = offset + 1 + length
            guard end <= bytes.count else {
                Issue.record("Truncated descriptor item at \(offset)")
                return
            }
            let value = bytes[(offset + 1)..<end].enumerated().reduce(0) {
                $0 | (Int($1.element) << ($1.offset * 8))
            }
            switch item & 0xFC {
            case 0x74: size = value
            case 0x84: reportID = UInt8(truncatingIfNeeded: value)
            case 0x94: count = value
            case 0x80: inputs[reportID, default: 0] += size * count
            case 0x90: outputs[reportID, default: 0] += size * count
            default: break
            }
            offset = end
        }
        for id: UInt8 in [0x21, 0x30, 0x81] { #expect(inputs[id] == 63 * 8) }
        for id: UInt8 in [0x01, 0x10, 0x80] { #expect(outputs[id] == 63 * 8) }
        #expect(inputs[0x3F] == 11 * 8)
    }

    @Test func usbInitializationAndLiveInput() async throws {
        let serial = "paired-controller"
        let session = SwitchProSession(deviceSerial: serial)
        let simple = await session.buildReport(.zero)
        #expect(simple.first == 0x3F)
        #expect(simple.count == 12)

        func send(_ bytes: [UInt8]) async throws -> Data {
            let frame = Data(bytes + [UInt8](repeating: 0, count: 64 - bytes.count))
            return try #require(await session.reply(to: .output, id: HIDReportID(rawValue: bytes[0]), data: frame))
        }

        for command: UInt8 in [0x01, 0x02, 0x03, 0x02, 0x04] {
            let reply = try await send([0x80, command])
            #expect(reply.count == 64)
            #expect(Array(reply.prefix(2)) == [0x81, command])
            if command == 0x01 {
                #expect(reply[3] == 0x03)
                #expect(Array(reply[4..<10]) == SwitchProSession.syntheticBluetoothAddress(deviceSerial: serial).reversed())
            }
        }

        let header: [UInt8] = [0x01, 0, 0, 1, 0x40, 0x40, 0, 1, 0x40, 0x40]
        for command: UInt8 in [0x33, 0x30, 0x40, 0x41, 0x48] {
            let reply = try await send(header + [command])
            #expect(reply.count == 64)
            #expect(reply[0] == 0x21)
            #expect(reply[14] == command)
        }
        for (address, length): (UInt8, UInt8) in [(0x20, 24), (0x80, 6), (0x3D, 18), (0x86, 18)] {
            let args: [UInt8] = [address, 0x60, 0, 0, length]
            let reply = try await send(header + [0x10] + args)
            #expect(Array(reply[13..<20]) == [0x90, 0x10] + args)
            #expect(Data(reply[20..<(20 + Int(length))]) == SwitchProSession.spiFlash(address: 0x6000 + UInt32(address), length: Int(length)))
        }
        let mode = try await send(header + [0x03, 0x30])
        #expect(Array(mode[13..<15]) == [0x80, 0x03])
        var state = ControllerState.zero
        state.buttons = [.a, .dpadUp]
        let full = await session.buildReport(state)
        #expect(full.count == 64)
        #expect(full[0] == 0x30)
        #expect(full[3] & 0x08 != 0)
        #expect(full[5] & 0x02 != 0)
    }

    @Test func dualSenseCalibrationFitsHostBuffer() throws {
        let session = DualSenseOutput()
        let id = HIDReportID(rawValue: 0x05)
        let full = try #require(session.handleGetReport(type: .feature, id: id, maxSize: 64))
        #expect(full.count == 41)
        #expect(full.first == 0x05)
        #expect(session.handleGetReport(type: .feature, id: id, maxSize: 8) == Data(full.prefix(8)))
        #expect(session.handleGetReport(type: .input, id: id, maxSize: 64) == nil)
    }
}