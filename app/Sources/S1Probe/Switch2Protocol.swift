// SPDX-License-Identifier: GPL-3.0-or-later
//
// Nintendo Switch 2 (Joy-Con 2 L/R and Pro Controller 2) BLE GATT protocol,
// SPI flash calibration, IMU bias & axis mapping, battery estimation, and HD rumble encoding.

import Foundation
import HostIOKit

enum Switch2ProductID: UInt16, CaseIterable, Sendable {
    case joyConRight = 0x2066
    case joyConLeft = 0x2067
    case proController2 = 0x2069

    var displayName: String {
        switch self {
        case .joyConLeft: "Joy-Con 2 (L)"
        case .joyConRight: "Joy-Con 2 (R)"
        case .proController2: "Pro Controller 2"
        }
    }

    var isJoyCon: Bool {
        self == .joyConLeft || self == .joyConRight
    }
}

enum Switch2UUID {
    static let inputNotify = "AB7DE9BE-89FE-49AD-828F-118F09DF7FD2"
    static let commandWrite = "649D4AC9-8EB7-4E6C-AF44-1EA54FE5F005"
    static let commandResponse = "C765A961-D9D8-4D36-A20A-5315B111836A"

    static let vibrationRight = "FA19B0FB-CD1F-46A7-84A1-BBB09E00C149"
    static let vibrationLeft = "289326CB-A471-485D-A8F4-240C14F18241"
    static let vibrationPro = "CC483F51-9258-427D-A939-630C31F72B05"

    static let vcRight = "65A724B3-F1E7-4A61-8078-A342376B27FF"
    static let vcLeft = "CE49A830-DCED-48AE-931E-C8CF88AADBEA"
    static let sideRight = "D5A9E01E-2FFC-4CCA-B20C-8B67142BF442"
    static let sideLeft = "CC1BBBB5-7354-4D32-A716-A81CB241A32A"

    static let allVibrationUUIDs: Set<String> = [vibrationRight, vibrationLeft, vibrationPro]
    static let allVCUUIDs: Set<String> = [vcRight, vcLeft]
    static let allSideUUIDs: Set<String> = [sideRight, sideLeft]
}

enum Switch2CommandID {
    static let memoryRead: UInt8 = 0x02
    static let subMemoryRead: UInt8 = 0x04

    static let playerLEDs: UInt8 = 0x09
    static let subLEDsSet: UInt8 = 0x07

    static let feature: UInt8 = 0x0C
    static let subFeatureSet: UInt8 = 0x02
    static let subFeatureEnable: UInt8 = 0x04

    // Console default feature mask (buttons, sticks, IMU, battery current, magnetometer).
    static let defaultFeaturesMask: UInt8 = 0xA7
}

enum Switch2SPIAddress {
    static let deviceInfo: UInt32 = 0x00013000
    static let gyroCalibration: UInt32 = 0x00013040
    static let stick1Factory: UInt32 = 0x00013080
    static let stick2Factory: UInt32 = 0x000130C0
    static let stick1User: UInt32 = 0x001FC042
    static let stick2User: UInt32 = 0x001FC062
    static let stickParamsLength: Int = 0x28
    static let stickBlockLength: Int = 0x28 + 9
}

struct Switch2RawButton: OptionSet, Sendable {
    let rawValue: UInt32

    static let y = Switch2RawButton(rawValue: 0x0000_0001)
    static let x = Switch2RawButton(rawValue: 0x0000_0002)
    static let b = Switch2RawButton(rawValue: 0x0000_0004)
    static let a = Switch2RawButton(rawValue: 0x0000_0008)
    static let srRight = Switch2RawButton(rawValue: 0x0000_0010)
    static let slRight = Switch2RawButton(rawValue: 0x0000_0020)
    static let r = Switch2RawButton(rawValue: 0x0000_0040)
    static let zr = Switch2RawButton(rawValue: 0x0000_0080)
    static let minus = Switch2RawButton(rawValue: 0x0000_0100)
    static let plus = Switch2RawButton(rawValue: 0x0000_0200)
    static let rStick = Switch2RawButton(rawValue: 0x0000_0400)
    static let lStick = Switch2RawButton(rawValue: 0x0000_0800)
    static let home = Switch2RawButton(rawValue: 0x0000_1000)
    static let capture = Switch2RawButton(rawValue: 0x0000_2000)
    static let cButton = Switch2RawButton(rawValue: 0x0000_4000)

    static let dpadDown = Switch2RawButton(rawValue: 0x0001_0000)
    static let dpadUp = Switch2RawButton(rawValue: 0x0002_0000)
    static let dpadRight = Switch2RawButton(rawValue: 0x0004_0000)
    static let dpadLeft = Switch2RawButton(rawValue: 0x0008_0000)
    static let srLeft = Switch2RawButton(rawValue: 0x0010_0000)
    static let slLeft = Switch2RawButton(rawValue: 0x0020_0000)
    static let l = Switch2RawButton(rawValue: 0x0040_0000)
    static let zl = Switch2RawButton(rawValue: 0x0080_0000)

