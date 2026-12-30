import 'dart:async';
import 'dart:collection';
import 'dart:core';
import 'dart:ui' show AppExitResponse;
import 'package:flutter/material.dart';
import 'package:idensity_ble_client/data_access/data_log_cells/data_log_cell_repository.dart';
import 'package:idensity_ble_client/data_access/app_database.dart';
import 'package:idensity_ble_client/data_access/device/device_repository.dart';
import 'package:idensity_ble_client/models/charts/chart_type.dart';
import 'package:idensity_ble_client/models/connection.dart';
import 'package:idensity_ble_client/models/connection_type.dart';
import 'package:idensity_ble_client/models/device.dart';
import 'package:idensity_ble_client/models/indication/indication.dart';
import 'package:idensity_ble_client/models/settings/adc_board_mode.dart';
import 'package:idensity_ble_client/models/settings/adc_board_settings.dart';
import 'package:idensity_ble_client/models/settings/calibr_curve.dart';
import 'package:idensity_ble_client/models/settings/analog_output_settings.dart';
import 'package:idensity_ble_client/models/settings/counter_settings.dart';
import 'package:idensity_ble_client/models/settings/fast_change.dart';
import 'package:idensity_ble_client/models/settings/serial_settings.dart';
import 'package:idensity_ble_client/models/settings/single_meas_result.dart';
import 'package:idensity_ble_client/models/settings/stand_settings.dart';
import 'package:idensity_ble_client/models/settings/tcp_settings.dart';
import 'package:idensity_ble_client/services/bluetooth/ble_connection.dart';
import 'package:idensity_ble_client/services/device_service.dart';
import 'package:idensity_ble_client/services/diagnostic/diagnostic_service.dart';
import 'package:idensity_ble_client/services/ethernet/ethernet_connection.dart';
import 'package:idensity_ble_client/services/modbus/modbus_service.dart';
import 'package:rxdart/subjects.dart';

class DeviceServiceImpl implements DeviceService {
  DeviceServiceImpl({
    required this.logCellRepository,
    required this.deviceRepository,
    required this.modbusService,
    required this.diagnosticService,
  });

  final DataLogCellRepository logCellRepository;
  final DeviceRepository deviceRepository;
  final ModbusService modbusService;
  final DiagnosticService diagnosticService;

  final Queue<(Device, Future<void> Function())> _commandQueue = Queue();
  final List<DataLogCellsCompanion> _logCells = [];
  final Map<Device, Connection> _connections = {};
  final Map<Device, StreamSubscription<dynamic>> _spectrumSubscriptions = {};
  Timer? _logCleanupTimer;
  AppLifecycleListener? _lifecycleListener;

  // Start of the last indication round: every device is read once per round
  // and the round is logged with one timestamp.
  DateTime _lastIndicationRound = DateTime.fromMillisecondsSinceEpoch(0);

  // Polling statistics, printed for each device about this often. They show
  // whether Modbus works at all while the spectrum streams, and whether fresh
  // readings reach the UI.
  static const Duration _statsPeriod = Duration(seconds: 5);
  final Map<Device, _PollStats> _pollStats = {};
  DateTime _statsSince = DateTime.now();

  final _updateController = StreamController<Device>.broadcast();
  @override
  Stream<Device> get updateStream => _updateController.stream;

  final BehaviorSubject<List<Device>> _devicesController = BehaviorSubject();

  @override
  Stream<List<Device>> get devicesStream => _devicesController.stream;

  final List<Device> _currentDevices = [];
  @override
  List<Device> get devices => List.unmodifiable(_currentDevices);

  bool _isPolling = false;

  final BehaviorSubject<bool> _pollingPaused = BehaviorSubject.seeded(false);

  @override
  bool get isPollingPaused => _pollingPaused.value;

  @override
  Stream<bool> get pollingPausedStream => _pollingPaused.stream;

