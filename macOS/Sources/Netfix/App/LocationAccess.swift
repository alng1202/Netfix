import CoreLocation
import Foundation

/// Location Services, needed only to read Wi‑Fi names: macOS treats the network name (SSID), the access point's
/// address (BSSID) and nearby networks as location data, and hides them (CoreWLAN returns nil; `wdutil` and
/// `system_profiler` print `<redacted>`) from apps without it. Netfix never asks for or uses the Mac's position.
/// Asked once, during a scan the user started or a diagnostic report; if the user says no, Wi‑Fi names are left out
/// and nothing is reported as a problem. Unlike other permissions it can't be reset with `tccutil`, so a "no" stays
/// until the user turns it on in System Settings → Privacy & Security → Location Services.
@MainActor
final class LocationAccess: NSObject, CLLocationManagerDelegate {
    static let shared = LocationAccess()

    private let manager = CLLocationManager()
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    private override init() {
        super.init()
        manager.delegate = self
    }

    /// True when Netfix may read Wi‑Fi names.
    static var allowed: Bool {
        switch CLLocationManager().authorizationStatus {
        case .authorizedAlways, .authorized: true
        default: false
        }
    }

    /// True when the user said no (or Location Services is off for the whole Mac).
    static var denied: Bool {
        let status = CLLocationManager().authorizationStatus
        return status == .denied || status == .restricted || !CLLocationManager.locationServicesEnabled()
    }

    /// Asks macOS's question if it hasn't been answered; returns whether Wi‑Fi names can be read. Gives up after a
    /// minute without an answer (the scan goes on without names).
    func request() async -> Bool {
        guard Bundle.main.bundleIdentifier != nil, CLLocationManager.locationServicesEnabled() else { return false }
        guard manager.authorizationStatus == .notDetermined else { return Self.allowed }
        return await withCheckedContinuation { continuation in
            waiting.append(continuation)
            if waiting.count == 1 { manager.requestWhenInUseAuthorization() }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(60))
                self.finish()
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            if manager.authorizationStatus != .notDetermined { self.finish() }
        }
    }

    private func finish() {
        let result = Self.allowed
        let continuations = waiting
        waiting = []
        continuations.forEach { $0.resume(returning: result) }
    }
}