    static let gr = Switch2RawButton(rawValue: 0x0100_0000)
    static let gl = Switch2RawButton(rawValue: 0x0200_0000)

    static let leftHalfMask: UInt32 =
        minus.rawValue | lStick.rawValue | capture.rawValue |
        dpadDown.rawValue | dpadUp.rawValue | dpadRight.rawValue | dpadLeft.rawValue |
        srLeft.rawValue | slLeft.rawValue | l.rawValue | zl.rawValue

    static let rightHalfMask: UInt32 =
        y.rawValue | x.rawValue | b.rawValue | a.rawValue |
        srRight.rawValue | slRight.rawValue | r.rawValue | zr.rawValue |
        plus.rawValue | rStick.rawValue | home.rawValue | cButton.rawValue
}

struct Switch2Advertisement: Sendable {
    let productID: Switch2ProductID
    let isPairing: Bool
    let targetHost: Data

    static let nintendoCompanyID: UInt16 = 0x0553
    static let nintendoVendorID: UInt16 = 0x057E

    static func parse(manufacturerData: Data) -> Switch2Advertisement? {
        guard manufacturerData.count >= 18 else { return nil }
        let companyID = UInt16(manufacturerData[0]) | (UInt16(manufacturerData[1]) << 8)
        guard companyID == nintendoCompanyID else { return nil }

        let base = 2
        let vendorID = UInt16(manufacturerData[base + 3]) | (UInt16(manufacturerData[base + 4]) << 8)
        guard vendorID == nintendoVendorID else { return nil }

        let pidRaw = UInt16(manufacturerData[base + 5]) | (UInt16(manufacturerData[base + 6]) << 8)
        guard let pid = Switch2ProductID(rawValue: pidRaw) else { return nil }

        let hostData = manufacturerData.subdata(in: (base + 10)..<(base + 16))
        return Switch2Advertisement(productID: pid, isPairing: hostData.allSatisfy { $0 == 0 }, targetHost: hostData)
    }
}

struct Switch2InputReport: Sendable {
    let clockMs: UInt32
    let buttonsRaw: UInt32
    let leftStickRawX: UInt16
    let leftStickRawY: UInt16
    let rightStickRawX: UInt16
    let rightStickRawY: UInt16
    let batteryMillivolts: UInt16
    let accelRaw: (Int16, Int16, Int16)
    let gyroRaw: (Int16, Int16, Int16)

    static func parseCommon(_ data: Data) -> Switch2InputReport? {
        guard data.count >= 0x3C && data.count <= 0x50 else { return nil }
        let clockMs = readUInt32LE(data, 0)
        let buttons = readUInt32LE(data, 4)

        let packedL = UInt32(data[10]) | (UInt32(data[11]) << 8) | (UInt32(data[12]) << 16)
        let packedR = UInt32(data[13]) | (UInt32(data[14]) << 8) | (UInt32(data[15]) << 16)

        return Switch2InputReport(
            clockMs: clockMs,
            buttonsRaw: buttons,
            leftStickRawX: UInt16(packedL & 0x0FFF),
            leftStickRawY: UInt16((packedL >> 12) & 0x0FFF),
            rightStickRawX: UInt16(packedR & 0x0FFF),
            rightStickRawY: UInt16((packedR >> 12) & 0x0FFF),
            batteryMillivolts: readUInt16LE(data, 0x1F),
            accelRaw: (readInt16LE(data, 0x30), readInt16LE(data, 0x32), readInt16LE(data, 0x34)),
            gyroRaw: (readInt16LE(data, 0x36), readInt16LE(data, 0x38), readInt16LE(data, 0x3A))
        )
    }

