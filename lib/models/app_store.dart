import 'dart:async';
import 'dart:io';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/firestore_service.dart';
import '../services/mqtt_service.dart';
import '../services/ble_control_service.dart';

// ─── Device Model ──────────────────────────────────────────────────────────────
class DeviceItem {
  final String name;
  final String channelName;
  final String plug;
  final IconData icon;
  bool isOn;

  DeviceItem({
    required this.name,
    required this.channelName,
    required this.plug,
    required this.icon,
    this.isOn = false,
  });

  DeviceItem copyWith({String? name, String? channelName, String? plug, IconData? icon, bool? isOn}) {
    return DeviceItem(
      name: name ?? this.name,
      channelName: channelName ?? this.channelName,
      plug: plug ?? this.plug,
      icon: icon ?? this.icon,
      isOn: isOn ?? this.isOn,
    );
  }
}

// ─── Channel Model ─────────────────────────────────────────────────────────────
class ChannelItem {
  final String name;
  final String room;
  final int totalPlugs;
  bool isOn;
  List<DeviceItem> devices;

  ChannelItem({
    required this.name,
    this.room = '',
    this.totalPlugs = 4,
    this.isOn = true,
    List<DeviceItem>? devices,
  }) : devices = devices ?? [];

  int get activeDevices => devices.where((d) => d.isOn).length;
  String get devicesLabel => '${devices.length}/$totalPlugs Devices';

  ChannelItem copyWith({String? name, String? room, bool? isOn, List<DeviceItem>? devices}) {
    return ChannelItem(
      name: name ?? this.name,
      room: room ?? this.room,
      totalPlugs: totalPlugs,
      isOn: isOn ?? this.isOn,
      devices: devices ?? this.devices,
    );
  }
}

// ─── Scene Model ───────────────────────────────────────────────────────────────
class SceneItem {
  final String name;
  final int deviceCount;
  bool isOn;
  final IconData icon;
  final List<String> deviceKeys;
  final int timerMinutes;
  // Schedule: startHour/startMinute to endHour/endMinute, on selected days
  final int? scheduleStartHour;
  final int? scheduleStartMinute;
  final int? scheduleEndHour;
  final int? scheduleEndMinute;
  // days: list of 0-6 (Mon-Sun), empty = every day
  final List<int> scheduleDays;

  SceneItem({
    required this.name,
    this.deviceCount = 0,
    this.isOn = false,
    this.icon = Icons.nightlight_round,
    List<String>? deviceKeys,
    this.timerMinutes = 0,
    this.scheduleStartHour,
    this.scheduleStartMinute,
    this.scheduleEndHour,
    this.scheduleEndMinute,
    List<int>? scheduleDays,
  }) : deviceKeys = deviceKeys ?? [],
       scheduleDays = scheduleDays ?? [];

  bool get hasSchedule =>
      scheduleStartHour != null && scheduleEndHour != null;
}

// ─── Member Model ──────────────────────────────────────────────────────────────
class MemberItem {
  final String uid;
  final String name;
  final bool isOwner;
  const MemberItem({required this.uid, required this.name, this.isOwner = false});
}

// ─── App Store (singleton) ────────────────────────────────────────────────────
class AppStore {
  AppStore._() {
    _mqtt.events.listen(_handleMqttEvent);
  }
  static final AppStore instance = AppStore._();

  final _fs   = FirestoreService.instance;
  final _mqtt  = MqttService.instance;
  final _ble   = BleControlService.instance;

  // ── Profile photo path (local) — all screens listen to this ─────────────
  final ValueNotifier<String?> profilePhoto = ValueNotifier(null);

