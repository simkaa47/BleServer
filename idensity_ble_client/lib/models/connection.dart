import 'package:idensity_ble_client/models/adc/adc_frame.dart';
import 'package:idensity_ble_client/models/connection_type.dart';

abstract interface class Connection {
  ConnectionType get connectionType;

  /// Connects and subscribes to notifications if that is not done yet.
  /// [readBytes] calls it itself; it is called on its own only while Modbus
  /// polling is paused, to keep the spectrum coming.
  Future<void> ensureConnected();

  Future<List<int>> readBytes(List<int> request, {int? expectedRespLen});
  Stream<AdcFrame> get spectrumStream;
  Future<void> dispose();
}
