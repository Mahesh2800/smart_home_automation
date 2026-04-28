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

class _MqttBrokerEndpoint {
  final String label;
  final String host;
  final int port;
  final bool useWebSocket;

  const _MqttBrokerEndpoint({
    required this.label,
    required this.host,
    required this.port,
    this.useWebSocket = false,
  });
}

class MqttInboundEvent {
  final MqttInboundType type;
  final Map<String, dynamic> payload;
  const MqttInboundEvent({required this.type, required this.payload});
}

class MqttService {
  MqttService._();
  static final MqttService instance = MqttService._();

  static const String _brokerHost = 'broker.emqx.io';
  static const int _brokerPort = 1883;
  static const String _brokerHostWs = 'broker.emqx.io';
  static const int _brokerPortWs = 8083;
  static const int _brokerPortWss = 8084;
  static const String _mqttUser = 'ApsisSmartHome';
  static const String _mqttPass = 'Apsis1234';

  static String cmdTopic(String mac) => '$mac/cmd';
  static String statusTopic(String mac) => '$mac/status';

  // Registered device MACs for this home
  final Set<String> _registeredMacs = {};

  void setRegisteredMacs(List<String> macs) {
    _registeredMacs.clear();
    for (final mac in macs) {
      final normalized =
          mac.toUpperCase().replaceAll(':', '').replaceAll('-', '');
      final base = int.tryParse(normalized, radix: 16);
      if (base != null) {
        for (final offset in [-2, -1, 0, 1, 2]) {
          final variant =
              (base + offset).toRadixString(16).toUpperCase().padLeft(12, '0');
          final colonMac =
              '${variant.substring(0, 2)}:${variant.substring(2, 4)}:'
              '${variant.substring(4, 6)}:${variant.substring(6, 8)}:'
              '${variant.substring(8, 10)}:${variant.substring(10, 12)}';
          _registeredMacs.add(colonMac);
        }
      } else {
        _registeredMacs.add(mac.toUpperCase());
      }
    }
    if (isConnected) _subscribeTopics();
  }

  final StreamController<MqttInboundEvent> _eventsCtrl =
      StreamController<MqttInboundEvent>.broadcast();

  MqttServerClient? _client;
  String? _uid;
  bool _connecting = false;
  Future<void>? _connectFuture;

  final Map<String, List<bool>> _plugStates = {};

  Stream<MqttInboundEvent> get events => _eventsCtrl.stream;

  bool get isConnected =>
      _client?.connectionStatus?.state == MqttConnectionState.connected;

  bool get isConnecting => _connecting;

