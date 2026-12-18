import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:idensity_ble_client/models/adc/adc_frame.dart';
import 'package:idensity_ble_client/models/bluetooth/bluetooth_settings.dart';
import 'package:idensity_ble_client/models/connection.dart';
import 'package:idensity_ble_client/models/connection_type.dart';
import 'package:universal_ble/universal_ble.dart';

class BleConnection implements Connection {
  static const String _serviceUuid    = 'd973f2e0-b19e-11e2-9e96-0800200c9a66';
  static const String _writeCharUuid  = 'd973f2e2-b19e-11e2-9e96-0800200c9a66';
  static const String _readCharUuid   = 'd973f2e1-b19e-11e2-9e96-0800200c9a66';
  static const String _spectrumCharUuid = 'd973f2e3-b19e-11e2-9e96-0800200c9a66';

  // On Windows connect includes uncached discovery of every service and
  // characteristic, which often takes longer than 5 s. A timed-out attempt is
  // not cancelled natively, and the poll loop retries at once, so a short
  // timeout means no attempt ever completes.
  static const Duration _connectTimeout = Duration(minutes: 1);

  // Windows keeps the MTU at 23, so a 100-register read (205 bytes) arrives in
  // 11 notifications, which does not always fit into 1 s.
  static const Duration _responseTimeout = Duration(seconds: 3);

  // After this many timeouts in a row the link is treated as dead, even though
  // the platform may still report it connected.
  static const int _maxConsecutiveTimeouts = 3;

  // Pause before the next connect after a failure or a forced disconnect.
  // universal_ble 0.21 on Windows cannot cancel a connect attempt, and its
  // disconnect reports "disconnected" asynchronously: a connect started right
  // after it takes that stale event as its own failure while the native
  // attempt goes on. Overlapping attempts make Windows deny the service
  // (AccessDenied), and the device then connects without it.
  static const Duration _reconnectDelay = Duration(seconds: 3);

  BleConnection(BluetoothSettings settings)
      : _bleDevice = BleDevice(
          deviceId: settings.macAddress,
          name: settings.deviceName,
        ) {
    _connectStateSub = _bleDevice.connectionStream.listen((isConnected) {
      debugPrint('BLE connected: $isConnected');
    });
  }

  final BleDevice _bleDevice;
  BleCharacteristic? _charRead;
  BleCharacteristic? _charWrite;
  BleCharacteristic? _charSpectrum;
  StreamSubscription<List<int>>? _readSub;
  StreamSubscription<List<int>>? _spectrumSub;
  StreamSubscription<bool>? _connectStateSub;
  Completer<List<int>>? _readCompleter;
  int? _expectedLen;
  int _receivedLen = 0;
  List<int> _inputBuf = [];
  int _consecutiveTimeouts = 0;
  DateTime _nextConnectAllowed = DateTime.fromMillisecondsSinceEpoch(0);

  final _spectrumController = StreamController<AdcFrame>.broadcast();

  // Level 1: BLE chunk reassembly
  final List<int> _bleBuffer = [];

  // Level 2: multi-packet reassembly
  var _nextPacketNum = 1;
  final List<int> _samples = [];

  @override
  ConnectionType get connectionType => ConnectionType.bluetooth;

  @override
  Stream<AdcFrame> get spectrumStream => _spectrumController.stream;

  @override
  Future<List<int>> readBytes(List<int> request, {int? expectedRespLen}) async {
    final state = await _bleDevice.connectionState;
    if (state != BleConnectionState.connected || _charWrite == null || _charRead == null) {
      await _connectAndSubscribe();
    }

    _expectedLen = expectedRespLen;
    _receivedLen = 0;
    _inputBuf = [];
    final completer = _readCompleter = Completer<List<int>>();
    try {
      await _charWrite!.write(request);
      final response = await completer.future.timeout(_responseTimeout);
      _consecutiveTimeouts = 0;
      return response;
    } on TimeoutException {
      if (++_consecutiveTimeouts >= _maxConsecutiveTimeouts) {
        await _dropLink('нет ответа на $_consecutiveTimeouts запроса подряд');
      }
      rethrow;
    } finally {
      _readCompleter = null;
    }
  }

  Future<void> _connectAndSubscribe() async {
    final wait = _nextConnectAllowed.difference(DateTime.now());
    if (wait > Duration.zero) await Future.delayed(wait);

    await _clearSubscriptions();
    try {
      // A link that is already up (e.g. an earlier attempt finished late) is
      // reused: disconnecting it first is what produced the stale event.
      if (await _bleDevice.connectionState != BleConnectionState.connected) {
        await UniversalBle.connect(_bleDevice.deviceId, timeout: _connectTimeout);
      }
      await _subscribe();
    } catch (e) {
      // Includes our service missing after an AccessDenied: only a fresh
      // connection brings it back.
      await _dropLink('подключение не удалось: $e');
      rethrow;
    }
  }

  /// Tears the link down and holds off the next connect for [_reconnectDelay].
  Future<void> _dropLink(String reason) async {
    debugPrint('BLE ${_bleDevice.deviceId}: разрыв соединения ($reason)');
    _consecutiveTimeouts = 0;
    await _clearSubscriptions();
    try {
      await _bleDevice.disconnect();
    } catch (e) {
      log('BleConnection._dropLink: disconnect failed ($e)', name: 'BleConnection');
    }
    _nextConnectAllowed = DateTime.now().add(_reconnectDelay);
  }

