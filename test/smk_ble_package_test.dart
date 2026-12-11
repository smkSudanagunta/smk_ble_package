import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smk_ble_package/smk_ble_package.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.smk.smk_ble_package/ble');
  const codec = StandardMethodCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final ble = SmkBle.instance;
  final calls = <MethodCall>[];
  const characteristic = BleCharacteristic(
    deviceId: 'device',
    serviceUuid: '180f',
    uuid: '2a19',
  );

  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'status' => 'on',
        'read' => Uint8List.fromList([75]),
        'connectedDevices' => ['device'],
        _ => null,
      };
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('reads typed bytes and uses the same address for writes', () async {
    expect(await ble.status(), BleStatus.on);
    expect(await ble.read(characteristic), [75]);
    await ble.write(characteristic, Uint8List.fromList([1]),
        mode: BleWriteMode.withoutResponse);

    expect(calls[1].arguments, {
      'deviceId': 'device',
      'serviceUuid': '180f',
      'characteristicUuid': '2a19',
    });
    expect((calls[2].arguments as Map)['withResponse'], isFalse);
  });

  test('restores a saved device using a bounded native connection', () async {
    await ble.restoreConnection('device', timeout: const Duration(seconds: 4));
    expect(calls.single.method, 'connect');
    expect(calls.single.arguments, {'deviceId': 'device', 'timeoutMs': 4000});
    expect(await ble.connectedDevices(), ['device']);
  });

  test('routes a native notification to the Dart stream', () async {
    final event = ble.notifications.first;
    await messenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(MethodCall('notification', {
        'deviceId': 'device',
        'serviceUuid': '180f',
        'characteristicUuid': '2a19',
        'value': Uint8List.fromList([42]),
      })),
      (_) {},
    );
    final notification = await event;
    expect(notification.characteristic.uuid, '2a19');
    expect(notification.value, [42]);
  });
}
