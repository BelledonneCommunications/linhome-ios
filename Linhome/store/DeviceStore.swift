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
import linphone

class DeviceStore {
	
	static let it = DeviceStore()
	static  let userDefaults = UserDefaults(suiteName: Config.appGroupName)!
	
	private var devicesConfig: Config? = nil
	
	var devices =  [Device]()
	var devicesXml = StorageManager.it.devicesXml
	
	let updatedSnapshotDeviceId = MutableLiveData<String>()
	let local_devices_fl_name = "local_devices"
	let devicesUpdated = MutableLiveData<Bool>()
	var storageMigrated = false
	
	var coreDelegate:CoreDelegateStub? = nil
	var serverFriendListDelegate: FriendListDelegateStub? = nil
	var serverFriendList: FriendList? = nil

	var enteringBackground = false
	private var friendsDatabasePathSet = false
	private var readingDevicesFromFriends = false
	private var localDevicesSavePending = false
	private var remoteListSynced = false
	private let remoteDevicesCacheKey = "remote_devices_cache"
	
	init () {
		coreDelegate = CoreDelegateStub(
			onGlobalStateChanged: { (core: Core, state: GlobalState, message: String) -> Void in
				Log.info("Core state changed to \(state)")
				if (state == .Shutdown || state == .Off) {
					self.friendsDatabasePathSet = false
					self.remoteListSynced = false
					return
				}
				if (state == .On) {
					self.ensureLocalFriendList()
					DispatchQueue.main.async {
						if (!self.storageMigrated) {
							self.migrateFromXmlStorage()
						} else {
							if (self.localDevicesSavePending) {
								self.saveLocalDevices()
							}
							self.readDevicesFromFriends()
						}
					}
				}
			},
			onConfiguringStatus : { (core, state, message) in
				if (state == .Successful) {
					self.readDevicesFromFriends()
				}
			},
			onFriendListCreated : { (core, list) in
				Log.info("[DeviceStore] friend list created. \(list.displayName)")
				if let remoteFlName = Config.vcardListUrl, remoteFlName == list.displayName {
					self.serverFriendList = list
					list.addDelegate(delegate: self.serverFriendListDelegate!)
				}
				if (core.globalState == .On) {
					self.readDevicesFromFriends()
				}
			},
			onFriendListRemoved : { (core, list) in
				Log.info("[DeviceStore] friend list removed. \(list.displayName)")
				if let remoteFlName = Config.vcardListUrl, remoteFlName == list.displayName {
					self.serverFriendList = nil
					self.remoteListSynced = false
					self.clearRemoteDevicesCache()
					self.readDevicesFromFriends()
				}
			}
		)
		serverFriendListDelegate = FriendListDelegateStub ( onSyncStatusChanged:  { list, status, message in
			Log.info("[DeviceStore] remote list onSyncStatusChanged \(list.displayName) \(status) \(message)")
			if (status == .Successful) {
				if (list.displayName == Config.vcardListUrl) {
					self.remoteListSynced = true
				}
				self.readDevicesFromFriends()
			}
		})
		Core.get().addDelegate(delegate: self.coreDelegate!)
	}
	
	
	func migrateFromXmlStorage() {
		storageMigrated = true
		if (!FileManager.default.fileExists(atPath: devicesXml)) {
			Log.info("[DeviceStore] no xml migration storage to perform")
			readDevicesFromFriends()
			return
		}
		self.devicesConfig = try!Factory.Instance.createConfig(path: "")
		let _ = self.devicesConfig?.loadFromXmlFile(filename: self.devicesXml)
		self.devices = self.readFromXml()
		self.saveLocalDevices()
		self.readDevicesFromFriends()
		try? FileManager.default.removeItem(atPath: self.devicesXml)
		fetchVCards()
		Log.info("[DeviceStore] migration done")
	}
	
	@discardableResult
	func ensureLocalFriendList() -> FriendList? {
		let core = Core.get()
		guard core.globalState == .On || core.globalState == .Configuring else {
			Log.warn("[DeviceStore] core is \(core.globalState), local devices friend list not available")
			return nil
		}
		if (!friendsDatabasePathSet) {
			core.friendsDatabasePath = FileUtil.sharedContainerUrl().path + "/devices.db"
			friendsDatabasePathSet = true
		}
		if let existing = core.getFriendListByName(name: local_devices_fl_name) {
			return existing
		}
		guard let created = try?core.createFriendList() else {
			Log.error("[DeviceStore] unable to create the local devices friend list")
			return nil
		}
		created.displayName = local_devices_fl_name
		core.addFriendList(list: created)
		return core.getFriendListByName(name: local_devices_fl_name) ?? created
	}
	
