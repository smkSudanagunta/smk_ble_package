import 'dart:async';
import 'package:flutter/foundation.dart';

// Flutter's bundled widget library keeps this example SDK-only.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:smk_ble_package/smk_ble_package.dart';

import 'device_page.dart';
import 'peripheral_page.dart';
import 'platform.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const BleInspector());
}

class BleInspector extends StatelessWidget {
  const BleInspector({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'Smk BLE',
        theme: ThemeData(
          brightness: Brightness.dark,
          colorSchemeSeed: const Color(0xff3edac6),
          scaffoldBackgroundColor: const Color(0xff101719),
          useMaterial3: true,
        ),
        home: const InspectorHome(),
      );
}

class InspectorHome extends StatefulWidget {
  const InspectorHome({super.key});

  @override
  State<InspectorHome> createState() => _InspectorHomeState();
}

class _InspectorHomeState extends State<InspectorHome> {
  final _ble = SmkBle.instance;
  final _devices = <String, BleAdvertisement>{};
  final _links = <String, BleConnectionState>{};
  final _webDevices = <String, String?>{};
  final _log = <String>[];
  final _subscriptions = <StreamSubscription<Object?>>[];
  final _search = TextEditingController();
  BleStatus _status = BleStatus.unknown;
  String _service = '';
  bool _scanStarting = false;
  bool _scanning = false;
  bool _namedOnly = false;
  bool _connectableOnly = false;
  int _selected = 0;

  @override
  void initState() {
    super.initState();
    _subscriptions.addAll([
      _ble.statuses.listen((status) => setState(() => _status = status)),
      _ble.scanStates.listen((state) {
        setState(() => _scanning = state.isScanning);
        _record(
            state.isScanning ? 'Scan started' : 'Scan ended · ${state.reason}');
      }),
      _ble.advertisements.listen(_advertisement, onError: _showError),
      _ble.connections.listen((event) {
        setState(() => _links[event.deviceId] = event.state);
        _record('${event.state.name} · ${event.deviceId}'
            '${event.error == null ? '' : ' · ${event.error}'}');
      }),
      _ble.bondStates.listen(
          (event) => _record('Bond ${event.state.name} · ${event.deviceId}')),
    ]);
    unawaited(_run(() async {
      await _ble.initialize(
        iosRestoreIdentifier: nativeIos ? 'smk.ble.inspector.central' : null,
      );
      final status = await _ble.status();
      final scanning = await _ble.isScanning();
      final connected = await _ble.connectedDevices();
      if (!mounted) return;
      setState(() {
        _status = status;
        _scanning = scanning;
        for (final id in connected) {
          _links[id] = BleConnectionState.connected;
        }
      });
    }));
  }

  void _advertisement(BleAdvertisement advertisement) {
    if (_devices.length >= 500 && !_devices.containsKey(advertisement.deviceId))
      return;
    setState(() => _devices[advertisement.deviceId] = advertisement);
  }

  void _record(String message) {
    if (!mounted) return;
    final time = TimeOfDay.now().format(context);
    setState(() {
      _log.insert(0, '$time  $message');
      if (_log.length > 250) _log.removeLast();
    });
  }