  Future<void> connectForUser(String uid, {String? homeId}) async {
    final topicId = homeId ?? uid;
    if (isConnected && _uid == topicId) return;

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

    final clientId = 'flutter_${DateTime.now().millisecondsSinceEpoch}';
    debugPrint('MQTT attempting connect, clientId=$clientId topicId=$topicId');

    // Try TCP first, then WebSocket fallbacks. mqtt_client expects a full
    // websocket URI, including the /mqtt path used by EMQX public broker.
    const attempts = [
      _MqttBrokerEndpoint(
        label: 'tcp',
        host: _brokerHost,
        port: _brokerPort,
      ),
      _MqttBrokerEndpoint(
        label: 'ws',
        host: 'ws://$_brokerHostWs/mqtt',
        port: _brokerPortWs,
        useWebSocket: true,
      ),
      _MqttBrokerEndpoint(
        label: 'wss',
        host: 'wss://$_brokerHostWs/mqtt',
        port: _brokerPortWss,
        useWebSocket: true,
      ),
    ];

    for (final endpoint in attempts) {
      debugPrint(
        'MQTT trying ${endpoint.label} ${endpoint.host}:${endpoint.port}',
      );
      final c = MqttServerClient.withPort(
        endpoint.host,
        clientId,
        endpoint.port,
        maxConnectionAttempts: 1,
      );
      c.logging(on: false);
      c.setProtocolV311();
      c.useWebSocket = endpoint.useWebSocket;
      if (endpoint.useWebSocket) {
        c.websocketProtocols = MqttClientConstants.protocolsSingleDefault;
      }
      c.keepAlivePeriod = 20;
      c.connectTimeoutPeriod = 5000;
      c.autoReconnect = false;
      c.onDisconnected = _onDisconnected;
      c.onConnected = _onConnected;
      c.connectionMessage = MqttConnectMessage()
          .withClientIdentifier(clientId)
          .authenticateAs(_mqttUser, _mqttPass)
          .startClean();

      try {
        final status = await c.connect();
        debugPrint(
          'MQTT connect status: ${status?.state} '
          'returnCode: ${status?.returnCode}',
        );
      } catch (e) {
        debugPrint('MQTT connect exception on ${endpoint.label}: $e');
        try {
          c.disconnect();
        } catch (_) {}
        continue;
      }

      if (c.connectionStatus?.state == MqttConnectionState.connected) {
        debugPrint('MQTT connected to ${endpoint.label}');
        _uid = topicId;
        _client = c;
        _connecting = false;
        _subscribeTopics();
        c.updates?.listen(_onMessage);
        return;
      }

      debugPrint(
        'MQTT not connected on ${endpoint.label}, '
        'state=${c.connectionStatus?.state} '
        'returnCode=${c.connectionStatus?.returnCode}',
      );
      try {
        c.disconnect();
      } catch (_) {}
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

  void syncPlugStates(String channelName, List<DeviceItem> devices) {
    final states = List<bool>.filled(4, false);
    for (final d in devices) {
      final idx = _plugIndex(d.plug);
      if (idx >= 0 && idx < 4) states[idx] = d.isOn;
    }
    _plugStates[channelName] = states;
  }

  String _buildPlugCommand(String channelName, String plug, bool isOn) {
    final states = _plugStates[channelName] ?? [false, false, false, false];
    final plugIndex = _plugIndex(plug);
    if (plugIndex >= 0 && plugIndex < 4) states[plugIndex] = isOn;
    _plugStates[channelName] = states;
    return '*${states.map((s) => s ? "1" : "0").join()}#';
  }

  String _buildChannelCommand(String channelName, bool isOn) {
    final states = List<bool>.filled(4, isOn);
    _plugStates[channelName] = states;
    return '*${states.map((s) => s ? "1" : "0").join()}#';
  }

  int _plugIndex(String plug) {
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
      for (final topic in _resolveCmdTopics(mac)) {
        _publishRaw(topic, cmd);
      }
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
      for (final topic in _resolveCmdTopics(mac)) {
        _publishRaw(topic, cmd);
      }
      return true;
    } catch (e) {
      debugPrint('MQTT publish device failed: $e');
      return false;
    }
  }

  List<String> _resolveCmdTopics(String? mac) {
    final baseMac =
        mac ?? (_registeredMacs.isNotEmpty ? _registeredMacs.first : null);
    if (baseMac == null) return ['AWB_SMSW/cmd'];

    final normalized =
        baseMac.toUpperCase().replaceAll(':', '').replaceAll('-', '');
    final base = int.tryParse(normalized, radix: 16);
    if (base == null) return [cmdTopic(baseMac)];

    final topics = <String>{};
    for (final offset in [0, -1, 1, -2, 2]) {
      final macHex =
          (base + offset).toRadixString(16).toUpperCase().padLeft(12, '0');
      final topicMac = '${macHex.substring(0, 2)}:${macHex.substring(2, 4)}:'
          '${macHex.substring(4, 6)}:${macHex.substring(6, 8)}:'
          '${macHex.substring(8, 10)}:${macHex.substring(10, 12)}';
      topics.add(cmdTopic(topicMac));
    }
    return topics.toList(growable: false);
  }

  void _subscribeTopics() {
    if (!isConnected) return;
    if (_registeredMacs.isEmpty) {
      _client!.subscribe('+/status', MqttQos.atMostOnce);
      debugPrint('MQTT subscribed to +/status (wildcard)');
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
      final raw =
          MqttPublishPayload.bytesToStringAsString(rec.payload.message).trim();
      debugPrint('MQTT << ${msg.topic} : $raw');

      String? topicMac;
      if (msg.topic.contains('/status')) {
        topicMac = msg.topic.split('/status').first.toUpperCase();
      }

      // Firmware sends: "C8:47:8C:42:88:48,*1010#" (MAC,plugstate)
      // or legacy: "*1010#"
      String parseRaw = raw;
      if (raw.contains(',')) {
        final parts = raw.split(',');
        if (parts.length == 2) {
          // MAC is in payload — use it to identify device
          final payloadMac = parts[0].trim().toUpperCase();
          topicMac ??= payloadMac;
          parseRaw = parts[1].trim();
        }
      }

      final clean = parseRaw.replaceAll(RegExp(r'^\*|#$'), '').trim();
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
      await connectForUser(topicId).timeout(const Duration(seconds: 18));
      return isConnected;
    } catch (e) {
      debugPrint('MQTT reconnect failed: $e');
      return false;
    }
  }

  void _onConnected() => debugPrint('MQTT connected callback fired');
  void _onDisconnected() => debugPrint(
      'MQTT disconnected, state=${_client?.connectionStatus?.state}');
}
