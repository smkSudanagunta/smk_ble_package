import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smk_ble_package/smk_ble_package.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.smk.smk_ble_package/ble');
  const codec = StandardMethodCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final local = SmkBle.instance.peripheral;
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'requestPeripheralPermissions' => true,
        'notifyServerValue' => 1,
        'listenL2cap' => 129,
        'openL2cap' => 'outgoing',
        _ => null,
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> event(String method, Map<String, Object?> payload) =>
      messenger.handlePlatformMessage(channel.name,
          codec.encodeMethodCall(MethodCall(method, payload)), (_) {});

  test('configures native advertising and a writable GATT attribute', () async {
    expect(await local.requestPermissions(), isTrue);
    await local.startAdvertising(
      serviceUuids: ['180f'],
      manufacturerData: {
        123: Uint8List.fromList([0x12])
      },
    );
    await local.startGattServer([
      BleServerService(uuid: '180f', characteristics: [
        BleServerCharacteristic(
          uuid: '2a19',
          properties: const {BleServerProperty.read, BleServerProperty.write},
          initialValue: Uint8List.fromList([42]),
        ),
      ]),
    ]);
    expect(await local.notify('180f', '2a19', peerId: 'peer'), 1);
    final definition = calls
        .singleWhere((call) => call.method == 'startGattServer')
        .arguments as Map;
    final service = (definition['services'] as List).single as Map;
    final item = (service['characteristics'] as List).single as Map;
    expect(item['properties'], ['read', 'write']);
    expect(item['value'], [42]);
    expect((calls.last.arguments as Map)['peerId'], 'peer');
    expect(() => local.startGattServer([]), throwsArgumentError);
    expect(
        () => local.startAdvertising(manufacturerData: {65536: Uint8List(0)}),
        throwsRangeError);
  });

  test('uses a dynamic PSM and preserves L2CAP stream event order', () async {
    final received = local.channels.take(3).toList();
    final psm = await local.listenL2cap();
    expect(psm, 129);
    expect(await local.openL2cap('peer', psm), 'outgoing');
    await local.writeL2cap('outgoing', Uint8List.fromList([1, 2]));
    for (final type in ['opened', 'data', 'closed']) {
      await event('l2capEvent', {
        'type': type,
        'channelId': 'incoming',
        'peerId': 'peer',
        'psm': psm,
        if (type == 'data') 'data': Uint8List.fromList([3]),
      });
    }
    final events = await received;
    expect(events.map((event) => event.type), BleL2capEventType.values);
    expect(events[1].data, [3]);
    expect((calls.last.arguments as Map)['data'], [1, 2]);
    await expectLater(local.openL2cap('peer', 0), throwsRangeError);
    expect(() => local.writeL2cap('outgoing', Uint8List(0)), throwsRangeError);
  });

  test('forwards accepted writes from the local GATT server', () async {
    final next = local.events.first;
    await event('peripheralEvent', {
      'type': 'write',
      'peerId': 'central',
      'serviceUuid': 'service',
      'characteristicUuid': 'value',
      'value': Uint8List.fromList([100]),
    });
    final write = await next;
    expect(write.type, BlePeripheralEventType.write);
    expect(write.peerId, 'central');
    expect(write.value, [100]);
  });
}
