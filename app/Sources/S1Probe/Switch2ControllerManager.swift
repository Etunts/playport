// SPDX-License-Identifier: GPL-3.0-or-later
//
// CoreBluetooth transport and logical controller coordinator for Nintendo Switch 2
// controllers (Joy-Con 2 L/R and Pro Controller 2) in Playport.

#if canImport(UIKit)
@preconcurrency import CoreBluetooth
import Combine
import Foundation
import HostIOKit
import UIKit

@MainActor
final class Switch2ControllerManager: NSObject, ObservableObject {
    static let shared = Switch2ControllerManager()

    struct ConnectedPadSummary: Equatable {
        let id: ObjectIdentifier
        let name: String
        let battery: Int?
    }

    private enum DefaultsKey {
        static let enabled = "Playport.Switch2.Enabled"
        static let nintendoLayout = "Playport.Switch2.NintendoLayout"
        static let singleSideways = "Playport.Switch2.SingleSideways"
        static let rumbleStrength = "Playport.Switch2.RumbleStrength"
        static let gyroBiasPrefix = "Playport.Switch2.GyroBias."
    }

    @Published private(set) var isScanning = false
    @Published private(set) var bluetoothStateText = "Off"
    @Published private(set) var leftConnected = false
    @Published private(set) var rightConnected = false
    @Published private(set) var proConnected = false
    @Published private(set) var leftBatteryPercent = -1
    @Published private(set) var rightBatteryPercent = -1
    @Published private(set) var proBatteryPercent = -1
    @Published private(set) var statusMessage = ""

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: DefaultsKey.enabled)
            if isEnabled {
                ensureCentralStarted()
            } else {
                teardownAllControllers()
            }
        }
    }

    @Published var nintendoLayout: Bool {
        didSet {
            UserDefaults.standard.set(nintendoLayout, forKey: DefaultsKey.nintendoLayout)
            reemitAllInputs()
        }
    }

    @Published var singleSideways: Bool {
        didSet {
            UserDefaults.standard.set(singleSideways, forKey: DefaultsKey.singleSideways)
            reemitAllInputs()
        }
    }

    @Published var rumbleStrength: Double {
        didSet {
            let clamped = max(0.0, min(1.0, rumbleStrength))
            if clamped != rumbleStrength {
                rumbleStrength = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: DefaultsKey.rumbleStrength)
        }
    }

    private var centralManager: CBCentralManager?
    private var wantScan = false
    private var scanStopWorkItem: DispatchWorkItem?
    private var sessionsByPeripheralID = [UUID: Switch2Session]()
    private var logicalPads = [Switch2LogicalPad]()
    private var lastConnectAttempt = [UUID: Date]()
    private var notedNonPairingPeripherals = Set<UUID>()
    private var rumbleTimer: DispatchSourceTimer?
    private var appActive = true

    var hasConnectedPad: Bool { logicalPads.contains { $0.isLive } }

    var connectedPadSummaries: [ConnectedPadSummary] {
        logicalPads.filter { $0.isLive }.map { pad in
            ConnectedPadSummary(id: ObjectIdentifier(pad), name: pad.displayName, battery: pad.combinedBatteryPercent)
        }
    }

    var activeMotionPadID: ObjectIdentifier? {
        logicalPads.first(where: { $0.isLive }).map(ObjectIdentifier.init)
    }

    private override init() {
        let defaults = UserDefaults.standard
        let storedEnabled = defaults.bool(forKey: DefaultsKey.enabled)
        let storedNintendo = defaults.bool(forKey: DefaultsKey.nintendoLayout)
        let storedSideways = defaults.object(forKey: DefaultsKey.singleSideways) as? Bool ?? true
        let storedRumble = defaults.object(forKey: DefaultsKey.rumbleStrength) as? Double ?? 0.45

        self.isEnabled = storedEnabled
        self.nintendoLayout = storedNintendo
        self.singleSideways = storedSideways
        self.rumbleStrength = max(0.0, min(1.0, storedRumble))
        super.init()

        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                Switch2ControllerManager.shared.appActive = false
                Switch2ControllerManager.shared.stopAllRumble()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                Switch2ControllerManager.shared.appActive = true
            }
        }
        appActive = UIApplication.shared.applicationState == .active

        if storedEnabled {
            ensureCentralStarted()
        }
    }

    // MARK: - User Actions

    func startScan() {
        if !isEnabled { isEnabled = true }
        notedNonPairingPeripherals.removeAll()
        lastConnectAttempt.removeAll()
        wantScan = true
        ensureCentralStarted()

        guard let cm = centralManager else { return }
        if cm.state == .poweredOn {
            beginScanning(cm)
        } else {
            statusMessage = "Waiting for Bluetooth..."
        }
    }

    func stopScan() {
        wantScan = false
        scanStopWorkItem?.cancel()
        scanStopWorkItem = nil
        centralManager?.stopScan()
        if isScanning { isScanning = false }
    }

    func disconnectAll() {
        stopScan()
        let sessions = Array(sessionsByPeripheralID.values)
        for session in sessions {
            session.sendSilenceRumble()
            centralManager?.cancelPeripheralConnection(session.peripheral)
            removeSession(session, reason: "Disconnected")
        }
        statusMessage = "Disconnected"
    }

    func recenterAndCalibrate() {
        var count = 0
        for session in sessionsByPeripheralID.values where session.isLive {
            session.recenterNow()
            count += 1
        }
        statusMessage = count > 0
            ? "Sticks centered and gyro calibration restarted"
            : "Connect a Switch 2 controller first"
    }

    func testRumble() {
        let liveSessions = sessionsByPeripheralID.values.filter { $0.isLive }
        guard !liveSessions.isEmpty else {
            statusMessage = "Connect a Switch 2 controller first"
            return
        }
        guard rumbleStrength > 0.005 else {
            statusMessage = "HD Rumble is at 0% — increase it to test"
            return
        }
        for pad in logicalPads where pad.isLive {
            pad.testRumbleUntil = Date().addingTimeInterval(0.28)
            pad.stopPacketsRemaining = 3
        }
        updateRumbleTimer()
        statusMessage = "Sent HD rumble pulse"
    }

    func stopAllRumble() {
        for pad in logicalPads {
            pad.stopPacketsRemaining = 3
            pad.testRumbleUntil = nil
        }
        for session in sessionsByPeripheralID.values where session.isLive {
            session.sendSilenceRumble()
        }
    }

    /// Re-register already-connected Switch 2 pads when HostIO starts a game.
    func attachToHostIO() {
        for pad in logicalPads where pad.isLive {
            HostIO.shared.attachSwitch2Pad(id: ObjectIdentifier(pad), name: pad.displayName)
            emitInput(for: pad)
        }
    }

    // MARK: - Central Management

    private func ensureCentralStarted() {
        guard isEnabled, centralManager == nil else { return }
        guard Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil else {
            bluetoothStateText = "Missing permission"
            statusMessage = "Bluetooth permission string missing in Info.plist"
            return
        }
        centralManager = CBCentralManager(delegate: self, queue: .main, options: nil)
    }

    private func teardownAllControllers() {
        stopScan()
        let sessions = Array(sessionsByPeripheralID.values)
        for session in sessions {
            session.sendSilenceRumble()
            centralManager?.cancelPeripheralConnection(session.peripheral)
            removeSession(session, reason: nil)
        }
        centralManager?.delegate = nil
        centralManager = nil
        bluetoothStateText = "Off"
        statusMessage = ""
        publishSummary()
    }

    private func beginScanning(_ cm: CBCentralManager) {
        cm.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        isScanning = true
        statusMessage = "Hold Sync on each Joy-Con 2 or Pro Controller 2 until lights sweep"

        scanStopWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isScanning else { return }
                self.stopScan()
                if !self.hasConnectedPad {
                    self.statusMessage = "Scan timed out. Hold Sync until lights sweep and scan again."
                }
            }
        }
        scanStopWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 60.0, execute: item)
    }

    private func assignPad(for session: Switch2Session) -> (pad: Switch2LogicalPad, freshPad: Bool) {
        if session.productID != .proController2 {
            for pad in logicalPads where pad.proSession == nil {
                if session.productID == .joyConLeft && pad.rightSession != nil && pad.leftSession == nil {
                    pad.leftSession = session
                    return (pad, false)
                }
                if session.productID == .joyConRight && pad.leftSession != nil && pad.rightSession == nil {
                    pad.rightSession = session
                    return (pad, false)
                }
            }
        }

        let pad = Switch2LogicalPad()
        switch session.productID {
        case .joyConLeft: pad.leftSession = session
        case .joyConRight: pad.rightSession = session
        case .proController2: pad.proSession = session
        }
        logicalPads.append(pad)
        return (pad, true)
    }

    fileprivate func sessionBecameReady(_ session: Switch2Session) {
        guard sessionsByPeripheralID[session.peripheral.identifier] === session else { return }
        let (pad, freshPad) = assignPad(for: session)
        session.logicalPad = pad

        let padIndex = logicalPads.firstIndex(where: { $0 === pad }) ?? 0
        let ledMask = Switch2CommandBuilder.playerLEDPatterns[min(padIndex, Switch2CommandBuilder.playerLEDPatterns.count - 1)]
        session.sendPlayerLED(mask: ledMask)
        pad.leftSession?.sendPlayerLED(mask: ledMask)
        pad.rightSession?.sendPlayerLED(mask: ledMask)

        if freshPad {
            HostIO.shared.attachSwitch2Pad(id: ObjectIdentifier(pad), name: pad.displayName)
        }
        PadRouter.shared.refreshControllers()
        GyroSensors.shared.switch2ControllersChanged()

        if rumbleStrength > 0 {
            session.pulseConnectionFeedback(strength: Float(rumbleStrength))
        }

        if isScanning && (pad.proSession != nil || (pad.leftSession != nil && pad.rightSession != nil)) {
            stopScan()
        }

        updateRumbleTimer()
        publishSummary()
        emitInput(for: pad)
    }

    fileprivate func sessionDidReceiveReport(_ session: Switch2Session, report: Switch2InputReport) {
        guard let pad = session.logicalPad else { return }
        emitInput(for: pad)

        // Forward gyro from Pro Controller 2, Right Joy-Con (of pair or alone), or Left Joy-Con (when alone).
        let isMotionSource: Bool
        let orientation: Switch2MotionSample.Orientation
        if let pro = pad.proSession {
            isMotionSource = (pro === session)
            orientation = .upright
        } else if pad.leftSession != nil, let right = pad.rightSession {
            isMotionSource = (right === session)
            orientation = .upright
        } else if pad.leftSession === session {
            isMotionSource = true
            orientation = singleSideways ? .sidewaysLeft : .upright
        } else if pad.rightSession === session {
            isMotionSource = true
            orientation = singleSideways ? .sidewaysRight : .upright
        } else {
            isMotionSource = false
            orientation = .upright
        }

        if isMotionSource, appActive, activeMotionPadID == ObjectIdentifier(pad) {
            let bias = session.gyroCalibrator.hasBias ? session.gyroCalibrator.bias : (0, 0, 0)
            let sample = Switch2MotionSample.compute(
                accelRaw: report.accelRaw,
                gyroRaw: report.gyroRaw,
                gyroBias: bias,
                orientation: orientation
            )
            GyroSensors.shared.feed.takeExternalController(rate: sample.rate, gravity: sample.gravity)
        }

        if let pct = pad.combinedBatteryPercent, pct != pad.lastPublishedBatteryPercent {
            pad.lastPublishedBatteryPercent = pct
            publishSummary()
            PadRouter.shared.refreshControllers()
        }
    }

    fileprivate func sessionDidFail(_ session: Switch2Session, reason: String) {
        statusMessage = "\(session.productID.displayName): \(reason)"
        centralManager?.cancelPeripheralConnection(session.peripheral)
        if !session.isLive {
            removeSession(session, reason: reason)
        }
    }

    private func removeSession(_ session: Switch2Session, reason: String?) {
        let wasRegistered = sessionsByPeripheralID.removeValue(forKey: session.peripheral.identifier) != nil
        session.teardown()

        if let pad = session.logicalPad {
            session.logicalPad = nil
            if pad.proSession === session { pad.proSession = nil }
            if pad.leftSession === session { pad.leftSession = nil }
            if pad.rightSession === session { pad.rightSession = nil }

            if !pad.isLive {
                logicalPads.removeAll(where: { $0 === pad })
                HostIO.shared.detachSwitch2Pad(id: ObjectIdentifier(pad), name: pad.displayName)
            } else {
                emitInput(for: pad)
            }
            PadRouter.shared.refreshControllers()
            GyroSensors.shared.switch2ControllersChanged()
        }

        if wasRegistered, let reason, !reason.isEmpty {
            statusMessage = reason
        }
        updateRumbleTimer()
        publishSummary()
    }

    private func reemitAllInputs() {
        for pad in logicalPads where pad.isLive {
            emitInput(for: pad)
        }
    }

    private func emitInput(for pad: Switch2LogicalPad) {
        guard pad.isLive else { return }
        let input: PadInput

        if let pro = pad.proSession, let r = pro.lastReport {
            let ls = pro.leftStickCal.normalized(rawX: r.leftStickRawX, rawY: r.leftStickRawY)
            let rs = pro.rightStickCal.normalized(rawX: r.rightStickRawX, rawY: r.rightStickRawY)
            input = Switch2Mapper.mapDualOrPro(
                leftRaw: r.buttonsRaw,
                rightRaw: r.buttonsRaw,
                leftStick: ls,
                rightStick: rs,
                nintendoLayout: nintendoLayout
            )
        } else if let left = pad.leftSession, let right = pad.rightSession {
            let lRaw = (left.lastReport?.buttonsRaw ?? 0) & Switch2RawButton.leftHalfMask
            let rRaw = (right.lastReport?.buttonsRaw ?? 0) & Switch2RawButton.rightHalfMask
            let ls = left.lastReport.map { left.leftStickCal.normalized(rawX: $0.leftStickRawX, rawY: $0.leftStickRawY) } ?? (0, 0)
            let rs = right.lastReport.map { right.leftStickCal.normalized(rawX: $0.rightStickRawX, rawY: $0.rightStickRawY) } ?? (0, 0)
            input = Switch2Mapper.mapDualOrPro(
                leftRaw: lRaw,
                rightRaw: rRaw,
                leftStick: ls,
                rightStick: rs,
                nintendoLayout: nintendoLayout
            )
        } else if let single = pad.leftSession ?? pad.rightSession, let sr = single.lastReport {
            let isRight = single.productID == .joyConRight
            let masked = sr.buttonsRaw & (isRight ? Switch2RawButton.rightHalfMask : Switch2RawButton.leftHalfMask)
            let stick = isRight
                ? single.leftStickCal.normalized(rawX: sr.rightStickRawX, rawY: sr.rightStickRawY)
                : single.leftStickCal.normalized(rawX: sr.leftStickRawX, rawY: sr.leftStickRawY)

            if singleSideways {
                input = Switch2Mapper.mapSingleSideways(raw: masked, isRight: isRight, stick: stick, nintendoLayout: nintendoLayout)
            } else {
                input = Switch2Mapper.mapDualOrPro(
                    leftRaw: isRight ? 0 : masked,
                    rightRaw: isRight ? masked : 0,
                    leftStick: isRight ? (0, 0) : stick,
                    rightStick: isRight ? stick : (0, 0),
                    nintendoLayout: nintendoLayout
                )
            }
        } else {
            return
        }

        if PadRouter.shared.handedOff {
            HostIO.shared.switch2PadChanged(id: ObjectIdentifier(pad), input: input)
        } else {
            PadRouter.shared.externalPadChanged(input)
        }
    }

    private func publishSummary() {
        var foundLeft: Switch2Session?
        var foundRight: Switch2Session?
        var foundPro: Switch2Session?

        for session in sessionsByPeripheralID.values where session.isLive {
            switch session.productID {
            case .joyConLeft where foundLeft == nil: foundLeft = session
            case .joyConRight where foundRight == nil: foundRight = session
            case .proController2 where foundPro == nil: foundPro = session
            default: break
            }
        }

        leftConnected = foundLeft != nil
        rightConnected = foundRight != nil
        proConnected = foundPro != nil
        leftBatteryPercent = foundLeft?.batteryEstimator.percentage ?? -1
        rightBatteryPercent = foundRight?.batteryEstimator.percentage ?? -1
        proBatteryPercent = foundPro?.batteryEstimator.percentage ?? -1
    }

    // MARK: - 15 ms HD Rumble Stream

    private func updateRumbleTimer() {
        let hasLive = sessionsByPeripheralID.values.contains { $0.isLive }
        if !hasLive {
            rumbleTimer?.cancel()
            rumbleTimer = nil
            return
        }
        guard rumbleTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(15), leeway: .milliseconds(2))
        timer.setEventHandler {
            MainActor.assumeIsolated { Switch2ControllerManager.shared.tickRumble() }
        }
        rumbleTimer = timer
        timer.resume()
    }

    private func tickRumble() {
        guard appActive else { return }
        let now = Date()
        let userStrength = Float(rumbleStrength)

        for pad in logicalPads where pad.isLive {
            var active = false
            if let testUntil = pad.testRumbleUntil {
                if testUntil > now {
                    active = userStrength > 0
                } else {
                    pad.testRumbleUntil = nil
                    pad.stopPacketsRemaining = max(pad.stopPacketsRemaining, 3)
                }
            }

            if active {
                pad.stopPacketsRemaining = 3
            } else if pad.stopPacketsRemaining > 0 {
                pad.stopPacketsRemaining -= 1
            } else {
                continue
            }

            let sample: Switch2RumbleEncoder.HapticSample = active
                ? Switch2RumbleEncoder.makeSample(low: 0.7, high: 0.7, strengthScale: userStrength)
                : .zero

            if let pro = pad.proSession, pro.isLive {
                pro.sendRumble(block0: sample, block1: sample)
            }
            if let left = pad.leftSession, left.isLive {
                left.sendRumble(block0: sample, block1: sample)
            }
            if let right = pad.rightSession, right.isLive {
                right.sendRumble(block0: sample, block1: sample)
            }
        }
    }

    fileprivate static func savedGyroBias(serial: String) -> (Double, Double, Double)? {
        guard !serial.isEmpty,
              let arr = UserDefaults.standard.array(forKey: DefaultsKey.gyroBiasPrefix + serial) as? [Double],
              arr.count == 3 else {
            return nil
        }
        return (arr[0], arr[1], arr[2])
    }

    fileprivate static func saveGyroBias(_ bias: (Double, Double, Double), serial: String) {
        guard !serial.isEmpty else { return }
        UserDefaults.standard.set([bias.0, bias.1, bias.2], forKey: DefaultsKey.gyroBiasPrefix + serial)
    }
}

