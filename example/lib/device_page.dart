import 'dart:async';
import 'package:flutter/foundation.dart';

// Flutter's bundled widget library keeps this example SDK-only.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:smk_ble_package/smk_ble_package.dart';

import 'platform.dart';

class DevicePage extends StatefulWidget {
  const DevicePage({
    super.key,
    required this.deviceId,
    required this.advertisement,
    this.deviceName,
    required this.initialState,
    required this.record,
    this.restoreOnOpen = false,
  });

  final String deviceId;
  final BleAdvertisement? advertisement;
  final String? deviceName;
  final BleConnectionState initialState;
  final ValueChanged<String> record;
  final bool restoreOnOpen;

  @override
  State<DevicePage> createState() => _DevicePageState();
}

class _DevicePageState extends State<DevicePage> {
  final _ble = SmkBle.instance;
  final _subscriptions = <StreamSubscription<Object?>>[];
  final _values = <String, String>{};
  final _notifying = <String>{};
  late BleConnectionState _state;
  List<BleService>? _services;
  BleAdvertisement? _advertisement;
  String? _error;
  bool _busy = false;
  int _databaseVersion = 0;
  int? _rssi;
  int? _mtu;
  int? _maxWrite;
  BlePhyStatus? _phy;
  BleBondState? _bond;

  bool get _connected => _state == BleConnectionState.connected;
  bool get _changingConnection =>
      _state == BleConnectionState.connecting ||
      _state == BleConnectionState.disconnecting;

