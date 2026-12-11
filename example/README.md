# Smk BLE example

Run `flutter pub get` and `flutter run` from this directory on a physical Android or iOS device. Use a peripheral whose GATT protocol you know so you can verify the effect of writes.

## Walk through the screens

1. **Scanner** starts a 20-second scan. Search by name or ID, or open **Scan filters** to filter by advertised service UUID, named devices, or connectability. Tap a result to view its advertising data.
2. **Advertisement** shows RSSI, advertised services, manufacturer and service data, and raw bytes when the OS exposes them. Tap **Connect** to establish the link and discover services.
3. **GATT** expands each service into its characteristics and descriptors. Try **Read**, enter hex in **Write**, or tap **Subscribe** to display updates. The package uses the characteristic's native discovery handle when UUIDs repeat.
4. **Link** reads connected RSSI and the maximum write size. Android also offers MTU, priority, PHY, and pairing controls. Pairing outcome appears in the bond state.
5. **Connections** lists devices seen in connection events during this session. It also accepts a previously saved Android address or iOS UUID in **Reconnect by device ID**. The example enables eligible iOS system restoration using a stable central identifier.
6. **Activity** shows scan and connection lifecycle events, operations, incoming notification values, and errors. The example caps the recent history at 250 entries.

## Use the package in your own app

The [scanner and activity views](lib/main.dart) subscribe before starting a scan and observe scan end events. The [device page](lib/device_page.dart) sequences GATT requests, clears data after disconnect or service invalidation, and enables actions according to characteristic properties.

The [package guide](../README.md) includes setup and scan/connect snippets. The [implementation guide](../doc/implementation.md) documents the native bridge, platform differences, failure behavior, and hardware verification cases.

## Peripheral lab

Open **Peripheral and L2CAP** on Android, iOS, macOS, or Linux. On Windows, open **Peripheral lab** for advertising and GATT serving. Use two BLE devices for a complete test.

1. In **GATT server**, register the demo service. In **Advertise**, publish its service UUID. Use the other device's Scanner and GATT screens to read, write, and subscribe.
2. Use **Set value** on the server and **Notify subscribers** to send an update. The Lab activity list records accepted writes and subscription changes.
3. In **L2CAP**, start the listener on one device. Copy its decimal PSM, or read the PSM characteristic on the other device and decode the two bytes as little-endian. Enter the listener's ID and PSM on the initiator. On Apple platforms, establish its central GATT connection in Scanner first.
4. Use **Send bytes** and **Close channel** to check bidirectional traffic and shutdown. Stop advertising, the server, and the listener before leaving the screen.

On Windows, start the GATT server before enabling connectable advertising. The **Manufacturer broadcast** switch lets you send a separate non-connectable payload using a demo company identifier. Windows has no LE L2CAP tab. On Linux, scan for an L2CAP peer before entering its address so BlueZ can supply the address type.

The example includes runners for Android, iOS, macOS, Windows, Linux, and Web. On Web, select **Choose Bluetooth device**. Enter any needed custom GATT UUID under the chooser settings first. See the [platform matrix](../doc/platforms.md) and the [peripheral guide](../doc/peripheral.md) for limits and edge cases.
