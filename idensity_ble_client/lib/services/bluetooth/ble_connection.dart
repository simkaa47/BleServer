import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:idensity_ble_client/models/adc/adc_frame.dart';
import 'package:idensity_ble_client/models/bluetooth/bluetooth_settings.dart';
import 'package:idensity_ble_client/models/connection.dart';
import 'package:idensity_ble_client/models/connection_type.dart';
import 'package:idensity_ble_client/services/modbus/modbus_rtu.dart';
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

  // Windows keeps the MTU at 23, so a 50-register read (105 bytes) arrives in
  // 6 notifications, which does not always fit into 1 s.
  static const Duration _responseTimeout = Duration(seconds: 3);

  // After this many timeouts in a row with nothing received at all, the link
  // is treated as dead, even though the platform may still report it
  // connected.
  static const int _maxSilentTimeouts = 3;

  // While the spectrum streams, the device answers late or loses answers, but
  // notifications keep coming: the link is alive, and a reconnect (up to a
  // minute on Windows) would not help. It is dropped only after this many
  // timeouts in a row, in case only our write path is stuck.
  static const int _maxBusyTimeouts = 10;

  // A spectrum/oscilloscope packet: 10-byte header, at most 512 samples of
  // 2 bytes, '#'. Only the last packet of a frame can be shorter.
  static const int _packetHeaderLen = 10;
  static const int _fullPacketLen = _packetHeaderLen + 1024 + 1;
  static const List<String> _packetTags = ['*AOLV', '*AML1', '*AML2', '*AML3'];

  // Pause before the next connect after a failure or a forced disconnect.
  // universal_ble 0.21 on Windows cannot cancel a connect attempt, and its
  // disconnect reports "disconnected" asynchronously: a connect started right
  // after it takes that stale event as its own failure while the native
  // attempt goes on. Overlapping attempts make Windows deny the service
  // (AccessDenied), and the device then connects without it.
  static const Duration _reconnectDelay = Duration(seconds: 3);

  // How the spectrum streams is printed this often while subscribed. Timeout
  // messages show it too, but there are none while Modbus polling is paused.
  static const Duration _statsPeriod = Duration(seconds: 5);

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
  List<int> _request = const [];
  int? _expectedLen;
  final List<List<int>> _responseChunks = [];
  int _consecutiveTimeouts = 0;
  int _spectrumBytes = 0; // running total, for the timeout message

  // Spectrum statistics for the current _statsPeriod
  Timer? _statsTimer;
  int _statNotifications = 0;
  int _statBytes = 0;
  int _statPackets = 0;
  int _statFrames = 0;
  int _statBrokenPackets = 0;

  // Modbus request statistics for the current _statsPeriod
  int _statRequests = 0;
  int _statResponses = 0;
  int _statTimeouts = 0;
  int _statFailures = 0; // the write or the notification reported an error
  int _statRespMsTotal = 0;
  int _statRespMsMax = 0;

  bool _skippingChunks = false; // inside a packet whose header was lost
  DateTime _lastRxAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _nextConnectAllowed = DateTime.fromMillisecondsSinceEpoch(0);
  bool _disposed = false;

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
  Future<void> ensureConnected() async {
    _throwIfDisposed();
    final state = await _bleDevice.connectionState;
    if (state != BleConnectionState.connected || _charWrite == null || _charRead == null) {
      await _connectAndSubscribe();
    }
  }

  @override
  Future<List<int>> readBytes(List<int> request, {int? expectedRespLen}) async {
    await ensureConnected();

    _request = request;
    _expectedLen = expectedRespLen;
    _responseChunks.clear();
    final spectrumBytesBefore = _spectrumBytes;
    final completer = _readCompleter = Completer<List<int>>();
    final stopwatch = Stopwatch()..start();
    _statRequests++;
    try {
      await _charWrite!.write(request);
      final response = await completer.future.timeout(_responseTimeout);
      _consecutiveTimeouts = 0;
      final ms = stopwatch.elapsedMilliseconds;
      _statResponses++;
      _statRespMsTotal += ms;
      if (ms > _statRespMsMax) _statRespMsMax = ms;
      return response;
    } on TimeoutException {
      _statTimeouts++;
      final received = _responseChunks.fold(0, (sum, c) => sum + c.length);
      final error = TimeoutException(
        'пришло $received из ${expectedRespLen ?? '?'} байт ответа '
        '(нотификаций: ${_responseChunks.length}), '
        'байт спектра за это время: ${_spectrumBytes - spectrumBytesBefore}',
        _responseTimeout,
      );
      final silent = DateTime.now().difference(_lastRxAt) >= _responseTimeout;
      final limit = silent ? _maxSilentTimeouts : _maxBusyTimeouts;
      if (++_consecutiveTimeouts >= limit) {
        await _dropLink(
          'запросов без ответа подряд: $_consecutiveTimeouts'
          '${silent ? '' : ', хотя нотификации приходят'}',
        );
      }
      throw error;
    } catch (_) {
      // The timeout above is thrown from its own handler and does not get here
      _statFailures++;
      rethrow;
    } finally {
      _readCompleter = null;
    }
  }

  void _onResponseChunk(List<int> chunk) {
    _lastRxAt = DateTime.now();
    final completer = _readCompleter;
    if (completer == null || completer.isCompleted) return;
    _responseChunks.add(chunk);
    final response = _expectedLen == null ? chunk : _extractResponse();
    if (response != null) completer.complete(response);
  }

  List<int>? _extractResponse() {
    final data = [for (final c in _responseChunks) ...c];
    final response = findModbusResponse(data, _request, _expectedLen!);
    if (response != null) return response;
    // While the spectrum streams, a notification sometimes arrives twice in a
    // row (seen in the spectrum stream with the real device on Windows). The
    // CRC shows whether the response is whole without the repeat.
    for (var i = 1; i < _responseChunks.length; i++) {
      if (!listEquals(_responseChunks[i], _responseChunks[i - 1])) continue;
      final withoutRepeat = [
        for (var j = 0; j < _responseChunks.length; j++)
          if (j != i) ..._responseChunks[j],
      ];
      final repaired = findModbusResponse(withoutRepeat, _request, _expectedLen!);
      if (repaired != null) return repaired;
    }
    return null;
  }

  Future<void> _connectAndSubscribe() async {
    final wait = _nextConnectAllowed.difference(DateTime.now());
    if (wait > Duration.zero) await Future.delayed(wait);
    _throwIfDisposed();

    await _clearSubscriptions();
    try {
      // A link that is already up (e.g. an earlier attempt finished late) is
      // reused: disconnecting it first is what produced the stale event.
      if (await _bleDevice.connectionState != BleConnectionState.connected) {
        await UniversalBle.connect(_bleDevice.deviceId, timeout: _connectTimeout);
      }
      _throwIfDisposed();
      await _subscribe();
      _throwIfDisposed();
    } catch (e) {
      // Includes our service missing after an AccessDenied: only a fresh
      // connection brings it back.
      await _dropLink('подключение не удалось: $e');
      rethrow;
    }
  }

  /// The device may be removed while a request or a connect attempt is under
  /// way. It must not go on to connect again: nobody would close that link, and
  /// the device would stay busy for other clients.
  void _throwIfDisposed() {
    if (_disposed) throw StateError('соединение закрыто: устройство удалено');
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
    _statsTimer?.cancel();
    _statsTimer = null;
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

    _resetFrame();
    if (_charRead!.notifications.isSupported) {
      await _charRead!.notifications.subscribe();
      _readSub = _charRead!.onValueReceived.listen(
        _onResponseChunk,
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
      _resetStats();
      _statsTimer = Timer.periodic(_statsPeriod, (_) => _printStats());
    }

    log('BleConnection: subscribe complete');
  }

  // Level 1: accumulate MTU chunks of one packet. Every packet starts a new
  // notification, so a header in the middle of a packet means the device lost
  // the rest of it.
  void _onSpectrumChunk(List<int> chunk) {
    _lastRxAt = DateTime.now();
    _spectrumBytes += chunk.length;
    _statNotifications++;
    _statBytes += chunk.length;
    if (_isPacketStart(chunk)) {
      _skippingChunks = false;
      if (_bleBuffer.isNotEmpty) {
        _statBrokenPackets++;
        _resetFrame();
      }
      _bleBuffer.addAll(chunk);
    } else if (_bleBuffer.isNotEmpty) {
      _bleBuffer.addAll(chunk);
    } else {
      // The header of this packet was lost: count the packet once
      if (!_skippingChunks) _statBrokenPackets++;
      _skippingChunks = true;
      return;
    }
    if (_bleBuffer.last != 0x23 || !_mayEndHere()) return;
    _parsePacket(List.unmodifiable(_bleBuffer));
    _bleBuffer.clear();
  }

  static bool _isPacketStart(List<int> chunk) {
    if (chunk.length < _packetHeaderLen) return false;
    bool isDigit(int b) => b >= 0x30 && b <= 0x39;
    return _packetTags.contains(String.fromCharCodes(chunk, 0, 5)) &&
        chunk[5] == 0x2C &&
        isDigit(chunk[6]) &&
        chunk[7] == 0x2C &&
        isDigit(chunk[8]) &&
        chunk[9] == 0x2C;
  }

  // '#' (0x23) is also a valid data byte. Only a full-size packet, or the last
  // packet of a frame, can end on it. *AML2 (4096 channels) is always 8 full
  // packets.
  bool _mayEndHere() {
    if (_bleBuffer.length >= _fullPacketLen) return true;
    if (String.fromCharCodes(_bleBuffer, 0, 5) == '*AML2') return false;
    final count = _bleBuffer[6] - 0x30;
    final packetNum = _bleBuffer[8] - 0x30;
    return packetNum >= count;
  }

  void _resetFrame() {
    _skippingChunks = false;
    _bleBuffer.clear();
    _samples.clear();
    _nextPacketNum = 1;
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
    // The device sends "*AML1,0,1,#" (no samples) between frames; it must not
    // break the frame being collected or produce an empty one.
    if (count == 0) return;
    _statPackets++;

    // Packet 1 always starts a new frame, so a frame that broke off does not
    // take the next one down with it.
    if (packetNum == 1) {
      _samples.clear();
    } else if (packetNum != _nextPacketNum) {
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

    for (var i = 10 + bytesPerSample - 1; i < dataEnd; i += bytesPerSample) {
      var sample = 0;
      for (var j = i; j > i - bytesPerSample; j--) {
        sample += data[j] << ((j - i + bytesPerSample - 1) * 8);
      }
      _samples.add(sample);
    }

    if (packetNum >= count) {
      _spectrumController.add(AdcFrame(type: type, samples: List.from(_samples)));
      _statFrames++;
      _samples.clear();
    }
  }

  void _printStats() {
    debugPrint(
      'Спектр за ${_statsPeriod.inSeconds} с: $_statBytes байт '
      '(нотификаций: $_statNotifications), пакетов целых: $_statPackets, '
      'оборванных: $_statBrokenPackets, кадров: $_statFrames',
    );
    final avgMs = _statResponses == 0 ? 0 : _statRespMsTotal ~/ _statResponses;
    debugPrint(
      'Modbus по BLE за ${_statsPeriod.inSeconds} с: запросов $_statRequests, '
      'ответов $_statResponses, таймаутов $_statTimeouts, ошибок $_statFailures, '
      'ответ в среднем $avgMs мс, максимум $_statRespMsMax мс',
    );
    _resetStats();
  }

  void _resetStats() {
    _statNotifications = 0;
    _statBytes = 0;
    _statPackets = 0;
    _statFrames = 0;
    _statBrokenPackets = 0;
    _statRequests = 0;
    _statResponses = 0;
    _statTimeouts = 0;
    _statFailures = 0;
    _statRespMsTotal = 0;
    _statRespMsMax = 0;
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _statsTimer?.cancel();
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
