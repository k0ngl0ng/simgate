import Foundation

/// Pure decision logic behind SIMGate's call-audio session/route handling and
/// the CallKit fallback rules.
///
/// `CallAudio` and `CallKitBridge` used to decide these things inline, spread
/// over dozens of mutable runtime flags (`callKitOwned`, `sessionWanted`,
/// `routeSyncArmed`, `speakerRequestGen`, `recovering`, ...). A wrong branch
/// there only shows up on a real device call — e.g. a speaker choice leaking
/// into the next call, or a stale CallKit route flip flipping `speakerOn`
/// during teardown. The rules live here as side-effect free functions so they
/// can be table-tested without AVFoundation / CallKit (`ios/Package.swift`,
/// `swift test`); the runtime classes only map their state in and act on the
/// returned decision.
enum CallAudioPolicy {

    // MARK: - Session setup when a call starts

    /// What `CallAudio.start()` should do with the shared audio session.
    enum StartSessionPlan: Equatable {
        /// CallKit owns an already-voice session: re-assert active only, never
        /// re-apply `setCategory` (it resets the I/O of a running engine).
        case keepCallKitSession
        /// Full `configureSession()` (category + active + output override).
        case configure
        /// Prewarmed engine on a voice session: `setActive(true)`, reconfigure
        /// only if that throws.
        case reactivate
        /// Prewarmed engine owned by CallKit: leave the session untouched.
        case leaveCallKit
    }

    /// - Parameters:
    ///   - engineRunning: an engine exists AND reports `isRunning` (prewarmed
    ///     or built by a previous attempt).
    ///   - callKitManaged: CallKit reported the call AND the user answered it
    ///     from the system UI.
    ///   - sessionIsVoice: category is `.playAndRecord` and mode `.voiceChat`.
    static func startSessionPlan(engineRunning: Bool,
                                 callKitManaged: Bool,
                                 sessionIsVoice: Bool) -> StartSessionPlan {
        if !engineRunning {
            if callKitManaged {
                return sessionIsVoice ? .keepCallKitSession : .configure
            }
            return .configure
        }
        if callKitManaged { return .leaveCallKit }
        return sessionIsVoice ? .reactivate : .configure
    }

    /// A fresh call must never inherit the previous call's speaker choice.
    /// `sessionWanted` is true only when audio is already coming up for this
    /// call (a retry after 501), in which case the choice must survive.
    static func shouldResetPerCallState(sessionWanted: Bool) -> Bool {
        !sessionWanted
    }

    /// Whether `configureSession()` / CallKit `didActivate` should override
    /// the output port to the built-in speaker (true) or to the default
    /// receiver (false). Re-asserting it on every configure is what keeps a
    /// leftover `.speaker` route from a previous call out of a new call.
    static func overrideToSpeaker(speakerOn: Bool) -> Bool {
        speakerOn
    }

    /// `stopEngine()` may deactivate the session only when neither this call
    /// nor any remaining CallKit call owns it; otherwise our deactivation
    /// fights CallKit and produces '!int' activation loops.
    static func shouldDeactivateSession(callKitOwned: Bool,
                                        callKitManagesAnyCall: Bool,
                                        categoryIsPlayAndRecord: Bool) -> Bool {
        !callKitOwned && !callKitManagesAnyCall && categoryIsPlayAndRecord
    }

    // MARK: - Output route

    /// Coarse classification of an output port for the built-in route rules.
    enum RoutePort: Equatable {
        case receiver
        case speaker
        case other
    }

    /// True when every port is a built-in earpiece / speaker (so "speaker on"
    /// is well defined). Empty or headset / Bluetooth / AirPlay routes are
    /// left to the system.
    static func isBuiltInRoute(_ ports: [RoutePort]) -> Bool {
        !ports.isEmpty && ports.allSatisfy { $0 == .receiver || $0 == .speaker }
    }