	func fetchVCards() {
		let isLinhomeAccount = Core.get().accountList.filter{$0.params?.idkey != Config.PUSH_GW_ID_KEY}.first?.params?.domain == CorePreferences.them.loginDomain
		if (isLinhomeAccount) {
			Log.info("[DeviceStore] fetching vCards")
			Core.get().config?.setString(section: "misc", key: "contacts-vcard-list", value: "https://subscribe.linhome.org/contacts/vcard")
			try?Core.get().config?.sync()
			Core.get().stop()
			try?Core.get().start()
		} else {
			Log.info("[DeviceStore] No vards to fetch, as account not from the main domain \(CorePreferences.them.loginDomain)")
		}
	}
	
	
	func readDevicesFromFriends() {
		if (readingDevicesFromFriends) {
			return
		}
		readingDevicesFromFriends = true
		defer { readingDevicesFromFriends = false }
		guard let localList = ensureLocalFriendList() else {
			Log.warn("[DeviceStore] local friend list not available, keeping the \(devices.count) device(s) currently in memory")
			return
		}
		var reloaded = [Device]()
		localList.friends.forEach { friend in
			guard let card = friend.vcard, card.isValid() else {
				Log.error("[DeviceStore] unable to create device from card (card is null or invdalid) \(friend.vcard?.asVcard4String() ?? "nil")")
				return
			}
			let device = Device(card: card, isRemotelyProvisionned: false)
			Log.info("[DeviceStore] found local device : \(device)")
			reloaded.append(device)
		}
		let neverPersisted = localDevicesSavePending ? devices.filter { device in
			!device.isRemotelyProvisionned && !reloaded.contains { DeviceStore.sameAddress($0.address, device.address) }
		} : []
		if (!neverPersisted.isEmpty) {
			Log.warn("[DeviceStore] restoring \(neverPersisted.count) local device(s) not persisted yet : \(neverPersisted.map { $0.address })")
			reloaded.append(contentsOf: neverPersisted)
		}
		self.devices = reloaded
		remoteDevices().forEach { device in
			if (self.devices.filter { $0.address == device.address}.count == 0) {
				Log.info("[DeviceStore] found remotely provisionned device : \(device)")
				self.devices.append(device)
			}
		}
		self.devices.forEach {
			DeviceStore.userDefaults.set( $0.name , forKey: "cached_device_names_"+$0.address)
		}
		self.devices.sort()
		if (!neverPersisted.isEmpty) {
			saveLocalDevices()
		}
		self.devicesUpdated.value = true
	}
	
	private func remoteDevices() -> [Device] {
		guard let listUrl = Config.vcardListUrl else {
			clearRemoteDevicesCache()
			return []
		}
		let friends = serverFriendList?.friends ?? []
		var parsed = [Device]()
		var invalid = 0
		friends.forEach { friend in
			guard let card: Vcard = friend.vcard, card.isValid() else {
				invalid += 1
				Log.error("[DeviceStore] received invalid or malformed vCard from remote : \(friend.vcard?.asVcard4String() ?? "nil")")
				return
			}
			parsed.append(Device(card: card, isRemotelyProvisionned: true))
		}
		if (remoteListSynced || (!friends.isEmpty && invalid == 0)) {
			saveRemoteDevicesCache(parsed, listUrl: listUrl)
			return parsed
		}
		if let cached = loadRemoteDevicesCache(listUrl: listUrl) {
			Log.info("[DeviceStore] using \(cached.count) cached remotely provisionned device(s) until the remote list is synchronized")
			return cached
		}
		return parsed
	}
	
	private func saveRemoteDevicesCache(_ remoteDevices: [Device], listUrl: String) {
		let entries: [[String: Any]] = remoteDevices.map { device in
			var entry: [String: Any] = ["id": device.id, "name": device.name, "address": device.address]
			entry["type"] = device.type
			entry["method"] = device.actionsMethodType
			entry["actions"] = (device.actions ?? []).compactMap { action -> [String: String]? in
				guard let type = action.type else {
					return nil
				}
				return ["type": type, "code": action.code ?? ""]
			}
			return entry
		}
		DeviceStore.userDefaults.set(["url": listUrl, "devices": entries], forKey: remoteDevicesCacheKey)
	}
	