  void _showError(Object error) {
    if (!mounted) return;
    final message = error is PlatformException
        ? '${error.message ?? error.code} [${error.code}]'
        : error.toString();
    _record(message);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _run(Future<void> Function() operation) async {
    try {
      await operation();
    } on Exception catch (error) {
      _showError(error);
    }
  }

  Future<void> _toggleScan() async {
    if (kIsWeb) {
      await _run(() async {
        final device = await _ble.requestWebDevice(
          optionalServiceUuids: _service.isEmpty ? [] : [_service],
        );
        if (!mounted) return;
        setState(() => _webDevices[device.deviceId] = device.name);
        _openDevice(device.deviceId);
      });
      return;
    }
    setState(() => _scanStarting = true);
    await _run(() async {
      if (_scanning) {
        await _ble.stopScan();
        return;
      }
      if (!await _ble.requestPermissions()) {
        throw const FormatException(
            'Allow Bluetooth access in system settings.');
      }
      await _ble.waitUntilReady();
      if (!mounted) return;
      setState(() => _devices.removeWhere((id, _) => !_links.containsKey(id)));
      await _ble.startScan(
        serviceUuids: _service.isEmpty ? [] : [_service],
        allowDuplicates: true,
        timeout: const Duration(seconds: 20),
      );
    });
    if (mounted) setState(() => _scanStarting = false);
  }

  Future<void> _filters() async {
    var service = _service;
    var named = _namedOnly;
    var connectable = _connectableOnly;
    final apply = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => SafeArea(
        top: false,
        child: SingleChildScrollView(
            child: Padding(
          padding: EdgeInsets.fromLTRB(
              24, 24, 24, 24 + MediaQuery.viewInsetsOf(context).bottom),
          child: StatefulBuilder(builder: (context, setSheetState) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Scan filters',
                    style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 16),
                TextFormField(
                  initialValue: service,
                  onChanged: (value) => service = value,
                  decoration: const InputDecoration(
                    labelText: kIsWeb
                        ? 'GATT service UUID'
                        : 'Advertised service UUID',
                    helperText: kIsWeb
                        ? 'Granted by the next chooser selection'
                        : 'Applies when the next scan starts',
                    hintText: '180F',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (!kIsWeb)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Named devices only'),
                    value: named,
                    onChanged: (value) => setSheetState(() => named = value),
                  ),
                if (!kIsWeb)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Connectable devices only'),
                    value: connectable,
                    onChanged: (value) =>
                        setSheetState(() => connectable = value),
                  ),
                FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('Apply')),
              ],
            );
          }),
        )),
      ),
    );
    if (apply == true && mounted) {
      setState(() {
        _service = service.trim();
        _namedOnly = named;
        _connectableOnly = connectable;
      });
    }
  }

  void _openDevice(String id, {bool restore = false}) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => DevicePage(
        deviceId: id,
        advertisement: _devices[id],
        deviceName: _webDevices[id],
        initialState: _links[id] ?? BleConnectionState.disconnected,
        restoreOnOpen: restore,
        record: _record,
      ),
    ));
  }

  Future<void> _restore() async {
    final id = await askForText(
      context,
      title: 'Reconnect by device ID',
      label: nativeAndroid ? 'Bluetooth address' : 'Peripheral ID',
      action: 'Reconnect',
    );
    if (mounted && id != null && id.trim().isNotEmpty) {
      _openDevice(kIsWeb ? id.trim() : id.trim().toUpperCase(), restore: true);
    }
  }

  Iterable<BleAdvertisement> get _visibleDevices {
    final query = _search.text.trim().toLowerCase();
    return _devices.values.where((device) {
      final name = device.name?.toLowerCase() ?? '';
      return (!_namedOnly || name.isNotEmpty) &&
          (!_connectableOnly || device.connectable == true) &&
          (name.contains(query) ||
              device.deviceId.toLowerCase().contains(query));
    }).toList()
      ..sort((a, b) => b.rssi.compareTo(a.rssi));
  }

  @override
  void dispose() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final statusColor =
        _status == BleStatus.on ? Theme.of(context).colorScheme.primary : null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Smk BLE'),
        actions: [
          if (hasPeripheralTools)
            IconButton(
              tooltip:
                  hasL2capTools ? 'Peripheral and L2CAP' : 'Peripheral lab',
              icon: const Icon(Icons.settings_input_antenna),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const PeripheralPage()),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Chip(
              avatar: Icon(Icons.bluetooth, size: 17, color: statusColor),
              label: Text(_status == BleStatus.on ? 'Ready' : _status.name),
              visualDensity: VisualDensity.compact,
            ),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        bottom: false,
        child: switch (_selected) {
          0 => _scanner(context),
          1 => _connections(),
          _ => _activity(),
        },
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _selected,
        onDestinationSelected: (index) => setState(() => _selected = index),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.radar), label: 'Scanner'),
          NavigationDestination(
              icon: Icon(Icons.device_hub), label: 'Connections'),
          NavigationDestination(icon: Icon(Icons.subject), label: 'Activity'),
        ],
      ),
    );
  }

  Widget _scanner(BuildContext context) {
    if (kIsWeb) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          FilledButton(
              onPressed: _toggleScan,
              child: const Text('Choose Bluetooth device')),
          TextButton(
              onPressed: _filters,
              child: const Text('Set GATT service UUID access')),
          if (_service.isNotEmpty) Text('Requested service access: $_service'),
          for (final device in _webDevices.entries)
            ListTile(
              title: Text(device.value ?? 'Unnamed device'),
              subtitle: Text(device.key),
              onTap: () => _openDevice(device.key),
            ),
        ],
      );
    }
    final devices = _visibleDevices.toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _search,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    hintText: 'Find by name or ID',
                    prefixIcon: Icon(Icons.search),
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.outlined(
                tooltip: 'Scan filters',
                onPressed: _filters,
                icon: const Icon(Icons.tune),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Row(
            children: [
              FilledButton.icon(
                onPressed: _scanStarting ? null : _toggleScan,
                icon:
                    Icon(_scanning ? Icons.stop_circle_outlined : Icons.radar),
                label: Text(_scanning ? 'Stop scan' : 'Start scan'),
              ),
              const SizedBox(width: 14),
              Expanded(
                  child: Text(
                      '${devices.length} found${_scanning ? ' · scanning' : ''}')),
            ],
          ),
        ),
        if (_scanning) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: devices.isEmpty
              ? const Center(child: Text('No matching advertisements'))
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
                  itemCount: devices.length,
                  itemBuilder: (context, index) {
                    final device = devices[index];
                    return Card(
                      child: ListTile(
                        leading: CircleAvatar(
                          child: Icon(device.connectable == false
                              ? Icons.cell_tower
                              : Icons.bluetooth),
                        ),
                        title: Text(device.name ?? 'Unnamed device'),
                        subtitle: Text(device.deviceId,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        trailing: Text('${device.rssi} dBm'),
                        onTap: () => _openDevice(device.deviceId),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _connections() => Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: OutlinedButton.icon(
              onPressed: _restore,
              icon: const Icon(Icons.replay),
              label: const Text('Reconnect by device ID'),
            ),
          ),
          Expanded(
            child: _links.isEmpty
                ? const Center(child: Text('No devices connected this session'))
                : ListView(
                    children: [
                      for (final entry in _links.entries)
                        ListTile(
                          leading: const Icon(Icons.bluetooth),
                          title: Text(_devices[entry.key]?.name ?? entry.key),
                          subtitle: Text(entry.value.name),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _openDevice(entry.key),
                        ),
                    ],
                  ),
          ),
        ],
      );

  Widget _activity() => Column(
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: _log.isEmpty ? null : () => setState(_log.clear),
              child: const Text('Clear activity'),
            ),
          ),
          Expanded(
            child: _log.isEmpty
                ? const Center(child: Text('No BLE activity yet'))
                : ListView.builder(
                    itemCount: _log.length,
                    itemBuilder: (context, index) => ListTile(
                      dense: true,
                      leading: const Icon(Icons.bolt, size: 18),
                      title: SelectableText(_log[index]),
                    ),
                  ),
          ),
        ],
      );
}
