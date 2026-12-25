import XCTest
@testable import Battery

/// #29 D5 (Cut D-2) — the concrete exception→banner mapping + arbitration for the popover root.
/// Verifies: silent when healthy; each exception maps to the right (severity, symbol, tint, action);
/// and the D5 single-slot priority (helper attention > power/limit exception > informational).
final class PopoverBannerMapperTests: XCTestCase {

    /// Mock differences, ruled by the owner 2026-12-25 ("recommended for both approved"; knowledge/35-mock-differences.html
    /// §1 B): a warning banner (the orange ⚠ family) sits on an orange-tinted fill; a note (neutral ⓘ) and the Low Power
    /// banner keep the grey group fill.
    func testOnlyAWarningBannerGetsTheOrangeFill() {
        let warnings: [(inout PopoverBannerInputs) -> Void] = [
            { $0.helperAttention = true; $0.helperMessage = "This copy of Battery can't run its energy helper." },
            { $0.setupRequired = true },
            { $0.chargeProblem = true; $0.chargeProblemMessage = "limit was changed outside the app" },
            { $0.autoEnergyHold = true },
        ]
        for set in warnings {
            var i = PopoverBannerInputs(); set(&i)
            XCTAssertEqual(PopoverBannerMapper.banner(for: i)?.isWarning, true, "\(i)")
        }
        var degraded = PopoverBannerInputs(); degraded.degraded = true
        XCTAssertEqual(PopoverBannerMapper.banner(for: degraded)?.isWarning, false)
        var lowPower = PopoverBannerInputs(); lowPower.lowPower = true
        XCTAssertEqual(PopoverBannerMapper.banner(for: lowPower)?.isWarning, false)
        var pauseInfo = PopoverBannerInputs(); pauseInfo.chargeProblem = true
        pauseInfo.chargeProblemMessage = ChargeStatusStrings.pauseRefusedDuringTopUp
        XCTAssertEqual(PopoverBannerMapper.banner(for: pauseInfo)?.isWarning, false, "the Pause refusal is a grey note (pick 5B)")
    }

    func testHealthyIsSilent() {
        XCTAssertNil(PopoverBannerMapper.banner(for: PopoverBannerInputs()))
    }

    func testLowPowerMapsToLeafYellowNoAction() {
        var i = PopoverBannerInputs(); i.lowPower = true
        let b = PopoverBannerMapper.banner(for: i)
        XCTAssertEqual(b?.severity, .exception)
        XCTAssertEqual(b?.symbol, "leaf.fill")
        XCTAssertEqual(b?.tint, .lowPower)
        XCTAssertNil(b?.action)   // informational — no trailing action
        XCTAssertEqual(b?.message, PopoverBannerStrings.lowPowerBatteryLow)
    }

    func testDegradedMapsToNeutralWithOpenGeneral() {
        var i = PopoverBannerInputs(); i.degraded = true
        let b = PopoverBannerMapper.banner(for: i)
        XCTAssertEqual(b?.severity, .exception)
        XCTAssertEqual(b?.tint, .neutral)
        XCTAssertEqual(b?.action, .openGeneral)   // D5-A3: charge-control family → Settings · General
    }

    func testSetupRequiredIsHelperAttention() {
        var i = PopoverBannerInputs(); i.setupRequired = true
        let b = PopoverBannerMapper.banner(for: i)
        XCTAssertEqual(b?.severity, .helperAttention)
        XCTAssertEqual(b?.action, .openGeneral)   // D5-A3: setup required → Settings · General
        XCTAssertEqual(b?.message, PopoverBannerStrings.setupRequired)
    }

    // MARK: - QA round 1, wave D, pick 1C: the whole banner is the button; VoiceOver says it opens Settings

    func testAClickableBannerSaysItOpensSettings() {
        for set in [{ (i: inout PopoverBannerInputs) in i.setupRequired = true },
                    { (i: inout PopoverBannerInputs) in i.degraded = true },
                    { (i: inout PopoverBannerInputs) in i.autoEnergyHold = true },
                    { (i: inout PopoverBannerInputs) in i.helperAttention = true; i.helperMessage = "x" }] {
            var i = PopoverBannerInputs(); set(&i)
            let b = PopoverBannerMapper.banner(for: i)
            XCTAssertNotNil(b?.action)
            XCTAssertEqual(b?.accessibilityHint, "Opens Settings")
        }
    }

    func testABannerWithNoActionIsNotAButton() {
        var i = PopoverBannerInputs(); i.lowPower = true
        XCTAssertNil(PopoverBannerMapper.banner(for: i)?.accessibilityHint)
    }

    // MARK: - QA round 1, wave D, pick 5B: a refused Pause is a grey info note with no button

    func testAPauseRefusalIsAGreyInfoNoteWithNoButton() {
        for message in [ChargeStatusStrings.pauseRefusedDuringTopUp, ChargeStatusStrings.pauseRefusedDuringTopUpNoCancel] {
            var i = PopoverBannerInputs(); i.chargeProblem = true; i.chargeProblemMessage = message
            let b = PopoverBannerMapper.banner(for: i)
            XCTAssertEqual(b?.message, message)
            XCTAssertEqual(b?.symbol, "info.circle.fill")
            XCTAssertEqual(b?.tint, .neutral)
            XCTAssertNil(b?.action, "Settings cannot cancel a Top Up")
            XCTAssertNil(b?.accessibilityHint)
        }
        var other = PopoverBannerInputs(); other.chargeProblem = true; other.chargeProblemMessage = "limit was changed outside the app"
        XCTAssertEqual(PopoverBannerMapper.banner(for: other)?.tint, .attention, "every other charge problem stays a warning")
        XCTAssertEqual(PopoverBannerMapper.banner(for: other)?.action, .openGeneral)
    }