    /// Adopt the output route chosen by the system CallKit in-call UI.
    ///
    /// Its speaker button flips the shared AVAudioSession route without a
    /// CXProviderDelegate callback, so `routeChangeNotification` is the only
    /// signal. Returns the new `speakerOn` value when it should change, or
    /// `nil` when the change must be ignored:
    /// - only while a call we own through CallKit is live (`routeArmed`,
    ///   `callKitOwned`, `sessionWanted`, engine present) and no repair is in
    ///   progress;
    /// - only for pure built-in receiver/speaker routes;
    /// - never during teardown / startup, where a leftover `.speaker` route
    ///   from the previous call would latch `speakerOn = true` for the next.
    static func adoptedSpeakerFromSystemRoute(routeArmed: Bool,
                                              callKitOwned: Bool,
                                              sessionWanted: Bool,
                                              enginePresent: Bool,
                                              recovering: Bool,
                                              ports: [RoutePort],
                                              currentSpeakerOn: Bool) -> Bool? {
        guard routeArmed, callKitOwned, sessionWanted, enginePresent, !recovering else {
            return nil
        }
        guard isBuiltInRoute(ports) else { return nil }
        let actual = ports.contains(.speaker)
        return actual == currentSpeakerOn ? nil : actual
    }

    // MARK: - Speaker verification after applying a route

    /// Outcome of a delayed "did the route actually move?" check.
    enum SpeakerVerifyDecision: Equatable {
        /// The check is stale or not applicable — do nothing.
        case ignore
        /// The built-in route matches the wanted speaker state.
        case ok
        /// The route disagrees and a repair is still allowed.
        case repair
        /// The route disagrees after the repair budget is spent.
        case giveUp
    }

    static let maxSpeakerRepairs = 4

    static func speakerVerifyDecision(generationMatches: Bool,
                                      speakerWantedMatches: Bool,
                                      enginePresent: Bool,
                                      recovering: Bool,
                                      ports: [RoutePort],
                                      wantSpeaker: Bool,
                                      repairCount: Int,
                                      maxRepairs: Int = CallAudioPolicy.maxSpeakerRepairs) -> SpeakerVerifyDecision {
        guard generationMatches, speakerWantedMatches, enginePresent, !recovering else {
            return .ignore
        }
        guard isBuiltInRoute(ports) else { return .ignore }
        if ports.contains(.speaker) == wantSpeaker { return .ok }
        return repairCount < maxRepairs ? .repair : .giveUp
    }

    // MARK: - CallKit call ownership

    /// CallKit is "managing" the call only when the report exists AND the user
    /// answered from the system UI. A pending (never answered) report will
    /// never activate the session for us.
    static func isCallKitManaged(reported: Bool, systemAnswered: Bool) -> Bool {
        reported && systemAnswered
    }

    /// A pending report is ended before taking the session over ourselves;
    /// an answered one must be left to CallKit.
    static func shouldEndPendingReportForInAppAnswer(reported: Bool,
                                                     systemAnswered: Bool) -> Bool {
        reported && !systemAnswered
    }

    /// An engine built before CallKit's latest `didActivate` survived the
    /// category change with dead I/O (input tap silent for the whole call);
    /// it must be rebuilt on the settled session.
    static func shouldRebuildEngineAfterCallKitActivation(callKitActive: Bool,
                                                          enginePresent: Bool,
                                                          engineActivationSeq: Int,
                                                          currentActivationCount: Int) -> Bool {
        callKitActive && enginePresent && engineActivationSeq < currentActivationCount
    }

    /// `didActivate` re-applies the voice category only when something drifted
    /// (e.g. a ringer / keep-alive switched the session to `.playback`).
    static func didActivateNeedsCategory(categoryIsPlayAndRecord: Bool,
                                         modeIsVoiceChat: Bool,
                                         allowBluetoothSet: Bool) -> Bool {
        !(categoryIsPlayAndRecord && modeIsVoiceChat && allowBluetoothSet)
    }

    // MARK: - CallKit failures and degradation

    /// Classification of a `reportNewIncomingCall` failure.
    enum CallKitIncomingError: Equatable {
        /// CallKit VoIP reporting is not permitted for this app (missing
        /// entitlement, restricted region / policy). Retrying until the app
        /// changes cannot help; fall back to the local ringer + notifications
        /// and remember the decision.
        case unentitled
        /// The same UUID was already reported; harmless, the system UI for it
        /// is already up.
        case duplicateUUID
        case filteredByDoNotDisturb
        case filteredByBlockList
        case other
    }