    static func parseSideReport(
        _ data: Data,
        isRight: Bool,
        clockMs: UInt32,
        gyroRadPerCount: Double,
        motionState: inout Switch2SideMotionState
    ) -> Switch2InputReport? {
        guard data.count >= 8 else { return nil }

        var btn: UInt32 = 0xE000_0000
        let r2: [UInt32] = [
            Switch2RawButton.b.rawValue, Switch2RawButton.a.rawValue,
            Switch2RawButton.y.rawValue, Switch2RawButton.x.rawValue,
            Switch2RawButton.r.rawValue, Switch2RawButton.zr.rawValue,
            Switch2RawButton.plus.rawValue, Switch2RawButton.rStick.rawValue
        ]
        let r3: [UInt32] = [
            Switch2RawButton.home.rawValue, 0,
            Switch2RawButton.gr.rawValue, 0,
            Switch2RawButton.cButton.rawValue, 0,
            Switch2RawButton.srRight.rawValue, Switch2RawButton.slRight.rawValue
        ]
        let l2: [UInt32] = [
            Switch2RawButton.dpadDown.rawValue, Switch2RawButton.dpadRight.rawValue,
            Switch2RawButton.dpadLeft.rawValue, Switch2RawButton.dpadUp.rawValue,
            Switch2RawButton.l.rawValue, Switch2RawButton.zl.rawValue,
            Switch2RawButton.minus.rawValue, Switch2RawButton.lStick.rawValue
        ]
        let l3: [UInt32] = [
            Switch2RawButton.capture.rawValue, 0,
            Switch2RawButton.gl.rawValue, 0,
            0, 0,
            Switch2RawButton.srLeft.rawValue, Switch2RawButton.slLeft.rawValue
        ]

        let d2 = data[2]
        let d3 = data[3]
        for i in 0..<8 {
            if (d2 >> i) & 1 != 0 { btn |= isRight ? r2[i] : l2[i] }
            if (d3 >> i) & 1 != 0 { btn |= isRight ? r3[i] : l3[i] }
        }

        let packedStick = UInt32(data[5]) | (UInt32(data[6]) << 8) | (UInt32(data[7]) << 16)
        let sx = UInt16(packedStick & 0x0FFF)
        let sy = UInt16((packedStick >> 12) & 0x0FFF)

        var ax: Int16 = 0
        var ay: Int16 = 0
        var az: Int16 = 0
        var gx: Int16 = 0
        var gy: Int16 = 0
        var gz: Int16 = 0

        let lengthOffset = isRight ? 0x0F : 0x0E
        if data.count > lengthOffset {
            let motionLen = Int(data[lengthOffset])
            if motionLen == 30 && data.count >= lengthOffset + 1 + motionLen {
                let m = data.subdata(in: (lengthOffset + 1)..<(lengthOffset + 1 + 30))
                let st = Int(readBitfield(m, start: 0, count: 12))
                ax = Int16(bitPattern: UInt16(truncatingIfNeeded: readBitfield(m, start: 144, count: 16)))
                ay = Int16(bitPattern: UInt16(truncatingIfNeeded: readBitfield(m, start: 176, count: 16)))
                az = Int16(bitPattern: UInt16(truncatingIfNeeded: readBitfield(m, start: 208, count: 16)))

                var q = decodeSideQuat(m)
                if motionState.hasPrevious {
                    let dt = Double((st &- motionState.lastSampleTick) & 0x0FFF) * 0.00125
                    let a = motionState.lastQuat
                    if a.0 * q.0 + a.1 * q.1 + a.2 * q.2 + a.3 * q.3 < 0 {
                        q = (-q.0, -q.1, -q.2, -q.3)
                    }
                    if dt > 0 && dt < 0.25 && gyroRadPerCount > 0 {
                        let rx = a.0 * q.1 - a.1 * q.0 - a.2 * q.3 + a.3 * q.2
                        let ry = a.0 * q.2 + a.1 * q.3 - a.2 * q.0 - a.3 * q.1
                        let rz = a.0 * q.3 - a.1 * q.2 + a.2 * q.1 - a.3 * q.0
                        let k = 2.0 / dt / gyroRadPerCount
                        gx = clampInt16(k * rx)
                        gy = clampInt16(k * ry)
                        gz = clampInt16(k * rz)
                    }
                }
                motionState.lastQuat = q
                motionState.lastSampleTick = st
                motionState.hasPrevious = true
            }
        }

        return Switch2InputReport(
            clockMs: clockMs,
            buttonsRaw: btn,
            leftStickRawX: isRight ? 2048 : sx,
            leftStickRawY: isRight ? 2048 : sy,
            rightStickRawX: isRight ? sx : 2048,
            rightStickRawY: isRight ? sy : 2048,
            batteryMillivolts: 0,
            accelRaw: (ax, ay, az),
            gyroRaw: (gx, gy, gz)
        )
    }

    private static func decodeSideQuat(_ m: Data) -> (Double, Double, Double, Double) {
        let offsets = [41, 72, 103]
        let order = [[0, 1, 2, 3], [1, 2, 3, 0], [2, 3, 0, 1], [3, 0, 1, 2]]
        let sel = Int(readBitfield(m, start: 32, count: 2)) & 3
        let maxRaw = Double((UInt64(1) << 25) - 1)
        let invSqrt2 = 1.0 / sqrt(2.0)

        var c = [0.0, 0.0, 0.0]
        for i in 0..<3 {
            let v = Double(readBitfield(m, start: offsets[i], count: 25))
            c[i] = (2.0 * v / maxRaw - 1.0) * invSqrt2
        }
        var k = [0.0, 0.0, 0.0, 0.0]
        for i in 0..<3 {
            k[order[sel][i]] = c[i]
        }
        let sq = max(0.0, 1.0 - c[0] * c[0] - c[1] * c[1] - c[2] * c[2])
        k[order[sel][3]] = sqrt(sq)
        return (k[3], k[0], k[1], k[2])
    }
}

