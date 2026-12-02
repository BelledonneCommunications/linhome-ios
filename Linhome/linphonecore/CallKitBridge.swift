/*
 * Copyright (c) 2010-2026 Belledonne Communications SARL.
 *
 * This file is part of linhome
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */

import UIKit
import CallKit
import AVFoundation
import linphonesw

final class CallKitBridge: NSObject {

	static let it = CallKitBridge()

	let microphoneMuted = MutableLiveData<Bool>()

	private final class Session {
		let uuid = UUID()
		let call: Call
		let incoming: Bool
		var reported: Bool
		var answerWanted = false
		var connected = false
		var endReason: CXCallEndedReason?

		init(call: Call, incoming: Bool) {
			self.call = call
			self.incoming = incoming
			self.reported = !incoming
		}
	}

	private static let ringingStates: [Call.State] = [.PushIncomingReceived, .IncomingReceived, .IncomingEarlyMedia]
	private static let answerableStates: [Call.State] = [.IncomingReceived, .IncomingEarlyMedia]

	private let provider: CXProvider
	private let controller = CXCallController()
	private var sessions: [Session] = []
	private var ownCallUUIDs = Set<UUID>()
	private var coreDelegate: CoreDelegateStub?
	private var handledCallSinceIdle = false

	private override init() {
		provider = CXProvider(configuration: CallKitBridge.makeConfiguration())
		super.init()
		provider.setDelegate(self, queue: .main)
	}

	private static func makeConfiguration() -> CXProviderConfiguration {
		let configuration = CXProviderConfiguration()
		configuration.supportsVideo = true
		configuration.maximumCallGroups = 1
		configuration.maximumCallsPerCallGroup = 1
		configuration.supportedHandleTypes = [.generic]
		configuration.includesCallsInRecents = false
		if Bundle.main.path(forResource: "bell", ofType: "caf") != nil {
			configuration.ringtoneSound = "bell.caf"
		}
		return configuration
	}

	func attach(to core: Core) {
		guard coreDelegate == nil else {
			return
		}
		let delegate = CoreDelegateStub(
			onPushNotificationReceived: { [weak self] core, payload in
				self?.onPushNotificationReceived(core: core, payload: payload)
			},
			onCallStateChanged: { [weak self] core, call, state, _ in
				self?.onCallStateChanged(core: core, call: call, state: state)
			},
			onLastCallEnded: { [weak self] core in
				self?.onLastCallEnded(core: core)
			},
			onAccountRegistrationStateChanged: { [weak self] core, _, _, _ in
				self?.forgetVoipRegistrationIfCleared(core: core)
			}
		)
		coreDelegate = delegate
		core.addDelegate(delegate: delegate)
		core.callkitEnabled = CorePreferences.them.callKitEnabled
	}

	func setEnabled(_ enabled: Bool) {
		guard CorePreferences.them.callKitEnabled != enabled else {
			return
		}
		CorePreferences.them.callKitEnabled = enabled
		let core = Core.get()
		if core.callsNb == 0 {
			core.callkitEnabled = enabled
		}
		core.accountList.forEach { $0.configurePushNotificationParameters() }
		Log.info("[CallKit] option \(enabled ? "enabled" : "disabled")")
	}

	func requestAnswer(_ call: Call) -> Bool {
		guard let session = session(for: call) else {
			return false
		}
		guard session.reported else {
			session.answerWanted = true
			return true
		}
		request(CXAnswerCallAction(call: session.uuid)) { [weak self] in
			self?.answerOrAbandon(session)
		}
		return true
	}

	func requestEnd(_ call: Call) -> Bool {
		guard let session = session(for: call) else {
			return false
		}
		guard session.reported else {
			hangUp(session.call)
			return true
		}
		request(CXEndCallAction(call: session.uuid)) { [weak self] in
			guard let self = self else {
				return
			}
			self.remove(session)
			self.hangUp(session.call)
			self.provider.reportCall(with: session.uuid, endedAt: Date(), reason: .remoteEnded)
		}
		return true
	}