  @override
  void setPollingPaused(bool paused) {
    if (paused == _pollingPaused.value) return;
    _pollingPaused.add(paused);
    debugPrint(paused ? 'Опрос Modbus приостановлен' : 'Опрос Modbus возобновлён');
  }

  @override
  Future<void> init() async {
    await _deleteOldLogs();
    _logCleanupTimer = Timer.periodic(const Duration(hours: 24), (_) => _deleteOldLogs());
    // Buffered log rows would be lost when the app closes or Android kills it
    // in the background: write them out first.
    _lifecycleListener = AppLifecycleListener(
      onExitRequested: () async {
        await _flushLog().timeout(const Duration(seconds: 3), onTimeout: () {});
        return AppExitResponse.exit;
      },
      onStateChange: (state) {
        if (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached) {
          unawaited(_flushLog());
        }
      },
    );
    final devices = await deviceRepository.getDevicesList();
    await addDevices(devices);
  }

  Future<void> _deleteOldLogs() async {
    final cutoff = DateTime.now().subtract(const Duration(days: 30));
    await logCellRepository.deleteOlderThan(cutoff);
  }

  @override
  Future<void> addDevices(List<Device> newDevices) async {
    for (final newDevice in newDevices) {
      if (!_currentDevices.any((d) => isEqual(d, newDevice))) {
        // Covers devices saved with an empty name before the scan fix:
        // add() upserts by id, so the repaired name is persisted.
        newDevice.ensureName();
        newDevice.id = await deviceRepository.add(newDevice);
        _currentDevices.add(newDevice);
        diagnosticService.registerDevice(newDevice);
        final connection = _createConnection(newDevice);
        _connections[newDevice] = connection;
        _spectrumSubscriptions[newDevice] = connection.spectrumStream
            .listen((frame) => newDevice.updateAdcFrame(frame));
        unawaited(askDevices());
        debugPrint(
          'Устройство добавлено: ${newDevice.name}. Текущих устройств: ${_currentDevices.length}',
        );
      }
    }
    _devicesController.add(List.from(_currentDevices));
  }

  @override
  Future<void> removeDevice(Device device) async {
    await deviceRepository.delete(device);
    // The poll loop may be waiting for an answer from this device: take the
    // device away from it (see _isRemoved) before anything is closed.
    _currentDevices.remove(device);
    _commandQueue.removeWhere((command) => command.$1 == device);
    final connection = _connections.remove(device);
    final spectrumSubscription = _spectrumSubscriptions.remove(device);
    _pollStats.remove(device);
    diagnosticService.unregisterDevice(device);
    await spectrumSubscription?.cancel();
    await connection?.dispose();
    device.dispose();
    _devicesController.add(List.from(_currentDevices));
    debugPrint(
      'Устройство удалено: ${device.name}. Текущих устройств: ${_currentDevices.length}',
    );
  }

  /// Polls the devices until none is left. Only one loop runs at a time: a
  /// device added right after the last one was removed is taken over by the loop
  /// that is still waiting for the removed one.
  Future<void> askDevices() async {
    if (_isPolling) return;
    _isPolling = true;
    debugPrint('Начало опроса устройств...');
    try {
      while (_currentDevices.isNotEmpty) {
        await _pollDevices();
      }
    } finally {
      _isPolling = false;
    }
  }

  /// Whether the device was removed while the poll loop was waiting for it. Its
  /// streams are closed then, and adding to them throws.
  bool _isRemoved(Device device) => !_connections.containsKey(device);

