import XCTest
@testable import SIMGatePolicy

final class CallAudioPolicyTests: XCTestCase {

    // MARK: - startSessionPlan

    func testStartSessionPlanCoversAllEightInputCombinations() {
        typealias P = CallAudioPolicy.StartSessionPlan
        let cases: [(engineRunning: Bool, callKitManaged: Bool, sessionIsVoice: Bool, expected: P)] = [
            // No running engine: build one. Only CallKit *and* an already-voice
            // session lets us skip setCategory (it would reset a live engine).
            (false, false, false, .configure),
            (false, false, true, .configure),
            (false, true, false, .configure),
            (false, true, true, .keepCallKitSession),
            // Prewarmed engine: never touch the session while CallKit owns it.
            (true, true, false, .leaveCallKit),
            (true, true, true, .leaveCallKit),
            // Owned by us: reactivate a voice session, reconfigure anything else.
            (true, false, false, .configure),
            (true, false, true, .reactivate),
        ]
        for c in cases {
            let plan = CallAudioPolicy.startSessionPlan(
                engineRunning: c.engineRunning,
                callKitManaged: c.callKitManaged,
                sessionIsVoice: c.sessionIsVoice)
            XCTAssertEqual(plan, c.expected,
                           "engine=\(c.engineRunning) ck=\(c.callKitManaged) voice=\(c.sessionIsVoice)")
        }
    }

    func testFreshCallResetsPerCallStateButRetryKeepsIt() {
        XCTAssertTrue(CallAudioPolicy.shouldResetPerCallState(sessionWanted: false))
        XCTAssertFalse(CallAudioPolicy.shouldResetPerCallState(sessionWanted: true))
    }

    func testOverrideToSpeakerFollowsWantedState() {
        XCTAssertFalse(CallAudioPolicy.overrideToSpeaker(speakerOn: false))
        XCTAssertTrue(CallAudioPolicy.overrideToSpeaker(speakerOn: true))
    }

    // MARK: - stopEngine deactivation

    func testDeactivateOnlyWhenNeitherCallKitNorPlaybackOwnsTheSession() {
        // Owned by CallKit or a CallKit call: never deactivate (would fight it).
        XCTAssertFalse(CallAudioPolicy.shouldDeactivateSession(
            callKitOwned: true, callKitManagesAnyCall: false, categoryIsPlayAndRecord: true))
        XCTAssertFalse(CallAudioPolicy.shouldDeactivateSession(
            callKitOwned: false, callKitManagesAnyCall: true, categoryIsPlayAndRecord: true))
        // Session no longer carries the call category: nothing to deactivate.
        XCTAssertFalse(CallAudioPolicy.shouldDeactivateSession(
            callKitOwned: false, callKitManagesAnyCall: false, categoryIsPlayAndRecord: false))
        XCTAssertTrue(CallAudioPolicy.shouldDeactivateSession(
            callKitOwned: false, callKitManagesAnyCall: false, categoryIsPlayAndRecord: true))
    }

    // MARK: - Route adoption from the system CallKit UI

    private func adopt(routeArmed: Bool = true,
                       callKitOwned: Bool = true,
                       sessionWanted: Bool = true,
                       enginePresent: Bool = true,
                       recovering: Bool = false,
                       ports: [CallAudioPolicy.RoutePort] = [.receiver],
                       current: Bool = false) -> Bool? {
        CallAudioPolicy.adoptedSpeakerFromSystemRoute(
            routeArmed: routeArmed, callKitOwned: callKitOwned,
            sessionWanted: sessionWanted, enginePresent: enginePresent,
            recovering: recovering, ports: ports, currentSpeakerOn: current)
    }

    func testAdoptsSpeakerFlipChosenBySystemCallUI() {
        // System UI switched receiver -> speaker while we thought receiver.
        XCTAssertEqual(adopt(ports: [.speaker], current: false), true)
        // System UI switched speaker -> receiver while we thought speaker.
        XCTAssertEqual(adopt(ports: [.receiver], current: true), false)
        // Already in sync: no state change (nil, not "same value").
        XCTAssertNil(adopt(ports: [.speaker], current: true))
        XCTAssertNil(adopt(ports: [.receiver], current: false))
    }