struct Switch2SideMotionState: Sendable {
    var hasPrevious = false
    var lastSampleTick = 0
    var lastQuat: (Double, Double, Double, Double) = (1, 0, 0, 0)
}

enum Switch2CommandBuilder {
    static func frame(command: UInt8, subcommand: UInt8, payload: [UInt8]) -> Data {
        var out = [UInt8]()
        out.reserveCapacity(8 + payload.count)
        out.append(contentsOf: [command, 0x91, 0x01, subcommand, 0x00, UInt8(clamping: payload.count), 0x00, 0x00])
        out.append(contentsOf: payload)
        return Data(out)
    }

    static func frameVC(command: UInt8, subcommand: UInt8, payload: [UInt8]) -> Data {
        var out = [UInt8](repeating: 0, count: 17)
        out.append(contentsOf: frame(command: command, subcommand: subcommand, payload: payload))
        return Data(out)
    }

    static func memoryReadPayload(length: UInt8, address: UInt32) -> [UInt8] {
        [
            length, 0x7E, 0x00, 0x00,
            UInt8(address & 0xFF),
            UInt8((address >> 8) & 0xFF),
            UInt8((address >> 16) & 0xFF),
            UInt8((address >> 24) & 0xFF)
        ]
    }

    static func matchesReply(_ data: Data, expectedCommand: UInt8) -> Bool {
        data.count >= 8 && data[0] == expectedCommand && (data[1] == 1 || data[1] == 2)
    }

    static func extractMemoryData(from reply: Data, expectedLength: Int) -> Data? {
        guard reply.count >= 16 + expectedLength, Int(reply[8]) == expectedLength else { return nil }
        return reply.subdata(in: 16..<(16 + expectedLength))
    }

    static func parseDeviceInfo(_ data: Data) -> (vendorID: UInt16, productID: UInt16, serial: String)? {
        guard data.count >= 0x16 else { return nil }
        let vid = readUInt16LE(data, 18)
        let pid = readUInt16LE(data, 20)
        let chars = data[2..<16].map { b -> Character in
            (b >= 0x20 && b <= 0x7E) ? Character(UnicodeScalar(b)) : "?"
        }
        return (vid, pid, String(chars))
    }

    static func playerLEDs(mask: UInt8) -> [UInt8] { [mask, 0x00, 0x00, 0x00] }
    static let playerLEDPatterns: [UInt8] = [0x01, 0x03, 0x07, 0x0F, 0x09, 0x05, 0x0D, 0x06]
}

struct Switch2StickCalibration: Sendable {
    var centerX: Double = 2048
    var centerY: Double = 2048
    var maxX: Double = 1200
    var maxY: Double = 1200
    var minX: Double = 1200
    var minY: Double = 1200
    var deadCounts: Double = 0
    var isCalibrated = false

    static let fallbackDeadShare: Double = 0.10
    static let minTrustedDeadShare: Double = 0.03
    static let maxTrustedDeadShare: Double = 0.25

    var deadShare: Double {
        let meanTravel = (maxX + minX + maxY + minY) * 0.25
        if meanTravel > 0 {
            let own = deadCounts / meanTravel
            if own >= Self.minTrustedDeadShare && own <= Self.maxTrustedDeadShare {
                return own
            }
        }
        return Self.fallbackDeadShare
    }

    static func parse9ByteCal(_ data: Data) -> Switch2StickCalibration? {
        guard data.count >= 9 else { return nil }
        if data[0] == 0xFF && data[1] == 0xFF && data[2] == 0xFF { return nil }

        let p = UInt32(data[0]) | (UInt32(data[1]) << 8) | (UInt32(data[2]) << 16)
        let q = UInt32(data[3]) | (UInt32(data[4]) << 8) | (UInt32(data[5]) << 16)
        let r = UInt32(data[6]) | (UInt32(data[7]) << 8) | (UInt32(data[8]) << 16)

        var cal = Switch2StickCalibration()
        cal.centerX = Double(p & 0x0FFF)
        cal.centerY = Double(p >> 12)
        cal.maxX = Double(q & 0x0FFF)
        cal.maxY = Double(q >> 12)
        cal.minX = Double(r & 0x0FFF)
        cal.minY = Double(r >> 12)
        cal.isCalibrated = cal.maxX > 100 && cal.maxY > 100 && cal.minX > 100 && cal.minY > 100
        return cal.isCalibrated ? cal : nil
    }

    static func parseParamsDeadCounts(_ block: Data) -> Double {
        guard block.count >= Switch2SPIAddress.stickParamsLength, block[0] != 0xFF else { return 0 }
        let offset = 1 + 3 * 2
        guard block.count >= offset + 3 else { return 0 }
        let p = UInt32(block[offset]) | (UInt32(block[offset + 1]) << 8) | (UInt32(block[offset + 2]) << 16)
        let x = p & 0x0FFF
        let y = p >> 12
        guard x == y, x > 0, x != 0x0FFF else { return 0 }
        return Double(x)
    }

