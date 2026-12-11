# Advertising, GATT server, and LE L2CAP

Use the [Dart peripheral API](../lib/src/ble_peripheral.dart) on Android, iOS, macOS, Windows, and Linux. Advertising, server registration, and the L2CAP listener each have their own lifecycle. Stop each resource when it is no longer needed.

## Advertise a GATT service

```dart
import 'dart:typed_data';
import 'package:smk_ble_package/smk_ble_package.dart';

const service = 'd5e80001-90a1-41a5-8afe-013f2e9c2aba';
const valueId = 'd5e80002-90a1-41a5-8afe-013f2e9c2aba';

final local = SmkBle.instance.peripheral;
if (!await local.requestPermissions()) {
  throw StateError('Bluetooth peripheral permission is required');
}

final events = local.events.listen((event) {
  if (event.type == BlePeripheralEventType.write) {
    print('${event.peerId} wrote ${event.value}');
  }
});

try {
  await local.startGattServer([
    BleServerService(uuid: service, characteristics: [
      BleServerCharacteristic(
        uuid: valueId,
        properties: {BleServerProperty.read, BleServerProperty.write, BleServerProperty.notify},
        initialValue: Uint8List.fromList([1]),
      ),
    ]),
  ]);
  await local.startAdvertising(serviceUuids: [service]);

  // Call these later, for example from an app button.
  await local.setValue(service, valueId, Uint8List.fromList([2]));
  final queued = await local.notify(service, valueId);
  print('Update queued for $queued subscribers');
} finally {
  await local.stopAdvertising();
  await local.stopGattServer();
  await events.cancel();
}
```

Start the GATT server before advertising a UUID that peers will connect to and discover. This order is required on Windows. The example screen keeps both active until you stop them. Subscribe before starting so the app sees lifecycle events and accepted writes.