    func testRouteChangeIgnoredOutsideAnOwnedLiveCall() {
        // This is the cross-call speaker leak guard: a leftover speaker route
        // from the previous call arrives during teardown/startup (disarmed,
        // not owned by CallKit, session not wanted, or engine gone).
        XCTAssertNil(adopt(routeArmed: false, ports: [.speaker], current: false))
        XCTAssertNil(adopt(callKitOwned: false, ports: [.speaker], current: false))
        XCTAssertNil(adopt(sessionWanted: false, ports: [.speaker], current: false))
        XCTAssertNil(adopt(enginePresent: false, ports: [.speaker], current: false))
        XCTAssertNil(adopt(recovering: true, ports: [.speaker], current: false))
    }

    func testRouteChangeIgnoredForNonBuiltInRoutes() {
        XCTAssertNil(adopt(ports: []))
        XCTAssertNil(adopt(ports: [.speaker, .other], current: false))
        XCTAssertNil(adopt(ports: [.other], current: false))
        XCTAssertNil(adopt(ports: [.receiver, .other], current: true))
    }

    // MARK: - Speaker verification

    private func verify(generationMatches: Bool = true,
                        speakerWantedMatches: Bool = true,
                        enginePresent: Bool = true,
                        recovering: Bool = false,
                        ports: [CallAudioPolicy.RoutePort],
                        want: Bool,
                        repairs: Int) -> CallAudioPolicy.SpeakerVerifyDecision {
        CallAudioPolicy.speakerVerifyDecision(
            generationMatches: generationMatches, speakerWantedMatches: speakerWantedMatches,
            enginePresent: enginePresent, recovering: recovering, ports: ports,
            wantSpeaker: want, repairCount: repairs)
    }

    func testSpeakerVerifyMatchesAndMismatches() {
        XCTAssertEqual(verify(ports: [.speaker], want: true, repairs: 0), .ok)
        XCTAssertEqual(verify(ports: [.receiver], want: false, repairs: 0), .ok)
        XCTAssertEqual(verify(ports: [.receiver], want: true, repairs: 0), .repair)
        XCTAssertEqual(verify(ports: [.speaker], want: false, repairs: 1), .repair)
    }

    func testSpeakerVerifyRepairBudgetThenGiveUp() {
        XCTAssertEqual(verify(ports: [.receiver], want: true, repairs: CallAudioPolicy.maxSpeakerRepairs - 1), .repair)
        XCTAssertEqual(verify(ports: [.receiver], want: true, repairs: CallAudioPolicy.maxSpeakerRepairs), .giveUp)
        XCTAssertEqual(verify(ports: [.receiver], want: true, repairs: CallAudioPolicy.maxSpeakerRepairs + 3), .giveUp)
    }

    func testSpeakerVerifyIgnoresStaleOrInvalidChecks() {
        // A newer request superseded this delayed check, or the wanted state
        // changed / engine vanished / a repair is already running.
        XCTAssertEqual(verify(generationMatches: false, ports: [.receiver], want: true, repairs: 0), .ignore)
        XCTAssertEqual(verify(speakerWantedMatches: false, ports: [.receiver], want: true, repairs: 0), .ignore)
        XCTAssertEqual(verify(enginePresent: false, ports: [.receiver], want: true, repairs: 0), .ignore)
        XCTAssertEqual(verify(recovering: true, ports: [.receiver], want: true, repairs: 0), .ignore)
        // Headsets / Bluetooth: system route, not ours to verify.
        XCTAssertEqual(verify(ports: [.other], want: true, repairs: 0), .ignore)
        XCTAssertEqual(verify(ports: [], want: true, repairs: 0), .ignore)
    }

    // MARK: - CallKit ownership

    func testCallKitManagedRequiresReportedAndSystemAnswered() {
        XCTAssertFalse(CallAudioPolicy.isCallKitManaged(reported: false, systemAnswered: false))
        XCTAssertFalse(CallAudioPolicy.isCallKitManaged(reported: true, systemAnswered: false))
        XCTAssertFalse(CallAudioPolicy.isCallKitManaged(reported: false, systemAnswered: true))
        XCTAssertTrue(CallAudioPolicy.isCallKitManaged(reported: true, systemAnswered: true))
    }

    func testPendingReportEndedForInAppAnswerButAnsweredOneKept() {
        XCTAssertTrue(CallAudioPolicy.shouldEndPendingReportForInAppAnswer(reported: true, systemAnswered: false))
        XCTAssertFalse(CallAudioPolicy.shouldEndPendingReportForInAppAnswer(reported: true, systemAnswered: true))
        XCTAssertFalse(CallAudioPolicy.shouldEndPendingReportForInAppAnswer(reported: false, systemAnswered: false))
    }