    static func fromFlash(factoryBlock: Data?, userBlock: Data?) -> Switch2StickCalibration {
        var cal = Switch2StickCalibration()
        var dead: Double = 0
        if let factoryBlock {
            dead = parseParamsDeadCounts(factoryBlock)
            if factoryBlock.count >= Switch2SPIAddress.stickBlockLength,
               let parsedFactory = parse9ByteCal(factoryBlock.subdata(in: Switch2SPIAddress.stickParamsLength..<factoryBlock.count)) {
                cal = parsedFactory
            }
        }
        if let userBlock, let parsedUser = parse9ByteCal(userBlock) {
            cal = parsedUser
        }
        cal.deadCounts = dead
        return cal
    }

    mutating func recenter(rawX: UInt16, rawY: UInt16) {
        let fx = Double(rawX)
        let fy = Double(rawY)
        guard fx >= 1200 && fx <= 2900 && fy >= 1200 && fy <= 2900 else { return }
        centerX = fx
        centerY = fy
    }

    func normalized(rawX: UInt16, rawY: UInt16) -> (x: Float, y: Float) {
        let sx = Double(rawX) - centerX
        let sy = Double(rawY) - centerY
        let tx = sx >= 0 ? maxX : minX
        let ty = sy >= 0 ? maxY : minY
        let nx = tx > 0 ? sx / tx : 0
        let ny = ty > 0 ? sy / ty : 0

        let dz = deadShare
        let r = hypot(nx, ny)
        if r <= dz || r == 0 { return (0, 0) }
        if r >= 1.0 { return (Float(max(-1, min(1, nx))), Float(max(-1, min(1, ny)))) }
        let scaled = (r - dz) / ((1.0 - dz) * r)
        return (Float(max(-1.0, min(1.0, nx * scaled))), Float(max(-1.0, min(1.0, ny * scaled))))
    }
}

struct Switch2GyroCalibrator: Sendable {
    static let defaultGyroDPS: Double = 0.0607
    static let factoryCalDPS: Double = 0.070
    static let defaultGyroRad: Double = defaultGyroDPS * .pi / 180.0
    static let accelGPerCount: Double = 1.0 / 4096.0

    private var sampleCount = 0
    private var desiredSamples = 33
    private var gyroSum: (Int64, Int64, Int64) = (0, 0, 0)
    private var gyroMin: (Int16, Int16, Int16) = (0, 0, 0)
    private var gyroMax: (Int16, Int16, Int16) = (0, 0, 0)
    private var accelMin: (Int16, Int16, Int16) = (0, 0, 0)
    private var accelMax: (Int16, Int16, Int16) = (0, 0, 0)

    private(set) var bias: (Double, Double, Double) = (0, 0, 0)
    private(set) var hasBias = false

    mutating func seed(bias: (Double, Double, Double)) {
        self.bias = bias
        self.hasBias = true
    }

    mutating func resetWindow() {
        sampleCount = 0
        gyroSum = (0, 0, 0)
    }

    mutating func setExpectedReportIntervalMs(_ intervalMs: Double) {
        let clamped = max(5.0, min(100.0, intervalMs))
        desiredSamples = max(12, min(120, Int((1000.0 / clamped).rounded())))
    }

    @discardableResult
    mutating func update(accelRaw: (Int16, Int16, Int16), gyroRaw: (Int16, Int16, Int16)) -> Bool {
        if sampleCount == 0 {
            gyroSum = (0, 0, 0)
            gyroMin = gyroRaw
            gyroMax = gyroRaw
            accelMin = accelRaw
            accelMax = accelRaw
        }
        gyroSum.0 += Int64(gyroRaw.0)
        gyroSum.1 += Int64(gyroRaw.1)
        gyroSum.2 += Int64(gyroRaw.2)

        gyroMin = (min(gyroMin.0, gyroRaw.0), min(gyroMin.1, gyroRaw.1), min(gyroMin.2, gyroRaw.2))
        gyroMax = (max(gyroMax.0, gyroRaw.0), max(gyroMax.1, gyroRaw.1), max(gyroMax.2, gyroRaw.2))
        accelMin = (min(accelMin.0, accelRaw.0), min(accelMin.1, accelRaw.1), min(accelMin.2, accelRaw.2))
        accelMax = (max(accelMax.0, accelRaw.0), max(accelMax.1, accelRaw.1), max(accelMax.2, accelRaw.2))

        if Int(gyroMax.0) - Int(gyroMin.0) > 100 ||
            Int(gyroMax.1) - Int(gyroMin.1) > 100 ||
            Int(gyroMax.2) - Int(gyroMin.2) > 100 ||
            Int(accelMax.0) - Int(accelMin.0) > 300 ||
            Int(accelMax.1) - Int(accelMin.1) > 300 ||
            Int(accelMax.2) - Int(accelMin.2) > 300 {
            sampleCount = 0
            return false
        }

        sampleCount += 1
        guard sampleCount >= desiredSamples else { return false }
        sampleCount = 0

        let denom = Double(desiredSamples)
        let m0 = Double(gyroSum.0) / denom
        let m1 = Double(gyroSum.1) / denom
        let m2 = Double(gyroSum.2) / denom
        guard abs(m0) <= 60.0, abs(m1) <= 60.0, abs(m2) <= 60.0 else { return false }

        if hasBias {
            bias = (0.5 * bias.0 + 0.5 * m0, 0.5 * bias.1 + 0.5 * m1, 0.5 * bias.2 + 0.5 * m2)
        } else {
            bias = (m0, m1, m2)
            hasBias = true
        }
        return true
    }