  /// One pass of the poll loop.
  Future<void> _pollDevices() async {
    final devicesToUpdate = List<Device>.from(_currentDevices);
    final now = DateTime.now();
    final indicationRound = !isPollingPaused &&
        now.difference(_lastIndicationRound) >= Device.indicationPollInterval;
    if (indicationRound) _lastIndicationRound = now;
    final readings = <(Device, IndicationData)>[];
    for (final device in devicesToUpdate) {
      await _runQueuedCommands();
      final connection = _connections[device];
      if (connection == null) continue;
      final stats = _pollStats.putIfAbsent(device, _PollStats.new);
      try {
        if (isPollingPaused) {
          // The connection is made by the first request, so with no
          // requests it has to be kept up here.
          await connection.ensureConnected();
        } else if (indicationRound) {
          final newIndicationData = await modbusService.getIndicationData(
            connection,
          );
          if (_isRemoved(device)) continue;
          stats.indication++;
          stats.hv = newIndicationData.hv;
          stats.temperature = newIndicationData.temperature;
          if (_commandQueue.isEmpty) {
            device.updateIndicationData(newIndicationData);
          } else {
            stats.indicationHeld++;
          }
          diagnosticService.check(device, newIndicationData);
          // The data just read, not device.indicationData: that one is
          // left as it was while writes are queued.
          readings.add((device, newIndicationData));
          _updateController.add(device);
        }
        if (!isPollingPaused && device.shouldReadSettings) {
          // With the spectrum streaming this read takes seconds. A write
          // must not wait for it, and settings read before the write would
          // bring the old value back to the screen.
          final newSettings = await modbusService.getDeviceSettings(
            connection,
            shouldStop: () => _commandQueue.isNotEmpty || _isRemoved(device),
          );
          if (_isRemoved(device)) continue;
          if (newSettings != null && _commandQueue.isEmpty) {
            device.updateDeviceSettings(newSettings);
            device.markSettingsRead();
            stats.settings++;
          }
        }
        if (_isRemoved(device)) continue;
        device.updateConnectionState(true);
        diagnosticService.updateConnectionEvent(device, true);
      } catch (e) {
        if (_isRemoved(device)) continue;
        stats.errors++;
        device.updateConnectionState(false);
        diagnosticService.updateConnectionEvent(device, false);
        debugPrint('Ошибка при получении данных устройства ${device.name}: $e');
      }
    }
    _logRound(readings);

    if (devicesToUpdate.isEmpty) {
      await Future.delayed(const Duration(seconds: 1));
    } else if (isPollingPaused) {
      // Only the link is checked: no need to ask the platform 20 times a second
      await Future.delayed(const Duration(milliseconds: 500));
    } else {
      await Future.delayed(const Duration(milliseconds: 50));
    }

    _printPollStatsIfDue();
  }

  /// Runs the queued writes, all of them: they go ahead of polling.
  Future<void> _runQueuedCommands() async {
    while (_commandQueue.isNotEmpty) {
      final (device, command) = _commandQueue.removeFirst();
      final stats = _pollStats.putIfAbsent(device, _PollStats.new);
      try {
        await command();
        stats.commands++;
        device.invalidateSettings();
        // Show the confirmed value now: reading all settings back takes
        // seconds while the spectrum streams.
        final connection = _connections[device];
        if (connection == null) continue;
        final settings = modbusService.settingsAfterWrites(connection);
        if (settings != null) device.updateDeviceSettings(settings);
      } catch (e) {
        stats.commandErrors++;
        debugPrint('Ошибка при выполнении команды: $e');
        // The link may be down: let polling go on, the rest runs next time
        return;
      }
    }
  }

  void _printPollStatsIfDue() {
    final now = DateTime.now();
    final elapsed = now.difference(_statsSince);
    if (elapsed < _statsPeriod) return;
    _statsSince = now;
    String fmt(double? v) => v == null ? '—' : v.toStringAsFixed(1);
    for (final device in _currentDevices) {
      final s = _pollStats[device];
      if (s == null) continue;
      // The real period: one request can hold the loop up to a minute
      // (a BLE connect attempt on Windows).
      debugPrint(
        'Опрос ${device.name} за ${elapsed.inSeconds} с: '
        'индикация ${s.indication}'
        '${s.indicationHeld > 0 ? ' (не показана, пока в очереди команды: ${s.indicationHeld})' : ''}, '
        'настройки ${s.settings}, ошибок ${s.errors}, '
        'команд ${s.commands}'
        '${s.commandErrors > 0 ? ' (с ошибкой: ${s.commandErrors})' : ''}, '
        'в очереди ${_commandQueue.length}'
        '${isPollingPaused ? ', опрос на паузе' : ''}; '
        'последние HV ${fmt(s.hv)} В, T ${fmt(s.temperature)} °C',
      );
      s.reset();
    }
  }

