import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../example/lib/main.dart';

void main() {
  testWidgets(
      'registers the demo service and publishes a readable listener PSM',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const channel = MethodChannel('com.smk.smk_ble_package/ble');
    const codec = StandardMethodCodec();
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];

    Future<void> peripheralEvent(String type) =>
        messenger.handlePlatformMessage(
          channel.name,
          codec.encodeMethodCall(MethodCall('peripheralEvent', {'type': type})),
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
        case 'requestPeripheralPermissions':
          return true;
        case 'startGattServer':
          await peripheralEvent('serverStarted');
        case 'startAdvertising':
          await peripheralEvent('advertisingStarted');
        case 'listenL2cap':
          return 145;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(const BleInspector());
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Peripheral and L2CAP'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('GATT server'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start GATT server'));
    await tester.pumpAndSettle();
    expect(find.text('Stop GATT server'), findsOneWidget);

    await tester.tap(find.text('Advertise'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start advertising'));
    await tester.pumpAndSettle();
    expect(find.text('Stop advertising'), findsOneWidget);

    await tester.tap(find.text('L2CAP'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Listen for connections'));
    await tester.pumpAndSettle();
    expect(find.text('Stop listener · PSM 145'), findsOneWidget);

    final update = calls.singleWhere((call) => call.method == 'setServerValue');
    expect((update.arguments as Map)['value'], [145, 0]);
  });
  testWidgets('Windows offers manufacturer broadcasting without an L2CAP tab',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    const channel = MethodChannel('com.smk.smk_ble_package/ble');
    final messenger = tester.binding.defaultBinaryMessenger;
    Map<Object?, Object?>? advertised;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'status':
          return 'on';
        case 'isScanning':
          return false;
        case 'connectedDevices':
          return <String>[];
        case 'requestPeripheralPermissions':
          return true;
        case 'startAdvertising':
          advertised = call.arguments as Map<Object?, Object?>;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(const BleInspector());
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Peripheral lab'));
    await tester.pumpAndSettle();

    expect(find.text('L2CAP'), findsNothing);
    expect(find.text('Start the GATT server before advertising its service.'),
        findsOneWidget);
    await tester.tap(find.text('Manufacturer broadcast'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start advertising'));
    await tester.pumpAndSettle();

    final packet = advertised!;
    expect(packet['connectable'], isFalse);
    expect(packet['serviceUuids'], isEmpty);
    expect((packet['manufacturerData'] as Map)[0xffff], [0x53, 0x4d, 0x4b]);
  });
  testWidgets('Linux shows the native L2CAP peer and PSM controls',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('com.smk.smk_ble_package/ble');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        channel,
        (call) async => switch (call.method) {
              'status' => 'on',
              'isScanning' => false,
              'connectedDevices' => <String>[],
              _ => null,
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(const BleInspector());
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Peripheral and L2CAP'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('L2CAP'));
    await tester.pumpAndSettle();

    expect(find.text('Listen for connections'), findsOneWidget);
    expect(find.text('Remote PSM (decimal)'), findsOneWidget);
    expect(
        find.text('Scan for the peer first so BlueZ knows its address type.'),
        findsOneWidget);
  });
}