	func requestMute(_ call: Call, muted: Bool) -> Bool {
		guard let session = session(for: call), session.reported else {
			return false
		}
		request(CXSetMutedCallAction(call: session.uuid, muted: muted)) { [weak self] in
			self?.applyMute(muted)
		}
		return true
	}

	private func onCallStateChanged(core: Core, call: Call, state: Call.State) {
		switch state {
		case .PushIncomingReceived:
			if session(for: call) == nil {
				reportIncoming(core: core, call: call)
			}
		case .IncomingReceived:
			if let session = session(for: call) {
				refresh(session)
				if session.answerWanted {
					DispatchQueue.main.async { [weak self] in
						self?.answerOrAbandon(session)
					}
				}
			} else if core.callsNb <= 1 {
				if CorePreferences.them.callKitEnabled {
					reportIncoming(core: core, call: call)
				} else {
					core.callkitEnabled = false
				}
			}
		case .OutgoingInit:
			if core.callsNb <= 1 {
				if CorePreferences.them.callKitEnabled {
					startOutgoing(core: core, call: call)
				} else {
					core.callkitEnabled = false
				}
			}
		case .OutgoingProgress:
			if let session = session(for: call), !session.incoming, !session.connected {
				provider.reportOutgoingCall(with: session.uuid, startedConnectingAt: nil)
			}
		case .Connected, .StreamsRunning:
			if let session = session(for: call), !session.connected {
				session.connected = true
				if !session.incoming {
					provider.reportOutgoingCall(with: session.uuid, connectedAt: nil)
				}
			}
		case .End, .Error, .Released:
			if let session = session(for: call) {
				finish(session, reason: endReason(for: session, state: state))
			}
		default:
			break
		}
	}

	private func onPushNotificationReceived(core: Core, payload: String) {
		guard let callId = CallKitBridge.callId(fromPayload: payload), let call = core.getCallByCallid(callId: callId) else {
			return
		}
		if let tracked = sessions.first(where: { $0.call === call }) {
			if tracked.reported && tracked.endReason == nil {
				provider.reportNewIncomingCall(with: tracked.uuid, update: update(for: call)) { _ in }
			}
		} else if CallKitBridge.ringingStates.contains(call.state) {
			reportIncoming(core: core, call: call)
		} else {
			reportAndDismiss(reason: .unanswered)
		}
	}

	private static func callId(fromPayload payload: String) -> String? {
		guard let data = payload.data(using: .utf8),
			let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			let aps = json["aps"] as? [String: Any],
			let callId = aps["call-id"] as? String, !callId.isEmpty else {
			return nil
		}
		return callId
	}

	private func reportAndDismiss(reason: CXCallEndedReason) {
		let uuid = UUID()
		ownCallUUIDs.insert(uuid)
		let update = CXCallUpdate()
		update.remoteHandle = CXHandle(type: .generic, value: Texts.appName)
		update.localizedCallerName = Texts.get("notif_incoming_call")
		Log.warn("[CallKit] VoIP push without a ringing call, reporting and dismissing \(uuid)")
		provider.reportNewIncomingCall(with: uuid, update: update) { [weak self] error in
			guard error == nil else {
				return
			}
			DispatchQueue.main.async {
				self?.provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
			}
		}
	}

	private func reportIncoming(core: Core, call: Call) {
		if core.callsNb <= 1 {
			core.callkitEnabled = true
		}
		handledCallSinceIdle = true
		let session = Session(call: call, incoming: true)
		sessions.append(session)
		ownCallUUIDs.insert(session.uuid)
		Log.info("[CallKit] reporting incoming call \(call.callLog?.callId ?? "") as \(session.uuid)")
		provider.reportNewIncomingCall(with: session.uuid, update: update(for: call)) { [weak self] error in
			DispatchQueue.main.async {
				self?.didReportIncoming(session, error: error)
			}
		}
	}

