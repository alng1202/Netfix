import AVFoundation
import CoreBluetooth
import Foundation

/// macOS permissions Netfix asks for while scanning or testing. Asking is fine (the signed app is asked once per
/// Mac). If the user says no, the check that needed it is skipped, never reported as a problem. When they scan
/// or test again, Netfix clears its own "no" (`tccutil reset <service> <Netfix>`, no password) so macOS asks again;
/// macOS never re-asks by itself. Local Network isn't one macOS lets apps reset, so that one is only shown as skipped.
enum Permissions {
    enum Service: String, CaseIterable {
        case microphone = "Microphone"
        case bluetooth = "BluetoothAlways"
        /// Reading another app's data (DisplayLink Manager's settings, in its sandbox container).
        case appData = "SystemPolicyAppData"
    }

    private static let deniedKey = "permissionsDenied"

    /// Remembers that the user said no, so the next scan asks again.
    static func noteDenied(_ service: Service) {
        var denied = Set(UserDefaults.standard.stringArray(forKey: deniedKey) ?? [])
        denied.insert(service.rawValue)
        UserDefaults.standard.set(Array(denied), forKey: deniedKey)
    }

    /// Before a scan the user started: clears every "no" from last time, so macOS asks again during this scan.
    static func askAgainForDenied() async {
        let denied = UserDefaults.standard.stringArray(forKey: deniedKey) ?? []
        guard !denied.isEmpty else { return }
        for raw in denied { if let service = Service(rawValue: raw) { await askAgain(service) } }
        UserDefaults.standard.removeObject(forKey: deniedKey)
    }

    /// Clears Netfix's own answer for one permission, so macOS shows its prompt next time.
    static func askAgain(_ service: Service) async {
        guard let id = Bundle.main.bundleIdentifier else { return }
        _ = await Shell.run("/usr/bin/tccutil", ["reset", service.rawValue, id], timeout: 10)
    }

    /// Microphone: asks (again, if the user said no before). True if allowed.
    static func microphone() async -> Bool {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied { await askAgain(.microphone) }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// Bluetooth: if the user said no before, clears it so the next Bluetooth call asks again.
    static func prepareBluetooth() async {
        if CBManager.authorization == .denied { await askAgain(.bluetooth) }
    }

    /// Bluetooth was refused (after the attempt).
    static var bluetoothDenied: Bool { CBManager.authorization == .denied }
}
