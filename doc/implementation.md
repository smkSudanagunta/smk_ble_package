# BLE implementation

The Flutter SDK's standard method codec carries calls and events on `com.smk.smk_ble_package/ble`. The Dart facade lives in [lib/smk_ble_package.dart](../lib/smk_ble_package.dart). The Android plugin talks to [BluetoothGatt](https://developer.android.com/reference/android/bluetooth/BluetoothGatt), and the iOS plugin uses [CBCentralManager](https://developer.apple.com/documentation/corebluetooth/cbcentralmanager) and [CBPeripheral](https://developer.apple.com/documentation/corebluetooth/cbperipheral).

## Native backends

Android and Apple use native Bluetooth APIs for both roles. The macOS plugin builds the same Swift source as iOS. Windows uses C++/WinRT for central GATT and peripheral service providers. The advertisement watcher and publisher handle scanning and manufacturer broadcasts. Native callbacks dispatch events to Flutter's platform thread. Linux uses GLib/GIO for BlueZ D-Bus discovery, GATT, and peripheral advertising registration. LE L2CAP uses nonblocking Linux Bluetooth sockets attached to the GLib main loop. The Web backend uses Dart JavaScript interop with the browser's Web Bluetooth objects. See [platform setup and coverage](platforms.md) and [peripheral operation details](peripheral.md).

## Android and iOS central feature coverage

| Capability | Android | iOS |
| --- | --- | --- |
| Adapter state and permission request | Nearby devices on API 31+, fine location on older Android | Core Bluetooth authorization prompt |
| Scan, stop, timeout, service filter, duplicate policy | Supported | Supported in foreground, subject to iOS background scan rules |
| Advertising payload | Service and manufacturer entries, raw record, RSSI and available TX power/connectability | Parsed service and manufacturer data, RSSI and available TX power/connectability |
| Multiple peripheral connections, disconnect, reconnect by ID | Supported | Supported while the OS can resolve the peripheral UUID |
| System relaunch restoration | Reconnect from an ID persisted by the host app | Stable restoration identifier and eligible OS relaunch |
| Primary services, characteristics, descriptors | Discovered by Android GATT | Discovered by Core Bluetooth |
| Characteristic read, write with and without response | Supported according to characteristic properties | Supported according to characteristic properties |
| Notifications and indications | CCCD update and local notification registration | Core Bluetooth subscription |
| Descriptor read and write | Raw bytes | Writes take bytes; reads can also return a decoded string or number |
| Connected RSSI and write limit | Supported | Supported |
| Explicit ATT MTU request | Supported, final value comes from the system callback | Negotiated by Core Bluetooth |
| PHY query and preference | Android 8+, subject to controller and peripheral support | Managed by Core Bluetooth |
| Connection priority | Android accepts or rejects the request | Managed by Core Bluetooth |
| Explicit pairing and bond state | System pairing prompt and bond state events | Managed by Core Bluetooth when security is required |
| GATT database invalidation | Service-changed callback on Android 12+ | Core Bluetooth modified-services callback |

This table describes the mobile central backends. Desktop and browser differences are listed in the platform guide. Android, Apple, Windows, and Linux support native advertising and GATT servers. Android, Apple, and Linux support LE L2CAP. Bluetooth Classic, mesh, firmware updates, and vendor-specific profiles are separate from these BLE building blocks.
## Connection and attribute lifecycle

Each native plugin tracks one connection per peripheral and one in-flight GATT request per connection. Different peripherals can operate concurrently. Concurrent requests on one connection fail with `busy`; callers should await GATT operations sequentially.

A native connection or GATT watchdog reports `timeout` and retires the session before accepting work on a replacement connection. Disconnect completes an in-flight request with `disconnected`. Android callback closures retain their original connection object, so an old GATT callback cannot complete an operation on a replacement link. Core Bluetooth callbacks are matched to the active peripheral and request. Disconnection, adapter loss, and native timeouts clear pending work.

Discovery returns a fresh snapshot. Characteristics found through discovery carry opaque handles that disambiguate repeated UUIDs. Handles expire on rediscovery, service invalidation, or disconnection. A manually constructed `BleCharacteristic` resolves by UUIDs only when there is one match in the current snapshot. A descriptor UUID must be unique on its characteristic. When `serviceChanges` emits, discard cached attributes and discover again. The plugin closes the link if the database changes during a pending native request.

On Android, enabling updates registers the local callback and writes the CCCD. The plugin rolls back the local registration when the enable write fails. On iOS, Core Bluetooth delivers reads and notifications through the same callback. Disable updates on a characteristic before reading it on iOS. Use `setNotifications` to write the CCCD so both layers stay in sync.

A write without response confirms platform acceptance. The peripheral protocol should provide its own acknowledgment if the application needs confirmation of receipt. iOS waits for Core Bluetooth's write readiness callback when necessary. Maximum write sizes are platform and mode dependent. A negotiated Android MTU does not authorize writes larger than the plugin's reported maximum.

## Events and error handling

| Surface | Behavior |
| --- | --- |
| `statuses` and `status()` | Subscribe to adapter changes and query its current state |
| `scanStates` and `isScanning()` | Observe active scan state and query it at startup. A stop event includes a reason such as `timeout`, `stopped`, `failed`, or `adapterUnavailable` |
| `advertisements` | Delivers results. Asynchronous scan failures arrive on the stream's error channel |
| `connections` and `connectedDevices()` | Observe app-owned links and ask which links are connected |
| `notifications` | Delivers characteristic values. Match the opaque handle when UUIDs repeat |
| `serviceChanges` | Signals that the GATT snapshot must be rediscovered |
| `bondStates` and `bondState()` | Observe Android pairing and query the current system bond state |

Platform failures arrive as `PlatformException`. Common codes include `busy`, `timeout`, `disconnected`, `unauthorized`, `bluetooth_unavailable`, `unsupported`, `invalid_argument`, `services_required`, and `stale_attribute`. Android callback failures can include a numeric GATT status in `details`. Treat platform and peripheral support as runtime capabilities. For example, a device can advertise a characteristic yet reject operations until the link is encrypted.

## Hardware verification

Use a connectable peripheral with known read, write, notify and indicate characteristics, a non-connectable advertiser, and two peripherals for concurrent connections. Run on a physical Android and iOS device.

1. Deny permissions and turn Bluetooth off during scanning and during an active connection. Verify that scan state, connection state, and errors reach the app.
2. Apply a service filter and scan through its deadline. Verify that advertising data and connectability are displayed and the scan ends visibly.
3. Exercise read, both write modes, descriptors, and subscription toggles. Verify the payloads at the peripheral. On iOS, disable updates before reading a notifying characteristic.
4. Disconnect the peer during an operation, reconnect it, rediscover, and retry with the fresh attributes. Exercise two links independently.
5. Test Android bond success and cancellation, MTU and PHY negotiation, and a device with an unsupported PHY. For iOS, separately verify that an eligible system relaunch restores links using the same manager identifier.
