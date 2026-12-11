import 'dart:async';

import 'package:flutter/services.dart';

part 'src/ble_peripheral.dart';

enum BleStatus {
  unknown,
  unsupported,
  unauthorized,
  off,
  turningOn,
  on,
  turningOff,
  resetting,
}

enum BleConnectionState { connecting, connected, disconnecting, disconnected }

enum BleWriteMode { withResponse, withoutResponse }

enum BleConnectionPriority { balanced, high, lowPower }

enum BleBondState { none, bonding, bonded }

enum BlePhy { unknown, le1M, le2M, leCoded }

typedef BlePhyStatus = ({BlePhy transmit, BlePhy receive});

typedef BleWebDevice = ({String deviceId, String? name});

typedef BleBondEvent = ({String deviceId, BleBondState state});

typedef BleScanState = ({bool isScanning, String? reason});

typedef BleConnectionEvent = ({
  String deviceId,
  BleConnectionState state,
  String? error,
});

typedef BleNotification = ({
  BleCharacteristic characteristic,
  Uint8List value,
});

typedef BleAdvertisement = ({
  String deviceId,
  String? name,
  int rssi,
  List<String> serviceUuids,
  Map<String, Uint8List> serviceData,
  Uint8List? manufacturerData,
  Map<int, Uint8List> manufacturerEntries,
  Uint8List? rawBytes,
  int? txPower,
  bool? connectable,
});

typedef BleService = ({String uuid, List<BleCharacteristic> characteristics});

/// A characteristic in the current GATT database of a connected peripheral.
final class BleCharacteristic {
  const BleCharacteristic({
    required this.deviceId,
    required this.serviceUuid,
    required this.uuid,
    this.properties = const [],
    this.descriptorUuids = const [],
    this.handle,
    this.isNotifying = false,
  });

  final String deviceId;
  final String serviceUuid;
  final String uuid;
  final List<String> properties;
  final List<String> descriptorUuids;

  /// Opaque address for this instance in the current discovery snapshot.
  final String? handle;

  /// Notification state when this characteristic metadata was emitted.
  final bool isNotifying;

  Map<String, Object> get _arguments => {
        'deviceId': deviceId,
        'serviceUuid': serviceUuid,
        'characteristicUuid': uuid,
        if (handle != null) 'handle': handle!,
      };

  factory BleCharacteristic._fromMap(Map<Object?, Object?> map) =>
      BleCharacteristic(
        deviceId: map['deviceId'] as String,
        serviceUuid: map['serviceUuid'] as String,
        uuid: map['characteristicUuid'] as String,
        handle: map['handle'] as String?,
        isNotifying: map['isNotifying'] as bool? ?? false,
        properties: List.unmodifiable(
            (map['properties'] as List?)?.cast<String>() ?? const <String>[]),
        descriptorUuids: List.unmodifiable(
            (map['descriptorUuids'] as List?)?.cast<String>() ??
                const <String>[]),
      );
}

/// Process-wide BLE central. Subscribe to streams before starting operations.
final class SmkBle {
  SmkBle._() {
    _channel.setMethodCallHandler(_handleEvent);
  }

  static final SmkBle instance = SmkBle._();

  final BlePeripheral peripheral = BlePeripheral._();
  static const _channel = MethodChannel('com.smk.smk_ble_package/ble');
  final _status = StreamController<BleStatus>.broadcast();
  final _advertisements = StreamController<BleAdvertisement>.broadcast();
  final _connections = StreamController<BleConnectionEvent>.broadcast();
  final _notifications = StreamController<BleNotification>.broadcast();
  final _scanStates = StreamController<BleScanState>.broadcast();
  final _bondStates = StreamController<BleBondEvent>.broadcast();
  final _serviceChanges = StreamController<String>.broadcast();

  Stream<BleStatus> get statuses => _status.stream;
  Stream<BleAdvertisement> get advertisements => _advertisements.stream;
  Stream<BleConnectionEvent> get connections => _connections.stream;
  Stream<BleNotification> get notifications => _notifications.stream;
  Stream<BleScanState> get scanStates => _scanStates.stream;

  /// Device IDs whose previously discovered GATT attributes were invalidated.
  Stream<String> get serviceChanges => _serviceChanges.stream;

  /// Android system bond changes, including changes initiated in Settings.
  Stream<BleBondEvent> get bondStates => _bondStates.stream;

  /// Call before any other operation. On iOS, supply a stable identifier to
  /// opt into Core Bluetooth state restoration across eligible relaunches.
  Future<void> initialize({String? iosRestoreIdentifier}) {
    if (iosRestoreIdentifier != null && iosRestoreIdentifier.trim().isEmpty) {
      throw ArgumentError.value(iosRestoreIdentifier, 'iosRestoreIdentifier');
    }
    return _channel.invokeMethod<void>('initialize', {
      'restoreIdentifier': iosRestoreIdentifier,
    });
  }

