import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';

@JS('navigator')
external JSObject get _navigator;

extension type _Bluetooth(JSObject _) implements JSObject {
  external JSPromise<_Device> requestDevice(JSObject options);
  external JSPromise<JSArray<_Device>> getDevices();
  external JSPromise<JSBoolean> getAvailability();
}

extension type _Device(JSObject _) implements JSObject {
  external JSString get id;
  external JSString? get name;
  external _Server? get gatt;
  external void addEventListener(JSString name, JSFunction callback);
}

extension type _Server(JSObject _) implements JSObject {
  external bool get connected;
  external JSPromise<_Server> connect();
  external void disconnect();
  external JSPromise<JSArray<_Service>> getPrimaryServices();
}

extension type _Service(JSObject _) implements JSObject {
  external JSString get uuid;
  external JSPromise<JSArray<_Characteristic>> getCharacteristics();
}

extension type _Characteristic(JSObject _) implements JSObject {
  external JSString get uuid;
  external JSObject get properties;
  external JSDataView? get value;
  external JSPromise<JSDataView> readValue();
  external JSPromise<JSAny?> writeValueWithResponse(JSUint8Array value);
  external JSPromise<JSAny?> writeValueWithoutResponse(JSUint8Array value);
  external JSPromise<_Characteristic> startNotifications();
  external JSPromise<_Characteristic> stopNotifications();
  external JSPromise<JSArray<_Descriptor>> getDescriptors();
  external void addEventListener(JSString name, JSFunction callback);
  external void removeEventListener(JSString name, JSFunction callback);
}

extension type _Descriptor(JSObject _) implements JSObject {
  external JSString get uuid;
  external JSPromise<JSDataView> readValue();
  external JSPromise<JSAny?> writeValue(JSUint8Array value);
}

final class SmkBleWeb {
  static const _name = 'com.smk.smk_ble_package/ble';
  static const _codec = StandardMethodCodec();
  final _knownDevices = <String, _Device>{};
  final _connected = <String>{};
  final _busy = <String>{};
  final _connecting = <String>{};
  final _cancelled = <String>{};
  final _draining = <String>{};
  final _attributes = <String, List<_Attribute>>{};
  int _nextHandle = 0;

  static void registerWith(Registrar registrar) {
    final instance = SmkBleWeb();
    const name = _name;
    MethodChannel(name, _codec, registrar)
        .setMethodCallHandler(instance._handle);
  }

  _Bluetooth? get _bluetooth {
    final bluetooth = _navigator.getProperty<JSObject?>('bluetooth'.toJS);
    return bluetooth == null ? null : _Bluetooth(bluetooth);
  }

  Future<Object?> _handle(MethodCall call) async {
    try {
      return await _operate(call);
    } on PlatformException {
      rethrow;
    } catch (error) {
      final name = error is JSObject
          ? error.getProperty<JSString?>('name'.toJS)?.toDart
          : null;
      throw PlatformException(
        code: switch (name) {
          'NotFoundError' => 'device_not_found',
          'SecurityError' || 'NotAllowedError' => 'unauthorized',
          'NotSupportedError' => 'unsupported',
          _ => 'bluetooth_error',
        },
        message: error.toString(),
      );
    }
  }

  Future<Object?> _operate(MethodCall call) async {
    final bluetooth = _bluetooth;
    if (call.method == 'initialize' || call.method == 'stopScan') return null;
    if (call.method == 'isScanning') return false;
    if (call.method == 'requestPermissions') return bluetooth != null;
    if (call.method == 'status') {
      if (bluetooth == null) return 'unsupported';
      if (!bluetooth.hasProperty('getAvailability'.toJS).toDart)
        return 'unknown';
      return (await bluetooth.getAvailability().toDart).toDart ? 'on' : 'off';
    }
    if (bluetooth == null) {
      throw _error('unsupported',
          'Web Bluetooth needs a supported browser and a secure context.');
    }
    final args = (call.arguments as Map?)?.cast<String, Object?>() ??
        const <String, Object?>{};
    switch (call.method) {
      case 'requestWebDevice':
        final services =
            (args['serviceUuids'] as List).cast<String>().map(_uuid).toList();
        final optionalServices = (args['optionalServiceUuids'] as List)
            .cast<String>()
            .map(_uuid)
            .toList();
        final namePrefix = args['namePrefix'] as String?;
        final filter = <String, Object>{
          if (services.isNotEmpty) 'services': services,
          if (namePrefix != null && namePrefix.isNotEmpty)
            'namePrefix': namePrefix,
        };
        final options = <String, Object>{
          if (filter.isNotEmpty)
            'filters': [filter]
          else
            'acceptAllDevices': true,
          'optionalServices': optionalServices,
        };
        // Invoke requestDevice before the first await to preserve user activation.
        final device =
            await bluetooth.requestDevice(options.jsify()! as JSObject).toDart;
        _remember(device);
        return {'deviceId': device.id.toDart, 'name': device.name?.toDart};
      case 'connectedDevices':
        return _connected.toList();
      case 'startScan':
        throw _error(
            'unsupported', 'Use requestWebDevice from a user gesture on Web.');
      case 'connect':
      case 'disconnect':
      case 'discoverServices':
      case 'read':
      case 'write':
      case 'setNotifications':
      case 'readDescriptor':
      case 'writeDescriptor':
        return _gatt(bluetooth, call.method, args);
      default:
        throw _error(
            'unsupported', 'The browser does not expose ${call.method}.');
    }
  }