- Android uses legacy advertising. Manufacturer data and an optional system device name share the packet budget with the service UUIDs. The plugin does not rename the system adapter. An oversized advertisement fails, so reduce the data when using 128-bit UUIDs or long device names.
- Apple platforms accept app-supplied local names and service UUIDs. Manufacturer payloads, raw advertisement bytes, and an explicit non-connectable mode are unavailable through Core Bluetooth's peripheral manager. Published names or UUIDs may be shortened or placed in overflow, especially in the background.
- Windows connectable advertising publishes one registered GATT service UUID at a time. Register the local GATT database first, then pass that service's UUID to `startAdvertising`. Manufacturer broadcasts use `connectable: false` with manufacturer entries and no service UUIDs or local name. WinRT can start with only part of the requested service advertisement data, reported as `partialAdvertisementData`. [WinRT GATT service provider](https://learn.microsoft.com/en-us/uwp/api/windows.devices.bluetooth.genericattributeprofile.gattserviceprovider) · [WinRT publisher payload limits](https://learn.microsoft.com/en-us/uwp/api/windows.devices.bluetooth.advertisement.bluetoothleadvertisementpublisher)
- Linux builds an advertisement through BlueZ. A connectable advertisement uses the peripheral type; a non-connectable advertisement uses the broadcast type. BlueZ and the adapter enforce supported advertising instances, payload length, and available hardware features. [BlueZ LE advertisement interface](https://manpages.debian.org/unstable/bluez/org.bluez.LEAdvertisement.5.en.html)
- Characteristic values are held in the native server. A successful peer write updates the value and emits an event. Reads respect offset and size. Android and Linux reject prepared/reliable writes. The Windows backend accepts complete writes at offset zero. The Apple implementation validates and commits each batch atomically, including contiguous fragments delivered together. The server accepts up to 512 bytes per attribute. Initial values and app updates follow the same limit.
- Peers subscribe to notification or indication characteristics using their central API. Android tracks the client configuration per peer and mode; Core Bluetooth owns it on Apple platforms. Apple, Windows, and Linux do not expose general server-side peer disconnect events through these implementations. Windows exposes an opaque subscribed-client ID. BlueZ subscription callbacks are aggregate, without a peer ID. Individual server update sizes depend on the peer's negotiated link.
- `notify` reports the number of subscribed peers the platform accepted or acknowledged for sending, which is not app-level receipt. Android serializes sends and may report a partial count in `PlatformException.details` on failure. Apple's queue can return `busy`; retry while the peer is still subscribed. On Linux, `notify` returns 1 when BlueZ accepted a broadcast for active subscribers and 0 when there are no subscribers. This backend cannot count recipients or target an individual central. Windows reports the number of successful WinRT notification results.
- Advertising and server operation are independent. Stopping advertising does not close existing links. Stopping the server removes services and values; Android also releases its server-side links. The example exposes one static database per active server. Use a fresh service definition when restarting.

## Exchange bytes over L2CAP

LE L2CAP is available on Android, iOS, macOS, and Linux. Windows desktop has no public user-mode LE credit-based channel API.

The listener allocates a dynamic Protocol/Service Multiplexer (PSM). LE PSMs are in the range 1–255. Share the current decimal PSM out of band or expose it through a GATT characteristic. The example encodes it as a two-byte little-endian value where L2CAP is available. Re-read the PSM after restarting a listener.

```dart
final local = SmkBle.instance.peripheral;
final subscription = local.channels.listen((event) {
  if (event.type == BleL2capEventType.data) {
    print('${event.channelId}: ${event.data}');
  }
});

// Listener device.
final psm = await local.listenL2cap();
print('Give this PSM to the peer: $psm');

// Initiator device, using the listener's current PSM.
// On iOS and macOS, connect the peripheral through SmkBle.connect first.
final channelId = await local.openL2cap(remoteDeviceId, remotePsm);
try {
  await local.writeL2cap(channelId, Uint8List.fromList([0x01, 0x02]));
} finally {
  await local.closeL2cap(channelId);
}

// Run on the listener when no longer accepting connections.
await local.stopL2capListener();
await subscription.cancel();
```

Listen before opening a channel so the app sees opened and data events, including data sent immediately by the peer. Treat payloads as a byte stream: reads can split or combine writes. Add a length prefix or another framing format when the peer protocol needs message boundaries. A write future completes after the local stack accepts the bytes. It is not a receipt from the peer.

- Android requires API 29+ and supports secure and insecure socket creation. Linux binds a free dynamic PSM in 128–255 with the selected adapter, uses kernel LE credit-based sockets, and maps the encryption setting to Bluetooth socket security. Scan for a Linux peer first so the backend can retrieve BlueZ's public or random address type for it; a manually entered unknown address is treated as public. On iOS and macOS, the listener configures encryption. Outgoing Core Bluetooth APIs cannot override it and require an active central connection. Check pairing requirements with the peer when setting up a secure channel.
- The plugin bounds simultaneous connections and permits one pending write per channel, with up to 64 KiB per call. Await each write and handle `busy`, `timeout`, and `channel_closed`. A failed or interrupted write may have sent a prefix. The protocol needs a way to resynchronize or reconnect after an incomplete frame.
- Publication and outgoing connection timeouts are bounded. On Apple platforms, a timed-out open remains fenced until its native callback arrives or the peripheral disconnects. The transport closes channels on link failure, adapter loss, and engine teardown.
- Stopping the listener prevents new channels. Close accepted channels separately. The example closes both listening and connected resources when leaving the lab.

## Hardware checks

1. Start the example's local GATT server and advertising on one device. On a second device, scan for the custom service and read, write, and subscribe to the value. Try a nonzero read offset and an out-of-range write, and verify that a second subscriber receives only the updates it requested.
2. Start and stop the listener, verify that the PSM changes or is reissued by the OS, and connect using the new value. Send payloads both ways, including data larger than one packet. Close either side during a send and check that the peer sees a closed event.
3. Deny Bluetooth permission, try an unsupported advertising payload, turn Bluetooth off while active, and retry after it becomes ready. Repeat with encrypted L2CAP enabled and disabled on the listener.

See [platforms.md](platforms.md) for native setup and availability.
