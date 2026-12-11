# SMK BLE Package

A Flutter Bluetooth Low Energy plugin for Android, iOS, macOS, Windows, Linux, and supported Web browsers. It uses Android Bluetooth, Apple Core Bluetooth, Windows Runtime, BlueZ, and Web Bluetooth. There are no third-party Dart runtime dependencies.

| Feature | Android | iOS | macOS | Windows | Linux | Web |
| --- | --- | --- | --- | --- | --- | --- |
| Find peripherals | Scan | Scan | Scan | Scan | Scan | Browser chooser |
| Central GATT | Yes | Yes | Yes | Yes | Yes | Authorized services |
| Peripheral advertising | Yes | Yes | Yes | GATT service or manufacturer broadcast | BlueZ advertising manager | — |
| Local GATT server | Yes | Yes | Yes | WinRT service provider | BlueZ GATT manager | — |
| LE L2CAP channels | Android 10+ | Yes | Yes | — | Linux LE CoC sockets | — |

The [platform guide](doc/platforms.md) lists setup, differences, and verification status. The [peripheral guide](doc/peripheral.md) covers native advertising, GATT server, and LE credit-based channels.

The [Smk BLE example](example/README.md) includes scanner, advertisement, GATT, link controls, connections, and activity screens. The [implementation guide](doc/implementation.md) lists capabilities by platform and explains timeouts, restoration, and error handling.

## Setup

Once the package is published on pub.dev, add it with:

```sh
flutter pub add smk_ble_package
```

For local development, add the checkout as a path dependency.

```yaml
dependencies:
  smk_ble_package:
    path: ../smk_ble_package
```

- **Android** adds the permissions through the plugin manifest. Call `requestPermissions()` before scanning. Android 12+ requires Nearby devices and precise location for the scanner. Enable Location on the phone if scan results are suppressed.
- **iOS and macOS** require `NSBluetoothAlwaysUsageDescription` in the host app's `Info.plist`. Call `requestPermissions()` and wait for `BleStatus.on` before scanning. For iOS background central activity and state restoration, also include `bluetooth-central` in the host app's `UIBackgroundModes` where applicable. [Apple background processing guide](https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html)

## Scan and connect

On Web, call `requestWebDevice(optionalServiceUuids: [...])` directly in a button callback, then pass its device ID to `connect`. Browser permission is scoped to the device and the services requested in the chooser. Use the scan stream on native platforms.

```dart
import 'package:smk_ble_package/smk_ble_package.dart';

final ble = SmkBle.instance;
await ble.initialize();

if (!await ble.requestPermissions()) {
  throw StateError('Bluetooth permission is required');
}

await ble.waitUntilReady();

final deviceFound = ble.advertisements
    .firstWhere((device) => device.name == 'My Sensor')
    .timeout(const Duration(seconds: 10));

try {
  await ble.startScan(serviceUuids: ['180f']);
  final device = await deviceFound;
  await ble.stopScan();
  await ble.connect(device.deviceId);
  final services = await ble.discoverServices(device.deviceId);
  final batteryService = services.firstWhere(
    (service) => service.uuid.startsWith('0000180f-'),
  );
  final batteryLevel = batteryService.characteristics.firstWhere(
    (characteristic) => characteristic.uuid.startsWith('00002a19-'),
  );
  print('Battery level: ${(await ble.read(batteryLevel)).first}%');
  print('RSSI: ${await ble.readRssi(device.deviceId)} dBm');
  await ble.disconnect(device.deviceId);
} finally {
  await ble.stopScan();
}
```

Use `scanStates` and `connections` for lifecycle changes. Each peripheral supports one in-flight GATT request, so await operations in order. A timeout retires the connection. Keep the characteristic objects returned by discovery, including their handles. Rediscover after reconnecting or when `serviceChanges` reports a GATT database change.

## Writes and notifications

Pass a `Uint8List` to `write`. Writes default to `BleWriteMode.withResponse`. A write without response completes when the platform accepts the bytes for transmission. Query `maximumWriteLength()` and split messages according to the peripheral's protocol. Android supports `requestMtu()`. iOS negotiates its own MTU and reports the write limit separately for each write mode.

Listen to the `notifications` stream before calling `setNotifications(characteristic, true)`. Filter by device, service, and characteristic UUID when observing multiple peripherals. Disable notifications before reading the same characteristic on iOS because Core Bluetooth uses one callback for both. Cancel the Dart subscription when finished.

Scan results include advertised service UUIDs, service data, RSSI in dBm, and manufacturer bytes. Manufacturer bytes start with the two-byte Bluetooth company ID. Use `manufacturerEntries` for the available entries keyed by Bluetooth company ID. The `manufacturerData` convenience field contains the first entry, prefixed by its company ID. Raw advertisement bytes are available on Android. UUIDs returned by the plugin use lowercase 128-bit form. Scan filters and characteristic calls also accept 16-bit and 32-bit UUIDs.

## Reconnect and restore

Persist the device ID in the host app after a successful connection. Once the adapter is ready, call `restoreConnection(savedId)` to attempt a fresh connection with a timeout. Rescan if the OS can no longer resolve the ID or the peripheral uses a changing address.

For iOS state restoration, subscribe to `connections` and `notifications` during startup, then initialize the plugin with the same stable `iosRestoreIdentifier` on every launch. Core Bluetooth can return eligible connections and pending connections after an OS relaunch. Use `connectedDevices()` to query links already adopted by the plugin. Android, Windows, and Linux reconnect through an OS-known address when it is still valid. macOS reconnects through a Core Bluetooth identifier the OS still recognizes. Web reconnection depends on the browser's saved-device API and current permissions.

## Act as a peripheral or open L2CAP

Use `SmkBle.instance.peripheral` on Android, iOS, macOS, Windows, and Linux. Register your services with `startGattServer`, then advertise their UUIDs with `startAdvertising`. Use `events` to receive GATT reads, writes, and subscription changes.

On Android, iOS, macOS, and Linux, call `listenL2cap()` to accept LE L2CAP channels and share its returned PSM with the remote device. The peer uses `openL2cap(deviceId, psm)`. Subscribe to `channels` before either call and use `writeL2cap` and `closeL2cap` with the channel ID. See the [peripheral guide](doc/peripheral.md) for a complete example.

## Inspect descriptors and tune an Android link

```dart
for (final uuid in characteristic.descriptorUuids) {
  final value = await ble.readDescriptor(characteristic, uuid);
  print(value);
}

if (Platform.isAndroid) {
  await ble.requestConnectionPriority(deviceId, BleConnectionPriority.high);
  final mtu = await ble.requestMtu(deviceId, 247);
  print('Negotiated MTU: $mtu');
  // PHY queries require Android 8 or newer.
  final phy = await ble.readPhy(deviceId);
  print('TX: ${phy.transmit.name}, RX: ${phy.receive.name}');
}
```

Import `dart:io` for `Platform`. Subscribe to `bondStates` before calling `createBond` on Android. The pairing request can return before the user accepts or cancels it.
