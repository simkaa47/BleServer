/// CRC-16/MODBUS of [length] bytes of [data] starting at [start].
int modbusCrc16(List<int> data, [int start = 0, int? length]) {
  final end = start + (length ?? data.length - start);
  var crc = 0xFFFF;
  for (var i = start; i < end; i++) {
    crc ^= data[i];
    for (var j = 0; j < 8; j++) {
      crc = (crc & 0x0001) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1;
    }
  }
  return crc;
}

/// Whether the [length]-byte frame at [start] ends with a valid CRC (low byte first).
bool modbusCrcValid(List<int> data, int start, int length) {
  final end = start + length;
  return modbusCrc16(data, start, length - 2) ==
      (data[end - 2] | (data[end - 1] << 8));
}

// Write functions echo the start address and register count (or value).
const _echoingFunctions = {5, 6, 15, 16};

/// Finds the response to [request] in [data]: a frame from the same unit with
/// the same function, [length] bytes long and with a valid CRC, or the 5-byte
/// exception frame. Bytes in front of it are skipped: they are the tail of a
/// response that arrived after its own request had timed out.
List<int>? findModbusResponse(List<int> data, List<int> request, int length) {
  final unit = request[0];
  final function = request[1];
  for (var s = 0; s + 5 <= data.length; s++) {
    if (data[s] != unit) continue;
    final f = data[s + 1];
    if (f == (function | 0x80) && modbusCrcValid(data, s, 5)) {
      return data.sublist(s, s + 5);
    }
    if (f != function || s + length > data.length) continue;
    if (_echoingFunctions.contains(function) &&
        !_sameBytes(data, s + 2, request, 2, 4)) {
      continue;
    }
    if (modbusCrcValid(data, s, length)) return data.sublist(s, s + length);
  }
  return null;
}

bool _sameBytes(List<int> a, int aStart, List<int> b, int bStart, int count) {
  for (var i = 0; i < count; i++) {
    if (a[aStart + i] != b[bStart + i]) return false;
  }
  return true;
}
