import Foundation
import IOKit.pwr_mgt

/// Holds a macOS `IOPMAssertion` preventing idle display sleep during unattended full-vault exports,
/// and guarantees release on stop, pause, or deallocation.
@MainActor
public final class SleepPreventer {
    private var assertionID: IOPMAssertionID = 0
    private var isHolding = false

    public init() {}

    deinit {
        if isHolding {
            IOPMAssertionRelease(assertionID)
        }
    }

    public func begin(reason: String = "WeChat Vault 正在执行本地全量合规导出") {
        guard !isHolding else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        if result == kIOReturnSuccess {
            assertionID = id
            isHolding = true
        }
    }

    public func end() {
        guard isHolding else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        isHolding = false
    }
}
