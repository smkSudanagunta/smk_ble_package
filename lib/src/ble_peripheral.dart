part of '../smk_ble_package.dart';

enum BleServerProperty { read, write, writeWithoutResponse, notify, indicate }

enum BlePeripheralEventType {
  advertisingStarted,
  advertisingStopped,
  serverStarted,
  serverStopped,
  peerConnected,
  peerDisconnected,
  read,
  write,
  subscribed,
  unsubscribed,
  l2capListening,
  l2capListenerStopped,
}

enum BleL2capEventType { opened, data, closed }

typedef BlePeripheralEvent = ({
  BlePeripheralEventType type,
  String? peerId,
  String? serviceUuid,
  String? characteristicUuid,
  Uint8List? value,
  int? psm,
  String? reason,
});

typedef BleL2capEvent = ({
  BleL2capEventType type,
  String channelId,
  String? peerId,
  int? psm,
  Uint8List? data,
  String? reason,
});

/// An attribute backed by a value in the native GATT server.
final class BleServerCharacteristic {
  const BleServerCharacteristic({
    required this.uuid,
    required this.properties,
    this.initialValue,
  });

  final String uuid;
  final Set<BleServerProperty> properties;
  final Uint8List? initialValue;

  Map<String, Object?> _encode() => {
        'uuid': uuid,
        'properties': properties.map((property) => property.name).toList(),
        'value': initialValue,
      };
}

final class BleServerService {
  const BleServerService({required this.uuid, required this.characteristics});

  final String uuid;
  final List<BleServerCharacteristic> characteristics;

  Map<String, Object> _encode() => {
        'uuid': uuid,
        'characteristics':
            characteristics.map((item) => item._encode()).toList(),
      };
}

/// Local advertising, GATT server, and LE credit-based channel operations.
final class BlePeripheral {
  BlePeripheral._();

  static const _channel = SmkBle._channel;
  final _events = StreamController<BlePeripheralEvent>.broadcast();
  final _channels = StreamController<BleL2capEvent>.broadcast();

  Stream<BlePeripheralEvent> get events => _events.stream;

  /// Subscribe before opening a channel or starting a listener.
  Stream<BleL2capEvent> get channels => _channels.stream;

  Future<bool> requestPermissions() async =>
      (await _channel.invokeMethod<bool>('requestPeripheralPermissions'))!;

  /// Android uses the system device name when [includeDeviceName] is set.
  /// Apple platforms and Linux accept [localName]. Windows pairs connectable
  /// advertising with a registered service or broadcasts manufacturer data on
  /// a non-connectable advertisement.
  Future<void> startAdvertising({
    List<String> serviceUuids = const [],
    String? localName,
    bool includeDeviceName = false,
    bool connectable = true,
    Map<int, Uint8List> manufacturerData = const {},
  }) {
    for (final companyId in manufacturerData.keys) {
      RangeError.checkValueInInterval(companyId, 0, 0xffff, 'companyId');
    }
    return _channel.invokeMethod<void>('startAdvertising', {
      'serviceUuids': serviceUuids,
      'localName': localName,
      'includeDeviceName': includeDeviceName,
      'connectable': connectable,
      'manufacturerData': manufacturerData,
    });
  }

  Future<void> stopAdvertising() =>
      _channel.invokeMethod<void>('stopAdvertising');

  /// Registers the complete local GATT database. Start advertising separately.
  Future<void> startGattServer(List<BleServerService> services) {
    if (services.isEmpty ||
        services.any((service) =>
            service.characteristics.isEmpty ||
            service.characteristics.any((item) => item.properties.isEmpty))) {
      throw ArgumentError(
          'Provide services with at least one characteristic and property.');
    }
    return _channel.invokeMethod<void>('startGattServer', {
      'services': services.map((service) => service._encode()).toList(),
    });
  }

  Future<void> stopGattServer() =>
      _channel.invokeMethod<void>('stopGattServer');

  /// Updates the native value used for subsequent peer reads.
  Future<void> setValue(
          String serviceUuid, String characteristicUuid, Uint8List value) =>
      _channel.invokeMethod<void>(
          'setServerValue', _attribute(serviceUuid, characteristicUuid, value));

  /// Sends the current value to subscribed peers and returns the number queued.
  /// Linux BlueZ reports 1 for a broadcast queued to active subscribers, since
  /// it does not expose a peer count or support targeting a single subscriber.
  /// A platform can reject the send when its transmit queue is full.
  Future<int> notify(String serviceUuid, String characteristicUuid,
          {String? peerId}) async =>
      (await _channel.invokeMethod<int>('notifyServerValue', {
        ..._attribute(serviceUuid, characteristicUuid),
        'peerId': peerId,
      }))!;

  /// Publishes a listener and returns the dynamically allocated local PSM.
  Future<int> listenL2cap({bool encrypted = true}) async => (await _channel
      .invokeMethod<int>('listenL2cap', {'encrypted': encrypted}))!;

  /// Stops accepting new channels. Accepted channels can be closed separately.
  Future<void> stopL2capListener() =>
      _channel.invokeMethod<void>('stopL2capListener');

  /// Connects to a remote PSM shared by the peer. On iOS, connect GATT first.
  Future<String> openL2cap(String deviceId, int psm,
      {bool encrypted = true}) async {
    RangeError.checkValueInInterval(psm, 1, 0xff, 'psm');
    return (await _channel.invokeMethod<String>('openL2cap', {
      'deviceId': deviceId,
      'psm': psm,
      'encrypted': encrypted,
    }))!;
  }

  /// Sends stream bytes. Messages spanning multiple events need app framing.
  Future<void> writeL2cap(String channelId, Uint8List data) {
    RangeError.checkValueInInterval(data.length, 1, 65536, 'data.length');
    return _channel.invokeMethod<void>(
        'writeL2cap', {'channelId': channelId, 'data': data});
  }

  Future<void> closeL2cap(String channelId) =>
      _channel.invokeMethod<void>('closeL2cap', {'channelId': channelId});

  Map<String, Object> _attribute(String serviceUuid, String characteristicUuid,
          [Uint8List? value]) =>
      {
        'serviceUuid': serviceUuid,
        'characteristicUuid': characteristicUuid,
        if (value != null) 'value': value,
      };

  void _handleEvent(String method, Map<Object?, Object?> data) {
    if (method == 'peripheralEvent') {
      _events.add((
        type: BlePeripheralEventType.values.byName(data['type'] as String),
        peerId: data['peerId'] as String?,
        serviceUuid: data['serviceUuid'] as String?,
        characteristicUuid: data['characteristicUuid'] as String?,
        value: data['value'] as Uint8List?,
        psm: data['psm'] as int?,
        reason: data['reason'] as String?,
      ));
    } else {
      _channels.add((
        type: BleL2capEventType.values.byName(data['type'] as String),
        channelId: data['channelId'] as String,
        peerId: data['peerId'] as String?,
        psm: data['psm'] as int?,
        data: data['data'] as Uint8List?,
        reason: data['reason'] as String?,
      ));
    }
  }
}