  Future<Object?> _gatt(
      _Bluetooth bluetooth, String method, Map<String, Object?> args) async {
    final id = args['deviceId'] as String;
    if (method == 'disconnect' && !_knownDevices.containsKey(id)) return null;
    if (method == 'connect' &&
        !_knownDevices.containsKey(id) &&
        bluetooth.hasProperty('getDevices'.toJS).toDart) {
      final saved = (await bluetooth.getDevices().toDart).toDart;
      for (final device in saved) {
        _remember(device);
      }
    }
    final server = _knownDevices[id]?.gatt;
    if (server == null)
      throw _error(
          'device_not_found', 'Choose this device in the browser first.');
    if (method == 'disconnect') {
      if (_connecting.contains(id)) _cancelled.add(id);
      server.disconnect();
      _drop(id);
      return null;
    }
    if (_draining.contains(id) || !_busy.add(id))
      throw _error('busy', 'A GATT operation is already in progress.');
    try {
      if (method == 'connect') {
        if (server.connected) return null;
        _connecting.add(id);
        _connection(id, 'connecting');
        try {
          final connect = server.connect().toDart;
          try {
            await connect
                .timeout(Duration(milliseconds: args['timeoutMs'] as int));
          } on TimeoutException {
            _draining.add(id);
            server.disconnect();
            unawaited(connect.then<void>(
              (_) {
                _draining.remove(id);
                server.disconnect();
              },
              onError: (Object _) {
                _draining.remove(id);
              },
            ));
            throw _error('timeout', 'Connection timed out.');
          }
          if (_cancelled.contains(id) || !server.connected) {
            server.disconnect();
            throw _error('disconnected', 'The connection did not complete.');
          }
        } catch (_) {
          _connection(id, 'disconnected');
          rethrow;
        } finally {
          _connecting.remove(id);
          _cancelled.remove(id);
        }
        _connected.add(id);
        _connection(id, 'connected');
        return null;
      }
      if (!server.connected || !_connected.contains(id)) {
        throw _error('disconnected', 'Connect the peripheral first.');
      }
      return await _attributeOperation(server, method, id, args).timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          server.disconnect();
          _drop(id);
          throw _error('timeout', 'GATT request timed out.');
        },
      );
    } finally {
      _busy.remove(id);
    }
  }

  Future<Object?> _attributeOperation(
    _Server server,
    String method,
    String id,
    Map<String, Object?> args,
  ) async {
    if (method == 'discoverServices') {
      for (final item in _attributes[id] ?? <_Attribute>[]) {
        if (item.listener != null) {
          await item.native.stopNotifications().toDart;
          item.detach();
        }
      }
      _clearAttributes(id);
      final attributes = <_Attribute>[];
      final discovered = <Map<String, Object?>>[];
      for (final service in (await server.getPrimaryServices().toDart).toDart) {
        final uuid = service.uuid.toDart;
        final members = <Map<String, Object?>>[];
        for (final characteristic
            in (await service.getCharacteristics().toDart).toDart) {
          final descriptors =
              (await characteristic.getDescriptors().toDart).toDart;
          final item = _Attribute(
            id,
            uuid,
            characteristic,
            descriptors,
            'web-${_nextHandle++}',
          );
          attributes.add(item);
          members.add(item.metadata);
        }
        discovered.add({'uuid': uuid, 'characteristics': members});
      }
      if (!_connected.contains(id))
        throw _error(
            'disconnected', 'Peripheral disconnected during discovery.');
      _attributes[id] = attributes;
      return discovered;
    }
    final handle = args['handle'];
    final service = _uuid(args['serviceUuid'] as String);
    final uuid = _uuid(args['characteristicUuid'] as String);
    final matches = (_attributes[id] ?? []).where((item) =>
        item.service == service &&
        item.uuid == uuid &&
        (handle == null || item.handle == handle));
    if (matches.length != 1) {
      throw _error(
          handle == null ? 'characteristic_unavailable' : 'stale_attribute',
          'Discover services and use a current characteristic.');
    }
    final item = matches.single;
    final characteristic = item.native;
    switch (method) {
      case 'read':
        return _bytes(await characteristic.readValue().toDart);
      case 'write':
        final value = (args['value'] as Uint8List).toJS;
        if (args['withResponse'] == true) {
          await characteristic.writeValueWithResponse(value).toDart;
        } else {
          await characteristic.writeValueWithoutResponse(value).toDart;
        }
      case 'readDescriptor':
        return _bytes(await item
            .descriptor(_uuid(args['descriptorUuid'] as String))
            .readValue()
            .toDart);
      case 'writeDescriptor':
        final descriptor = _uuid(args['descriptorUuid'] as String);
        if (descriptor.startsWith('00002902-')) {
          throw _error('invalid_argument',
              'Use setNotifications for the client configuration descriptor.');
        }
        await item
            .descriptor(descriptor)
            .writeValue((args['value'] as Uint8List).toJS)
            .toDart;
      case 'setNotifications':
        if (args['enabled'] == true) {
          if (item.listener != null) return null;
          final listener = ((JSObject _) {
            final data = characteristic.value;
            if (data != null)
              _event('notification', {...item.metadata, 'value': _bytes(data)});
          }).toJS;
          characteristic.addEventListener(
              'characteristicvaluechanged'.toJS, listener);
          item.listener = listener;
          try {
            await characteristic.startNotifications().toDart;
          } catch (_) {
            item.detach();
            rethrow;
          }
        } else {
          await characteristic.stopNotifications().toDart;
          item.detach();
        }
    }
    return null;
  }

  void _remember(_Device device) {
    final id = device.id.toDart;
    if (_knownDevices.containsKey(id)) return;
    _knownDevices[id] = device;
    device.addEventListener(
        'gattserverdisconnected'.toJS, ((JSObject _) => _drop(id)).toJS);
  }

  void _drop(String id) {
    _clearAttributes(id);
    if (_connected.remove(id)) _connection(id, 'disconnected');
  }

  void _clearAttributes(String id) {
    for (final item in _attributes.remove(id) ?? <_Attribute>[]) {
      item.detach();
    }
  }

  void _connection(String id, String state) =>
      _event('connection', {'deviceId': id, 'state': state});

  void _event(String method, Map<String, Object?> value) => ui.channelBuffers
      .push(_name, _codec.encodeMethodCall(MethodCall(method, value)), (_) {});
}