	private func loadRemoteDevicesCache(listUrl: String) -> [Device]? {
		guard let cache = DeviceStore.userDefaults.dictionary(forKey: remoteDevicesCacheKey), cache["url"] as? String == listUrl, let entries = cache["devices"] as? [[String: Any]] else {
			return nil
		}
		return entries.compactMap { entry in
			guard let id = entry["id"] as? String, let name = entry["name"] as? String, let address = entry["address"] as? String else {
				return nil
			}
			let actions = (entry["actions"] as? [[String: String]] ?? []).map { Action(type: $0["type"], code: $0["code"]) }
			return Device(id: id, type: entry["type"] as? String, name: name, address: address, actionsMethodType: entry["method"] as? String, actions: actions, isRemotelyProvisionned: true)
		}
	}
	
	private func clearRemoteDevicesCache() {
		DeviceStore.userDefaults.removeObject(forKey: remoteDevicesCacheKey)
	}
	
	func readFromXml() -> [Device] {
		var result = [Device]()
		guard let devicesConfig = devicesConfig  else {
			return result
		}
		devicesConfig.sectionsNamesList.forEach { section in
			var actions = [Action]()
			let actionsString = devicesConfig.getString(section: section, key: "actions", defaultString: nil)
			if (actionsString.count > 0) {
				actionsString.components(separatedBy: "|").forEach { it in
					actions.append(Action(type: it.components(separatedBy: ",").first, code: it.components(separatedBy: ",").last))
				}
			}
			result.append(
				Device(
					id: section,
					type: devicesConfig.getString(section: section, key: "type"),
					name: devicesConfig.getString(section: section, key: "name", defaultString: "missing"),
					address: devicesConfig.getString(section: section, key: "address", defaultString: "missing"),
					actionsMethodType: devicesConfig.getString(section: section, key: "actions_method_type"),
					actions: actions,
					isRemotelyProvisionned: false
				)
			)
		}
		result.sort()
		return result
	}
	
	func saveLocalDevices() {
		devices.sort()
		devices.forEach { device in
			DeviceStore.userDefaults.set( device.name , forKey: "cached_device_names_"+device.address)
		}
		guard let localList = ensureLocalFriendList() else {
			localDevicesSavePending = true
			Log.error("[DeviceStore] unable to save local devices now, friend list not available, will retry when the core is started")
			return
		}
		localList.friends.forEach {
			let _ = localList.removeFriend(linphoneFriend: $0)
		}
		var saved = 0
		devices.filter { !$0.isRemotelyProvisionned }.forEach { device in
			guard let friend = device.friend else {
				Log.error("[DeviceStore] unable to build a vCard for device \(device.address), it was not saved.")
				return
			}
			if (localList.addFriend(linphoneFriend: friend) != .OK) {
				Log.error("[DeviceStore] unable to save device \(device.address) to local friend list.")
			} else {
				saved += 1
			}
		}
		localDevicesSavePending = false
		Log.info("[DeviceStore] saved \(saved) local device(s)")
	}
	
	func persistDevice(device: Device) {
		devices.append(device)
		saveLocalDevices()
	}
	
	func removeDevice(device: Device) {
		if (FileUtil.fileExists(path: device.thumbNail)) {
			FileUtil.delete(path: device.thumbNail)
		}
		devices.removeAll { $0.id == device.id }
		saveLocalDevices()
	}
	
	static func sameAddress(_ first: String, _ second: String) -> Bool {
		if (first == second) {
			return true
		}
		guard let firstAddress = try?Core.get().createAddress(address: first), let secondAddress = try?Core.get().createAddress(address: second) else {
			return false
		}
		return firstAddress.username == secondAddress.username && firstAddress.domain == secondAddress.domain
	}
	
	func findDeviceByAddress(address: Address) -> Device? {
		if let device = devices.first(where: {
			if let deviceAddress = try?Core.get().createAddress(address: $0.address) {
				return deviceAddress.username == address.username && deviceAddress.domain == address.domain
			} else {
				return false
			}
		}) {
			return device
		}
		return nil
	}
	
	func findDeviceByAddress(address: String?) -> Device? {
		guard address != nil else {
			return nil
		}
		do {
			return findDeviceByAddress(address: try Core.get().createAddress(address: address!))
		} catch {
			return nil
		}
	}
	
	static func getDeviceNameForExtension(address: Address) -> String {
		if let cached = DeviceStore.userDefaults.string(forKey: "cached_device_names_"+address.asStringUriOnly()) {
			return cached
		} else {
			return address.username!
		}
	}
	
	func clearRemoteProvisionnedDevicesUponLogout() {
		remoteListSynced = false
		clearRemoteDevicesCache()
		if let list = serverFriendList {
			Log.info("[DeviceStore] removing server friend list (remotely provisionning devices)")
			Core.get().removeFriendList(list: list)
		}
		serverFriendList = nil
		devices.removeAll { $0.isRemotelyProvisionned }
		readDevicesFromFriends()
		devicesUpdated.value = true
	}
}