// MARK: - CBCentralManagerDelegate

extension Switch2ControllerManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            switch central.state {
            case .poweredOn:
                bluetoothStateText = "Ready"
                if wantScan { beginScanning(central) }
            case .poweredOff:
                bluetoothStateText = "Bluetooth Off"
                isScanning = false
                statusMessage = "Turn on Bluetooth in iOS Settings to connect Switch 2 controllers"
            case .unauthorized:
                bluetoothStateText = "Unauthorized"
                isScanning = false
                statusMessage = "Allow Bluetooth access for Playport in iOS Settings"
            case .unsupported:
                bluetoothStateText = "Unsupported"
                isScanning = false
                statusMessage = "Bluetooth LE is unavailable on this device"
            case .resetting:
                bluetoothStateText = "Resetting"
            default:
                bluetoothStateText = "Unknown"
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let mfg = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        MainActor.assumeIsolated {
            guard sessionsByPeripheralID[peripheral.identifier] == nil,
                  let mfg,
                  let adv = Switch2Advertisement.parse(manufacturerData: mfg) else {
                return
            }

            guard adv.isPairing else {
                if notedNonPairingPeripherals.insert(peripheral.identifier).inserted, !hasConnectedPad {
                    statusMessage = "\(adv.productID.displayName) nearby — hold Sync until lights sweep"
                }
                return
            }

            if let prev = lastConnectAttempt[peripheral.identifier], Date().timeIntervalSince(prev) < 3.0 {
                return
            }
            lastConnectAttempt[peripheral.identifier] = Date()

            let session = Switch2Session(peripheral: peripheral, productID: adv.productID, manager: self)
            sessionsByPeripheralID[peripheral.identifier] = session
            statusMessage = "Connecting \(adv.productID.displayName)..."
            central.connect(peripheral, options: nil)

            let pid = peripheral.identifier
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self, weak session] in
                MainActor.assumeIsolated {
                    guard let self, let session,
                          self.sessionsByPeripheralID[pid] === session,
                          session.peripheral.state != .connected else {
                        return
                    }
                    self.sessionDidFail(session, reason: "Connection timed out")
                }
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard let session = sessionsByPeripheralID[peripheral.identifier] else { return }
            statusMessage = "Configuring \(session.productID.displayName)..."
            session.beginDiscovery()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let desc = error?.localizedDescription
        MainActor.assumeIsolated {
            guard let session = sessionsByPeripheralID[peripheral.identifier] else { return }
            removeSession(session, reason: desc ?? "Failed to connect")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let desc = error?.localizedDescription
        MainActor.assumeIsolated {
            guard let session = sessionsByPeripheralID[peripheral.identifier] else { return }
            let msg = desc.map { "\(session.productID.displayName) disconnected: \($0)" }
                ?? "\(session.productID.displayName) disconnected"
            removeSession(session, reason: msg)
        }
    }
}