  Future<void> _clearSubscriptions() async {
    await Future.wait([
      _charRead?.unsubscribe().catchError((_) {}) ?? Future.value(),
      _charSpectrum?.unsubscribe().catchError((_) {}) ?? Future.value(),
      _readSub?.cancel() ?? Future.value(),
      _spectrumSub?.cancel() ?? Future.value(),
    ]);
    _readSub = null;
    _spectrumSub = null;
    _charWrite = null;
    _charRead = null;
    _charSpectrum = null;
  }

  Future<void> _subscribe() async {
    if (!Platform.isLinux) {
      final mtu = await _bleDevice.requestMtu(256);
      debugPrint('MTU = $mtu bytes');
    }

    _charWrite = await _bleDevice.getCharacteristic(_writeCharUuid, service: _serviceUuid, preferCached: false);
    _charRead = await _bleDevice.getCharacteristic(_readCharUuid, service: _serviceUuid, preferCached: false);
    _charSpectrum = await _bleDevice.getCharacteristic(_spectrumCharUuid, service: _serviceUuid, preferCached: false);

    if (_charRead!.notifications.isSupported) {
      await _charRead!.notifications.subscribe();
      _readSub = _charRead!.onValueReceived.listen(
        (value) {
          if (_readCompleter == null || _readCompleter!.isCompleted) return;
          _receivedLen += value.length;
          _inputBuf.addAll(value);
          if (_expectedLen == null || _receivedLen >= _expectedLen!) {
            _readCompleter!.complete(_inputBuf);
          }
        },
        onError: (error) {
          if (_readCompleter != null && !_readCompleter!.isCompleted) {
            _readCompleter!.completeError(error);
          }
        },
      );
    }

    if (_charSpectrum!.notifications.isSupported) {
      await _charSpectrum!.notifications.subscribe();
      _spectrumSub = _charSpectrum!.onValueReceived.listen(_onSpectrumChunk);
    }

    log('BleConnection: subscribe complete');
  }

  // Level 1: accumulate MTU chunks until terminator '#' (0x23 = 35)
  void _onSpectrumChunk(List<int> chunk) {
    debugPrint('Нотификация от х-ки спектра - $chunk');
    _bleBuffer.addAll(chunk);
    if (_bleBuffer.last != 35) return;
    _parsePacket(List.unmodifiable(_bleBuffer));
    _bleBuffer.clear();
  }

  // Level 2: parse one complete application packet, assemble multi-packet frame
  void _parsePacket(List<int> data) {
    if (data.length < 10) return;

    final header = ascii.decode(data.sublist(0, 5));
    final meta = ascii.decode(data.sublist(0, 10)).split(',');
    if (meta.length < 3) return;

    final count = int.tryParse(meta[1].trim());
    final packetNum = int.tryParse(meta[2].trim().replaceAll(RegExp(r'\D'), ''));
    if (count == null || packetNum == null) return;

    if (packetNum != _nextPacketNum) {
      _nextPacketNum = 1;
      _samples.clear();
      return;
    }
    _nextPacketNum = (packetNum + 1 > count) ? 1 : packetNum + 1;

    AdcFrameType? type;
    int bytesPerSample;
    int dataEnd;

    switch (header) {
      case '*AOLV':
        type = AdcFrameType.oscilloscope;
        bytesPerSample = 2;
        dataEnd = data.length - 1;
      case '*AML1':
        type = AdcFrameType.spectrumPartial;
        bytesPerSample = 2;
        dataEnd = data.length < 1035 ? data.length - 1 : 1034;
      case '*AML2':
        type = AdcFrameType.spectrumFull;
        bytesPerSample = 2;
        dataEnd = data.length < 1035 ? data.length - 1 : 1034;
      case '*AML3':
        type = AdcFrameType.counters;
        bytesPerSample = 4;
        dataEnd = data.length - 1;
      default:
        return;
    }

    if (packetNum == 1) _samples.clear();

    for (var i = 10 + bytesPerSample - 1; i < dataEnd; i += bytesPerSample) {
      var sample = 0;
      for (var j = i; j > i - bytesPerSample; j--) {
        sample += data[j] << ((j - i + bytesPerSample - 1) * 8);
      }
      _samples.add(sample);
    }

    if (packetNum >= count) {
      _spectrumController.add(AdcFrame(type: type, samples: List.from(_samples)));
      _samples.clear();
    }
  }

  @override
  Future<void> dispose() async {
    try {
      await _charRead?.unsubscribe();
    } catch (e) {
      log('BleConnection.dispose: unsubscribe read failed ($e)', name: 'BleConnection');
    }
    try {
      await _charSpectrum?.unsubscribe();
    } catch (e) {
      log('BleConnection.dispose: unsubscribe spectrum failed ($e)', name: 'BleConnection');
    }
    await _connectStateSub?.cancel();
    await _readSub?.cancel();
    await _spectrumSub?.cancel();
    await _spectrumController.close();
    try {
      await _bleDevice.disconnect();
    } catch (e) {
      log('BleConnection.dispose: disconnect failed ($e)', name: 'BleConnection');
    }
  }
}