  @override
  void initState() {
    super.initState();
    _state = widget.initialState;
    _advertisement = widget.advertisement;
    _subscriptions.addAll([
      _ble.connections
          .where((event) => event.deviceId == widget.deviceId)
          .listen((event) {
        setState(() {
          _state = event.state;
          if (!_connected) {
            _databaseVersion++;
            _services = null;
            _notifying.clear();
            _values.clear();
            _rssi = _mtu = _maxWrite = null;
            _phy = null;
          }
          if (event.error != null) _error = event.error;
        });
      }),
      _ble.advertisements.where((ad) => ad.deviceId == widget.deviceId).listen(
          (ad) {
        setState(() => _advertisement = ad);
      }, onError: (Object _) {}),
      _ble.notifications
          .where((event) => event.characteristic.deviceId == widget.deviceId)
          .listen((event) {
        final value = formatHex(event.value);
        setState(
            () => _values[_characteristicKey(event.characteristic)] = value);
        widget.record(
            'Notification · ${shortUuid(event.characteristic.uuid)} · $value');
      }),
      _ble.serviceChanges.where((id) => id == widget.deviceId).listen((_) {
        setState(() {
          _databaseVersion++;
          _services = null;
          _notifying.clear();
          _values.clear();
          _error = 'GATT database changed. Discover services again.';
        });
        widget.record('GATT database changed · ${widget.deviceId}');
      }),
      _ble.bondStates
          .where((event) => event.deviceId == widget.deviceId)
          .listen((event) {
        setState(() => _bond = event.state);
      }),
    ]);
    if (widget.restoreOnOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_connect(restore: true));
      });
    }
  }

  @override
  void dispose() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    super.dispose();
  }

  Future<void> _run(String label, Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      widget.record('$label · ${widget.deviceId}');
    } on Exception catch (error) {
      final message = error is PlatformException
          ? '${error.message ?? error.code} [${error.code}]'
          : error.toString();
      if (mounted) setState(() => _error = message);
      widget.record('$label failed · $message');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connect({bool restore = false}) => _run(
        restore ? 'Restore connection' : 'Connect',
        () async {
          if (!await _ble.requestPermissions()) {
            throw const FormatException('Bluetooth permission is required.');
          }
          if (!kIsWeb) await _ble.waitUntilReady();
          await _ble.stopScan();
          if (restore) {
            await _ble.restoreConnection(widget.deviceId);
          } else {
            await _ble.connect(widget.deviceId);
          }
          await _discoverGatt();
        },
      );

  Future<void> _discoverGatt() async {
    final version = _databaseVersion;
    final services = await _ble.discoverServices(widget.deviceId);
    if (!mounted || !_connected || version != _databaseVersion) return;
    setState(() {
      _services = services;
      _values.clear();
      _notifying
        ..clear()
        ..addAll(services
            .expand((service) => service.characteristics)
            .where((item) => item.isNotifying)
            .map(_characteristicKey));
    });
  }

  String _characteristicKey(BleCharacteristic item) =>
      item.handle ?? '${item.serviceUuid}/${item.uuid}';

  Future<void> _read(BleCharacteristic item) => _run(
        'Read ${shortUuid(item.uuid)}',
        () async {
          final result = await _ble.read(item);
          if (mounted && _connected) {
            setState(
                () => _values[_characteristicKey(item)] = formatHex(result));
          }
        },
      );

  Future<void> _write(BleCharacteristic item, {String? descriptor}) async {
    final modes = <BleWriteMode>[
      if (item.properties.contains('write')) BleWriteMode.withResponse,
      if (item.properties.contains('writeWithoutResponse'))
        BleWriteMode.withoutResponse,
    ];
    final write = await askForWrite(
        context, descriptor == null ? modes : [BleWriteMode.withResponse]);
    if (write == null || !mounted) return;
    await _run('Write ${shortUuid(descriptor ?? item.uuid)}', () async {
      if (descriptor != null) {
        await _ble.writeDescriptor(item, descriptor, write.value);
      } else {
        if (hasWriteLimit) {
          final max =
              await _ble.maximumWriteLength(widget.deviceId, mode: write.mode);
          if (write.value.length > max) {
            throw FormatException('The current write limit is $max bytes.');
          }
        }
        await _ble.write(item, write.value, mode: write.mode);
      }
      if (mounted && _connected) {
        final key = descriptor == null
            ? _characteristicKey(item)
            : '${_characteristicKey(item)}/$descriptor';
        setState(() => _values[key] = 'Sent ${formatHex(write.value)}');
      }
    });
  }

  Future<void> _toggleNotifications(BleCharacteristic item) => _run(
        'Toggle updates ${shortUuid(item.uuid)}',
        () async {
          final key = _characteristicKey(item);
          final enabled = !_notifying.contains(key);
          await _ble.setNotifications(item, enabled);
          if (!mounted || !_connected) return;
          setState(() {
            if (enabled) {
              _notifying.add(key);
            } else {
              _notifying.remove(key);
            }
          });
        },
      );

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 3,
      initialIndex: widget.restoreOnOpen || _connected ? 1 : 0,
      child: Scaffold(
        appBar: AppBar(
          title:
              Text(_advertisement?.name ?? widget.deviceName ?? 'Peripheral'),
          bottom: const TabBar(tabs: [
            Tab(text: 'Advertisement'),
            Tab(text: 'GATT'),
            Tab(text: 'Link'),
          ]),
        ),
        body: SafeArea(
          top: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _connectionBar(),
              if (_busy) const LinearProgressIndicator(minHeight: 2),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Text(_error!,
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.error)),
                ),
              Expanded(
                child: TabBarView(
                    children: [_advertisementTab(), _gattTab(), _linkTab()]),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _connectionBar() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_state.name,
                      style: Theme.of(context).textTheme.labelLarge),
                  SelectableText(widget.deviceId,
                      style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
            if (_connected)
              OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _run(
                        'Disconnect', () => _ble.disconnect(widget.deviceId)),
                child: const Text('Disconnect'),
              )
            else
              FilledButton(
                onPressed: _busy ||
                        _changingConnection ||
                        _advertisement?.connectable == false
                    ? null
                    : () => _connect(restore: widget.restoreOnOpen),
                child: const Text('Connect'),
              ),
          ],
        ),
      );

  Widget _advertisementTab() {
    final data = _advertisement;
    if (data == null)
      return const Center(
          child: Text('No advertisement captured for this device'));
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Wrap(
          spacing: 8,
          children: [
            Chip(label: Text('${data.rssi} dBm RSSI')),
            if (data.txPower != null)
              Chip(label: Text('${data.txPower} dBm TX')),
            if (data.connectable != null)
              Chip(
                  label: Text(
                      data.connectable! ? 'Connectable' : 'Non-connectable')),
          ],
        ),
        for (final service in data.serviceUuids)
          _field('Advertised service', service),
        for (final entry in data.serviceData.entries)
          _field(
              'Service data · ${shortUuid(entry.key)}', formatHex(entry.value)),
        for (final entry in data.manufacturerEntries.entries)
          _field(
              'Company 0x${entry.key.toRadixString(16).padLeft(4, '0').toUpperCase()}',
              formatHex(entry.value)),
        if (data.manufacturerEntries.isEmpty && data.manufacturerData != null)
          _field('Manufacturer data', formatHex(data.manufacturerData!)),
        if (data.rawBytes != null)
          _field('Raw advertisement', formatHex(data.rawBytes!)),
      ],
    );
  }

  Widget _gattTab() {
    if (!_connected)
      return const Center(child: Text('Connect to browse GATT services'));
    final services = _services;
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed:
                _busy ? null : () => _run('Discover GATT', _discoverGatt),
            icon: const Icon(Icons.refresh),
            label: Text(
                services == null ? 'Discover services' : 'Rediscover services'),
          ),
        ),
        if (services != null && services.isEmpty)
          const ListTile(title: Text('No GATT services found')),
        if (services != null)
          for (final (index, service) in services.indexed)
            Card(
              child: ExpansionTile(
                key: ValueKey((index, service.uuid)),
                title: Text('Service ${shortUuid(service.uuid)}'),
                subtitle:
                    Text('${service.characteristics.length} characteristics'),
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: SelectableText(service.uuid),
                  ),
                  for (final characteristic in service.characteristics)
                    _characteristic(characteristic),
                ],
              ),
            ),
      ],
    );
  }

  Widget _characteristic(BleCharacteristic item) {
    final properties = item.properties;
    final key = _characteristicKey(item);
    final active = _notifying.contains(key);
    final canRead = properties.contains('read') && !(nativeApple && active);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Divider(),
          Text(shortUuid(item.uuid),
              style: Theme.of(context).textTheme.titleMedium),
          SelectableText(item.uuid,
              style: Theme.of(context).textTheme.bodySmall),
          Text(properties.join(' · ')),
          if (_values[key] case final value?) _field('Value', value),
          Wrap(
            spacing: 8,
            children: [
              if (properties.contains('read'))
                TextButton(
                    onPressed: _busy || !canRead ? null : () => _read(item),
                    child: const Text('Read')),
              if (properties.contains('write') ||
                  properties.contains('writeWithoutResponse'))
                TextButton(
                    onPressed: _busy ? null : () => _write(item),
                    child: const Text('Write')),
              if (properties.contains('notify') ||
                  properties.contains('indicate'))
                TextButton(
                  onPressed: _busy ? null : () => _toggleNotifications(item),
                  child: Text(active ? 'Unsubscribe' : 'Subscribe'),
                ),
            ],
          ),
          if (item.descriptorUuids.isNotEmpty)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('Descriptors (${item.descriptorUuids.length})'),
              children: [
                for (final uuid in item.descriptorUuids)
                  _descriptor(item, uuid),
              ],
            ),
        ],
      ),
    );
  }

  Widget _descriptor(BleCharacteristic item, String uuid) {
    final key = '${_characteristicKey(item)}/$uuid';
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(shortUuid(uuid)),
      subtitle: Text(_values[key] ?? uuid),
      trailing: Wrap(
        children: [
          IconButton(
            tooltip: 'Read descriptor',
            onPressed: _busy
                ? null
                : () => _run('Read descriptor ${shortUuid(uuid)}', () async {
                      final data = await _ble.readDescriptor(item, uuid);
                      if (mounted && _connected) {
                        setState(() => _values[key] = data is Uint8List
                            ? formatHex(data)
                            : data.toString());
                      }
                    }),
            icon: const Icon(Icons.download),
          ),
          if (shortUuid(uuid) != '2902')
            IconButton(
              tooltip: 'Write descriptor',
              onPressed: _busy ? null : () => _write(item, descriptor: uuid),
              icon: const Icon(Icons.upload),
            ),
        ],
      ),
    );
  }

  Widget _linkTab() => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_rssi != null) _field('Connected RSSI', '$_rssi dBm'),
          if (_maxWrite != null)
            _field('Maximum write with response', '$_maxWrite bytes'),
          if (_mtu != null) _field('Negotiated ATT MTU', '$_mtu bytes'),
          if (_phy case final phy?)
            _field('PHY', 'TX ${phy.transmit.name} · RX ${phy.receive.name}'),
          if (_bond != null) _field('Bond', _bond!.name),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (hasConnectedRssi)
                _linkButton('Read RSSI', () async {
                  final rssi = await _ble.readRssi(widget.deviceId);
                  if (mounted && _connected) setState(() => _rssi = rssi);
                }),
              if (hasWriteLimit)
                _linkButton('Write limit', () async {
                  final size = await _ble.maximumWriteLength(widget.deviceId);
                  if (mounted && _connected) setState(() => _maxWrite = size);
                }),
              if (nativeAndroid) ...[
                _linkButton('Request MTU', _requestMtu),
                _linkButton('Request priority', _requestPriority),
                _linkButton('Read PHY', () async {
                  final phy = await _ble.readPhy(widget.deviceId);
                  if (mounted && _connected) setState(() => _phy = phy);
                }),
                _linkButton('Prefer PHY', _preferPhy),
                _linkButton('Check bond', () async {
                  final bond = await _ble.bondState(widget.deviceId);
                  if (mounted) setState(() => _bond = bond);
                }, needsConnection: false),
                _linkButton('Pair', () async {
                  await _ble.createBond(widget.deviceId);
                  final bond = await _ble.bondState(widget.deviceId);
                  if (mounted) setState(() => _bond = bond);
                }, needsConnection: false),
              ],
            ],
          ),
        ],
      );

  Widget _linkButton(String name, Future<void> Function() action,
          {bool needsConnection = true}) =>
      OutlinedButton(
        onPressed: _busy || (needsConnection && !_connected)
            ? null
            : () => _run(name, action),
        child: Text(name),
      );

  Future<void> _requestMtu() async {
    final input = await askForText(context,
        title: 'Request MTU', label: 'Bytes (23–517)', action: 'Request');
    if (input == null || !mounted) return;
    final size = int.tryParse(input.trim());
    if (size == null || size < 23 || size > 517)
      throw const FormatException('Enter an MTU from 23 to 517.');
    final mtu = await _ble.requestMtu(widget.deviceId, size);
    if (mounted && _connected) setState(() => _mtu = mtu);
  }

  Future<void> _requestPriority() async {
    final priority =
        await _choose('Connection priority', BleConnectionPriority.values);
    if (priority != null)
      await _ble.requestConnectionPriority(widget.deviceId, priority);
  }

  Future<void> _preferPhy() async {
    final selected = await _choose('Preferred transmit and receive PHY', [
      BlePhy.le1M,
      BlePhy.le2M,
      BlePhy.leCoded,
    ]);
    if (selected == null) return;
    final phy = await _ble.setPreferredPhy(widget.deviceId,
        transmit: selected, receive: selected);
    if (mounted && _connected) setState(() => _phy = phy);
  }

  Future<T?> _choose<T extends Enum>(String title, List<T> values) =>
      showDialog<T>(
        context: context,
        builder: (context) => SimpleDialog(
          title: Text(title),
          children: [
            for (final value in values)
              SimpleDialogOption(
                  onPressed: () => Navigator.pop(context, value),
                  child: Text(value.name)),
          ],
        ),
      );

  Widget _field(String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: Theme.of(context).textTheme.labelMedium),
            SelectableText(value,
                style: const TextStyle(fontFamily: 'monospace')),
          ],
        ),
      );
}