    /// `CXErrorDomainIncomingCall` = `com.apple.CallKit.error.incomingcall`;
    /// codes follow `CXErrorCodeIncomingCallError`.
    static let incomingCallErrorDomain = "com.apple.CallKit.error.incomingcall"

    static func classifyIncomingReportFailure(domain: String, code: Int) -> CallKitIncomingError {
        guard domain == incomingCallErrorDomain else { return .other }
        switch code {
        case 1: return .unentitled
        case 2: return .duplicateUUID
        case 3: return .filteredByDoNotDisturb
        case 4: return .filteredByBlockList
        default: return .other
        }
    }

    /// Only "not entitled" is worth latching across incoming calls. Transient
    /// failures (Do Not Disturb, call in progress, etc.) must let the next
    /// call try CallKit again.
    static func shouldLatchCallKitUnavailable(_ error: CallKitIncomingError) -> Bool {
        error == .unentitled
    }

    /// Stamp tying the latched "CallKit unavailable" decision to one app
    /// build. A new version/build gets a fresh attempt automatically.
    static func callKitUnavailableStamp(version: String, build: String) -> String {
        "\(version)(\(build))"
    }

    // MARK: - System incoming-call UI backend (CallKit / LiveCommunicationKit)

    /// Which framework presents the system incoming-call UI. `auto` picks
    /// CallKit until the device refuses it with `unentitled`, then sticks to
    /// LiveCommunicationKit (iOS 17.4+, the framework Apple provides for
    /// iPhones sold in mainland China where CallKit VoIP reporting is
    /// restricted).
    enum CallUIPreference: String, Equatable {
        case auto
        case callKit
        case liveCommunicationKit
    }

    enum SystemCallBackend: String, Equatable {
        case callKit
        case liveCommunicationKit

        var label: String {
            switch self {
            case .callKit: return "CallKit"
            case .liveCommunicationKit: return "LiveCommunicationKit"
            }
        }
    }

    /// What the next incoming report should use.
    /// - `callKitRestricted`: a previous CallKit report was refused with
    ///   `unentitled` and LiveCommunicationKit accepted the same call.
    /// - `supportsLiveCommunicationKit`: runtime availability of the
    ///   framework (iOS 17.4+ and compiled with the LiveCommunicationKit SDK).
    static func resolvedBackend(preference: CallUIPreference,
                                callKitRestricted: Bool,
                                supportsLiveCommunicationKit: Bool) -> SystemCallBackend {
        switch preference {
        case .callKit:
            return .callKit
        case .liveCommunicationKit:
            return supportsLiveCommunicationKit ? .liveCommunicationKit : .callKit
        case .auto:
            if callKitRestricted && supportsLiveCommunicationKit { return .liveCommunicationKit }
            return .callKit
        }
    }

    /// What to do after `reportNewIncomingCall` failed.
    enum IncomingFailureAction: Equatable {
        /// CallKit refused with `unentitled`: re-report the same call through
        /// LiveCommunicationKit and remember the restriction if it accepts.
        case fallbackToLiveCommunicationKit
        /// No system fallback left: latch "system incoming UI unavailable"
        /// for this build and use the in-app ringer + notifications.
        case latchUnavailable
        /// Transient failure (DND, blocklist, unknown): try CallKit again next time.
        case giveUp
    }

    /// Only `unentitled` falls back or latches. A duplicated UUID is handled
    /// by the bridge as accepted; other errors are transient.
    static func incomingFailureAction(kind: CallKitIncomingError,
                                      preference: CallUIPreference,
                                      supportsLiveCommunicationKit: Bool) -> IncomingFailureAction {
        guard kind == .unentitled else { return .giveUp }
        switch preference {
        case .callKit:
            return .latchUnavailable
        case .auto, .liveCommunicationKit:
            return supportsLiveCommunicationKit ? .fallbackToLiveCommunicationKit : .latchUnavailable
        }
    }

    /// Default for "后台来电使用系统界面" before the user has chosen:
    /// outside mainland China always on; in mainland China (CH/A) only when
    /// LiveCommunicationKit is available as the call-screen backend, because
    /// CallKit VoIP reporting is restricted there.
    static func shouldDefaultSystemCallUI(region: String,
                                          supportsLiveCommunicationKit: Bool) -> Bool {
        region.uppercased() != "CN" || supportsLiveCommunicationKit
    }
}