  Future<void> loadProfilePhoto() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    final prefs = await SharedPreferences.getInstance();
    final path = prefs.getString('profile_photo_$uid');
    if (path != null && File(path).existsSync()) {
      profilePhoto.value = path;
    }
  }

  Future<void> setProfilePhoto(String path) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('profile_photo_$uid', path);
    profilePhoto.value = path;
  }

  // ── homeId — active home ───────────────────────────────────────────────
  String? homeId;
  final ValueNotifier<List<String>> allHomeIds = ValueNotifier([]);
  final ValueNotifier<Map<String, String>> homeNames = ValueNotifier({});
  // Allowed device keys for current user in active home (null = full access)
  List<String>? allowedDeviceKeys;
  List<String>? allowedSceneKeys; // null = full access, [] = no scenes

  bool isDeviceAllowed(String channelName, int deviceIndex) {
    if (allowedDeviceKeys == null) return true;
    return allowedDeviceKeys!.contains('$channelName|||$deviceIndex');
  }

  bool isSceneAllowed(String sceneName) {
    if (allowedSceneKeys == null) return true; // full access
    return allowedSceneKeys!.contains(sceneName);
  }

  // Returns channels filtered by permission — non-owners only see permitted devices
  List<ChannelItem> get permittedChannels {
    if (allowedDeviceKeys == null) return channels.value; // owner sees all
    return channels.value.map((ch) {
      final permittedDevices = ch.devices.asMap().entries
          .where((e) => allowedDeviceKeys!.contains('${ch.name}|||${e.key}'))
          .map((e) => e.value)
          .toList();
      return ch.copyWith(devices: permittedDevices);
    }).where((ch) => ch.devices.isNotEmpty).toList();
  }

  // ── Connection mode notifier — UI listens to show BLE/WiFi indicator ──────
  final ValueNotifier<bool> isBleConnected = ValueNotifier(false);

  // ── ValueNotifiers (UI listens to these) ──────────────────────────────────
  final ValueNotifier<List<ChannelItem>> channels = ValueNotifier([]);
  final ValueNotifier<List<SceneItem>>   scenes   = ValueNotifier([]);
  final ValueNotifier<bool> isLoading = ValueNotifier(false);
  final ValueNotifier<Map<String, dynamic>> lastTelemetry = ValueNotifier({});
  final ValueNotifier<Map<String, dynamic>> lastAck = ValueNotifier({});

  // Members — loaded from Firestore
  final ValueNotifier<List<MemberItem>> members = ValueNotifier([]);

  List<DeviceItem> get allDevices =>
      channels.value.expand((c) => c.devices).toList();

  // ── Load homeId then all data from Firestore ───────────────────────────────
  Future<void> loadFromFirestore() async {
    isLoading.value = true;
    // Load all homes user belongs to
    final ids = await _fs.getAllHomeIds();
    allHomeIds.value = ids;
    // Load home names
    final names = <String, String>{};
    for (final id in ids) {
      final name = await _fs.getHomeName(id);
      names[id] = name ?? id;
    }
    homeNames.value = names;
    // Set active home if not set
    homeId ??= ids.isNotEmpty ? ids.first : null;
    if (homeId != null) {
      await _loadActiveHome();
    }
    isLoading.value = false;
  }

  Future<void> _loadActiveHome() async {
    if (homeId == null) return;
    channels.value = await _fs.loadChannels(homeId!);
    scenes.value   = await _fs.loadScenes(homeId!);
    await loadMembers();
    await loadProfilePhoto();
    // Load permissions for current user
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid != null) {
      final homeDoc = await _fs.getHomeMembers(homeId!);
      final ownerUid = homeDoc.isNotEmpty
          ? homeDoc.firstWhere((m) => m['isOwner'] == '1', orElse: () => {})['uid'] ?? ''
          : '';
      allowedDeviceKeys = await _fs.loadPermissions(homeId!, uid, ownerUid);
      allowedSceneKeys  = await _fs.loadScenePermissions(homeId!, uid, ownerUid);
    }
    startScheduleChecker();
    startMembersListener();
    startPermissionsListener();
  }

  // Switch active home
  Future<void> switchHome(String newHomeId) async {
    homeId = newHomeId;
    channels.value = [];
    scenes.value = [];
    members.value = [];
    allowedDeviceKeys = null;
    stopMembersListener();
    stopPermissionsListener();
    await _loadActiveHome();
  }

  // Real-time permissions listener
  StreamSubscription<dynamic>? _permissionsSubscription;

  void startPermissionsListener() {
    _permissionsSubscription?.cancel();
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || homeId == null) return;
    final listenHomeId = homeId!;

    _permissionsSubscription = FirebaseFirestore.instance
        .collection('homes')
        .doc(listenHomeId)
        .collection('permissions')
        .doc(uid)
        .snapshots()
        .listen((snap) async {
      if (!snap.exists) {
        // No permissions doc = full access
        allowedDeviceKeys = null;
        debugPrint('Permissions updated: full access');
        return;
      }
      final keys = List<String>.from(snap.data()?['allowedDeviceKeys'] ?? []);
      allowedDeviceKeys = keys.isEmpty ? null : keys;
      final sceneKeys = snap.data()?['allowedSceneKeys'];
      allowedSceneKeys = sceneKeys == null ? null : List<String>.from(sceneKeys);
      debugPrint('Permissions updated: devices=$allowedDeviceKeys scenes=$allowedSceneKeys');
      channels.value = List.from(channels.value);
    }, onError: (e) {
      debugPrint('Permissions listener error: $e');
    });
  }

  void stopPermissionsListener() {
    _permissionsSubscription?.cancel();
    _permissionsSubscription = null;
  }

  // Real-time members listener
  StreamSubscription<dynamic>? _membersSubscription;

  void startMembersListener() {
    _membersSubscription?.cancel();
    if (homeId == null) return;
    final listenHomeId = homeId!;
    final currentUid = FirebaseAuth.instance.currentUser?.uid;
    _membersSubscription = FirebaseFirestore.instance
        .collection('homes')
        .doc(listenHomeId)
        .snapshots()
        .listen((snap) async {
      // Home was deleted
      if (!snap.exists) {
        if (currentUid != null) {
          _clearHomeState(listenHomeId);
          _onRemovedFromHome?.call();
        }
        return;
      }
      final data = snap.data()!;
      final uids = List<String>.from(data['members'] ?? []);
      final ownerUid = (data['ownerUid'] as String?) ?? '';

      // Current user was removed from this home
      if (currentUid != null && !uids.contains(currentUid)) {
        _clearHomeState(listenHomeId);
        _onRemovedFromHome?.call();
        return;
      }

      if (uids.isEmpty) {
        members.value = [];
        return;
      }
      final userDocs = await Future.wait(
        uids.map((uid) => FirebaseFirestore.instance.collection('users').doc(uid).get()),
      );
      final results = <MemberItem>[];
      for (var i = 0; i < uids.length; i++) {
        final uid = uids[i];
        final docData = userDocs[i].data();
        final email = (docData?['email'] as String?) ?? '';
        final rawName = (docData?['displayName'] as String?)?.trim() ?? '';
        final fallback = email.contains('@') ? email.split('@').first : (email.isNotEmpty ? email : uid);
        final name = rawName.isNotEmpty ? rawName : fallback;
        results.add(MemberItem(
          uid: uid,
          name: name.isNotEmpty ? name : uid,
          isOwner: uid == ownerUid,
        ));
      }
      members.value = results;
    }, onError: (e) {
      debugPrint('Members listener error: $e');
    });
  }

  // Callback invoked when current user is removed from the home
  VoidCallback? _onRemovedFromHome;
  void setOnRemovedFromHome(VoidCallback cb) => _onRemovedFromHome = cb;
  void clearOnRemovedFromHome() => _onRemovedFromHome = null;

  void stopMembersListener() {
    _membersSubscription?.cancel();
    _membersSubscription = null;
  }

  Future<void> loadMembers() async {
    if (homeId == null) return;
    try {
      final raw = await _fs.getHomeMembers(homeId!);
      if (raw.isNotEmpty) {
        members.value = raw.map((m) => MemberItem(
          uid: m['uid']!,
          name: m['name']!.isNotEmpty ? m['name']! : m['uid']!,
          isOwner: m['isOwner'] == '1',
        )).toList();
      } else {
        // Fallback: build from current user only so screen is never blank
        final uid = FirebaseAuth.instance.currentUser?.uid;
        final email = FirebaseAuth.instance.currentUser?.email ?? '';
        final name = FirebaseAuth.instance.currentUser?.displayName?.trim();
        final displayName = (name != null && name.isNotEmpty)
            ? name
            : (email.contains('@') ? email.split('@').first : email);
        if (uid != null) {
          members.value = [MemberItem(uid: uid, name: displayName.isNotEmpty ? displayName : uid, isOwner: true)];
        }
      }
    } catch (e) {
      debugPrint('loadMembers error: $e');
      // Fallback on error
      final uid = FirebaseAuth.instance.currentUser?.uid;
      final email = FirebaseAuth.instance.currentUser?.email ?? '';
      final name = FirebaseAuth.instance.currentUser?.displayName?.trim();
      final displayName = (name != null && name.isNotEmpty)
          ? name
          : (email.contains('@') ? email.split('@').first : email);
      if (uid != null) {
        members.value = [MemberItem(uid: uid, name: displayName.isNotEmpty ? displayName : uid, isOwner: true)];
      }
    }
  }

  Future<void> removeMember(String memberUid) async {
    if (homeId == null) return;
    await _fs.removeMember(homeId!, memberUid);
    // listener will update members.value automatically
  }

  Future<void> startRealtime(String uid) async {
    await _mqtt.connectForUser(uid, homeId: homeId);
  }

  Future<void> stopRealtime() async {
    await _mqtt.disconnect();
  }

  // ── BLE direct control ───────────────────────────────────────────────────────────
  Future<bool> connectBle(dynamic device) async {
    final ok = await _ble.connect(device);
    if (ok) {
      // Sync plug states from current Firestore data so BLE commands are accurate
      for (final ch in channels.value) {
        _ble.syncPlugStates(ch.name, ch.devices);
      }
    }
    isBleConnected.value = ok;
    return ok;
  }

  Future<void> disconnectBle() async {
    await _ble.disconnect();
    isBleConnected.value = false;
  }

  // Refresh BLE status (call periodically or on UI focus)
  void refreshBleStatus() {
    isBleConnected.value = _ble.isConnected;
  }

  // ── Create a new home ──────────────────────────────────────────────────────
  Future<String?> createHome(String displayName) async {
    final id = await _fs.createHome(displayName);
    if (id != null) homeId = id;
    return id;
  }

  // ── Leave a specific home ───────────────────────────────────────────────
  Future<void> leaveHome({String? targetHomeId}) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    final id = targetHomeId ?? homeId;
    if (uid == null || id == null) return;
    await _fs.removeMember(id, uid);
    _clearHomeState(id);
  }

  // ── Delete a specific home (owner only) ─────────────────────────────────
  Future<void> deleteHome({String? targetHomeId}) async {
    final id = targetHomeId ?? homeId;
    if (id == null) return;
    await _fs.deleteHome(id);
    _clearHomeState(id);
  }

  void _clearHomeState(String removedId) {
    // Remove from allHomeIds and homeNames first
    allHomeIds.value = allHomeIds.value.where((id) => id != removedId).toList();
    final updatedNames = Map<String, String>.from(homeNames.value);
    updatedNames.remove(removedId);
    homeNames.value = updatedNames;

    // If the removed home was the active one, clear active state
    if (homeId == removedId) {
      homeId = null;
      channels.value = [];
      scenes.value = [];
      members.value = [];
      allowedDeviceKeys = null;
      allowedSceneKeys = null;
      stopScheduleChecker();
      stopMembersListener();
      stopPermissionsListener();
    }
  }

  // ── Join an existing home ──────────────────────────────────────────────────
  Future<bool> joinHome(String id) async {
    final ok = await _fs.joinHome(id);
    if (ok) homeId = id;
    return ok;
  }

  // ── Join via invite QR token ─────────────────────────────────────────────────────
  // Returns null on success, error message on failure
  Future<String?> redeemInvite(String token) async {
    final result = await _fs.redeemInviteToken(token);
    if (result.ok && result.homeId != null) {
      // Add to list of homes, don't replace
      final ids = List<String>.from(allHomeIds.value);
      if (!ids.contains(result.homeId)) ids.add(result.homeId!);
      allHomeIds.value = ids;
      // Load name for new home
      final name = await _fs.getHomeName(result.homeId!);
      homeNames.value = {...homeNames.value, result.homeId!: name ?? result.homeId!};
      return null;
    }
    return result.errorMessage;
  }

  // ══════════════════════════════════════════════════════════════════════════
  //  CHANNEL OPERATIONS
  // ══════════════════════════════════════════════════════════════════════════

  Future<void> addChannel(String name, {String room = 'New Room'}) async {
    final existing = channels.value;
    if (existing.any((c) => c.name.toLowerCase() == name.toLowerCase())) return;
    final newChannel = ChannelItem(name: name, room: room, isOn: false);
    channels.value = [...existing, newChannel];
    if (homeId != null) await _fs.addChannel(homeId!, newChannel);
  }

  Future<void> toggleChannel(int index) async {
    final list = List<ChannelItem>.from(channels.value);
    final previous = list[index].isOn;
    list[index] = list[index].copyWith(isOn: !previous);
    channels.value = list;

    bool sent = false;

    // Try BLE first (instant, local)
    if (_ble.isConnected) {
      sent = await _ble.sendChannelCommand(list[index].name, list[index].isOn);
      isBleConnected.value = _ble.isConnected;
    }

    // Fall back to MQTT (remote)
    if (!sent) {
      await _ensureRealtimeConnected();
      sent = await _mqtt.publishChannelCommand(
        channelName: list[index].name,
        isOn: list[index].isOn,
      );
    }

    if (!sent) {
      list[index] = list[index].copyWith(isOn: previous);
      channels.value = list;
      return;
    }
    if (homeId != null) await _fs.updateChannelState(homeId!, list[index].name, list[index].isOn);
  }

  Future<void> deleteChannel(String channelName) async {
    channels.value = channels.value.where((c) => c.name != channelName).toList();
    if (homeId != null) {
      await _fs.deleteChannel(homeId!, channelName);
      // Unregister the MAC for this channel so it can be re-provisioned
      // Channel name is typically the device name/MAC — unregister by channel name as MAC
      await _fs.unregisterDevice(homeId!, channelName);
    }
  }

  Future<void> clearDevicesInChannel(String channelName) async {
    final list = List<ChannelItem>.from(channels.value);
    final ci = list.indexWhere((c) => c.name == channelName);
    if (ci == -1) return;
    list[ci] = list[ci].copyWith(devices: []);
    channels.value = list;
    if (homeId != null) await _fs.clearChannelDevices(homeId!, channelName);
  }

  Future<void> renameChannel(String oldName, String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    final list = List<ChannelItem>.from(channels.value);
    final ci = list.indexWhere((c) => c.name == oldName);
    if (ci == -1) return;
    final exists = list.any((c) => c.name.toLowerCase() == trimmed.toLowerCase() && c.name != oldName);
    if (exists) throw Exception('A channel with this name already exists.');
    final updatedDevices = list[ci].devices.map((d) => d.copyWith(channelName: trimmed)).toList();
    final updatedChannel = list[ci].copyWith(name: trimmed, devices: updatedDevices);
    list[ci] = updatedChannel;
    channels.value = list;
    if (homeId != null) await _fs.renameChannel(homeId!, oldName, updatedChannel);
  }

  // ══════════════════════════════════════════════════════════════════════════
  //  DEVICE OPERATIONS
  // ══════════════════════════════════════════════════════════════════════════

  Future<void> toggleDevice(String channelName, int deviceIndex) async {
    // Check permission
    if (!isDeviceAllowed(channelName, deviceIndex)) {
      debugPrint('Permission denied: $channelName|||$deviceIndex');
      return;
    }
    final list = List<ChannelItem>.from(channels.value);
    final ci = list.indexWhere((c) => c.name == channelName);
    if (ci == -1) return;
    final devices = List<DeviceItem>.from(list[ci].devices);
    final previous = devices[deviceIndex].isOn;
    devices[deviceIndex] = devices[deviceIndex].copyWith(isOn: !previous);
    list[ci] = list[ci].copyWith(devices: devices);
    channels.value = list;

    bool sent = false;

    // Try BLE first (instant, local)
    if (_ble.isConnected) {
      sent = await _ble.sendPlugCommand(
        channelName,
        devices[deviceIndex].plug,
        devices[deviceIndex].isOn,
      );
      isBleConnected.value = _ble.isConnected;
    }

    // Fall back to MQTT (remote)
    if (!sent) {
      await _ensureRealtimeConnected();
      sent = await _mqtt.publishDeviceCommand(
        channelName: channelName,
        deviceName: devices[deviceIndex].name,
        plug: devices[deviceIndex].plug,
        isOn: devices[deviceIndex].isOn,
      );
    }

    if (!sent) {
      devices[deviceIndex] = devices[deviceIndex].copyWith(isOn: previous);
      list[ci] = list[ci].copyWith(devices: devices);
      channels.value = list;
      return;
    }
    if (homeId != null) await _fs.updateDeviceState(homeId!, channelName, devices[deviceIndex], devices[deviceIndex].isOn);
  }

  Future<void> addDeviceToChannel(String channelName, DeviceItem device) async {
    final list = List<ChannelItem>.from(channels.value);
    final ci = list.indexWhere((c) => c.name == channelName);
    if (ci == -1) return;
    final devices = [...list[ci].devices, device];
    list[ci] = list[ci].copyWith(devices: devices);
    channels.value = list;
    if (homeId != null) await _fs.addDevice(homeId!, channelName, device);
  }

  Future<void> deleteDevice(String channelName, DeviceItem device) async {
    final list = List<ChannelItem>.from(channels.value);
    final ci = list.indexWhere((c) => c.name == channelName);
    if (ci == -1) return;
    final devices = list[ci].devices.where((d) => !(d.name == device.name && d.plug == device.plug)).toList();
    list[ci] = list[ci].copyWith(devices: devices);
    channels.value = list;
    if (homeId != null) await _fs.deleteDevice(homeId!, channelName, device);
  }

  Future<void> renameDevice(String channelName, DeviceItem device, String newName) async {
    final list = List<ChannelItem>.from(channels.value);
    final ci = list.indexWhere((c) => c.name == channelName);
    if (ci == -1) return;
    final devices = List<DeviceItem>.from(list[ci].devices);
    final di = devices.indexWhere((d) => d.name == device.name && d.plug == device.plug);
    if (di == -1) return;
    devices[di] = devices[di].copyWith(name: newName);
    list[ci] = list[ci].copyWith(devices: devices);
    channels.value = list;
    if (homeId != null) await _fs.renameDevice(homeId!, channelName, device, newName);
  }

  // ══════════════════════════════════════════════════════════════════════════
  //  SCENE OPERATIONS
  // ══════════════════════════════════════════════════════════════════════════

  Future<void> addScene(SceneItem scene) async {
    scenes.value = [...scenes.value, scene];
    if (homeId != null) await _fs.addScene(homeId!, scene);
  }

  // Active scene timers: sceneName -> Timer
  final Map<String, Timer> _sceneTimers = {};
  Timer? _scheduleChecker;

  void startScheduleChecker() {
    _scheduleChecker?.cancel();
    // Check every 30 seconds for more responsive scheduling
    _scheduleChecker = Timer.periodic(const Duration(seconds: 30), (_) {
      _checkSchedules();
    });
    _checkSchedules();
  }

  void stopScheduleChecker() {
    _scheduleChecker?.cancel();
    _scheduleChecker = null;
  }

  void _checkSchedules() {
    final now = DateTime.now();
    final currentMinutes = now.hour * 60 + now.minute;
    final currentDay = now.weekday - 1; // 0=Mon, 6=Sun

    for (var i = 0; i < scenes.value.length; i++) {
      final scene = scenes.value[i];
      if (!scene.hasSchedule) continue;

      if (scene.scheduleDays.isNotEmpty &&
          !scene.scheduleDays.contains(currentDay)) continue;

      final startMinutes = scene.scheduleStartHour! * 60 + scene.scheduleStartMinute!;
      final endMinutes   = scene.scheduleEndHour!   * 60 + scene.scheduleEndMinute!;

      final shouldBeOn = endMinutes > startMinutes
          ? currentMinutes >= startMinutes && currentMinutes < endMinutes
          : currentMinutes >= startMinutes || currentMinutes < endMinutes;

      if (shouldBeOn && !scene.isOn) {
        debugPrint('Schedule: turning ON "${scene.name}" at $currentMinutes (start=$startMinutes end=$endMinutes)');
        _activateScene(i, true);
      } else if (!shouldBeOn && scene.isOn) {
        debugPrint('Schedule: turning OFF "${scene.name}" at $currentMinutes (start=$startMinutes end=$endMinutes)');
        _activateScene(i, false);
      }
    }
  }

  // Activate/deactivate scene to a specific state (used by scheduler)
  Future<void> _activateScene(int index, bool targetOn) async {
    final list = List<SceneItem>.from(scenes.value);
    if (index >= list.length) return;
    final scene = list[index];
    if (scene.isOn == targetOn) return;
    list[index] = SceneItem(
      name: scene.name,
      deviceCount: scene.deviceCount,
      isOn: targetOn,
      icon: scene.icon,
      deviceKeys: scene.deviceKeys,
      timerMinutes: scene.timerMinutes,
      scheduleStartHour: scene.scheduleStartHour,
      scheduleStartMinute: scene.scheduleStartMinute,
      scheduleEndHour: scene.scheduleEndHour,
      scheduleEndMinute: scene.scheduleEndMinute,
      scheduleDays: scene.scheduleDays,
    );
    scenes.value = List.from(list);
    if (homeId != null) await _fs.updateSceneState(homeId!, scene.name, targetOn);

    // Cancel timer if turning off
    if (!targetOn) {
      _sceneTimers[scene.name]?.cancel();
      _sceneTimers.remove(scene.name);
    }

    final devicesToControl = <MapEntry<String, int>>[];
    if (scene.deviceKeys.isNotEmpty) {
      for (final key in scene.deviceKeys) {
        final parts = key.split('|||');
        if (parts.length != 2) continue;
        final channelName = parts[0];
        final deviceIndex = int.tryParse(parts[1]);
        if (deviceIndex == null) continue;
        final ci = channels.value.indexWhere((c) => c.name == channelName);
        if (ci == -1 || deviceIndex >= channels.value[ci].devices.length) continue;
        devicesToControl.add(MapEntry(channelName, deviceIndex));
      }
    } else {
      for (final ch in channels.value) {
        for (var i = 0; i < ch.devices.length; i++) {
          devicesToControl.add(MapEntry(ch.name, i));
        }
      }
    }
    for (final entry in devicesToControl) {
      await _setDeviceState(entry.key, entry.value, targetOn);
    }
  }

  Future<void> toggleScene(int index) async {
    final list = List<SceneItem>.from(scenes.value);
    final scene = list[index];
    // Check scene permission
    if (!isSceneAllowed(scene.name)) {
      debugPrint('Scene permission denied: ${scene.name}');
      return;
    }
    final newIsOn = !scene.isOn;
    list[index] = SceneItem(
      name: scene.name,
      deviceCount: scene.deviceCount,
      isOn: newIsOn,
      icon: scene.icon,
      deviceKeys: scene.deviceKeys,
      timerMinutes: scene.timerMinutes,
      scheduleStartHour: scene.scheduleStartHour,
      scheduleStartMinute: scene.scheduleStartMinute,
      scheduleEndHour: scene.scheduleEndHour,
      scheduleEndMinute: scene.scheduleEndMinute,
      scheduleDays: scene.scheduleDays,
    );
    scenes.value = List.from(list);
    if (homeId != null) await _fs.updateSceneState(homeId!, scene.name, newIsOn);

    // Collect devices to control
    final devicesToControl = <MapEntry<String, int>>[];

    if (scene.deviceKeys.isNotEmpty) {
      for (final key in scene.deviceKeys) {
        final parts = key.split('|||');
        if (parts.length != 2) continue;
        final channelName = parts[0];
        final deviceIndex = int.tryParse(parts[1]);
        if (deviceIndex == null) continue;
        final ci = channels.value.indexWhere((c) => c.name == channelName);
        if (ci == -1 || deviceIndex >= channels.value[ci].devices.length) continue;
        devicesToControl.add(MapEntry(channelName, deviceIndex));
      }
    } else {
      // No devices assigned — control all devices
      for (final ch in channels.value) {
        for (var i = 0; i < ch.devices.length; i++) {
          devicesToControl.add(MapEntry(ch.name, i));
        }
      }
    }

    // SET each device to the scene's new state (not toggle)
    for (final entry in devicesToControl) {
      await _setDeviceState(entry.key, entry.value, newIsOn);
    }

    // Cancel any existing timer for this scene
    _sceneTimers[scene.name]?.cancel();
    _sceneTimers.remove(scene.name);

    // If turning ON and timer is set, schedule auto-off
    if (newIsOn && scene.timerMinutes > 0) {
      _sceneTimers[scene.name] = Timer(
        Duration(minutes: scene.timerMinutes),
        () async {
          final currentList = List<SceneItem>.from(scenes.value);
          final idx = currentList.indexWhere((s) => s.name == scene.name);
          if (idx != -1 && currentList[idx].isOn) {
            await toggleScene(idx);
          }
        },
      );
    }
  }

  // Set a device to a specific state (not toggle)
  Future<void> _setDeviceState(String channelName, int deviceIndex, bool targetState) async {
    final list = List<ChannelItem>.from(channels.value);
    final ci = list.indexWhere((c) => c.name == channelName);
    if (ci == -1) return;
    final devices = List<DeviceItem>.from(list[ci].devices);
    if (deviceIndex >= devices.length) return;

    // Only send command if state needs to change
    if (devices[deviceIndex].isOn == targetState) return;

    devices[deviceIndex] = devices[deviceIndex].copyWith(isOn: targetState);
    list[ci] = list[ci].copyWith(devices: devices);
    channels.value = list;

    bool sent = false;
    if (_ble.isConnected) {
      sent = await _ble.sendPlugCommand(channelName, devices[deviceIndex].plug, targetState);
      isBleConnected.value = _ble.isConnected;
    }
    if (!sent) {
      await _ensureRealtimeConnected();
      sent = await _mqtt.publishDeviceCommand(
        channelName: channelName,
        deviceName: devices[deviceIndex].name,
        plug: devices[deviceIndex].plug,
        isOn: targetState,
      );
    }
    if (!sent) {
      // Revert on failure
      devices[deviceIndex] = devices[deviceIndex].copyWith(isOn: !targetState);
      list[ci] = list[ci].copyWith(devices: devices);
      channels.value = list;
      return;
    }
    if (homeId != null) {
      await _fs.updateDeviceState(homeId!, channelName, devices[deviceIndex], targetState);
    }
  }

  Future<void> deleteScene(String sceneName) async {
    scenes.value = scenes.value.where((s) => s.name != sceneName).toList();
    if (homeId != null) await _fs.deleteScene(homeId!, sceneName);
  }

  // ══════════════════════════════════════════════════════════════════════════
  //  MQTT INBOUND
  // ══════════════════════════════════════════════════════════════════════════

  Future<void> _handleMqttEvent(MqttInboundEvent event) async {
    if (event.type == MqttInboundType.channelState) {
      final channelName = _readString(event.payload, keys: const ['channelName', 'channel', 'name']);
      final isOn = _readBool(event.payload, keys: const ['isOn', 'state', 'value']);
      if (channelName == null || channelName.isEmpty || isOn == null) return;

      final list = List<ChannelItem>.from(channels.value);
      final ci = list.indexWhere((c) => c.name == channelName);
      if (ci == -1) {
        final created = ChannelItem(name: channelName, isOn: isOn);
        channels.value = [...list, created];
        if (homeId != null) await _fs.addChannel(homeId!, created);
      } else {
        list[ci] = list[ci].copyWith(isOn: isOn);
        channels.value = list;
      }
      if (homeId != null) await _fs.updateChannelState(homeId!, channelName, isOn);
      return;
    }

    if (event.type == MqttInboundType.deviceState) {
      final channelName = _readString(event.payload, keys: const ['channelName', 'channel']);
      final deviceName  = _readString(event.payload, keys: const ['deviceName', 'device', 'name']);
      final plug = _readString(event.payload, keys: const ['plug', 'pin']) ?? 'Plug 1';
      final isOn = _readBool(event.payload, keys: const ['isOn', 'state', 'value']);
      if (channelName == null || channelName.isEmpty || deviceName == null || deviceName.isEmpty || isOn == null) return;

      final list = List<ChannelItem>.from(channels.value);
      final ci = list.indexWhere((c) => c.name == channelName);
      ChannelItem channel;
      if (ci == -1) {
        channel = ChannelItem(name: channelName, isOn: true, devices: []);
        list.add(channel);
      } else {
        channel = list[ci];
      }

      final devices = List<DeviceItem>.from(channel.devices);
      final di = devices.indexWhere((d) => d.name == deviceName && d.plug == plug);
      DeviceItem current;
      if (di == -1) {
        current = DeviceItem(name: deviceName, channelName: channelName, plug: plug, icon: Icons.device_unknown, isOn: isOn);
        devices.add(current);
        if (homeId != null) await _fs.addDevice(homeId!, channelName, current);
      } else {
        current = devices[di].copyWith(isOn: isOn);
        devices[di] = current;
      }

      final updatedChannel = channel.copyWith(devices: devices);
      if (ci == -1) {
        list[list.length - 1] = updatedChannel;
        if (homeId != null) await _fs.addChannel(homeId!, updatedChannel);
      } else {
        list[ci] = updatedChannel;
      }
      channels.value = list;
      if (homeId != null) await _fs.updateDeviceState(homeId!, channelName, current, isOn);
      return;
    }

    if (event.type == MqttInboundType.telemetry) {
      lastTelemetry.value = Map<String, dynamic>.from(event.payload);
      return;
    }

    if (event.type == MqttInboundType.ack) {
      lastAck.value = Map<String, dynamic>.from(event.payload);
    }
  }

  String? _readString(Map<String, dynamic> data, {required List<String> keys}) {
    for (final key in keys) {
      final raw = data[key];
      if (raw is String && raw.trim().isNotEmpty) return raw.trim();
      if (raw is num) return raw.toString();
    }
    return null;
  }

  bool? _readBool(Map<String, dynamic> data, {required List<String> keys}) {
    for (final key in keys) {
      final raw = data[key];
      if (raw is bool) return raw;
      if (raw is num) return raw != 0;
      if (raw is String) {
        final v = raw.trim().toLowerCase();
        if (v == '1' || v == 'true' || v == 'on') return true;
        if (v == '0' || v == 'false' || v == 'off') return false;
      }
    }
    return null;
  }

  Future<void> _ensureRealtimeConnected() async {
    if (_mqtt.isConnected) return;
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || uid.trim().isEmpty) return;
    try {
      await _mqtt.connectForUser(uid, homeId: homeId);
    } catch (e) {
      debugPrint('MQTT ensure connect failed: $e');
    }
  }
}
