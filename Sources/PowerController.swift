import Foundation
import IOKit.pwr_mgt

enum PowerHoldMode: Int, Comparable {
    case none = 0
    case systemOnly = 1
    case displayAndSystem = 2

    static func < (lhs: PowerHoldMode, rhs: PowerHoldMode) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Owns the two IOPM assertions that keep the display and system awake.
final class PowerController {
    private var displayAssertionID: IOPMAssertionID = 0
    private var systemAssertionID: IOPMAssertionID = 0

    var isHeld: Bool {
        displayAssertionID != 0 || systemAssertionID != 0
    }

    private(set) var currentMode: PowerHoldMode = .none
    private(set) var currentReason: String?
    private(set) var lastError: String?

    func apply(shouldHold: Bool) {
        apply(
            mode: shouldHold ? .displayAndSystem : .none,
            reason: "ScreenStay: media is playing"
        )
    }

    func apply(mode: PowerHoldMode, reason: String) {
        guard mode != .none else {
            release()
            return
        }

        let needsDisplay = mode == .displayAndSystem
        let needsSystem = true
        let cfReason = reason as CFString
        let level = IOPMAssertionLevel(kIOPMAssertionLevelOn)

        var displayResult: IOReturn = kIOReturnSuccess
        var systemResult: IOReturn = kIOReturnSuccess

        // Acquire needed assertions before releasing unneeded ones so there is
        // never an unprotected gap during transitions.
        if needsSystem {
            if systemAssertionID == 0 {
                var id: IOPMAssertionID = 0
                systemResult = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                    level,
                    cfReason,
                    &id
                )
                if systemResult == kIOReturnSuccess {
                    systemAssertionID = id
                }
            } else if currentReason != reason {
                IOPMAssertionSetProperty(
                    systemAssertionID,
                    kIOPMAssertionNameKey as CFString,
                    cfReason
                )
            }
        }

        if needsDisplay {
            if displayAssertionID == 0 {
                var id: IOPMAssertionID = 0
                displayResult = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    level,
                    cfReason,
                    &id
                )
                if displayResult == kIOReturnSuccess {
                    displayAssertionID = id
                }
            } else if currentReason != reason {
                IOPMAssertionSetProperty(
                    displayAssertionID,
                    kIOPMAssertionNameKey as CFString,
                    cfReason
                )
            }
        } else if displayAssertionID != 0 {
            IOPMAssertionRelease(displayAssertionID)
            displayAssertionID = 0
        }

        if displayAssertionID != 0 {
            currentMode = .displayAndSystem
        } else if systemAssertionID != 0 {
            currentMode = .systemOnly
        } else {
            currentMode = .none
        }

        if !isHeld {
            currentReason = nil
            lastError = String(
                format: "电源断言创建失败（display 0x%08X, system 0x%08X）",
                displayResult,
                systemResult
            )
        } else {
            currentReason = reason
            lastError = nil
        }
    }

    func release() {
        if displayAssertionID != 0 {
            IOPMAssertionRelease(displayAssertionID)
            displayAssertionID = 0
        }
        if systemAssertionID != 0 {
            IOPMAssertionRelease(systemAssertionID)
            systemAssertionID = 0
        }
        currentMode = .none
        currentReason = nil
        lastError = nil
    }

    deinit {
        release()
    }
}