// MARK: - Logical Pad Grouping

@MainActor
private final class Switch2LogicalPad {
    var proSession: Switch2Session?
    var leftSession: Switch2Session?
    var rightSession: Switch2Session?

    var testRumbleUntil: Date?
    var stopPacketsRemaining = 0
    var lastPublishedBatteryPercent = -1

    var isLive: Bool {
        (proSession?.isLive ?? false) || (leftSession?.isLive ?? false) || (rightSession?.isLive ?? false)
    }

    var displayName: String {
        if proSession != nil { return "Pro Controller 2" }
        if leftSession != nil && rightSession != nil { return "Joy-Con 2 (L+R)" }
        if leftSession != nil { return "Joy-Con 2 (L)" }
        if rightSession != nil { return "Joy-Con 2 (R)" }
        return "Switch 2 Controller"
    }

    var combinedBatteryPercent: Int? {
        var values = [Int]()
        if let p = proSession?.batteryEstimator.percentage { values.append(p) }
        if let l = leftSession?.batteryEstimator.percentage { values.append(l) }
        if let r = rightSession?.batteryEstimator.percentage { values.append(r) }
        return values.min()
    }
}

// MARK: - Per-Peripheral BLE Session

@MainActor
private final class Switch2Session: NSObject, CBPeripheralDelegate {
    private struct QueuedCommand {
        let cmd: UInt8
        let sub: UInt8
        let payload: [UInt8]
        let done: ((Data?) -> Void)?
    }