    func testAPauseInfoNoteNeverTakesTheSlotFromAWarning() {
        // Wave D fix round 1 (review M-6): at equal rank the grey note yields to every warning.
        var held = PopoverBannerInputs()
        held.chargeProblem = true; held.chargeProblemMessage = ChargeStatusStrings.pauseRefusedDuringTopUp
        held.autoEnergyHold = true
        XCTAssertEqual(PopoverBannerMapper.banner(for: held)?.message, PopoverBannerStrings.autoEnergyHold)
        var lowPower = PopoverBannerInputs()
        lowPower.chargeProblem = true; lowPower.chargeProblemMessage = ChargeStatusStrings.pauseRefusedDuringTopUpNoCancel
        lowPower.lowPower = true
        XCTAssertEqual(PopoverBannerMapper.banner(for: lowPower)?.tint, .lowPower)
        var degraded = PopoverBannerInputs()
        degraded.chargeProblem = true; degraded.chargeProblemMessage = ChargeStatusStrings.pauseRefusedDuringTopUp
        degraded.degraded = true
        XCTAssertEqual(PopoverBannerMapper.banner(for: degraded)?.message, PopoverBannerStrings.degraded,
                       "the standing read-back note keeps its place too")
        var alone = PopoverBannerInputs()
        alone.chargeProblem = true; alone.chargeProblemMessage = ChargeStatusStrings.pauseRefusedDuringTopUp
        XCTAssertEqual(PopoverBannerMapper.banner(for: alone)?.message, ChargeStatusStrings.pauseRefusedDuringTopUp,
                       "alone it still shows")
        var fault = PopoverBannerInputs()
        fault.chargeProblem = true; fault.chargeProblemMessage = "limit was changed outside the app"
        fault.autoEnergyHold = true
        XCTAssertEqual(PopoverBannerMapper.banner(for: fault)?.message, "limit was changed outside the app",
                       "a real charge problem still outranks the holds")
    }

    func testTheBannerHoverCarriesTheHelperDetailWhenThereIsOne() {
        var stuck = PopoverBannerInputs()
        stuck.helperAttention = true
        stuck.helperMessage = HelperUIState.needsManualReset.guidance
        stuck.helperHover = HelperUIState.needsManualReset.hoverDetail
        let b = PopoverBannerMapper.banner(for: stuck)
        XCTAssertEqual(b?.message, "The energy helper is stuck. Restart your Mac, then open Battery again.")
        XCTAssertTrue(b?.hoverText.contains("sudo sfltool resetbtm") == true, b?.hoverText ?? "nil")
        var plain = PopoverBannerInputs(); plain.helperAttention = true; plain.helperMessage = "Approve the energy helper."
        XCTAssertEqual(PopoverBannerMapper.banner(for: plain)?.hoverText, "Approve the energy helper.",
                       "no detail: the hover is the sentence, as before")
    }

    func testHelperAttentionUsesInjectedMessageAndRoutesToGeneral() {
        var i = PopoverBannerInputs(); i.helperAttention = true; i.helperMessage = "Approve the energy helper."
        let b = PopoverBannerMapper.banner(for: i)
        XCTAssertEqual(b?.severity, .helperAttention)
        XCTAssertEqual(b?.message, "Approve the energy helper.")
        XCTAssertEqual(b?.action, .openGeneral)   // D5-A3: helper attention re-homed to Settings · General
    }

    func testAutoEnergyHoldUsesInjectedNoteAndRoutesToAutomation() {
        var i = PopoverBannerInputs(); i.autoEnergyHold = true; i.autoEnergyNote = "Low Power held (thermal)."
        let b = PopoverBannerMapper.banner(for: i)
        XCTAssertEqual(b?.severity, .exception)
        XCTAssertEqual(b?.symbol, "lock.fill")
        XCTAssertEqual(b?.message, "Low Power held (thermal).")
        XCTAssertEqual(b?.action, .openAutomation)   // D5-A3: auto-energy → Settings · Automation
    }

    func testAutoEnergyHoldFallsBackToDefaultNote() {
        var i = PopoverBannerInputs(); i.autoEnergyHold = true
        let b = PopoverBannerMapper.banner(for: i)
        XCTAssertEqual(b?.message, PopoverBannerStrings.autoEnergyHold)
    }

    func testHelperAttentionWinsOverExceptionAndInformational() {
        var i = PopoverBannerInputs()
        i.helperAttention = true; i.helperMessage = "helper"
        i.degraded = true          // exception tier
        i.lowPower = true          // exception tier
        let b = PopoverBannerMapper.banner(for: i)
        XCTAssertEqual(b?.severity, .helperAttention)   // single slot, highest wins
        XCTAssertEqual(b?.message, "helper")
    }

    func testHelperAttentionBeatsSetupOnTie() {
        var i = PopoverBannerInputs()
        i.helperAttention = true; i.helperMessage = "helper"
        i.setupRequired = true     // also helperAttention severity
        let b = PopoverBannerMapper.banner(for: i)
        XCTAssertEqual(b?.message, "helper")   // first-of-equal-severity (helper listed before setup)
    }

    func testExceptionBeatsNothingElse() {
        var i = PopoverBannerInputs(); i.degraded = true; i.lowPower = true
        let b = PopoverBannerMapper.banner(for: i)
        XCTAssertEqual(b?.severity, .exception)
        XCTAssertEqual(b?.tint, .neutral)   // degraded (first exception candidate) wins the tie
    }
}
