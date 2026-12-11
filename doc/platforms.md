# Platform support

| Capability | Android | iOS | macOS | Windows | Linux | Web |
| --- | --- | --- | --- | --- | --- | --- |
| Minimum used by example | API 24 | iOS 15 | Flutter macOS runner target | Windows 10 with a BLE adapter | BlueZ 5 on system D-Bus | A browser with Web Bluetooth |
| Discovery | Native scan | Native scan | Native scan | WinRT advertisement watcher | BlueZ LE discovery | User-activated device chooser |
| Connection and service discovery | GATT | Core Bluetooth | Core Bluetooth | WinRT GATT | BlueZ GATT | Browser-authorized devices and services |
| Reads, both write modes, descriptors, notifications | Yes | Yes | Yes | Yes | Yes | Browser and device dependent |
| Connected RSSI | Yes | Yes | Yes | — | — | — |
| Maximum write length | Yes | Yes | Yes | Based on GATT session PDU | — | — |
| Pairing, priority, PHY, explicit MTU | Android API and hardware dependent | OS managed | OS managed | OS managed by this backend | OS managed by this backend | Browser managed |
| Connectable advertising and GATT server | Yes | Yes | Yes | One advertised local service | BlueZ peripheral managers | — |
| Standalone manufacturer broadcast | Yes | — | — | WinRT publisher | BlueZ advertising manager | — |
| LE credit-based L2CAP | API 29+ | Yes | Yes | — | Linux kernel and controller support | — |
| OS relaunch restoration | Reconnect by known address | Eligible Core Bluetooth restoration | Reconnect by known UUID | Reconnect by known address | Reconnect by known address | Previously authorized devices where supported |

## Host app setup

- **Android**. The plugin manifest provides BLE permissions. Ask for central permissions before scanning and peripheral permissions before starting a local server, advertising, or listening on L2CAP. BLE scans use precise location permission and can depend on the system Location setting. The manifest leaves beacon filtering by `neverForLocation` disabled. The adapter and firmware must support peripheral advertising. [Android permissions](https://developer.android.com/develop/connectivity/bluetooth/bt-permissions)
- **iOS**. Set `NSBluetoothAlwaysUsageDescription` in the application's Info.plist. For applicable background operation, use `bluetooth-central` and/or `bluetooth-peripheral` in `UIBackgroundModes`. Background mode does not guarantee continuous advertising, scanning, or stream processing. [Core Bluetooth background behavior](https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/CoreBluetoothBackgroundProcessingForIOSApps/PerformingTasksWhileYourAppIsInTheBackground.html)
- **macOS**. Set `NSBluetoothAlwaysUsageDescription` in Info.plist and add `com.apple.security.device.bluetooth` to the app's sandbox entitlements. Enable these entitlements in both debug and release. The plugin supports Swift Package Manager and CocoaPods.
- **Windows**. Use Flutter's Windows runner with a current Desktop C++ workload and Windows SDK with C++/WinRT headers. Packaged apps must declare Bluetooth capability in their manifest. Peripheral features require Windows 10 version 1703 or later and a peripheral-capable adapter. Windows must be able to access the device from the current account; scan again when a private address changes. Native status is queried from the Windows adapter and radio. [WinRT BluetoothLEDevice](https://learn.microsoft.com/en-us/uwp/api/windows.devices.bluetooth.bluetoothledevice)
- **Linux**. Run BlueZ and make a Bluetooth adapter available on the system D-Bus. Build with Flutter's Linux GTK dependencies and the GIO and BlueZ development headers (for example, `libglib2.0-dev` and `libbluetooth-dev` on Ubuntu). Sandboxed distributions must grant Bluetooth D-Bus access. BlueZ can connect before it finishes resolving GATT services. Retry discovery after `busy` while the link remains connected. Local discovery filters share the adapter with other apps. Peripheral mode requires BlueZ to expose `GattManager1` and `LEAdvertisingManager1` on the adapter. LE L2CAP requires access to native `AF_BLUETOOTH` sockets, which a sandbox or container may block. [BlueZ Device API](https://bluez.readthedocs.io/en/latest/device-api/)
- **Web**. Serve the Flutter app over HTTPS or a permitted loopback origin. Use a compatible browser and call `requestWebDevice` directly from a user gesture. The browser owns the chooser. Request every GATT service the app needs by passing a service filter or `optionalServiceUuids`. Cancelled choosers and denied permissions are reported as errors. Discovery is limited to services granted by the browser; continuous scanning, raw advertising data, RSSI, and all local peripheral and L2CAP features are unavailable via this backend. [Web Bluetooth requestDevice](https://developer.mozilla.org/en-US/docs/Web/API/Bluetooth/requestDevice)

## Cross-platform behavior

Treat opaque device IDs as belonging to the operating system or browser profile that issued them. Android, Windows, and BlueZ usually report an address; private addresses can change. Apple issues local UUIDs. Web IDs are origin scoped. Persist an ID only where the host platform can resolve it again.

A GATT service may require authentication or encryption independently of the app's general Bluetooth permission. Expect permission or protocol errors for protected attributes. Attribute validity can change after reconnection or service replacement. Refresh discovery before using cached attributes and handle partial platform support with the error code `unsupported`.

Windows exposes WinRT GATT service advertising and manufacturer broadcasts. The public Windows user-mode Bluetooth APIs provide RFCOMM sockets, so the plugin reports LE L2CAP as `unsupported`. Linux uses BlueZ for advertising and GATT, and the kernel Bluetooth socket API for LE L2CAP. [Windows Bluetooth driver stack](https://learn.microsoft.com/en-us/windows-hardware/drivers/bluetooth/bluetooth-driver-stack) A physical adapter and peer are required to verify radio behavior. The hardware checklist in [implementation.md](implementation.md) covers central behavior; the peripheral checklist is in [peripheral.md](peripheral.md).

## Build verification

From `example/`, run `flutter build linux --debug` on Linux or
`flutter build windows --debug` on Windows.

The Linux ARM64 runner and its plugin built natively in Ubuntu 24.04 with
Flutter 3.50.2 and BlueZ 5.72 development headers. The Windows x64 runner and
plugin DLL cross-built with LLVM, Microsoft C++/WinRT SDK headers, and Flutter's
Windows embedder. The resulting Windows runner imports the plugin DLL, which
exports the Flutter registrar. Neither build was exercised against physical
BLE hardware. The Windows executable was not run on Windows.