    static func parseFactoryGyroBias(_ data: Data) -> (Double, Double, Double)? {
        guard data.count >= 16 else { return nil }
        var vals = [Float](repeating: 0, count: 4)
        for i in 0..<4 {
            let f = Float(bitPattern: readUInt32LE(data, i * 4))
            guard f.isFinite else { return nil }
            vals[i] = f
        }
        var out = [Double](repeating: 0, count: 3)
        for i in 0..<3 {
            let dps = Double(vals[i + 1]) * (180.0 / .pi)
            guard abs(dps) <= 5.0 else { return nil }
            out[i] = dps / factoryCalDPS
        }
        return (out[0], out[1], out[2])
    }
}

struct Switch2BatteryEstimator: Sendable {
    private static let mvTable: [Double] = [
        2390, 2804, 2997, 3090, 3127, 3135, 3178, 3212,
        3242, 3279, 3345, 3423, 3503, 3592, 3685
    ]
    private static let pctTable: [Double] = [
        0, 1, 3, 5, 8, 12, 20, 30,
        40, 50, 60, 70, 80, 90, 100
    ]

    private var samples = [UInt16]()
    private let maxSamples = 32
    private(set) var percentage: Int?

    mutating func push(millivolts: UInt16) -> Int? {
        guard millivolts >= 2000 && millivolts <= 4500 else { return percentage }
        samples.append(millivolts)
        if samples.count > maxSamples {
            samples.removeFirst(samples.count - maxSamples)
        }
        let sorted = samples.sorted()
        let medianMv = Double(sorted[sorted.count / 2])
        let rounded = max(0, min(100, Int(Self.percentageForMillivolts(medianMv).rounded())))
        percentage = rounded
        return rounded
    }

    static func percentageForMillivolts(_ mv: Double) -> Double {
        if mv <= mvTable[0] { return 0 }
        let last = mvTable.count - 1
        if mv >= mvTable[last] { return 100 }
        for i in 0..<last {
            let v0 = mvTable[i]
            let v1 = mvTable[i + 1]
            if mv <= v1 {
                let t = (mv - v0) / max(1.0, v1 - v0)
                return pctTable[i] + t * (pctTable[i + 1] - pctTable[i])
            }
        }
        return 100
    }
}

struct Switch2MotionSample: Sendable {
    /// Controller-frame rotation rate in rad/s (X right, Y forward, Z up — matches GCMotion).
    let rate: GyroVector
    /// Controller-frame gravity direction in G (face up and still: (0, 0, -1) — matches GCMotion.gravity).
    let gravity: GyroVector

    enum Orientation: Sendable {
        case upright
        case sidewaysLeft
        case sidewaysRight
    }

    static func compute(
        accelRaw: (Int16, Int16, Int16),
        gyroRaw: (Int16, Int16, Int16),
        gyroBias: (Double, Double, Double),
        orientation: Orientation
    ) -> Switch2MotionSample {
        let ax = Double(accelRaw.0)
        let ay = Double(accelRaw.1)
        let az = Double(accelRaw.2)

        let gx = Double(gyroRaw.0) - gyroBias.0
        let gy = Double(gyroRaw.1) - gyroBias.1
        let gz = Double(gyroRaw.2) - gyroBias.2

        let mappedAccel: (Double, Double, Double)
        let mappedGyro: (Double, Double, Double)
        switch orientation {
        case .upright:
            mappedAccel = (-ax, -ay, -az)
            mappedGyro = (gx, gy, gz)
        case .sidewaysRight:
            mappedAccel = (ay, -ax, -az)
            mappedGyro = (-gy, gx, gz)
        case .sidewaysLeft:
            mappedAccel = (-ay, ax, -az)
            mappedGyro = (gy, -gx, gz)
        }

        let gScale = Switch2GyroCalibrator.accelGPerCount
        let rps = Switch2GyroCalibrator.defaultGyroRad
        return Switch2MotionSample(
            rate: GyroVector(x: mappedGyro.0 * rps, y: mappedGyro.1 * rps, z: mappedGyro.2 * rps),
            gravity: GyroVector(x: mappedAccel.0 * gScale, y: mappedAccel.1 * gScale, z: mappedAccel.2 * gScale)
        )
    }
}