	private func didReportIncoming(_ session: Session, error: Error?) {
		if let error = error {
			Log.warn("[CallKit] incoming call \(session.uuid) rejected by the system: \(error.localizedDescription)")
			remove(session)
			guard session.endReason == nil, CallKitBridge.ringingStates.contains(session.call.state) else {
				return
			}
			let code = (error as NSError).code
			let reason: Reason = code == CXErrorCodeIncomingCallError.filteredByBlockList.rawValue ? .Declined : .Busy
			try? session.call.decline(reason: reason)
			return
		}
		session.reported = true
		if let reason = session.endReason {
			remove(session)
			provider.reportCall(with: session.uuid, endedAt: Date(), reason: reason)
			return
		}
		refresh(session)
		if session.answerWanted {
			request(CXAnswerCallAction(call: session.uuid)) { [weak self] in
				self?.answerOrAbandon(session)
			}
		}
	}

	private func startOutgoing(core: Core, call: Call) {
		core.callkitEnabled = true
		handledCallSinceIdle = true
		let session = Session(call: call, incoming: false)
		sessions.append(session)
		ownCallUUIDs.insert(session.uuid)
		let action = CXStartCallAction(call: session.uuid, handle: handle(for: call))
		action.isVideo = call.params?.videoEnabled ?? false
		request(action) { [weak self] in
			guard let self = self else {
				return
			}
			Log.warn("[CallKit] outgoing call not reported, falling back to in-app audio handling")
			self.remove(session)
			if Core.get().callsNb <= 1 {
				Core.get().callkitEnabled = false
			}
		}
	}

	private func refresh(_ session: Session) {
		guard session.reported, session.endReason == nil else {
			return
		}
		provider.reportCall(with: session.uuid, updated: update(for: session.call))
	}

	private func answer(_ session: Session) -> Bool {
		guard session.endReason == nil else {
			return true
		}
		guard CallKitBridge.answerableStates.contains(session.call.state) else {
			session.answerWanted = session.call.state == .PushIncomingReceived
			return session.answerWanted
		}
		session.answerWanted = false
		Core.get().configureAudioSession()
		return session.call.extendedAccept(core: Core.get())
	}

	private func answerOrAbandon(_ session: Session) {
		if !answer(session) {
			abandon(session)
		}
	}

	private func abandon(_ session: Session) {
		Log.error("[CallKit] unable to answer call \(session.uuid), ending it")
		session.answerWanted = false
		finish(session, reason: .failed)
		hangUp(session.call)
	}

	private func hangUp(_ call: Call) {
		if CallKitBridge.ringingStates.contains(call.state) {
			try? call.decline(reason: .Declined)
		} else if ![Call.State.End, .Released, .Error].contains(call.state) {
			try? call.terminate()
		}
	}

	private func applyMute(_ muted: Bool) {
		Core.get().micEnabled = !muted
		microphoneMuted.value = muted
	}

	private func finish(_ session: Session, reason: CXCallEndedReason) {
		guard session.endReason == nil else {
			return
		}
		session.endReason = reason
		guard session.reported else {
			return
		}
		remove(session)
		Log.info("[CallKit] call \(session.uuid) ended, reason \(reason.rawValue)")
		provider.reportCall(with: session.uuid, endedAt: Date(), reason: reason)
	}

	private func endReason(for session: Session, state: Call.State) -> CXCallEndedReason {
		switch session.call.callLog?.status {
		case .AcceptedElsewhere:
			return .answeredElsewhere
		case .DeclinedElsewhere:
			return .declinedElsewhere
		default:
			break
		}
		if state == .Error {
			return .failed
		}
		return session.incoming && !session.connected ? .unanswered : .remoteEnded
	}

	private func onLastCallEnded(core: Core) {
		guard handledCallSinceIdle else {
			return
		}
		handledCallSinceIdle = false
		DispatchQueue.main.async {
			guard Core.get().callsNb == 0 else {
				return
			}
			Core.get().callkitEnabled = CorePreferences.them.callKitEnabled
			if UIApplication.shared.applicationState != .active {
				(UIApplication.shared.delegate as? AppDelegate)?.enterBackground()
			}
		}
	}

