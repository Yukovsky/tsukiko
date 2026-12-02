import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// WAV 16 кГц, моно, PCM 16 бит: [seconds] секунд синуса [hz] с амплитудой
/// [amp] (0: тишина).
void writeWav(
  String path, {
  double seconds = 2,
  double hz = 440,
  double amp = 0.5,
}) {
  final n = (16000 * seconds).round();
  final b = ByteData(44 + n * 2);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      b.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  b.setUint32(4, 36 + n * 2, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, 16000, Endian.little);
  b.setUint32(28, 32000, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  b.setUint32(40, n * 2, Endian.little);
  for (var i = 0; i < n; i++) {
    b.setInt16(
      44 + i * 2,
      (amp * 32767 * math.sin(2 * math.pi * hz * i / 16000)).round(),
      Endian.little,
    );
  }
  File(path).writeAsBytesSync(b.buffer.asUint8List());
}

/// Отсчёты WAV (после 44 байт заголовка).
List<int> readSamples(String path) {
  final bytes = File(path).readAsBytesSync();
  final bd = ByteData.sublistView(bytes);
  return [
    for (var i = 44; i + 1 < bytes.length; i += 2)
      bd.getInt16(i, Endian.little),
  ];
}