struct Switch2RumbleEncoder: Sendable {
    struct HapticSample: Sendable {
        let lowFreqCode: UInt16
        let lowAmp: UInt16
        let highFreqCode: UInt16
        let highAmp: UInt16

        static let zero = HapticSample(lowFreqCode: 0, lowAmp: 0, highFreqCode: 0, highAmp: 0)
    }

    private static let lowDefaultCode: UInt16 = frequencyCode(145.0)
    private static let highDefaultCode: UInt16 = frequencyCode(320.0)

    static func frequencyCode(_ hz: Float) -> UInt16 {
        let clampedHz = max(9.935, min(16034.0, hz))
        var c = Int(96.0 * log2(Double(clampedHz)) - 318.0105285644531)
        if c > 0x3FE { return UInt16(min(0x3FF, c)) }
        if c < 0 { c = 0 }
        let c0 = UInt16(c)
        let c1 = UInt16(c + 1)
        return abs(frequencyHz(c1) - clampedHz) < abs(frequencyHz(c0) - clampedHz) ? c1 : c0
    }

    static func frequencyHz(_ code: UInt16) -> Float {
        Float(110.0 * exp2((Double(code) - 333.0) / 96.0))
    }

    static func amplitudeCode(_ norm: Float) -> UInt16 {
        let clamped = max(0.0, min(1.0, norm))
        if clamped <= 0 { return 0 }
        let c = Int(clamped * 1023.0)
        if c > 0x3FE { return 0x3FF }
        let err0 = abs(Float(c) / 1023.0 - clamped)
        let err1 = abs(Float(c + 1) / 1023.0 - clamped)
        return UInt16(err1 < err0 ? c + 1 : c)
    }

    static func makeSample(low: Float, high: Float, strengthScale: Float) -> HapticSample {
        let scale = max(0.0, min(1.0, strengthScale))
        var lo = max(0.0, min(1.0, low)) * scale
        var hi = max(0.0, min(1.0, high)) * scale
        let sum = lo + hi
        let capFactor: Float = sum > 1.0 ? (0.98 / sum) : 0.98
        lo *= capFactor
        hi *= capFactor
        return HapticSample(
            lowFreqCode: lowDefaultCode,
            lowAmp: amplitudeCode(lo),
            highFreqCode: highDefaultCode,
            highAmp: amplitudeCode(hi)
        )
    }

    static func encodePacket(block0: HapticSample, block1: HapticSample, sequence: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0, count: 33)
        bytes[0] = 0x00
        let header: UInt8 = 0x40 | (3 << 4) | (sequence & 0x0F)
        bytes[1] = header
        bytes[17] = header

        let packed0 = pack5Bytes(block0)
        let packed1 = pack5Bytes(block1)
        for sampleIdx in 0..<3 {
            let o0 = 2 + sampleIdx * 5
            let o1 = 18 + sampleIdx * 5
            for b in 0..<5 {
                bytes[o0 + b] = packed0[b]
                bytes[o1 + b] = packed1[b]
            }
        }
        return Data(bytes)
    }

    private static func pack5Bytes(_ sample: HapticSample) -> [UInt8] {
        let x: UInt64 =
            UInt64(sample.lowFreqCode & 0x3FF) |
            (UInt64(sample.lowAmp & 0x3FF) << 10) |
            (UInt64(sample.highFreqCode & 0x3FF) << 20) |
            (UInt64(sample.highAmp & 0x3FF) << 30)
        return [
            UInt8(x & 0xFF),
            UInt8((x >> 8) & 0xFF),
            UInt8((x >> 16) & 0xFF),
            UInt8((x >> 24) & 0xFF),
            UInt8((x >> 32) & 0xFF)
        ]
    }
}

