import 'dart:async';

import 'package:idensity_ble_client/config.dart';
import 'package:idensity_ble_client/models/adc/adc_frame.dart';
import 'package:idensity_ble_client/models/connection_settings.dart';
import 'package:idensity_ble_client/models/connection_type.dart';
import 'package:idensity_ble_client/models/indication/indication.dart';
import 'package:idensity_ble_client/models/settings/device_settings.dart';
import 'package:rxdart/rxdart.dart';

class Device {
  static const settingsPollInterval = Duration(seconds: 5);
  static const indicationPollInterval = Duration(milliseconds: 500);
  static const measProcCnt = 2;

  int? id;
  ConnectionSettings connectionSettings = ConnectionSettings();
  IndicationData? _indicationData;
  DeviceSettings? _deviceSettings;
  IndicationData? get indicationData => _indicationData;
  DeviceSettings? get deviceSettings => _deviceSettings;
  String name = "";

  /// Name for a device that advertises exactly [kDeviceIdentifier], so nothing
  /// is left once the identifier is stripped. The name keys logs, charts and
  /// device selection, so it must be non-empty and unique: append the address tail.
  static String fallbackName(String address) {
    final tail = address.length > 5
        ? address.substring(address.length - 5)
        : address;
    return tail.isEmpty ? kDeviceIdentifier : '$kDeviceIdentifier $tail';
  }

  /// Replaces an empty [name] with [fallbackName] built from the device address.
  void ensureName() {
    if (name.trim().isNotEmpty) return;
    final address = connectionSettings.connectionType == ConnectionType.bluetooth
        ? connectionSettings.bluetoothSettings.macAddress
        : connectionSettings.ethernetSettings.ip;
    name = fallbackName(address);
  }

  List<int>? spectrum;
  List<int>? oscillogramma;

  DateTime _lastSettingsReadTime = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastIndicationReadTime = DateTime.fromMillisecondsSinceEpoch(0);

  /// Returns true when enough time has passed since the last settings read.
  bool get shouldReadSettings =>
      DateTime.now().difference(_lastSettingsReadTime) >= settingsPollInterval;

  /// Call after successfully reading settings from the device.
  void markSettingsRead() => _lastSettingsReadTime = DateTime.now();

  /// Call after writing any setting — forces a re-read on the next poll cycle.
  void invalidateSettings() =>
      _lastSettingsReadTime = DateTime.fromMillisecondsSinceEpoch(0);

  bool get shouldReadIndication =>
      DateTime.now().difference(_lastIndicationReadTime) >=
      indicationPollInterval;

  void markIndicationRead() => _lastIndicationReadTime = DateTime.now();

  final _indicationDataController = BehaviorSubject<IndicationData>();
  Stream<IndicationData> get dataStream => _indicationDataController.stream;

  final _deviceSettingsController = BehaviorSubject<DeviceSettings>();
  Stream<DeviceSettings> get settingsStream => _deviceSettingsController.stream;

  final _adcFrameController = BehaviorSubject<AdcFrame>();
  Stream<AdcFrame> get adcFrameStream => _adcFrameController.stream;

  final _connectedController = BehaviorSubject<bool>.seeded(false);
  Stream<bool> get connectionStream => _connectedController.stream;
  bool get isConnected => _connectedController.value;

  void updateConnectionState(bool connected) {
    if (_connectedController.value != connected) {
      _connectedController.add(connected);
    }
  }

  void dispose() {
    _indicationDataController.close();
    _deviceSettingsController.close();
    _adcFrameController.close();
    _connectedController.close();
  }

  void updateAdcFrame(AdcFrame frame) {
    if (frame.type == AdcFrameType.oscilloscope) {
      oscillogramma = frame.samples;
    } else {
      spectrum = frame.samples;
    }
    _adcFrameController.add(frame);
  }

  void updateIndicationData(IndicationData data) {
    if (_indicationData != null) {
      final ftMeasure =
          _indicationData!.isMeasuringState && !data.isMeasuringState;

      for (var i = 0; i < Device.measProcCnt; i++) {
        final standsLen =
            _indicationData!.measProcessIndications[i].standIndications.length;
        final singlesLen =
            _indicationData!
                .measProcessIndications[i]
                .singleMeasureIndications
                .length;
        for (var j = 0; j < standsLen; j++) {
          data.measProcessIndications[i].standIndications[j] =
              _indicationData!.measProcessIndications[i].standIndications[j];
          data.measProcessIndications[i].standIndications[j].updateTime(
            _deviceSettings?.measProcesses[i].standSettings[j].standDuration,
          );
          if (ftMeasure) {
            data.measProcessIndications[i].standIndications[j].disactivate();
            invalidateSettings();
          }
        }
        for (var j = 0; j < singlesLen; j++) {
          data.measProcessIndications[i].singleMeasureIndications[j] =
              _indicationData!
                  .measProcessIndications[i]
                  .singleMeasureIndications[j];
          data.measProcessIndications[i].singleMeasureIndications[j].updateTime(
            _deviceSettings?.measProcesses[i].singleMeasTime,
          );
          if (ftMeasure) {
            data.measProcessIndications[i].singleMeasureIndications[j]
                .disactivate();
            invalidateSettings();
          }
        }
      }
    }

    _indicationData = data;
    _indicationDataController.add(data);
  }

  void updateDeviceSettings(DeviceSettings settings) {
    _deviceSettings = settings;
    _deviceSettingsController.add(settings);
  }
}