    func testEnginePredatingCallKitActivationIsRebuilt() {
        XCTAssertTrue(CallAudioPolicy.shouldRebuildEngineAfterCallKitActivation(
            callKitActive: true, enginePresent: true, engineActivationSeq: 0, currentActivationCount: 1))
        XCTAssertFalse(CallAudioPolicy.shouldRebuildEngineAfterCallKitActivation(
            callKitActive: true, enginePresent: true, engineActivationSeq: 1, currentActivationCount: 1))
        XCTAssertFalse(CallAudioPolicy.shouldRebuildEngineAfterCallKitActivation(
            callKitActive: true, enginePresent: false, engineActivationSeq: 0, currentActivationCount: 1))
        XCTAssertFalse(CallAudioPolicy.shouldRebuildEngineAfterCallKitActivation(
            callKitActive: false, enginePresent: true, engineActivationSeq: 0, currentActivationCount: 1))
    }

    func testDidActivateOnlyReappliesCategoryWhenSomethingDrifted() {
        XCTAssertFalse(CallAudioPolicy.didActivateNeedsCategory(
            categoryIsPlayAndRecord: true, modeIsVoiceChat: true, allowBluetoothSet: true))
        XCTAssertTrue(CallAudioPolicy.didActivateNeedsCategory(
            categoryIsPlayAndRecord: false, modeIsVoiceChat: true, allowBluetoothSet: true))
        XCTAssertTrue(CallAudioPolicy.didActivateNeedsCategory(
            categoryIsPlayAndRecord: true, modeIsVoiceChat: false, allowBluetoothSet: true))
        XCTAssertTrue(CallAudioPolicy.didActivateNeedsCategory(
            categoryIsPlayAndRecord: true, modeIsVoiceChat: true, allowBluetoothSet: false))
    }

    // MARK: - CallKit error classification / unentitled latch

    func testIncomingCallErrorClassification() {
        let d = CallAudioPolicy.incomingCallErrorDomain
        XCTAssertEqual(CallAudioPolicy.classifyIncomingReportFailure(domain: d, code: 1), .unentitled)
        XCTAssertEqual(CallAudioPolicy.classifyIncomingReportFailure(domain: d, code: 2), .duplicateUUID)
        XCTAssertEqual(CallAudioPolicy.classifyIncomingReportFailure(domain: d, code: 3), .filteredByDoNotDisturb)
        XCTAssertEqual(CallAudioPolicy.classifyIncomingReportFailure(domain: d, code: 4), .filteredByBlockList)
        XCTAssertEqual(CallAudioPolicy.classifyIncomingReportFailure(domain: d, code: 0), .other)
        XCTAssertEqual(CallAudioPolicy.classifyIncomingReportFailure(domain: d, code: 99), .other)
        // Some other domain with the same numeric code (e.g. transaction
        // errors) must not be mistaken for incomingcall's unentitled.
        XCTAssertEqual(CallAudioPolicy.classifyIncomingReportFailure(
            domain: "com.apple.CallKit.error.requesttransaction", code: 1), .other)
        XCTAssertEqual(CallAudioPolicy.classifyIncomingReportFailure(domain: "NSCocoaErrorDomain", code: 1), .other)
    }

    func testOnlyUnentitledIsLatched() {
        XCTAssertTrue(CallAudioPolicy.shouldLatchCallKitUnavailable(.unentitled))
        // Transient failures must let the next call try CallKit again.
        XCTAssertFalse(CallAudioPolicy.shouldLatchCallKitUnavailable(.duplicateUUID))
        XCTAssertFalse(CallAudioPolicy.shouldLatchCallKitUnavailable(.filteredByDoNotDisturb))
        XCTAssertFalse(CallAudioPolicy.shouldLatchCallKitUnavailable(.filteredByBlockList))
        XCTAssertFalse(CallAudioPolicy.shouldLatchCallKitUnavailable(.other))
    }

