// SPDX-License-Identifier: GPL-3.0-or-later
//
// Settings › Controls rows for Nintendo Switch 2 (Joy-Con 2 L/R and Pro Controller 2) BLE pairing.

#if canImport(UIKit)
import SwiftUI

struct Switch2SettingsRows: View {
    @ObservedObject private var manager = Switch2ControllerManager.shared

    var body: some View {
        SettingsNote(text: "Nintendo Switch 2 (Bluetooth LE)")
        SettingsSwitchRow(
            id: "switch2Enabled",
            title: "Joy-Con 2 / Pro Controller 2",
            subtitle: manager.statusMessage.isEmpty
                ? "Connect directly over BLE with L+R pairing, gyro aim and HD rumble"
                : manager.statusMessage,
            on: $manager.isEnabled
        )

        if manager.isEnabled || manager.hasConnectedPad {
            PadRow(
                id: "set:switch2Scan",
                title: manager.isScanning ? "Stop scanning" : "Scan & pair Switch 2",
                subtitle: "Hold the small Sync button on each Joy-Con 2 rail or top of Pro Controller 2 until lights sweep",
                value: manager.isScanning ? "Scanning…" : statusSummary,
                hint: manager.isScanning ? "Stop" : "Scan"
            ) {
                if manager.isScanning {
                    manager.stopScan()
                } else {
                    manager.startScan()
                }
            }

            SettingsSwitchRow(
                id: "switch2NintendoLayout",
                title: "Nintendo A/B & X/Y labels",
                subtitle: "Off uses Xbox positional layout (South = A, East = B)",
                on: $manager.nintendoLayout
            )

            if !manager.proConnected && !(manager.leftConnected && manager.rightConnected) {
                SettingsSwitchRow(
                    id: "switch2SingleSideways",
                    title: "Single Joy-Con sideways",
                    subtitle: "Rotate stick and face buttons when using one Joy-Con 2 alone",
                    on: $manager.singleSideways
                )
            }

            if manager.hasConnectedPad {
                PadRow(
                    id: "set:switch2Calibrate",
                    title: "Center sticks & recalibrate gyro",
                    subtitle: "Re-zero sticks at rest and restart Switch 2 gyro bias calibration",
                    hint: "Run"
                ) {
                    manager.recenterAndCalibrate()
                }

                PadRow(
                    id: "set:switch2TestRumble",
                    title: "Test HD rumble",
                    subtitle: "Send a short HD rumble pulse to connected Switch 2 controllers",
                    value: "\(Int((manager.rumbleStrength * 100).rounded()))%",
                    hint: "Test"
                ) {
                    manager.testRumble()
                }

                PadRow(
                    id: "set:switch2Disconnect",
                    title: "Disconnect Switch 2 controllers",
                    destructive: true,
                    hint: "Disconnect"
                ) {
                    manager.disconnectAll()
                }
            }
        }
    }

    private var statusSummary: String {
        if manager.proConnected { return "Pro 2" }
        if manager.leftConnected && manager.rightConnected { return "L + R paired" }
        if manager.leftConnected { return "Left only" }
        if manager.rightConnected { return "Right only" }
        return manager.bluetoothStateText
    }
}
#endif
