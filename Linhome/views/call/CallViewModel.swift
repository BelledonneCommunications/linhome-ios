/*
 * Copyright (c) 2010-2020 Belledonne Communications SARL.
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


import Foundation
import linphonesw
import AVFoundation
import UIKit

struct CallStatsSummary {
	var audio: [String] = []
	var video: [String] = []
	var videoActive = false
}

class CallViewModel : ViewModel {
	
	var call : Call
	var device : Device?
	let defaultDeviceType = DeviceTypes.it.defaultType
	
	var callState :  MutableLiveData<Call.State>
	let videoContent = MutableLiveData(false)
	let videoFullScreen = MutableLiveData(false)
	
	var speakerDisabled = MutableLiveData(true)
	let microphoneMuted = MutableLiveData(!Core.get().micEnabled)
	
	let videoSize = MutableLiveData<CGSize>()
	
	let callQuality = MutableLiveData<Float>(-1)
	let callStats = MutableLiveData(CallStatsSummary())
	private var qualityTimer: Timer?
	private var routeChangeObserver: NSObjectProtocol?
	private var speakerWanted: Bool?
	private static let externalOutputs: [AVAudioSession.Port] = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .airPlay, .carAudio, .usbAudio, .HDMI, .lineOut]
	
	private var historyEvent : HistoryEvent
	private var callDelegate :  CallDelegateStub?
	private var speakerAutoEnabled = false
	private var callKitMuteObserver : MutableLiveDataOnChangeClosure<Bool>?
	
	init (call:Call)  {
		self.call = call
		historyEvent = call.callLog!.getHistoryEvent()
		self.device = DeviceStore.it.findDeviceByAddress(address: call.remoteAddress!)
		self.callState  = MutableLiveData(call.state)
		super.init()
		self.speakerDisabled.value = !speakerOn()
		if let event = call.callLog?.getHistoryEvent() {
			videoContent.value = event.hasVideo
		}
		
		callDelegate =  CallDelegateStub(
			onStateChanged : { (call: Call, state: Call.State, message: String) -> Void in
				self.historyEvent = call.callLog!.getHistoryEvent()
				self.fireActionsOnCallStateChanged(cstate: state)
				self.attemptSetDeviceThumbnail(cstate: state)
				call.remoteParams.map{
					if ($0.videoEnabled) {
						call.requestNotifyNextVideoFrameDecoded()
					}
				}
				if (state != .Released) {
					self.callState.value = state
				}
				if ([Call.State.Connected, Call.State.StreamsRunning].contains(state)) {
					self.syncSpeakerState()
				}
			},
			onStatsUpdated : { [weak self] (call: Call, stats: CallStats) -> Void in
				self?.updateStats(call: call, stats: stats)
			},
			onNextVideoFrameDecoded : { (call: Call) -> Void in
				if let recordingFile = call.params?.recordFile, let mimeType = call.currentParams?.usedVideoPayloadType?.mimeType {
					Core.get().config?.setString(section: "recording_formats",key: recordingFile,value: mimeType)
				}
				self.videoContent.value = true
				if let event = call.callLog?.getHistoryEvent() {
					if (!event.hasVideo) {
						event.hasVideo = true
						event.persist()
					}
					if (!event.hasMediaThumbnail()) {
						try? call.takeVideoSnapshot(filePath: event.mediaThumbnailFileName)
						DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) {
							if (event.hasMediaThumbnail()) {
								if let image = UIImage(contentsOfFile: event.mediaThumbnailFileName), let remoteAddress = call.remoteAddress?.asStringUriOnly() {
									self.videoSize.value = image.size
									CorePreferences.them.config.setString(section: "detected_video_dimensions",key: remoteAddress,value: "\(image.size.width),\(image.size.height)")
								}
							}
						}
					}
				}
			})
		call.addDelegate(delegate: callDelegate!)
		refreshQuality()
		refreshStats()
		let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
			self?.refreshQuality()
		}
		RunLoop.main.add(timer, forMode: .common)
		qualityTimer = timer
		routeChangeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
			self?.audioRouteChanged(notification)
		}
		let muteObserver = MutableLiveDataOnChangeClosure<Bool>({ [weak self] muted in
			if let muted = muted {
				self?.microphoneMuted.value = muted
			}
		})
		callKitMuteObserver = muteObserver
		CallKitBridge.it.microphoneMuted.addObserver(observer: muteObserver)
		if (videoContent.value != true && call.params?.videoEnabled == true) {
			call.sendVfuRequest()
		}
		fireActionsOnCallStateChanged(cstate: call.state)
		if let address = call.remoteAddress?.asStringUriOnly(){
			let storedDimensions = CorePreferences.them.config.getString(section: "detected_video_dimensions",key: address ,defaultString: "").components(separatedBy: ",")
			guard storedDimensions.count == 2 else {
				return
			}
			videoSize.value = CGSize(width:  Double(storedDimensions.first!)!,height: Double(storedDimensions.last!)!)
		}
	}
	
	
	func proceedCurrentCallState() {
		fireActionsOnCallStateChanged(cstate: call.state)
	}
	
	private func fireActionsOnCallStateChanged(cstate: Call.State) {
		if (cstate == Call.State.IncomingReceived) {
			call.extendedAcceptEarlyMedia(core: Core.get())
		}
		if (cstate == Call.State.StreamsRunning && call.callLog?.dir == Call.Dir.Outgoing && call.params?.isRecording != true) {
			do {
				call.startRecording()
			} catch {
				Log.error("Failed to start recording :\(error)")
			}
		}
		if (cstate == Call.State.StreamsRunning && call.callLog?.dir == Call.Dir.Outgoing && !speakerAutoEnabled) {
			speakerAutoEnabled = true
			if (!speakerOn() && AudioHelper.speakerAllowed()) {
				do {
					try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
					speakerDisabled.value = false
				} catch _ {
				}
			}
		}
	}
	
	
	private func attemptSetDeviceThumbnail(cstate: Call.State) {
		if (cstate == Call.State.End) { // Copy call media file to device file if there is none or user needs last
			if (device != nil) {
				if (CorePreferences.them.showLatestSnapshot || !self.device!.hasThumbNail()) {
					if let event = call.callLog?.getHistoryEvent() {
						DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) {
							if (event.hasMediaThumbnail()) {
								FileUtil.copy(event.mediaThumbnailFileName, self.device!.thumbNail, overWrite: true)
								DeviceStore.it.updatedSnapshotDeviceId.value = self.device!.id
							}
						}
						
					}
				}
			}
			
		}
	}
	
	deinit {
		qualityTimer?.invalidate()
		routeChangeObserver.map { NotificationCenter.default.removeObserver($0) }
	}
	
	private func audioRouteChanged(_ notification: Notification) {
		let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
		let reason = reasonValue.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
		let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
		if (reason == .override && !outputs.isEmpty) {
			speakerWanted = speakerOn()
		} else if (speakerWanted == true && [.categoryChange, .routeConfigurationChange].contains(reason) && outputs.contains(where: { $0.portType == .builtInReceiver }) && !outputs.contains(where: { CallViewModel.externalOutputs.contains($0.portType) }) && AudioHelper.speakerAllowed()) {
			do {
				try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
			} catch {
				Log.error("Unable to restore speaker output \(error)")
			}
		} else if ([.newDeviceAvailable, .oldDeviceUnavailable].contains(reason)) {
			speakerWanted = speakerOn()
		}
		syncSpeakerState()
	}
	
	private func syncSpeakerState() {
		let disabled = !speakerOn()
		if (speakerDisabled.value != disabled) {
			speakerDisabled.value = disabled
		}
	}
	
	private func refreshQuality() {
		let quality = call.currentQuality
		let value: Float = quality.isFinite ? quality : -1
		if (callQuality.value != value) {
			callQuality.value = value
		}
	}
	
	func refreshStats() {
		[call.audioStats, call.videoStats].compactMap { $0 }.forEach {
			updateStats(call: call, stats: $0)
		}
	}
	
	private func updateStats(call: Call, stats: CallStats) {
		guard let current = call.currentParams, stats.uploadBandwidth.isFinite, stats.downloadBandwidth.isFinite else {
			return
		}
		var summary = callStats.value ?? CallStatsSummary()
		summary.videoActive = call.params?.videoEnabled == true && current.videoDirection != .Inactive
		var lines = [
			codecLine(stats.type == .Video ? current.usedVideoPayloadType : current.usedAudioPayloadType),
			Texts.get("call_stats_bandwidth", args: [rounded(stats.uploadBandwidth), rounded(stats.downloadBandwidth)]),
			Texts.get("call_stats_loss_rate", args: [rounded(stats.senderLossRate), rounded(stats.receiverLossRate)])
		]
		switch stats.type {
		case .Audio:
			lines.append(Texts.get("call_stats_jitter_buffer", args: [rounded(stats.jitterBufferSizeMs)]))
			summary.audio = lines
		case .Video:
			lines.append(Texts.get("call_stats_resolution", args: [current.sentVideoDefinition?.name ?? "-", current.receivedVideoDefinition?.name ?? "-"]))
			lines.append(Texts.get("call_stats_fps", args: [rounded(current.sentFramerate), rounded(current.receivedFramerate)]))
			summary.video = lines
		default:
			return
		}
		callStats.value = summary
	}
	
	private func codecLine(_ payloadType: PayloadType?) -> String {
		guard let payloadType = payloadType else {
			return Texts.get("call_stats_codec", args: ["-", "-"])
		}
		return Texts.get("call_stats_codec", args: [payloadType.mimeType, "\(payloadType.clockRate / 1000)"])
	}
	
	private func rounded(_ value: Float) -> String {
		return value.isFinite ? "\(Int(value.rounded()))" : "-"
	}
	
	func end()  {
		qualityTimer?.invalidate()
		qualityTimer = nil
		routeChangeObserver.map { NotificationCenter.default.removeObserver($0) }
		routeChangeObserver = nil
		callKitMuteObserver.map { CallKitBridge.it.microphoneMuted.removeObserver(observer: $0) }
		callKitMuteObserver = nil
		DispatchQueue.main.async {
			self.call.removeDelegate(delegate: self.callDelegate!)
		}
	}
	
	
	func decline() {
		if (!CallKitBridge.it.requestEnd(call)) {
			try?call.decline(reason: .Declined)
		}
	}
	
	func cancel() {
		if (!CallKitBridge.it.requestEnd(call)) {
			try?call.terminate()
		}
	}
	
	func terminate() {
		if (!CallKitBridge.it.requestEnd(call)) {
			try?call.terminate()
		}
	}
	
	
	func toggleMute() {
		let micEnabled = Core.get().micEnabled
		if (CallKitBridge.it.requestMute(call, muted: micEnabled)) {
			return
		}
		Core.get().micEnabled = !micEnabled
		microphoneMuted.value = micEnabled
	}
	
	
	func speakerOn() -> Bool {
		return AVAudioSession.sharedInstance().currentRoute.outputs.count > 0 && AVAudioSession.sharedInstance().currentRoute.outputs[0].portType == .builtInSpeaker
	}
	
	func isHeadPhoneAvailable() -> Bool {
		guard let availableInputs = AVAudioSession.sharedInstance().availableInputs else {return false}
		for inputDevice in availableInputs {
			if inputDevice.portType == .headsetMic  || inputDevice.portType == .headphones {
				return true
			}
		}
		return false
	}
	
	func toggleSpeaker() {
		if (speakerOn()) {
			do {
				try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
				if isHeadPhoneAvailable() {
					try AVAudioSession.sharedInstance().setPreferredInput(
						AVAudioSession.sharedInstance().availableInputs?.filter({ $0.portType.rawValue.contains("Receiver") }).first)
				} else {
					try AVAudioSession.sharedInstance().setPreferredInput(AVAudioSession.sharedInstance().availableInputs?.first)
				}
				speakerWanted = false
				speakerDisabled.value = true
			} catch _ {
				
			}
		} else if (AudioHelper.speakerAllowed()) {
			do {
				try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
				speakerWanted = true
				speakerDisabled.value = false
			} catch _ {

			}
		}
	}
	
	
	func toggleVideoFullScreen() {
		videoFullScreen.value = !videoFullScreen.value!
	}
	
	func performAction(action: Action) {
		do {
			try device.map { d in
				if (d.actionsMethodType == "method_dtmf_sip_info") {
					Core.get().useInfoForDtmf = true
					try call.sendDtmfs(dtmfs: action.code!)
					DialogUtil.toast(textKey: "action_sent", oneArg: action.actionText())
				}
				if (d.actionsMethodType == "method_dtmf_rfc_4733") {
					Core.get().useRfc2833ForDtmf = true
					try call.sendDtmfs(dtmfs: action.code!)
					DialogUtil.toast(textKey: "action_sent", oneArg: action.actionText())
				}
				if (d.actionsMethodType == "method_sip_message")  {
					let params = try Core.get().createDefaultChatRoomParams()
					params.groupEnabled = false
					params.encryptionEnabled = false
					var chatRoom = Core.get().searchChatRoom(params: params, localAddr: call.remoteAddress, remoteAddr: call.remoteAddress, participants: [call.remoteAddress!])
					if (chatRoom == nil)  {
						chatRoom = try Core.get().createChatRoom(params: params, localAddr: call.remoteAddress, participants: [call.remoteAddress!])
					}
					let message = try chatRoom?.createMessageFromUtf8(message: action.code!)
					message?.send()
					DialogUtil.toast(textKey: "action_sent", oneArg: action.actionText())
				}
			}
		} catch {
			Log.error("Unable to perform action \(action) error is \(error)")
		}
	}
	
	func extendedAccept() {
		if (GSMActivityHelper.it.otherCallInProgress()) {
			DialogUtil.toast(textKey: "unable_to_accept_call_gsm_call_in_progress")
		} else if (!CallKitBridge.it.requestAnswer(call)) {
			call.extendedAccept(core : Core.get())
		}
	}
	
	
}