    let peripheral: CBPeripheral
    var productID: Switch2ProductID
    weak var manager: Switch2ControllerManager?
    weak var logicalPad: Switch2LogicalPad?

    private(set) var isLive = false
    private(set) var lastReport: Switch2InputReport?
    var leftStickCal = Switch2StickCalibration()
    var rightStickCal = Switch2StickCalibration()
    var gyroCalibrator = Switch2GyroCalibrator()
    var batteryEstimator = Switch2BatteryEstimator()

    private var writeChar: CBCharacteristic?
    private var responseChar: CBCharacteristic?
    private var inputChar: CBCharacteristic?
    private var vibChar: CBCharacteristic?
    private var vcChar: CBCharacteristic?
    private var sideChar: CBCharacteristic?

    private var commandQueue = [QueuedCommand]()
    private var inFlightCommand: QueuedCommand?
    private var inFlightToken = 0
    private var viaVC = false
    private var hasReceivedReply = false
    private var handshakeStarted = false
    private var handshakeComplete = false
    private var responseNotifyRetries = 0
    private var currentLEDMask: UInt8 = 0x01
    private var rumbleSequence: UInt8 = 0
    private var keepAliveTimer: DispatchSourceTimer?
    private var serialNumber = ""
    private var lastSavedBiasAt = Date.distantPast
    private var lastReportAt: TimeInterval = 0
    private var sideMotionState = Switch2SideMotionState()