  /// Buffers the readings of one indication round, all with one timestamp:
  /// the moment the round ended. A device whose read failed has no rows.
  void _logRound(List<(Device, IndicationData)> readings) {
    if (readings.isEmpty) return;
    final dt = DateTime.now();

    for (final (device, data) in readings) {
      void add(ChartType type, double value) {
        // The device can report NaN (seen for the temperature). SQLite stores
        // NaN as NULL, which fails NOT NULL on `value` and loses the whole
        // batch; Infinity would break chart scaling. Skip such a point.
        if (!value.isFinite) return;
        _logCells.add(
          DataLogCellsCompanion.insert(
            deviceName: device.name,
            chartType: type.index,
            dt: dt,
            value: value,
          ),
        );
      }

      add(ChartType.counter, data.counters);
      add(ChartType.currentValue0, data.measResults[0].currentValue);
      add(ChartType.averageValue0, data.measResults[0].averageValue);
      add(ChartType.currentValue1, data.measResults[1].currentValue);
      add(ChartType.averageValue1, data.measResults[1].averageValue);
      add(ChartType.aiCurrent0, data.analogInputIndications[0].current);
      add(ChartType.aoCurrent0, data.analogOutputIndications[0].current);
      add(ChartType.aiCurrent1, data.analogInputIndications[1].current);
      add(ChartType.aoCurrent1, data.analogOutputIndications[1].current);
      add(ChartType.hv, data.hv);
      add(ChartType.temp, data.temperature);
    }

    // Not awaited so the poll loop is not held up by the DB
    if (_logCells.length > 100) unawaited(_flushLog());
  }

  /// Writes the buffered log rows to the DB. Errors are logged, not thrown.
  Future<void> _flushLog() async {
    if (_logCells.isEmpty) return;
    final batch = List.of(_logCells);
    _logCells.clear();
    try {
      await logCellRepository.insertBatch(batch);
    } catch (e) {
      debugPrint('Проблема с записью в БД логов измерения: $e');
    }
  }

  @override
  void dispose() {
    _lifecycleListener?.dispose();
    unawaited(_flushLog());
    _logCleanupTimer?.cancel();
    _updateController.close();
    _devicesController.close();
    _pollingPaused.close();
    for (final device in _currentDevices) {
      device.dispose();
    }
    for (final connection in _connections.values) {
      connection.dispose();
    }
  }

  bool isEqual(Device first, Device second) {
    return first.connectionSettings.connectionType ==
                second.connectionSettings.connectionType &&
            (first.connectionSettings.connectionType ==
                    ConnectionType.bluetooth &&
                // MAC case differs by platform (Android: upper) and
                // universal_ble version (3.x: always lower).
                first.connectionSettings.bluetoothSettings.macAddress
                        .toLowerCase() ==
                    second.connectionSettings.bluetoothSettings.macAddress
                        .toLowerCase()) ||
        (first.connectionSettings.connectionType == ConnectionType.ethernet &&
            first.connectionSettings.ethernetSettings.ip ==
                second.connectionSettings.ethernetSettings.ip);
  }

  void _enqueue(Device device, Future<void> Function() command) =>
      _commandQueue.add((device, command));

  @override
  Future<void> writeDeviceType(int type, Device device) async {
    _enqueue(device, () async {
      await _connection(
        device,
      )?.let((c) => modbusService.writeDeviceType(type, c));
    });
  }