  Future<BleStatus> status() async =>
      BleStatus.values.byName((await _channel.invokeMethod<String>('status'))!);

  /// Waits for the adapter to become ready, including during iOS startup.
  Future<void> waitUntilReady({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final ready = Completer<void>();
    final subscription = statuses.listen((state) {
      if (state == BleStatus.on && !ready.isCompleted) ready.complete();
    });
    try {
      if (await status() == BleStatus.on) return;
      await ready.future.timeout(timeout);
    } finally {
      unawaited(subscription.cancel());
    }
  }

  /// Prompts for Bluetooth runtime permissions where applicable.
  Future<bool> requestPermissions() async =>
      (await _channel.invokeMethod<bool>('requestPermissions'))!;

  /// Starts the central's single scan. Repeated advertisements may be emitted.
  Future<void> startScan({
    List<String> serviceUuids = const [],
    Duration? timeout,
    bool allowDuplicates = false,
  }) =>
      _channel.invokeMethod<void>('startScan', {
        'serviceUuids': serviceUuids,
        'timeoutMs': timeout == null ? null : _milliseconds(timeout, 'timeout'),
        'allowDuplicates': allowDuplicates,
      });

  Future<void> stopScan() => _channel.invokeMethod<void>('stopScan');

  Future<bool> isScanning() async =>
      (await _channel.invokeMethod<bool>('isScanning'))!;

  /// Opens the browser device chooser. Call directly from a user gesture.
  /// Service access is limited to filters and [optionalServiceUuids].
  Future<BleWebDevice> requestWebDevice({
    List<String> serviceUuids = const [],
    List<String> optionalServiceUuids = const [],
    String? namePrefix,
  }) async {
    final device =
        (await _channel.invokeMapMethod<String, Object?>('requestWebDevice', {
      'serviceUuids': serviceUuids,
      'optionalServiceUuids': optionalServiceUuids,
      'namePrefix': namePrefix,
    }))!;
    return (
      deviceId: device['deviceId'] as String,
      name: device['name'] as String?
    );
  }

  /// Completes when the native GATT connection is established.
  Future<void> connect(
    String deviceId, {
    Duration timeout = const Duration(seconds: 20),
  }) =>
      _device<void>('connect', deviceId, {
        'timeoutMs': _milliseconds(timeout, 'timeout'),
      });

  Future<void> disconnect(String deviceId) =>
      _device<void>('disconnect', deviceId);

  /// Reconnects a previously saved identifier. Save IDs in the host app.
  Future<void> restoreConnection(
    String deviceId, {
    Duration timeout = const Duration(seconds: 20),
  }) =>
      connect(deviceId, timeout: timeout);

  /// Includes peripherals adopted from iOS state restoration once connected.
  Future<List<String>> connectedDevices() async => List.unmodifiable(
      (await _channel.invokeListMethod<String>('connectedDevices'))!);

  Future<List<BleService>> discoverServices(String deviceId) async {
    final result =
        (await _device<List<Object?>>('discoverServices', deviceId))!;
    return List.unmodifiable(result.map((entry) {
      final map = entry as Map<Object?, Object?>;
      return (
        uuid: map['uuid'] as String,
        characteristics: List<BleCharacteristic>.unmodifiable(
          (map['characteristics'] as List).map(
            (item) => BleCharacteristic._fromMap(item as Map<Object?, Object?>),
          ),
        ),
      );
    }));
  }

  Future<Uint8List> read(BleCharacteristic characteristic) async =>
      (await _channel.invokeMethod<Uint8List>(
          'read', characteristic._arguments))!;

  Future<void> write(
    BleCharacteristic characteristic,
    Uint8List value, {
    BleWriteMode mode = BleWriteMode.withResponse,
  }) =>
      _channel.invokeMethod<void>('write', {
        ...characteristic._arguments,
        'value': value,
        'withResponse': mode == BleWriteMode.withResponse,
      });

  /// Listen to [notifications] before enabling updates.
  Future<void> setNotifications(
          BleCharacteristic characteristic, bool enabled) =>
      _channel.invokeMethod<void>('setNotifications', {
        ...characteristic._arguments,
        'enabled': enabled,
      });

  /// Descriptor values are bytes, or a string or number decoded by iOS.
  Future<Object> readDescriptor(
    BleCharacteristic characteristic,
    String descriptorUuid,
  ) async =>
      (await _channel.invokeMethod<Object>('readDescriptor', {
        ...characteristic._arguments,
        'descriptorUuid': descriptorUuid,
      }))!;

  /// Use [setNotifications] for the client configuration descriptor (2902).
  Future<void> writeDescriptor(
    BleCharacteristic characteristic,
    String descriptorUuid,
    Uint8List value,
  ) =>
      _channel.invokeMethod<void>('writeDescriptor', {
        ...characteristic._arguments,
        'descriptorUuid': descriptorUuid,
        'value': value,
      });

  /// Android only. Completes when the OS accepts the priority request.
  Future<void> requestConnectionPriority(
    String deviceId,
    BleConnectionPriority priority,
  ) =>
      _device<void>('requestConnectionPriority', deviceId, {
        'priority': priority.name,
      });

  /// Android only. Pairing progress and outcome arrive on [bondStates].
  Future<void> createBond(String deviceId) =>
      _device<void>('createBond', deviceId);

  /// Android only. The peripheral does not need an open GATT connection.
  Future<BleBondState> bondState(String deviceId) async => BleBondState.values
      .byName((await _device<String>('bondState', deviceId))!);

  /// Android 8+. Returns the transmit and receive PHYs selected by the stack.
  Future<BlePhyStatus> readPhy(String deviceId) => _phy('readPhy', deviceId);

  /// Android 8+. A preference can be declined by the controller or peripheral.
  Future<BlePhyStatus> setPreferredPhy(
    String deviceId, {
    required BlePhy transmit,
    required BlePhy receive,
  }) =>
      _phy('setPreferredPhy', deviceId, {
        'transmit': transmit.name,
        'receive': receive.name,
      });

  Future<BlePhyStatus> _phy(
    String method,
    String deviceId, [
    Map<String, Object> arguments = const {},
  ]) async {
    final result =
        (await _device<Map<Object?, Object?>>(method, deviceId, arguments))!;
    return (
      transmit: BlePhy.values.byName(result['transmit'] as String),
      receive: BlePhy.values.byName(result['receive'] as String),
    );
  }

  Future<int> readRssi(String deviceId) async =>
      (await _device<int>('readRssi', deviceId))!;

  /// Android only. Returns the negotiated ATT MTU.
  Future<int> requestMtu(String deviceId, int mtu) async {
    RangeError.checkValueInInterval(mtu, 23, 517, 'mtu');
    return (await _device<int>('requestMtu', deviceId, {'mtu': mtu}))!;
  }

  /// Maximum supported payload for a single write in the selected mode.
  Future<int> maximumWriteLength(
    String deviceId, {
    BleWriteMode mode = BleWriteMode.withResponse,
  }) async =>
      (await _device<int>('maximumWriteLength', deviceId, {
        'withResponse': mode == BleWriteMode.withResponse,
      }))!;

  Future<T?> _device<T>(
    String method,
    String deviceId, [
    Map<String, Object> additional = const {},
  ]) =>
      _channel.invokeMethod<T>(method, {'deviceId': deviceId, ...additional});

  static int _milliseconds(Duration duration, String name) {
    final milliseconds = duration.inMilliseconds;
    return RangeError.checkValueInInterval(milliseconds, 1, 0x7fffffff, name);
  }

  Future<void> _handleEvent(MethodCall call) async {
    final data = call.arguments as Map<Object?, Object?>;
    switch (call.method) {
      case 'status':
        _status.add(BleStatus.values.byName(data['status'] as String));
      case 'servicesChanged':
        _serviceChanges.add(data['deviceId'] as String);
      case 'scanState':
        _scanStates.add((
          isScanning: data['isScanning'] as bool,
          reason: data['reason'] as String?,
        ));
      case 'bondState':
        _bondStates.add((
          deviceId: data['deviceId'] as String,
          state: BleBondState.values.byName(data['state'] as String),
        ));
      case 'advertisement':
        _advertisements.add((
          deviceId: data['deviceId'] as String,
          name: data['name'] as String?,
          rssi: data['rssi'] as int,
          serviceUuids:
              List.unmodifiable((data['serviceUuids'] as List).cast<String>()),
          serviceData: Map.unmodifiable(
              (data['serviceData'] as Map).cast<String, Uint8List>()),
          manufacturerData: data['manufacturerData'] as Uint8List?,
          manufacturerEntries: Map.unmodifiable(
            (data['manufacturerEntries'] as Map?)?.cast<int, Uint8List>() ??
                const <int, Uint8List>{},
          ),
          rawBytes: data['rawBytes'] as Uint8List?,
          txPower: data['txPower'] as int?,
          connectable: data['connectable'] as bool?,
        ));
      case 'scanError':
        _advertisements.addError(PlatformException(
          code: 'scan_failed',
          message: data['message'] as String?,
        ));
      case 'connection':
        _connections.add((
          deviceId: data['deviceId'] as String,
          state: BleConnectionState.values.byName(data['state'] as String),
          error: data['error'] as String?,
        ));
      case 'peripheralEvent':
      case 'l2capEvent':
        peripheral._handleEvent(call.method, data);
      case 'notification':
        _notifications.add((
          characteristic: BleCharacteristic._fromMap(data),
          value: data['value'] as Uint8List,
        ));
    }
  }
}
