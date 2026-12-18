import Foundation
import IOKit.pwr_mgt
import IOKit.ps

/// Keeps the Mac from idle-sleeping while the band is connected and the Mac is on mains power,
/// so live heart rate keeps arriving overnight. The screen can still turn off; closing the lid
/// still sleeps the Mac. On battery the Mac sleeps as usual (the band keeps its own 5-minute log).
final class KeepAwake {
    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?
    private let log: (String) -> Void
    var bandConnected = false { didSet { update() } }

    init(log: @escaping (String) -> Void) {
        self.log = log
        // Power source changes are rare; checking every 30 s is plenty and avoids C callbacks.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.update() }
    }

    static var onMains: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return (type as String) == kIOPMACPowerKey
    }

    var isHolding: Bool { assertion != 0 }

    func update() {
        let want = bandConnected && Self.onMains
        if want && assertion == 0 {
            var id: IOPMAssertionID = 0
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "Pebble Connect: live heart rate while plugged in" as CFString, &id)
            if r == kIOReturnSuccess { assertion = id; log("  keeping the Mac awake (plugged in, band connected)") }
            else { log("  could not keep the Mac awake (error \(r))") }
        } else if !want && assertion != 0 {
            IOPMAssertionRelease(assertion); assertion = 0
            log("  letting the Mac sleep normally (\(bandConnected ? "on battery" : "band disconnected"))")
        }
    }

    deinit { if assertion != 0 { IOPMAssertionRelease(assertion) } }
}
