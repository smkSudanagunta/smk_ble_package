import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:smk_ble_package/smk_ble_package.dart';

import 'device_page.dart';
import 'platform.dart';

class PeripheralPage extends StatefulWidget {
  const PeripheralPage({super.key});

  @override
  State<PeripheralPage> createState() => _PeripheralPageState();
}

class _PeripheralPageState extends State<PeripheralPage> {
  static const _serviceUuid = 'd5e80001-90a1-41a5-8afe-013f2e9c2aba';
  static const _valueUuid = 'd5e80002-90a1-41a5-8afe-013f2e9c2aba';
  static const _psmUuid = 'd5e80003-90a1-41a5-8afe-013f2e9c2aba';
  final _host = SmkBle.instance.peripheral;
  final _peer = TextEditingController();
  final _psmInput = TextEditingController();
  final _events = <String>[];
  final _channels = <String, String>{};
  late final StreamSubscription<BlePeripheralEvent> _peripheralEvents;
  late final StreamSubscription<BleL2capEvent> _channelEvents;
  Uint8List _value = Uint8List.fromList([0x01]);
  Uint8List _manufacturerValue = Uint8List.fromList([0x53, 0x4d, 0x4b]);
  bool _manufacturerBroadcast = false;
  bool _advertising = false;
  bool _server = false;
  bool _busy = false;
  bool _encrypted = true;
  int? _psm;
  String? _error;

  @override
  void initState() {
    super.initState();
    _peripheralEvents = _host.events.listen((event) {
      if (!mounted) return;
      setState(() {
        switch (event.type) {
          case BlePeripheralEventType.advertisingStarted:
            _advertising = true;
          case BlePeripheralEventType.advertisingStopped:
            _advertising = false;
          case BlePeripheralEventType.serverStarted:
            _server = true;
          case BlePeripheralEventType.serverStopped:
            _server = false;
          case BlePeripheralEventType.l2capListening:
            _psm = event.psm;
          case BlePeripheralEventType.l2capListenerStopped:
            _psm = null;
          case BlePeripheralEventType.write:
            if (event.characteristicUuid == _valueUuid && event.value != null) {
              _value = event.value!;
            }
          default:
            break;
        }
      });
      _record([
        event.type.name,
        if (event.peerId != null) event.peerId!,
        if (event.value != null) formatHex(event.value!),
        if (event.reason != null) event.reason!,
      ].join(' · '));
    });
    _channelEvents = _host.channels.listen((event) {
      if (!mounted) return;
      setState(() {
        if (event.type == BleL2capEventType.opened) {
          _channels[event.channelId] = event.peerId ?? 'Unknown peer';
        } else if (event.type == BleL2capEventType.closed) {
          _channels.remove(event.channelId);
        }
      });
      if (event.type == BleL2capEventType.data) {
        _record('RX ${formatHex(event.data!)} · ${event.peerId}');
      } else {
        _record(
            '${event.type.name} · PSM ${event.psm} · ${event.reason ?? event.peerId}');
      }
    });
  }

  void _record(String line) {
    if (!mounted) return;
    setState(() {
      _events.insert(0, line);
      if (_events.length > 150) _events.removeLast();
    });
  }

