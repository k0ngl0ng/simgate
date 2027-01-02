import Foundation
import AVFoundation
#if canImport(LiveCommunicationKit)
import LiveCommunicationKit

/// System incoming-call UI through `LiveCommunicationKit` (iOS 17.4+).
///
/// iPhones sold in mainland China restrict CallKit VoIP reporting
/// (`unentitled`); Apple provides LiveCommunicationKit as the sanctioned
/// call-screen framework there (lock-screen banner, Dynamic Island, system
/// recents). `CallKitBridge` owns all call bookkeeping and creates this only
/// after CallKit refused a report with `unentitled` (or when forced), so the
/// rest of the app (`AppModel`, `CallAudio`) never learns which framework is
/// driving the system UI.
///
/// Behaviour mirrored from the CallKit path:
/// - `JoinConversationAction` = user answered in the system UI (the
///   conversation is fulfilled as connected and `CallKitBridge` records
///   "system answered" so CallAudio knows the system activated the session).
/// - `EndConversationAction` / mute / DTMF / pause arrive as delegate actions
///   and are forwarded to the same app callbacks.
/// - `reportNewIncomingConversation` is an async XPC call: an end that comes
///   in before it returns is buffered and replayed as soon as the
///   conversation exists (otherwise the system UI would ring forever).
@available(iOS 17.4, *)
final class LiveCommKitBridge: NSObject, ConversationManagerDelegate, @unchecked Sendable {
    var onAnswerUUID: ((UUID) -> Void)?
    var onEndUUID: ((UUID) -> Void)?
    var onMuteUUID: ((UUID, Bool) -> Void)?
    var onDTMFUUID: ((UUID, String) -> Void)?
    var onAudioActivate: ((AVAudioSession) -> Void)?
    var onAudioDeactivate: ((AVAudioSession) -> Void)?
    var onReset: (() -> Void)?

    private let manager: ConversationManager
    private let lock = NSLock()
    /// Conversations whose `reportNewIncomingConversation` is still in flight.
    private var reporting: Set<UUID> = []
    /// Ends that arrived while the report was still in flight.
    private var pendingEnd: [UUID: Conversation.EndedReason] = [:]

    override init() {
        let config = ConversationManager.Configuration(
            ringtoneName: nil,
            iconTemplateImageData: nil,
            maximumConversationGroups: 1,
            maximumConversationsPerConversationGroup: 1,
            includesConversationInRecents: true,
            supportsVideo: false,
            supportedHandleTypes: [.phoneNumber, .generic]
        )
        manager = ConversationManager(configuration: config)
        super.init()
        manager.delegate = self
    }

    /// Report an incoming call. `completion(nil)` means the system accepts
    /// the conversation (its UI is now up); any other result is a failure.
    func report(uuid: UUID, number: String, displayName: String, completion: @escaping (Error?) -> Void) {
        let handle = Handle(type: .phoneNumber, value: number, displayName: displayName)
        let update = Conversation.Update(
            localMember: nil,
            members: [handle],
            activeRemoteMembers: [handle],
            capabilities: [.playingTones, .pausing]
        )
        lock.lock()
        reporting.insert(uuid)
        lock.unlock()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.manager.reportNewIncomingConversation(uuid: uuid, update: update)
                self.lock.lock()
                self.reporting.remove(uuid)
                let early = self.pendingEnd.removeValue(forKey: uuid)
                self.lock.unlock()
                if let early,
                   let conversation = self.manager.conversations.first(where: { $0.uuid == uuid }) {
                    self.manager.reportConversationEvent(
                        .conversationEnded(Date(), reason: early), for: conversation)
                }
                completion(nil)
            } catch {
                self.lock.lock()
                self.reporting.remove(uuid)
                self.pendingEnd.removeValue(forKey: uuid)
                self.lock.unlock()
                completion(error)
            }
        }
    }

    /// Remove the conversation from the system UI. Buffered if the report is
    /// still awaiting its XPC reply.
    func end(uuid: UUID, reason: Conversation.EndedReason) {
        performOnMain { [weak self] in
            guard let self else { return }
            if let conversation = self.manager.conversations.first(where: { $0.uuid == uuid }) {
                self.lock.lock()
                self.pendingEnd.removeValue(forKey: uuid)
                self.lock.unlock()
                self.manager.reportConversationEvent(
                    .conversationEnded(Date(), reason: reason), for: conversation)
            } else {
                self.lock.lock()
                if self.reporting.contains(uuid) { self.pendingEnd[uuid] = reason }
                self.lock.unlock()
            }
        }
    }

    func invalidate() {
        manager.invalidate()
    }

    private func performOnMain(_ block: @escaping @Sendable () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    // MARK: - ConversationManagerDelegate

    func conversationManager(_ manager: ConversationManager, conversationChanged conversation: Conversation) {}

    func conversationManagerDidBegin(_ manager: ConversationManager) {}

    func conversationManagerDidReset(_ manager: ConversationManager) {
        lock.lock()
        reporting.removeAll()
        pendingEnd.removeAll()
        lock.unlock()
        onReset?()
    }

    func conversationManager(_ manager: ConversationManager, perform action: ConversationAction) {
        switch action {
        case let join as JoinConversationAction:
            join.fulfill(dateConnected: Date())
            onAnswerUUID?(join.conversationUUID)

        case let end as EndConversationAction:
            end.fulfill(dateEnded: Date())
            onEndUUID?(end.conversationUUID)

        case let mute as MuteConversationAction:
            mute.fulfill()
            onMuteUUID?(mute.conversationUUID, mute.isMuted)

        case let pause as PauseConversationAction:
            pause.fulfill()

        case let tone as PlayToneAction:
            tone.fulfill()
            onDTMFUUID?(tone.conversationUUID, tone.digits)

        default:
            action.fulfill()
        }
    }

    func conversationManager(_ manager: ConversationManager, timedOutPerforming action: ConversationAction) {
        action.fail()
    }

    func conversationManager(_ manager: ConversationManager, didActivate audioSession: AVAudioSession) {
        onAudioActivate?(audioSession)
    }

    func conversationManager(_ manager: ConversationManager, didDeactivate audioSession: AVAudioSession) {
        onAudioDeactivate?(audioSession)
    }
}
#endif
