import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';

import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import '../models/app_store.dart';

enum MqttInboundType {
  channelState,
  deviceState,
  telemetry,
  ack,
}

class MqttInboundEvent {
  final MqttInboundType type;
  final Map<String, dynamic> payload;
  const MqttInboundEvent({required this.type, required this.payload});
}

class _BrokerConfig {
  final String host;
  final int port;
  final bool useWebSocket;
  const _BrokerConfig(this.host, this.port, {this.useWebSocket = false});
}

class MqttService {
  MqttService._();
  static final MqttService instance = MqttService._();

  static const List<_BrokerConfig> _brokers = [
    _BrokerConfig('test.mosquitto.org', 1883, useWebSocket: false),
    _BrokerConfig('test.mosquitto.org', 8080, useWebSocket: true),
  ];

  // Firmware uses MAC-based topics: {MAC}/cmd and {MAC}/status
  // MAC is stored as "C8:47:8C:42:88:48" in Firestore
  // Topic uses MAC with colons: "C8:47:8C:42:88:48/cmd"
  static String cmdTopic(String mac)    => '$mac/cmd';
  static String statusTopic(String mac) => '$mac/status';

  // Registered device MACs for this home — set after loading from Firestore
  final Set<String> _registeredMacs = {};

  void setRegisteredMacs(List<String> macs) {
    _registeredMacs.clear();
    // For each stored MAC, add all variants (WiFi MAC could be BLE MAC ±2)
    // This ensures we subscribe/publish to the correct topic regardless of
    // whether the WiFi MAC or BLE MAC was stored during provisioning
    for (final mac in macs) {
      final normalized = mac.toUpperCase().replaceAll(':', '').replaceAll('-', '');
      final base = int.tryParse(normalized, radix: 16);
      if (base != null) {
        for (final offset in [-2, -1, 0, 1, 2]) {
          final variant = (base + offset)
              .toRadixString(16).toUpperCase().padLeft(12, '0');
          // Format as colon MAC
          final colonMac = '${variant.substring(0,2)}:${variant.substring(2,4)}:'
              '${variant.substring(4,6)}:${variant.substring(6,8)}:'
              '${variant.substring(8,10)}:${variant.substring(10,12)}';
          _registeredMacs.add(colonMac);
        }
      } else {
        _registeredMacs.add(mac.toUpperCase());
      }
    }
    // Re-subscribe if already connected
    if (isConnected) _subscribeTopics();
  }

  final StreamController<MqttInboundEvent> _eventsCtrl =
      StreamController<MqttInboundEvent>.broadcast();

  MqttServerClient? _client;
  String? _uid;
  bool _connecting = false;
  Future<void>? _connectFuture; // single in-flight connection future

  // Track plug states per channel: channelName -> [plug1, plug2, plug3, plug4]
  final Map<String, List<bool>> _plugStates = {};

  Stream<MqttInboundEvent> get events => _eventsCtrl.stream;

  bool get isConnected =>
      _client?.connectionStatus?.state == MqttConnectionState.connected;

  bool get isConnecting => _connecting;

  Future<void> connectForUser(String uid, {String? homeId}) async {
    final topicId = homeId ?? uid;
    if (isConnected && _uid == topicId) return;

    // If a connection is already in flight, wait for it then return
    if (_connectFuture != null) {
      await _connectFuture!.catchError((_) {});
      return;
    }

    _connectFuture = _doConnect(topicId);
    try {
      await _connectFuture!;
    } finally {
      _connectFuture = null;
    }
  }