    func testUnavailableStampIsScopedToVersionAndBuild() {
        let a = CallAudioPolicy.callKitUnavailableStamp(version: "0.9.18", build: "70")
        let b = CallAudioPolicy.callKitUnavailableStamp(version: "0.9.18", build: "71")
        let c = CallAudioPolicy.callKitUnavailableStamp(version: "0.9.19", build: "70")
        XCTAssertEqual(a, "0.9.18(70)")
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a, c)
    }

    // MARK: - System call UI backend (LiveCommunicationKit fallback)

    func testResolvedBackendHonoursPreferenceAndRestriction() {
        func r(_ pref: CallAudioPolicy.CallUIPreference,
               restricted: Bool,
               supported: Bool) -> CallAudioPolicy.SystemCallBackend {
            CallAudioPolicy.resolvedBackend(preference: pref,
                                            callKitRestricted: restricted,
                                            supportsLiveCommunicationKit: supported)
        }
        XCTAssertEqual(r(.auto, restricted: false, supported: true), .callKit)
        XCTAssertEqual(r(.auto, restricted: true, supported: true), .liveCommunicationKit)
        // Without the framework a restriction cannot switch backends.
        XCTAssertEqual(r(.auto, restricted: true, supported: false), .callKit)
        // A forced CallKit preference is never overridden by the restriction.
        XCTAssertEqual(r(.callKit, restricted: true, supported: true), .callKit)
        XCTAssertEqual(r(.liveCommunicationKit, restricted: false, supported: true), .liveCommunicationKit)
        // Forced LCK on a system without it falls back to CallKit.
        XCTAssertEqual(r(.liveCommunicationKit, restricted: false, supported: false), .callKit)
    }

    func testIncomingFailureActionFallsBackToLiveCommunicationKitOnlyWhenPossible() {
        typealias A = CallAudioPolicy.IncomingFailureAction
        // Function values are called positionally (no argument labels).
        let a = CallAudioPolicy.incomingFailureAction
        func act(_ kind: CallAudioPolicy.CallKitIncomingError,
                 _ pref: CallAudioPolicy.CallUIPreference,
                 _ supported: Bool) -> A {
            a(kind, pref, supported)
        }
        // unentitled + LCK available: re-report the same call through LCK.
        XCTAssertEqual(act(.unentitled, .auto, true), .fallbackToLiveCommunicationKit)
        XCTAssertEqual(act(.unentitled, .liveCommunicationKit, true), .fallbackToLiveCommunicationKit)
        // No LCK (or CallKit forced): latch the local fallback for this build.
        XCTAssertEqual(act(.unentitled, .auto, false), .latchUnavailable)
        XCTAssertEqual(act(.unentitled, .liveCommunicationKit, false), .latchUnavailable)
        XCTAssertEqual(act(.unentitled, .callKit, true), .latchUnavailable)
        // Transient / other failures never fall back and never latch.
        let transient: [CallAudioPolicy.CallKitIncomingError] = [.duplicateUUID, .filteredByDoNotDisturb, .filteredByBlockList, .other]
        for kind in transient {
            XCTAssertEqual(act(kind, .auto, true), .giveUp)
            XCTAssertEqual(act(kind, .auto, false), .giveUp)
            XCTAssertEqual(act(kind, .liveCommunicationKit, true), .giveUp)
        }
    }

    func testSystemCallUIDefaultIsOnForMainlandOnlyWithLiveCommunicationKit() {
        XCTAssertTrue(CallAudioPolicy.shouldDefaultSystemCallUI(region: "US", supportsLiveCommunicationKit: false))
        XCTAssertTrue(CallAudioPolicy.shouldDefaultSystemCallUI(region: "US", supportsLiveCommunicationKit: true))
        XCTAssertTrue(CallAudioPolicy.shouldDefaultSystemCallUI(region: "CN", supportsLiveCommunicationKit: true))
        XCTAssertTrue(CallAudioPolicy.shouldDefaultSystemCallUI(region: "cn", supportsLiveCommunicationKit: true))
        XCTAssertFalse(CallAudioPolicy.shouldDefaultSystemCallUI(region: "CN", supportsLiveCommunicationKit: false))
    }

    func testBackendLabels() {
        XCTAssertEqual(CallAudioPolicy.SystemCallBackend.callKit.label, "CallKit")
        XCTAssertEqual(CallAudioPolicy.SystemCallBackend.liveCommunicationKit.label, "LiveCommunicationKit")
        XCTAssertEqual(CallAudioPolicy.CallUIPreference.auto.rawValue, "auto")
    }
}