String formatHex(Iterable<int> bytes) => bytes.isEmpty
    ? '(empty)'
    : bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0').toUpperCase())
        .join(' ');

String shortUuid(String uuid) =>
    uuid.startsWith('0000') && uuid.endsWith('-0000-1000-8000-00805f9b34fb')
        ? uuid.substring(4, 8)
        : uuid;

Future<String?> askForText(
  BuildContext context, {
  required String title,
  required String label,
  required String action,
}) async {
  var input = '';
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        autofocus: true,
        onChanged: (value) => input = value,
        onSubmitted: (value) => Navigator.pop(context, value),
        decoration: InputDecoration(labelText: label),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel')),
        FilledButton(
            onPressed: () => Navigator.pop(context, input),
            child: Text(action)),
      ],
    ),
  );
}

Future<({Uint8List value, BleWriteMode mode})?> askForWrite(
  BuildContext context,
  List<BleWriteMode> modes,
) {
  var input = '';
  String? error;
  var mode = modes.first;
  return showDialog<({Uint8List value, BleWriteMode mode})>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDialogState) => AlertDialog(
        title: const Text('Write bytes'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              autofocus: true,
              onChanged: (value) => input = value,
              decoration: InputDecoration(
                  labelText: 'Hex bytes',
                  hintText: '01 A0 FF',
                  errorText: error),
            ),
            if (modes.length > 1)
              DropdownButton<BleWriteMode>(
                value: mode,
                onChanged: (value) {
                  if (value != null) setDialogState(() => mode = value);
                },
                items: const [
                  DropdownMenuItem(
                      value: BleWriteMode.withResponse,
                      child: Text('With response')),
                  DropdownMenuItem(
                      value: BleWriteMode.withoutResponse,
                      child: Text('Without response')),
                ],
              ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              final hex = input.replaceAll(RegExp(r'\s'), '');
              if (hex.isEmpty ||
                  hex.length.isOdd ||
                  !RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex)) {
                setDialogState(() => error = 'Enter complete hex bytes.');
                return;
              }
              final bytes = Uint8List.fromList([
                for (var i = 0; i < hex.length; i += 2)
                  int.parse(hex.substring(i, i + 2), radix: 16),
              ]);
              Navigator.pop(context, (value: bytes, mode: mode));
            },
            child: const Text('Write'),
          ),
        ],
      ),
    ),
  );
}