    init(peripheral: CBPeripheral, productID: Switch2ProductID, manager: Switch2ControllerManager) {
        self.peripheral = peripheral
        self.productID = productID
        self.manager = manager
        super.init()
        self.peripheral.delegate = self
    }

    func beginDiscovery() {
        peripheral.discoverServices(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20.0) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.handshakeComplete, !self.isLive else { return }
                self.manager?.sessionDidFail(self, reason: "Handshake timed out")
            }
        }
    }

    func teardown() {
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
        commandQueue.removeAll()
        inFlightCommand = nil
        isLive = false
        saveGyroBiasIfNeeded(force: true)
    }

    func sendPlayerLED(mask: UInt8) {
        currentLEDMask = mask
        let payload = Switch2CommandBuilder.playerLEDs(mask: mask)
        writeUnacknowledged(command: Switch2CommandID.playerLEDs, subcommand: Switch2CommandID.subLEDsSet, payload: payload)
    }

    func recenterNow() {
        if let report = lastReport {
            switch productID {
            case .joyConLeft:
                leftStickCal.recenter(rawX: report.leftStickRawX, rawY: report.leftStickRawY)
            case .joyConRight:
                leftStickCal.recenter(rawX: report.rightStickRawX, rawY: report.rightStickRawY)
            case .proController2:
                leftStickCal.recenter(rawX: report.leftStickRawX, rawY: report.leftStickRawY)
                rightStickCal.recenter(rawX: report.rightStickRawX, rawY: report.rightStickRawY)
            }
        }
        gyroCalibrator.resetWindow()
        if let report = lastReport,
           abs(Int(report.gyroRaw.0)) <= 100,
           abs(Int(report.gyroRaw.1)) <= 100,
           abs(Int(report.gyroRaw.2)) <= 100 {
            gyroCalibrator.seed(bias: (Double(report.gyroRaw.0), Double(report.gyroRaw.1), Double(report.gyroRaw.2)))
            saveGyroBiasIfNeeded(force: true)
        }
    }

    func pulseConnectionFeedback(strength: Float) {
        let s = max(Float(0.25), strength)
        let sample = Switch2RumbleEncoder.makeSample(low: 0.4, high: 0.6, strengthScale: s)
        sendRumble(block0: sample, block1: sample)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
            MainActor.assumeIsolated { self?.sendSilenceRumble() }
        }
    }

    func sendSilenceRumble() {
        sendRumble(block0: .zero, block1: .zero)
    }

    func sendRumble(block0: Switch2RumbleEncoder.HapticSample, block1: Switch2RumbleEncoder.HapticSample) {
        guard isLive, peripheral.state == .connected, let vibChar, peripheral.canSendWriteWithoutResponse else { return }
        let pkt = Switch2RumbleEncoder.encodePacket(block0: block0, block1: block1, sequence: rumbleSequence)
        rumbleSequence = (rumbleSequence &+ 1) & 0x0F
        peripheral.writeValue(pkt, for: vibChar, type: .withoutResponse)
    }

    private func enqueue(command: UInt8, subcommand: UInt8, payload: [UInt8], done: ((Data?) -> Void)? = nil) {
        commandQueue.append(QueuedCommand(cmd: command, sub: subcommand, payload: payload, done: done))
        pumpCommands()
    }

    private func writeUnacknowledged(command: UInt8, subcommand: UInt8, payload: [UInt8]) {
        guard let ch = activeCommandCharacteristic() else { return }
        let data = viaVC
            ? Switch2CommandBuilder.frameVC(command: command, subcommand: subcommand, payload: payload)
            : Switch2CommandBuilder.frame(command: command, subcommand: subcommand, payload: payload)
        let type: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(data, for: ch, type: type)
    }

    private func activeCommandCharacteristic() -> CBCharacteristic? {
        viaVC ? (vcChar ?? writeChar) : writeChar
    }

    private func pumpCommands() {
        guard inFlightCommand == nil, !commandQueue.isEmpty, let ch = activeCommandCharacteristic() else { return }
        let next = commandQueue.removeFirst()
        inFlightCommand = next
        inFlightToken += 1
        let token = inFlightToken

        let framed = viaVC
            ? Switch2CommandBuilder.frameVC(command: next.cmd, subcommand: next.sub, payload: next.payload)
            : Switch2CommandBuilder.frame(command: next.cmd, subcommand: next.sub, payload: next.payload)
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(framed, for: ch, type: writeType)

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.inFlightToken == token, let timedOut = self.inFlightCommand else { return }
                if !self.viaVC && !self.hasReceivedReply && self.vcChar != nil && self.productID != .proController2 {
                    self.viaVC = true
                    self.inFlightCommand = nil
                    self.commandQueue.insert(timedOut, at: 0)
                    if let sideChar = self.sideChar {
                        self.peripheral.setNotifyValue(true, for: sideChar)
                    }
                    self.pumpCommands()
                    return
                }
                self.inFlightCommand = nil
                timedOut.done?(nil)
                self.pumpCommands()
            }
        }
    }

    private func readSPI(length: UInt8, address: UInt32, done: @escaping (Data?) -> Void) {
        let payload = Switch2CommandBuilder.memoryReadPayload(length: length, address: address)
        enqueue(command: Switch2CommandID.memoryRead, subcommand: Switch2CommandID.subMemoryRead, payload: payload) { reply in
            guard let reply else { done(nil); return }
            done(Switch2CommandBuilder.extractMemoryData(from: reply, expectedLength: Int(length)))
        }
    }

    private func startHandshake() {
        guard !handshakeStarted else { return }
        handshakeStarted = true
        if writeChar == nil && vcChar != nil && productID != .proController2 {
            viaVC = true
            if let sideChar { peripheral.setNotifyValue(true, for: sideChar) }
        }

        readSPI(length: 0x40, address: Switch2SPIAddress.deviceInfo) { [weak self] info in
            guard let self else { return }
            if let info, let parsed = Switch2CommandBuilder.parseDeviceInfo(info), parsed.vendorID == Switch2Advertisement.nintendoVendorID {
                if let pid = Switch2ProductID(rawValue: parsed.productID) { self.productID = pid }
                self.serialNumber = parsed.serial
            } else if !self.hasReceivedReply {
                self.manager?.sessionDidFail(self, reason: "Controller did not answer identity read")
                return
            }

            self.seedGyroBias { [weak self] in
                guard let self else { return }
                if self.viaVC {
                    self.leftStickCal = Switch2StickCalibration()
                    self.rightStickCal = Switch2StickCalibration()
                    self.enableFeatures()
                    return
                }
                self.readStickCal(slot: 0) { [weak self] in
                    guard let self else { return }
                    if self.productID == .proController2 {
                        self.readStickCal(slot: 1) { [weak self] in self?.enableFeatures() }
                    } else {
                        self.enableFeatures()
                    }
                }
            }
        }
    }

    private func seedGyroBias(done: @escaping () -> Void) {
        if let saved = Switch2ControllerManager.savedGyroBias(serial: serialNumber) {
            gyroCalibrator.seed(bias: saved)
            done()
            return
        }
        readSPI(length: 0x10, address: Switch2SPIAddress.gyroCalibration) { [weak self] data in
            guard let self else { return }
            if self.productID == .joyConRight, let data, let bias = Switch2GyroCalibrator.parseFactoryGyroBias(data) {
                self.gyroCalibrator.seed(bias: bias)
            }
            done()
        }
    }

    private func readStickCal(slot: Int, done: @escaping () -> Void) {
        let factoryAddr = slot == 0 ? Switch2SPIAddress.stick1Factory : Switch2SPIAddress.stick2Factory
        let userAddr = slot == 0 ? Switch2SPIAddress.stick1User : Switch2SPIAddress.stick2User
        readSPI(length: UInt8(Switch2SPIAddress.stickBlockLength), address: factoryAddr) { [weak self] factory in
            guard let self else { return }
            self.readSPI(length: 0x0B, address: userAddr) { [weak self] user in
                guard let self else { return }
                let cal = Switch2StickCalibration.fromFlash(factoryBlock: factory, userBlock: user)
                if slot == 0 { self.leftStickCal = cal } else { self.rightStickCal = cal }
                done()
            }
        }
    }

    private func enableFeatures() {
        let payload: [UInt8] = [Switch2CommandID.defaultFeaturesMask, 0x00, 0x00, 0x00]
        enqueue(command: Switch2CommandID.feature, subcommand: Switch2CommandID.subFeatureSet, payload: payload) { [weak self] _ in
            guard let self else { return }
            self.enqueue(command: Switch2CommandID.feature, subcommand: Switch2CommandID.subFeatureEnable, payload: payload) { [weak self] reply in
                guard let self else { return }
                if reply == nil && !self.viaVC {
                    self.manager?.sessionDidFail(self, reason: "Feature initialization failed")
                    return
                }
                self.finishActivation()
            }
        }
    }

    private func finishActivation() {
        handshakeComplete = true
        isLive = true

        if !viaVC, let inputChar {
            peripheral.setNotifyValue(true, for: inputChar)
        } else if viaVC, let sideChar {
            peripheral.setNotifyValue(true, for: sideChar)
        }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isLive, self.peripheral.state == .connected else { return }
                self.sendPlayerLED(mask: self.currentLEDMask)
            }
        }
        keepAliveTimer = timer
        timer.resume()

        manager?.sessionBecameReady(self)
    }

    private func saveGyroBiasIfNeeded(force: Bool = false) {
        guard gyroCalibrator.hasBias, !serialNumber.isEmpty else { return }
        let now = Date()
        if force || now.timeIntervalSince(lastSavedBiasAt) >= 30.0 {
            Switch2ControllerManager.saveGyroBias(gyroCalibrator.bias, serial: serialNumber)
            lastSavedBiasAt = now
        }
    }

    // MARK: - CBPeripheralDelegate

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let desc = error?.localizedDescription
        MainActor.assumeIsolated {
            if let desc {
                manager?.sessionDidFail(self, reason: desc)
                return
            }
            for service in peripheral.services ?? [] {
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let desc = error?.localizedDescription
        MainActor.assumeIsolated {
            if let desc {
                manager?.sessionDidFail(self, reason: desc)
                return
            }
            for char in service.characteristics ?? [] {
                let uuid = char.uuid.uuidString.uppercased()
                if uuid == Switch2UUID.commandWrite { writeChar = char }
                else if uuid == Switch2UUID.commandResponse { responseChar = char }
                else if uuid == Switch2UUID.inputNotify { inputChar = char }
                else if Switch2UUID.allVibrationUUIDs.contains(uuid) { vibChar = char }
                else if Switch2UUID.allVCUUIDs.contains(uuid) { vcChar = char }
                else if Switch2UUID.allSideUUIDs.contains(uuid) { sideChar = char }
            }

            if let responseChar, (writeChar != nil || vcChar != nil), (inputChar != nil || sideChar != nil), !handshakeStarted {
                peripheral.setNotifyValue(true, for: responseChar)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let desc = error?.localizedDescription
        MainActor.assumeIsolated {
            guard characteristic === responseChar else { return }
            if let desc {
                if responseNotifyRetries < 5 {
                    responseNotifyRetries += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, !self.handshakeStarted, let ch = self.responseChar else { return }
                            self.peripheral.setNotifyValue(true, for: ch)
                        }
                    }
                    return
                }
                manager?.sessionDidFail(self, reason: desc)
                return
            }
            if !handshakeStarted { startHandshake() }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value, !value.isEmpty else { return }
        MainActor.assumeIsolated {
            if characteristic === responseChar {
                if let cmd = inFlightCommand, Switch2CommandBuilder.matchesReply(value, expectedCommand: cmd.cmd) {
                    hasReceivedReply = true
                    inFlightCommand = nil
                    cmd.done?(value)
                    pumpCommands()
                }
                return
            }

            if characteristic === inputChar, !viaVC {
                if let report = Switch2InputReport.parseCommon(value) {
                    handleParsedReport(report)
                }
                return
            }

            if characteristic === sideChar, viaVC, productID != .proController2 {
                let ms = UInt32(Date().timeIntervalSinceReferenceDate * 1000.0) & 0xFFFF_FFFF
                if let report = Switch2InputReport.parseSideReport(
                    value,
                    isRight: productID == .joyConRight,
                    clockMs: ms,
                    gyroRadPerCount: Switch2GyroCalibrator.defaultGyroRad,
                    motionState: &sideMotionState
                ) {
                    handleParsedReport(report)
                }
            }
        }
    }

    private func handleParsedReport(_ report: Switch2InputReport) {
        let now = ProcessInfo.processInfo.systemUptime
        if lastReportAt > 0 {
            gyroCalibrator.setExpectedReportIntervalMs((now - lastReportAt) * 1000.0)
        }
        lastReportAt = now
        lastReport = report

        _ = batteryEstimator.push(millivolts: report.batteryMillivolts)
        if gyroCalibrator.update(accelRaw: report.accelRaw, gyroRaw: report.gyroRaw) {
            saveGyroBiasIfNeeded()
        }
        manager?.sessionDidReceiveReport(self, report: report)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        MainActor.assumeIsolated {
            manager?.sessionDidFail(self, reason: "Controller reset Bluetooth services")
        }
    }
}
#endif