enum Switch2Mapper {
    static func mapDualOrPro(
        leftRaw: UInt32,
        rightRaw: UInt32,
        leftStick: (x: Float, y: Float),
        rightStick: (x: Float, y: Float),
        nintendoLayout: Bool
    ) -> PadInput {
        var input = PadInput()
        input.up = leftRaw & Switch2RawButton.dpadUp.rawValue != 0
        input.down = leftRaw & Switch2RawButton.dpadDown.rawValue != 0
        input.left = leftRaw & Switch2RawButton.dpadLeft.rawValue != 0
        input.right = leftRaw & Switch2RawButton.dpadRight.rawValue != 0
        input.leftShoulder = leftRaw & Switch2RawButton.l.rawValue != 0
        input.options = leftRaw & Switch2RawButton.minus.rawValue != 0
        input.leftThumb = leftRaw & Switch2RawButton.lStick.rawValue != 0

        input.rightShoulder = rightRaw & Switch2RawButton.r.rawValue != 0
        input.menu = rightRaw & Switch2RawButton.plus.rawValue != 0
        input.rightThumb = rightRaw & Switch2RawButton.rStick.rawValue != 0
        input.home = rightRaw & Switch2RawButton.home.rawValue != 0

        let ninA = rightRaw & Switch2RawButton.a.rawValue != 0
        let ninB = rightRaw & Switch2RawButton.b.rawValue != 0
        let ninX = rightRaw & Switch2RawButton.x.rawValue != 0
        let ninY = rightRaw & Switch2RawButton.y.rawValue != 0

        if nintendoLayout {
            input.a = ninA
            input.b = ninB
            input.x = ninX
            input.y = ninY
        } else {
            // Xbox positional default (south = A, east = B, west = X, north = Y)
            input.a = ninB
            input.b = ninA
            input.x = ninY
            input.y = ninX
        }

        input.leftTrigger = (leftRaw & Switch2RawButton.zl.rawValue != 0) ? 1.0 : 0.0
        input.rightTrigger = (rightRaw & Switch2RawButton.zr.rawValue != 0) ? 1.0 : 0.0
        input.lx = leftStick.x
        input.ly = leftStick.y
        input.rx = rightStick.x
        input.ry = rightStick.y
        return input
    }

    static func mapSingleSideways(
        raw: UInt32,
        isRight: Bool,
        stick: (x: Float, y: Float),
        nintendoLayout: Bool
    ) -> PadInput {
        var input = PadInput()
        let south: Bool
        let east: Bool
        let west: Bool
        let north: Bool

        if isRight {
            input.lx = stick.y
            input.ly = -stick.x
            south = raw & Switch2RawButton.a.rawValue != 0
            east = raw & Switch2RawButton.x.rawValue != 0
            west = raw & Switch2RawButton.b.rawValue != 0
            north = raw & Switch2RawButton.y.rawValue != 0
            input.leftShoulder = raw & Switch2RawButton.slRight.rawValue != 0
            input.rightShoulder = raw & Switch2RawButton.srRight.rawValue != 0
            input.menu = raw & Switch2RawButton.plus.rawValue != 0
            input.home = raw & Switch2RawButton.home.rawValue != 0
            input.leftThumb = raw & Switch2RawButton.rStick.rawValue != 0
            input.leftTrigger = (raw & Switch2RawButton.r.rawValue != 0) ? 1.0 : 0.0
            input.rightTrigger = (raw & Switch2RawButton.zr.rawValue != 0) ? 1.0 : 0.0
        } else {
            input.lx = -stick.y
            input.ly = stick.x
            south = raw & Switch2RawButton.dpadLeft.rawValue != 0
            east = raw & Switch2RawButton.dpadDown.rawValue != 0
            west = raw & Switch2RawButton.dpadUp.rawValue != 0
            north = raw & Switch2RawButton.dpadRight.rawValue != 0
            input.leftShoulder = raw & Switch2RawButton.slLeft.rawValue != 0
            input.rightShoulder = raw & Switch2RawButton.srLeft.rawValue != 0
            input.menu = raw & Switch2RawButton.minus.rawValue != 0
            input.options = raw & Switch2RawButton.capture.rawValue != 0
            input.leftThumb = raw & Switch2RawButton.lStick.rawValue != 0
            input.leftTrigger = (raw & Switch2RawButton.l.rawValue != 0) ? 1.0 : 0.0
            input.rightTrigger = (raw & Switch2RawButton.zl.rawValue != 0) ? 1.0 : 0.0
        }

        if nintendoLayout {
            input.a = east
            input.b = south
            input.x = north
            input.y = west
        } else {
            input.a = south
            input.b = east
            input.x = west
            input.y = north
        }
        return input
    }
}

private func readUInt16LE(_ data: Data, _ offset: Int) -> UInt16 {
    UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
}

private func readInt16LE(_ data: Data, _ offset: Int) -> Int16 {
    Int16(bitPattern: readUInt16LE(data, offset))
}

private func readUInt32LE(_ data: Data, _ offset: Int) -> UInt32 {
    UInt32(data[offset]) |
    (UInt32(data[offset + 1]) << 8) |
    (UInt32(data[offset + 2]) << 16) |
    (UInt32(data[offset + 3]) << 24)
}

private func clampInt16(_ v: Double) -> Int16 {
    guard v.isFinite else { return 0 }
    return Int16(max(-32767.0, min(32767.0, v)).rounded())
}

private func readBitfield(_ data: Data, start: Int, count: Int) -> UInt64 {
    var v: UInt64 = 0
    for i in 0..<count {
        let bit = start + i
        let byteIdx = bit >> 3
        guard byteIdx < data.count else { break }
        if (data[byteIdx] >> (bit & 7)) & 1 != 0 {
            v |= (1 << i)
        }
    }
    return v
}