  Future<void> _run(Future<void> Function() operation) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await operation();
    } on Exception catch (error) {
      if (mounted)
        setState(() => _error = error is PlatformException
            ? error.message ?? error.code
            : error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _permissions() async {
    if (!await _host.requestPermissions())
      throw const FormatException(
          'Bluetooth permission or a peripheral-capable adapter is required.');
  }

  Future<void> _toggleAdvertising() async {
    if (_advertising) return _host.stopAdvertising();
    await _permissions();
    if (nativeWindows && _manufacturerBroadcast) {
      await _host.startAdvertising(
        connectable: false,
        manufacturerData: {0xffff: _manufacturerValue},
      );
      return;
    }
    await _host.startAdvertising(
      serviceUuids: [_serviceUuid],
      localName: nativeApple ? 'SMK BLE Lab' : null,
    );
  }

  Future<void> _toggleServer() async {
    if (_server) return _host.stopGattServer();
    await _permissions();
    await _host.startGattServer([
      BleServerService(uuid: _serviceUuid, characteristics: [
        BleServerCharacteristic(
          uuid: _valueUuid,
          properties: const {
            BleServerProperty.read,
            BleServerProperty.write,
            BleServerProperty.writeWithoutResponse,
            BleServerProperty.notify
          },
          initialValue: _value,
        ),
        if (hasL2capTools)
          BleServerCharacteristic(
            uuid: _psmUuid,
            properties: const {BleServerProperty.read},
            initialValue: _psmBytes,
          ),
      ]),
    ]);
  }

  Uint8List get _psmBytes =>
      Uint8List.fromList([(_psm ?? 0) & 0xff, (_psm ?? 0) >> 8]);

  Future<void> _toggleListener() async {
    if (_psm != null) {
      await _host.stopL2capListener();
      if (mounted) setState(() => _psm = null);
    } else {
      await _permissions();
      final psm = await _host.listenL2cap(encrypted: _encrypted);
      if (mounted) setState(() => _psm = psm);
    }
    if (_server) await _host.setValue(_serviceUuid, _psmUuid, _psmBytes);
  }

  Future<void> _openChannel() async {
    final psm = int.tryParse(_psmInput.text.trim());
    if (psm == null || psm < 1 || psm > 255 || _peer.text.trim().isEmpty) {
      throw const FormatException(
          'Enter a peer ID and a PSM between 1 and 255.');
    }
    if (nativeAndroid) await _permissions();
    await _host.openL2cap(_peer.text.trim(), psm,
        encrypted: nativeApple || _encrypted);
  }

  Future<void> _editBroadcast() async {
    final input = await askForWrite(context, [BleWriteMode.withResponse]);
    if (input != null && mounted) {
      setState(() => _manufacturerValue = input.value);
    }
  }

  Future<void> _editValue() async {
    final input = await askForWrite(context, [BleWriteMode.withResponse]);
    if (input == null || !mounted) return;
    await _run(() async {
      await _host.setValue(_serviceUuid, _valueUuid, input.value);
      if (mounted) setState(() => _value = input.value);
    });
  }

  Future<void> _send(String channelId) async {
    final input = await askForWrite(context, [BleWriteMode.withResponse]);
    if (input == null || !mounted) return;
    await _run(() async {
      await _host.writeL2cap(channelId, input.value);
      _record('TX ${formatHex(input.value)}');
    });
  }

  Future<bool> _leave() async {
    if (_busy) return false;
    await _run(() async {
      if (_advertising) await _host.stopAdvertising();
      if (_psm != null) await _host.stopL2capListener();
      if (_server) await _host.stopGattServer();
      for (final id in _channels.keys.toList()) {
        await _host.closeL2cap(id);
      }
    });
    return _error == null;
  }

  @override
  void dispose() {
    unawaited(_peripheralEvents.cancel());
    unawaited(_channelEvents.cancel());
    _peer.dispose();
    _psmInput.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DefaultTabController(
        length: hasL2capTools ? 3 : 2,
        child: PopScope(
          canPop: !_advertising &&
              !_server &&
              _psm == null &&
              _channels.isEmpty &&
              !_busy,
          onPopInvokedWithResult: (didPop, _) async {
            if (!didPop && await _leave() && context.mounted)
              Navigator.of(context).pop();
          },
          child: Scaffold(
            appBar: AppBar(
              title: const Text('Peripheral lab'),
              bottom: TabBar(tabs: [
                const Tab(text: 'Advertise'),
                const Tab(text: 'GATT server'),
                if (hasL2capTools) const Tab(text: 'L2CAP'),
              ]),
            ),
            body: SafeArea(
              top: false,
              child: Column(
                children: [
                  if (_busy) const LinearProgressIndicator(minHeight: 2),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(_error!,
                          style: TextStyle(
                              color: Theme.of(context).colorScheme.error)),
                    ),
                  Expanded(
                      child: TabBarView(children: [
                    _advertise(),
                    _gatt(),
                    if (hasL2capTools) _l2cap()
                  ])),
                ],
              ),
            ),
          ),
        ),
      );

  Widget _advertise() => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(_advertising ? 'Advertising' : 'Advertising stopped',
              style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          if (nativeWindows) ...[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Manufacturer broadcast'),
              subtitle: const Text('Non-connectable advertisement'),
              value: _manufacturerBroadcast,
              onChanged: _busy || _advertising
                  ? null
                  : (value) => setState(() => _manufacturerBroadcast = value),
            ),
            if (_manufacturerBroadcast)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Demo company ID 0xFFFF'),
                subtitle: SelectableText(formatHex(_manufacturerValue)),
                trailing: TextButton(
                  onPressed: _busy || _advertising ? null : _editBroadcast,
                  child: const Text('Edit payload'),
                ),
              )
            else if (!_server)
              const Text(
                  'Start the GATT server before advertising its service.'),
          ],
          if (!_manufacturerBroadcast) const SelectableText(_serviceUuid),
          const SizedBox(height: 12),
          FilledButton(
              onPressed: _busy ||
                      (nativeWindows &&
                          !_advertising &&
                          !_manufacturerBroadcast &&
                          !_server)
                  ? null
                  : () => _run(_toggleAdvertising),
              child: Text(
                  _advertising ? 'Stop advertising' : 'Start advertising')),
          ..._activity(),
        ],
      );

  Widget _gatt() => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          FilledButton(
              onPressed: _busy ? null : () => _run(_toggleServer),
              child: Text(_server ? 'Stop GATT server' : 'Start GATT server')),
          const ListTile(
              title: Text('Demo service'),
              subtitle: SelectableText(_serviceUuid)),
          ListTile(
              title: const Text('Read, write, notify'),
              subtitle: SelectableText('$_valueUuid\n${formatHex(_value)}')),
          if (hasL2capTools)
            ListTile(
                title: const Text('PSM · read only'),
                subtitle: SelectableText('$_psmUuid\n${formatHex(_psmBytes)}')),
          Wrap(spacing: 8, children: [
            OutlinedButton(
                onPressed: _busy || !_server ? null : _editValue,
                child: const Text('Set value')),
            OutlinedButton(
                onPressed: _busy || !_server
                    ? null
                    : () => _run(() async {
                          final recipients =
                              await _host.notify(_serviceUuid, _valueUuid);
                          if (recipients == 0) {
                            _record('No active subscribers');
                          } else {
                            _record(nativeLinux
                                ? 'Update queued on BlueZ'
                                : 'Update queued for $recipients peers');
                          }
                        }),
                child: const Text('Notify subscribers')),
          ]),
          ..._activity(),
        ],
      );

  Widget _l2cap() => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Encrypted listener'),
            value: _encrypted,
            onChanged: _busy || _psm != null
                ? null
                : (value) => setState(() => _encrypted = value),
          ),
          FilledButton(
              onPressed: _busy ? null : () => _run(_toggleListener),
              child: Text(_psm == null
                  ? 'Listen for connections'
                  : 'Stop listener · PSM $_psm')),
          const SizedBox(height: 12),
          if (nativeLinux)
            const Text(
                'Scan for the peer first so BlueZ knows its address type.'),
          if (nativeApple)
            const Text(
                'Connect in the Scanner before opening a channel to that peripheral.'),
          TextField(
              controller: _peer,
              decoration: const InputDecoration(labelText: 'Remote peer ID')),
          TextField(
              controller: _psmInput,
              keyboardType: TextInputType.number,
              decoration:
                  const InputDecoration(labelText: 'Remote PSM (decimal)')),
          OutlinedButton(
              onPressed: _busy ? null : () => _run(_openChannel),
              child: const Text('Open channel')),
          for (final channel in _channels.entries)
            ListTile(
              title: Text(channel.value),
              subtitle: const Text('Channel open'),
              trailing: Wrap(children: [
                IconButton(
                    tooltip: 'Send bytes',
                    onPressed: _busy ? null : () => _send(channel.key),
                    icon: const Icon(Icons.upload)),
                IconButton(
                    tooltip: 'Close channel',
                    onPressed: _busy
                        ? null
                        : () => _run(() => _host.closeL2cap(channel.key)),
                    icon: const Icon(Icons.close)),
              ]),
            ),
          ..._activity(),
        ],
      );

  Iterable<Widget> _activity() sync* {
    if (_events.isEmpty) return;
    yield const Divider();
    yield Text('Recent peripheral activity',
        style: Theme.of(context).textTheme.titleMedium);
    for (final line in _events.take(20)) {
      yield ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: SelectableText(line));
    }
  }
}