  @override
  Future<void> writeAdcBoardSettings(AdcBoardSettings settings, Device device) async {
    // Like the desktop "show spectrum" command, entering spectrum mode also
    // selects full-spectrum processing. Other edits keep the current one: the
    // firmware sets its own (CNTRS_RANGE) when a measurement starts.
    final switchToFullSpectrum = settings.mode == AdcBoardMode.spectrum &&
        device.deviceSettings?.adcBoardSettings.mode != AdcBoardMode.spectrum;
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeAdcBoardSettings(
          settings,
          c,
          switchToFullSpectrum: switchToFullSpectrum,
        ),
      );
    });
  }

  @override
  Future<void> writeRtc(DateTime dt, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeRtc(dt, c),
      );
    });
  }

  @override
  Future<void> writeLevelLength(double value, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeLevelLength(value, c),
      );
    });
  }

  @override
  Future<void> writeMeasDuration(
    double value,
    int measProcIndex,
    Device device,
  ) async {
    _enqueue(device, () async {
      await _connection(
        device,
      )?.let((c) => modbusService.writeMeasDuration(value, measProcIndex, c));
    });
  }

  @override
  Future<void> writeAveragePoints(
    int value,
    int measProcIndex,
    Device device,
  ) async {
    _enqueue(device, () async {
      await _connection(
        device,
      )?.let((c) => modbusService.writeAveragePoints(value, measProcIndex, c));
    });
  }

  @override
  Future<void> writeCalcType(
    int value,
    int measProcIndex,
    Device device,
  ) async {
    _enqueue(device, () async {
      await _connection(
        device,
      )?.let((c) => modbusService.writeCalcType(value, measProcIndex, c));
    });
  }

  @override
  Future<void> writeMeasType(
    int value,
    int measProcIndex,
    Device device,
  ) async {
    _enqueue(device, () async {
      await _connection(
        device,
      )?.let((c) => modbusService.writeMeasType(value, measProcIndex, c));
    });
  }

  Connection? _connection(Device device) => _connections[device];

  Connection _createConnection(Device device) => switch (device
      .connectionSettings
      .connectionType) {
    ConnectionType.bluetooth => BleConnection(
      device.connectionSettings.bluetoothSettings,
    ),
    ConnectionType.ethernet => EthernetConnection(
      device.connectionSettings.ethernetSettings,
    ),
  };

  @override
  Future<void> writeMeasDiameter(double value, int measProcIndex, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeMeasDiameter(value, measProcIndex, c),
      );
    });
  }

  @override
  Future<void> writeDensityLiquid(double value, int measProcIndex, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeDensityLiquid(value, measProcIndex, c),
      );
    });
  }

  @override
  Future<void> writeDensitySolid(double value, int measProcIndex, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeDensitySolid(value, measProcIndex, c),
      );
    });
  }

  @override
  Future<void> writeFastChanges(
    FastChange fastChange,
    int measProcIndex,
    Device device,
  ) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeFastChanges(fastChange, measProcIndex, c),
      );
    });
  }

  @override
  Future<void> writeMeasProcActivity(
    bool activity,
    int measProcIndex,
    Device device,
  ) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeMeasProcActivity(activity, measProcIndex, c),
      );
    });
  }

  @override
  Future<void> writeMeasProcStandartization(
    StandSettings stand,
    int standIndex,
    int measProcIndex,
    Device device,
  ) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeMeasProcStandartization(
          stand,
          standIndex,
          measProcIndex,
          c,
        ),
      );
    });
  }

  bool _anyMeasureActive(Device device) =>
      device.indicationData?.measProcessIndications.any(
        (proc) =>
            proc.standIndications.any((s) => s.isActive) ||
            proc.singleMeasureIndications.any((s) => s.isActive),
      ) ??
      false;

  @override
  Future<void> makeStandartization(
    StandSettings stand,
    int standIndex,
    int measProcIndex,
    Device device,
  ) async {
    final indications = device.indicationData;
    if (indications != null && !indications.isMeasuringState && !_anyMeasureActive(device)) {
      _enqueue(device, () async {
        indications.measProcessIndications[measProcIndex].standIndications[standIndex].activate();
        await _connection(device)?.let(
          (c) => modbusService.makeStandartization(
            stand,
            standIndex,
            measProcIndex,
            c,
          ),
        );
      });
    }
  }
  
  @override
  Future<void> makeSingleMeasurement(
    int measIndex,
    int measProcIndex,
    Device device,
  ) async {
    final indications = device.indicationData;
    if (indications != null && !indications.isMeasuringState && !_anyMeasureActive(device)) {
      _enqueue(device, () async {
        indications.measProcessIndications[measProcIndex].singleMeasureIndications[measIndex].activate();
        await _connection(device)?.let(
          (c) => modbusService.makeSingleMeasurement(measIndex, measProcIndex, c),
        );
      });
    }
  }

  @override
  Future<void> writeCounterSettings(CounterSettings settings, int counterIndex, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeCounterSettings(settings, counterIndex, c),
      );
    });
  }

  @override
  Future<void> writeAnalogOutputSettings(AnalogOutputSettings settings, int outputIndex, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeAnalogOutputSettings(settings, outputIndex, c),
      );
    });
  }

  @override
  Future<void> sendAnalogTestValue(int outputIndex, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.sendAnalogTestValue(outputIndex, c),
      );
    });
  }

  @override
  Future<void> writeAnalogInputActivity(bool active, int inputIndex, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeAnalogInputActivity(active, inputIndex, c),
      );
    });
  }

  @override
  Future<void> writeModbusId(int value, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeModbusId(value, c),
      );
    });
  }

  @override
  Future<void> writeTcpSettings(TcpSettings settings, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeTcpSettings(settings, c),
      );
    });
  }

  @override
  Future<void> writeSerialSettings(SerialSettings settings, Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.writeSerialSettings(settings, c),
      );
    });
  }

  @override
  Future<void> switchMeasState(bool value, Device device) async{
     _enqueue(device, () async {
      await _connection(device)?.let(
        (c) =>  modbusService.switchMeasState(value, c)
      );
    });
  }

  @override
  Future<void> resetSpectrum(Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.resetSpectrum(c),
      );
    });
  }

  @override
  Future<void> rebootDevice(Device device) async {
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) => modbusService.rebootDevice(c),
      );
    });
  }

  @override
  Future<void> writeMeasProcCalibrCurve(CalibrCurve calibrCurve, int measProcIndex, Device device) async{
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) =>  modbusService.writeMeasProcCalibrCurve(calibrCurve, measProcIndex, c)
      );
    });
  }
  
  @override
  Future<void> writeMeasProcSingleMeasDuration(int duration, int measProcIndex, Device device) async{
    _enqueue(device, () async {
      await _connection(device)?.let(
        (c) =>  modbusService.writeMeasProcSingleMeasDuration(duration, measProcIndex, c)
      );
    });
  }

  @override
  Future<void> writeSingleMeasResult(
    SingleMeasResult result,
    int measIndex,
    int measProcIndex,
    Device device,
  ) async {
    _enqueue(device, () async {
      final results = device.deviceSettings?.measProcesses[measProcIndex].singleMeasResults;
      if (results == null) return;
      int mask = 0;
      for (var i = 0; i < results.length; i++) {
        final isChecked = i == measIndex ? result.isChecked : results[i].isChecked;
        if (isChecked) mask |= (1 << i);
      }
      await _connection(device)?.let(
        (c) => modbusService.writeSingleMeasResult(result, measIndex, measProcIndex, mask, c),
      );
    });
  }
}

extension _Nullsafe<T> on T {
  R let<R>(R Function(T) fn) => fn(this);
}

/// Polling counts for one device over one statistics period.
class _PollStats {
  int indication = 0;
  int indicationHeld = 0; // read, but not shown: writes were queued
  int settings = 0;
  int errors = 0;
  int commands = 0;
  int commandErrors = 0;
  double? hv; // from the last indication read, shown or not
  double? temperature;

  void reset() {
    indication = 0;
    indicationHeld = 0;
    settings = 0;
    errors = 0;
    commands = 0;
    commandErrors = 0;
    hv = null;
    temperature = null;
  }
}