final class _Attribute {
  _Attribute(
      this.deviceId, this.service, this.native, this.descriptors, this.handle);

  final String deviceId;
  final String service;
  final _Characteristic native;
  final List<_Descriptor> descriptors;
  final String handle;
  JSFunction? listener;

  String get uuid => native.uuid.toDart;

  Map<String, Object?> get metadata => {
        'deviceId': deviceId,
        'serviceUuid': service,
        'characteristicUuid': uuid,
        'descriptorUuids': descriptors.map((item) => item.uuid.toDart).toList(),
        'handle': handle,
        'isNotifying': listener != null,
        'properties': [
          for (final name in [
            'read',
            'write',
            'writeWithoutResponse',
            'notify',
            'indicate'
          ])
            if (native.properties.getProperty<JSBoolean?>(name.toJS)?.toDart ==
                true)
              name,
        ],
      };

  _Descriptor descriptor(String uuid) {
    final matches = descriptors.where((item) => item.uuid.toDart == uuid);
    if (matches.length != 1)
      throw _error(
          'descriptor_unavailable', 'Descriptor is missing or ambiguous.');
    return matches.single;
  }

  void detach() {
    if (listener case final listener?) {
      native.removeEventListener('characteristicvaluechanged'.toJS, listener);
      this.listener = null;
    }
  }
}

String _uuid(String value) => switch (value.length) {
      4 => '0000${value.toLowerCase()}-0000-1000-8000-00805f9b34fb',
      8 => '${value.toLowerCase()}-0000-1000-8000-00805f9b34fb',
      _ => value.toLowerCase(),
    };

PlatformException _error(String code, String message) =>
    PlatformException(code: code, message: message);

Uint8List _bytes(JSDataView value) {
  final view = value.toDart;
  return view.buffer.asUint8List(view.offsetInBytes, view.lengthInBytes);
}