	private func forgetVoipRegistrationIfCleared(core: Core) {
		guard !CorePreferences.them.callKitEnabled, CorePreferences.them.voipPushMayBeRegistered else {
			return
		}
		let cleared = core.accountList.allSatisfy { account in
			account.state == .Ok && account.params?.pushNotificationAllowed == false
		}
		if cleared {
			CorePreferences.them.voipPushMayBeRegistered = false
			Log.info("[CallKit] all accounts re-registered without VoIP push")
		}
	}

	private func session(for call: Call) -> Session? {
		let callId = call.callLog?.callId ?? ""
		return sessions.first { session in
			session.endReason == nil && (session.call === call || (!callId.isEmpty && session.call.callLog?.callId == callId))
		}
	}

	func isOwnCall(_ uuid: UUID) -> Bool {
		return ownCallUUIDs.contains(uuid)
	}
	
	private func session(for uuid: UUID) -> Session? {
		return sessions.first { $0.uuid == uuid && $0.endReason == nil }
	}

	private func remove(_ session: Session) {
		sessions.removeAll { $0 === session }
	}

	private func request(_ action: CXCallAction, fallback: @escaping () -> Void) {
		controller.request(CXTransaction(action: action)) { error in
			guard let error = error else {
				return
			}
			Log.error("[CallKit] \(type(of: action)) refused: \(error.localizedDescription)")
			DispatchQueue.main.async(execute: fallback)
		}
	}

	private func handle(for call: Call) -> CXHandle {
		return CXHandle(type: .generic, value: call.remoteAddress?.asStringUriOnly() ?? Texts.appName)
	}

	private func displayName(for call: Call) -> String {
		guard let address = call.remoteAddress else {
			return Texts.get("notif_incoming_call")
		}
		if let device = DeviceStore.it.findDeviceByAddress(address: address) {
			return device.name
		}
		if let name = address.displayName, !name.isEmpty {
			return name
		}
		return address.username ?? address.asStringUriOnly()
	}

	private func update(for call: Call) -> CXCallUpdate {
		let update = CXCallUpdate()
		update.remoteHandle = handle(for: call)
		update.localizedCallerName = displayName(for: call)
		update.hasVideo = call.remoteParams?.videoEnabled ?? true
		update.supportsHolding = false
		update.supportsGrouping = false
		update.supportsUngrouping = false
		update.supportsDTMF = true
		return update
	}
}

extension CallKitBridge: CXProviderDelegate {

	func providerDidReset(_ provider: CXProvider) {
		Log.warn("[CallKit] provider reset")
		let pending = sessions
		sessions.removeAll()
		pending.forEach { hangUp($0.call) }
		Core.get().activateAudioSession(activated: false)
	}

	func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
		guard let session = session(for: action.callUUID) else {
			action.fail()
			return
		}
		Core.get().configureAudioSession()
		session.answerWanted = true
		if answer(session) {
			action.fulfill()
		} else {
			action.fail()
			abandon(session)
		}
	}

	func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
		guard let session = session(for: action.callUUID) else {
			action.fulfill()
			return
		}
		remove(session)
		session.endReason = .remoteEnded
		hangUp(session.call)
		action.fulfill()
	}

	func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
		Core.get().configureAudioSession()
		action.fulfill()
		if let session = session(for: action.callUUID) {
			provider.reportCall(with: session.uuid, updated: update(for: session.call))
		}
	}

	func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
		guard session(for: action.callUUID) != nil else {
			action.fail()
			return
		}
		applyMute(action.isMuted)
		action.fulfill()
	}

	func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
		action.fail()
	}

	func provider(_ provider: CXProvider, perform action: CXPlayDTMFCallAction) {
		guard let session = session(for: action.callUUID) else {
			action.fail()
			return
		}
		do {
			try session.call.sendDtmfs(dtmfs: action.digits)
			action.fulfill()
		} catch {
			Log.error("[CallKit] unable to send DTMF: \(error)")
			action.fail()
		}
	}

	func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
		Log.error("[CallKit] action timed out: \(type(of: action))")
	}

	func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
		Core.get().activateAudioSession(activated: true)
	}

	func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
		Core.get().activateAudioSession(activated: false)
	}
}
