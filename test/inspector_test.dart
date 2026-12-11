import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../example/lib/main.dart';

void main() {
  testWidgets('browses an advertisement and reads a discovered GATT value',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const channel = MethodChannel('com.smk.smk_ble_package/ble');
    const codec = StandardMethodCodec();
    const id = 'AB:CD:12:34:56:78';
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];

    Future<void> event(String method, Map<String, Object?> arguments) =>
        messenger.handlePlatformMessage(
          channel.name,
          codec.encodeMethodCall(MethodCall(method, arguments)),
          (_) {},
        );

    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'status':
          return 'on';
        case 'isScanning':
          return false;
        case 'connectedDevices':
          return <String>[];
        case 'requestPermissions':
          return true;
        case 'connect':
          await event('connection', {'deviceId': id, 'state': 'connected'});
        case 'discoverServices':
          return [
            {
              'uuid': '0000180f-0000-1000-8000-00805f9b34fb',
              'characteristics': [
                {
                  'deviceId': id,
                  'serviceUuid': '0000180f-0000-1000-8000-00805f9b34fb',
                  'characteristicUuid': '00002a19-0000-1000-8000-00805f9b34fb',
                  'properties': ['read'],
                  'descriptorUuids': ['00002901-0000-1000-8000-00805f9b34fb'],
                  'handle': 'battery-instance',
                },
              ],
            },
          ];
        case 'read':
          return Uint8List.fromList([100]);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(const BleInspector());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start scan'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(calls.map((call) => call.method), contains('startScan'));
    await event('scanState', {'isScanning': true});
    await event('advertisement', {
      'deviceId': id,
      'name': 'Bench Sensor',
      'rssi': -48,
      'txPower': -3,
      'connectable': true,
      'serviceUuids': ['0000180f-0000-1000-8000-00805f9b34fb'],
      'serviceData': <String, Uint8List>{},
      'manufacturerEntries': {
        0x1234: Uint8List.fromList([0xab])
      },
    });
    await tester.pump();
    expect(find.text('Bench Sensor'), findsOneWidget);
    expect(find.text('Stop scan'), findsOneWidget);

    // Stop the simulated scan so the continuous progress animation settles.
    await event('scanState', {'isScanning': false, 'reason': 'timeout'});
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bench Sensor'));
    await tester.pumpAndSettle();
    expect(find.text('Company 0x1234'), findsOneWidget);
    expect(find.text('AB'), findsOneWidget);

    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('GATT'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Service 180f'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Read'));
    await tester.pumpAndSettle();

    expect(find.text('64'), findsOneWidget);
    final read = calls.singleWhere((call) => call.method == 'read');
    expect((read.arguments as Map)['handle'], 'battery-instance');

    await event('servicesChanged', {'deviceId': id});
    await tester.pumpAndSettle();
    expect(find.text('GATT database changed. Discover services again.'),
        findsOneWidget);
    expect(find.text('Service 180f'), findsNothing);
  });
}