  Future<void> _doConnect(String topicId) async {
    _connecting = true;
    _client?.disconnect();
    _client = null;

    final safeId = topicId
        .replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '')
        .substring(0, topicId.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '').length.clamp(0, 15));
    final clientId = 'fl_${safeId}_${DateTime.now().millisecondsSinceEpoch}';

    debugPrint('MQTT attempting connect, clientId=$clientId topicId=$topicId');

    for (final broker in _brokers) {
      debugPrint('MQTT trying ${broker.host}:${broker.port} ws=${broker.useWebSocket}');
      final host = broker.useWebSocket ? 'ws://${broker.host}' : broker.host;
      final c = MqttServerClient.withPort(host, clientId, broker.port);
      c.logging(on: false);
      c.useWebSocket = broker.useWebSocket;
      c.keepAlivePeriod = 20;
      c.connectTimeoutPeriod = 8000;
      c.autoReconnect = false;
      c.onDisconnected = _onDisconnected;
      c.onConnected = _onConnected;
      c.connectionMessage = MqttConnectMessage()
          .withClientIdentifier(clientId)
          .startClean()
          .withWillQos(MqttQos.atLeastOnce);

      try {
        final status = await c.connect();
        debugPrint('MQTT connect status: ${status?.state} returnCode: ${status?.returnCode}');
      } catch (e) {
        debugPrint('MQTT connect exception on ${broker.host}: $e');
        c.disconnect();
        continue;
      }

      if (c.connectionStatus?.state == MqttConnectionState.connected) {
        debugPrint('MQTT connected to ${broker.host}:${broker.port}');
        _uid = topicId;
        _client = c;
        _connecting = false;
        _subscribeTopics();
        c.updates?.listen(_onMessage);
        return;
      }

      debugPrint('MQTT not connected on ${broker.host}, state=${c.connectionStatus?.state}');
      c.disconnect();
    }

    _connecting = false;
    throw Exception('MQTT connection failed on all brokers.');
  }

  Future<void> disconnect() async {
    _connecting = false;
    _connectFuture = null;
    _client?.disconnect();
    _client = null;
    _uid = null;
  }

  // Sync plug states from known device list (call before publishing to ensure accurate *XXXX# command)
  void syncPlugStates(String channelName, List<DeviceItem> devices) {
    final states = List<bool>.filled(4, false);
    for (final d in devices) {
      final idx = _plugIndex(d.plug);
      if (idx >= 0 && idx < 4) states[idx] = d.isOn;
    }
    _plugStates[channelName] = states;
  }

  // Build the 4-digit command string for a channel — * prefix required by ESP32
  // e.g. plug 1 ON, rest OFF = "*1000"
  String _buildPlugCommand(String channelName, String plug, bool isOn) {
    final states = _plugStates[channelName] ?? [false, false, false, false];
    final plugIndex = _plugIndex(plug);
    if (plugIndex >= 0 && plugIndex < 4) states[plugIndex] = isOn;
    _plugStates[channelName] = states;
    return '*${states.map((s) => s ? "1" : "0").join()}#';
  }

  // Build command string for entire channel on/off
  String _buildChannelCommand(String channelName, bool isOn) {
    final states = List<bool>.filled(4, isOn);
    _plugStates[channelName] = states;
    return '*${states.map((s) => s ? "1" : "0").join()}#';
  }

  int _plugIndex(String plug) {
    // "Plug 1" -> 0, "Plug 2" -> 1, etc.
    final match = RegExp(r'\d+').firstMatch(plug);
    if (match == null) return 0;
    return (int.tryParse(match.group(0) ?? '1') ?? 1) - 1;
  }

  Future<bool> publishChannelCommand({
    required String channelName,
    required bool isOn,
    String? mac,
  }) async {
    if (!await _ensureConnected()) return false;
    final cmd = _buildChannelCommand(channelName, isOn);
    try {
      final topic = _resolveCmdTopic(mac);
      _publishRaw(topic, cmd);
      return true;
    } catch (e) {
      debugPrint('MQTT publish channel failed: $e');
      return false;
    }
  }

  Future<bool> publishDeviceCommand({
    required String channelName,
    required String deviceName,
    required String plug,
    required bool isOn,
    String? mac,
  }) async {
    if (!await _ensureConnected()) return false;
    final cmd = _buildPlugCommand(channelName, plug, isOn);
    try {
      final topic = _resolveCmdTopic(mac);
      _publishRaw(topic, cmd);
      return true;
    } catch (e) {
      debugPrint('MQTT publish device failed: $e');
      return false;
    }
  }

  // Resolve the correct command topic
  // Firmware subscribes to WiFi MAC / cmd
  // WiFi MAC = BLE MAC - 1 (on this ESP32 chip variant)
  // We subtract 1 from stored MAC to get WiFi MAC
  String _resolveCmdTopic(String? mac) {
    final baseMac = mac ?? (_registeredMacs.isNotEmpty
        ? _registeredMacs.first
        : null);
    if (baseMac == null) return 'AWB_SMSW/cmd'; // fallback

    // Convert to int, subtract 1 to get WiFi MAC from BLE MAC
    final normalized = baseMac.toUpperCase().replaceAll(':', '').replaceAll('-', '');
    final base = int.tryParse(normalized, radix: 16);
    if (base == null) return cmdTopic(baseMac);

    // WiFi MAC = stored MAC - 1 (BLE MAC offset on this chip)
    final wifiMacHex = (base - 1).toRadixString(16).toUpperCase().padLeft(12, '0');
    final wifiMac = '${wifiMacHex.substring(0,2)}:${wifiMacHex.substring(2,4)}:'
        '${wifiMacHex.substring(4,6)}:${wifiMacHex.substring(6,8)}:'
        '${wifiMacHex.substring(8,10)}:${wifiMacHex.substring(10,12)}';
    return cmdTopic(wifiMac);
  }

  void _subscribeTopics() {
    if (!isConnected) return;
    if (_registeredMacs.isEmpty) {
      // Fallback wildcard subscription until MACs are loaded
      _client!.subscribe('+/status', MqttQos.atMostOnce);
      debugPrint('MQTT subscribed to +/status (wildcard, no MACs yet)');
    } else {
      for (final mac in _registeredMacs) {
        final topic = statusTopic(mac);
        _client!.subscribe(topic, MqttQos.atMostOnce);
        debugPrint('MQTT subscribed to $topic');
      }
    }
  }

  void _publishRaw(String topic, String message) {
    final builder = MqttClientPayloadBuilder();
    builder.addString(message);
    _client!.publishMessage(topic, MqttQos.atMostOnce, builder.payload!);
    debugPrint('MQTT >> $topic : $message');
  }

  void _onMessage(List<MqttReceivedMessage<MqttMessage>> messages) {
    for (final msg in messages) {
      final rec = msg.payload as MqttPublishMessage;
      final raw = MqttPublishPayload.bytesToStringAsString(rec.payload.message).trim();
      debugPrint('MQTT << ${msg.topic} : $raw');

      // Extract MAC from topic: "C8:47:8C:42:88:48/status" → "C8:47:8C:42:88:48"
      String? topicMac;
      if (msg.topic.contains('/status')) {
        topicMac = msg.topic.split('/status').first.toUpperCase();
      }

      // Firmware sends: *1010  (with or without trailing #)
      // Strip * prefix and optional # suffix
      final clean = raw.replaceAll(RegExp(r'^\*|#$'), '').trim();
      if (RegExp(r'^[01]{4}$').hasMatch(clean)) {
        _eventsCtrl.add(MqttInboundEvent(
          type: MqttInboundType.deviceState,
          payload: {
            if (topicMac != null) 'deviceId': topicMac,
            'plugStates': clean,
            'plug1': clean[0] == '1',
            'plug2': clean[1] == '1',
            'plug3': clean[2] == '1',
            'plug4': clean[3] == '1',
          },
        ));
        return;
      }

      // JSON format
      try {
        final decoded = _safeJson(raw);
        if (decoded != null) {
          _eventsCtrl.add(MqttInboundEvent(
            type: MqttInboundType.deviceState,
            payload: {
              if (topicMac != null) 'deviceId': topicMac,
              ...decoded,
            },
          ));
        }
      } catch (_) {}
    }
  }

  Map<String, dynamic>? _safeJson(String raw) {
    try {
      final obj = jsonDecode(raw);
      if (obj is Map<String, dynamic>) return obj;
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _ensureConnected() async {
    if (isConnected) return true;
    final topicId = _uid;
    if (topicId == null) return false;
    try {
      await connectForUser(topicId).timeout(const Duration(seconds: 5));
      return isConnected;
    } catch (e) {
      debugPrint('MQTT reconnect failed: $e');
      return false;
    }
  }

  void _onConnected() => debugPrint('MQTT connected callback fired');
  void _onDisconnected() => debugPrint('MQTT disconnected, state=${_client?.connectionStatus?.state}');
}
