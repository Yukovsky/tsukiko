import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:equatable/equatable.dart';

import '../platform/os.dart';
import 'transcript.dart';

/// Дорожки многодорожечных файлов (запись OBS: микрофон, Discord, игра).
/// Файл без Flutter: его импортируют и приложение, и отдельная программа
/// расшифровки.

/// Дорожка тихая, если громче этого уровня (dBFS) меньше [silenceShare]
/// секунд.
/// Расширения контейнеров, где бывает несколько звуковых дорожек. Только
/// у них стоит спрашивать дорожки: обычный звук не пробуется.
const containerExt = {
  '.mp4',
  '.mov',
  '.m4v',
  '.m4a',
  '.m4b',
  '.mkv',
  '.webm',
  '.mka',
  '.avi',
  '.ts',
  '.mts',
  '.m2ts',
  '.wmv',
  '.3gp',
};

const silenceDb = -50.0;
const silenceShare = 0.01;
const envelopeBuckets = 600;
const previewMs = 15000;

class TrackAnalysis extends Equatable {
  const TrackAnalysis({
    required this.loudnessDb,
    required this.silent,
    required this.envelope,
  });

  /// Средний RMS, dBFS.
  final double loudnessDb;
  final bool silent;

  /// 0..1, [envelopeBuckets] точек на всю длину.
  final List<double> envelope;

  @override
  List<Object?> get props => [loudnessDb, silent, envelope];
}

enum TrackMode { separate, mix }

class TrackChoice extends Equatable {
  const TrackChoice({
    required this.number,
    this.name = '',
    this.enabled = true,
    this.diarize = false,
  });
  final int number;

  /// Пусто: подставит очередь («Дорожка N»).
  final String name;
  final bool enabled;

  /// «Разделять голоса».
  final bool diarize;

  TrackChoice copyWith({String? name, bool? enabled, bool? diarize}) =>
      TrackChoice(
        number: number,
        name: name ?? this.name,
        enabled: enabled ?? this.enabled,
        diarize: diarize ?? this.diarize,
      );

  Map<String, Object?> toJson() => {
    'number': number,
    'name': name,
    'enabled': enabled,
    'diarize': diarize,
  };

  static TrackChoice fromJson(Map<String, Object?> j) => TrackChoice(
    number: (j['number'] as num?)?.toInt() ?? 1,
    name: (j['name'] as String?) ?? '',
    enabled: j['enabled'] != false,
    diarize: j['diarize'] == true,
  );

  @override
  List<Object?> get props => [number, name, enabled, diarize];
}

class TrackPlan extends Equatable {
  const TrackPlan({
    this.mode = TrackMode.separate,
    required this.tracks,
    this.remember = false,
  });
  final TrackMode mode;

  /// Все дорожки файла по номеру.
  final List<TrackChoice> tracks;
  final bool remember;

  List<TrackChoice> get enabled => [
    for (final t in tracks)
      if (t.enabled) t,
  ];

  TrackPlan copyWith({
    TrackMode? mode,
    List<TrackChoice>? tracks,
    bool? remember,
  }) => TrackPlan(
    mode: mode ?? this.mode,
    tracks: tracks ?? this.tracks,
    remember: remember ?? this.remember,
  );

  /// [remember] не пишется.
  Map<String, Object?> toJson() => {
    'mode': mode.name,
    'tracks': [for (final t in tracks) t.toJson()],
  };

  static TrackPlan fromJson(Map<String, Object?> j) => TrackPlan(
    mode: j['mode'] == 'mix' ? TrackMode.mix : TrackMode.separate,
    tracks: [
      for (final t in (j['tracks'] as List? ?? const []))
        TrackChoice.fromJson((t as Map).cast<String, Object?>()),
    ],
  );

  @override
  List<Object?> get props => [mode, tracks, remember];
}

/// Всё про дорожки одной записи очереди.
class TrackSetup extends Equatable {
  const TrackSetup({
    required this.info,
    required this.wavDir,
    required this.analysis,
    required this.suggested,
    this.progress = 0,
    this.error,
    this.plan,
  });
  final MediaInfo info;

  /// systemTemp/tsukiko-tracks-XXXX
  final String wavDir;

  /// По позиции в `info.tracks`; null, пока считается.
  final List<TrackAnalysis?> analysis;

  /// Подготовка 0..1.
  final double progress;
  final String? error;

  /// Что показать в окне (умолчания или схема).
  final TrackPlan suggested;

  /// Выбор человека; null, пока окно не закрыто.
  final TrackPlan? plan;

  bool get analyzing => error == null && analysis.contains(null);
  bool get pending => plan == null;

  String wavFor(int number) =>
      '$wavDir${Platform.pathSeparator}track$number.wav';

  TrackSetup copyWith({
    List<TrackAnalysis?>? analysis,
    double? progress,
    String? error,
    TrackPlan? suggested,
    TrackPlan? plan,
  }) => TrackSetup(
    info: info,
    wavDir: wavDir,
    analysis: analysis ?? this.analysis,
    suggested: suggested ?? this.suggested,
    progress: progress ?? this.progress,
    error: error ?? this.error,
    plan: plan ?? this.plan,
  );

  @override
  List<Object?> get props => [
    info.schemeKey,
    wavDir,
    analysis,
    progress,
    error,
    suggested,
    plan,
  ];
}

/// Умолчания окна: имя из `title`, тихие дорожки сняты, режим «По дорожкам».
/// Схема [remembered] важнее умолчаний, если число дорожек совпало.
TrackPlan suggestPlan(
  MediaInfo info,
  List<TrackAnalysis?> analysis, {
  TrackPlan? remembered,
}) {
  if (remembered != null && remembered.tracks.length == info.tracks.length) {
    return remembered.copyWith(remember: true);
  }
  return TrackPlan(
    tracks: [
      for (var i = 0; i < info.tracks.length; i++)
        TrackChoice(
          number: info.tracks[i].number,
          name: info.tracks[i].title ?? '',
          enabled: !(i < analysis.length && (analysis[i]?.silent ?? false)),
        ),
    ],
  );
}

// ── WAV кусками ─────────────────────────────────────────────────────────────

/// Час одной дорожки это около 115 МБ, поэтому файлы читаются кусками
/// через [RandomAccessFile], а не целиком.
const _chunkSamples = 16000 * 10;

/// Где в WAV лежат данные: смещение и длина в байтах. Заголовок у наших
/// файлов простой, но чанки перед `data` (LIST) бывают у чужих.
({int offset, int length}) _wavData(RandomAccessFile f) {
  final head = f.readSync(math.min(4096, f.lengthSync()));
  f.setPositionSync(0);
  final bd = ByteData.sublistView(head);
  var at = 12;
  while (at + 8 <= head.length) {
    final id = String.fromCharCodes(head.sublist(at, at + 4));
    final size = bd.getUint32(at + 4, Endian.little);
    if (id == 'data') {
      final left = f.lengthSync() - (at + 8);
      return (offset: at + 8, length: math.min(size, left));
    }
    at += 8 + size + (size & 1);
  }
  return (offset: 44, length: math.max(0, f.lengthSync() - 44));
}

Uint8List _wavHeader(int samples) {
  final b = ByteData(44);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      b.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  b.setUint32(4, 36 + samples * 2, Endian.little);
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
  b.setUint32(40, samples * 2, Endian.little);
  return b.buffer.asUint8List();
}

/// Среднее [wavs] на отрезке `[from, from + count)` отсчётов (count < 0:
/// до конца самой длинной) в [dst]. Синхронно, вызывать из изолята.
void _mixSync(List<String> wavs, String dst, int from, int count) {
  final files = [for (final w in wavs) File(w).openSync()];
  final out = File(dst).openSync(mode: FileMode.write);
  try {
    final data = [for (final f in files) _wavData(f)];
    final longest = data.fold<int>(0, (m, d) => math.max(m, d.length ~/ 2));
    final end = count < 0 ? longest : math.min(longest, from + count);
    final total = math.max(0, end - from);
    out.writeFromSync(_wavHeader(total));
    for (var pos = from; pos < end; pos += _chunkSamples) {
      final n = math.min(_chunkSamples, end - pos);
      final sum = Int32List(n);
      for (var i = 0; i < files.length; i++) {
        final avail = math.min(n, data[i].length ~/ 2 - pos);
        if (avail <= 0) continue;
        files[i].setPositionSync(data[i].offset + pos * 2);
        final bytes = files[i].readSync(avail * 2);
        final bd = ByteData.sublistView(bytes);
        for (var k = 0; k < bytes.length ~/ 2; k++) {
          sum[k] += bd.getInt16(k * 2, Endian.little);
        }
      }
      final bytes = ByteData(n * 2);
      for (var k = 0; k < n; k++) {
        bytes.setInt16(k * 2, sum[k] ~/ files.length, Endian.little);
      }
      out.writeFromSync(bytes.buffer.asUint8List());
    }
  } finally {
    for (final f in files) {
      f.closeSync();
    }
    out.closeSync();
  }
}

/// Громкость, тишина и огибающая дорожки.
Future<TrackAnalysis> analyzeWav(String wav) => Isolate.run(() {
  final f = File(wav).openSync();
  try {
    final d = _wavData(f);
    final total = d.length ~/ 2;
    f.setPositionSync(d.offset);
    // Квадраты сумм по секундам и по корзинам огибающей.
    final seconds = <double>[];
    final bucketSum = List<double>.filled(envelopeBuckets, 0);
    final bucketCount = List<int>.filled(envelopeBuckets, 0);
    var secSum = 0.0, secN = 0, all = 0.0, at = 0;
    while (at < total) {
      final n = math.min(_chunkSamples, total - at);
      final bd = ByteData.sublistView(f.readSync(n * 2));
      final got = bd.lengthInBytes ~/ 2;
      if (got == 0) break;
      for (var i = 0; i < got; i++) {
        final v = bd.getInt16(i * 2, Endian.little) / 32768.0;
        final sq = v * v;
        all += sq;
        secSum += sq;
        if (++secN == 16000) {
          seconds.add(secSum / secN);
          secSum = 0;
          secN = 0;
        }
        final b = math.min(
          envelopeBuckets - 1,
          (at + i) * envelopeBuckets ~/ total,
        );
        bucketSum[b] += sq;
        bucketCount[b]++;
      }
      at += got;
    }
    if (secN > 0) seconds.add(secSum / secN);
    double db(double meanSquare) =>
        meanSquare <= 1e-12 ? -120 : 10 * math.log(meanSquare) / math.ln10;
    final loud = seconds.where((s) => db(s) > silenceDb).length;
    return TrackAnalysis(
      loudnessDb: db(total == 0 ? 0 : all / total),
      silent: seconds.isEmpty || loud / seconds.length < silenceShare,
      envelope: [
        for (var i = 0; i < envelopeBuckets; i++)
          bucketCount[i] == 0
              ? 0.0
              : ((db(bucketSum[i] / bucketCount[i]) + 60) / 60).clamp(0.0, 1.0),
      ],
    );
  } finally {
    f.closeSync();
  }
});

/// Среднее по дорожкам, длина по самой длинной.
Future<void> mixWavs(List<String> wavs, String dst) =>
    Isolate.run(() => _mixSync(wavs, dst, 0, -1));

/// Кусок смеси дорожек [wavs] с [fromMs] длиной [lengthMs] (у конца короче).
Future<String> sliceWavs(
  List<String> wavs,
  int fromMs,
  int lengthMs,
  String dst,
) async {
  await Isolate.run(() => _mixSync(wavs, dst, fromMs * 16, lengthMs * 16));
  return dst;
}

/// Кусок выбранных дорожек, смешанный и проигранный; null, если нечего.
Future<Process?> playTrackPreview(
  TrackSetup s,
  List<int> numbers,
  int fromMs, {
  int lengthMs = previewMs,
}) async {
  final wavs = [
    for (final n in numbers)
      if (File(s.wavFor(n)).existsSync()) s.wavFor(n),
  ];
  if (wavs.isEmpty) return null;
  final dst = await sliceWavs(
    wavs,
    fromMs,
    lengthMs,
    '${s.wavDir}${Platform.pathSeparator}preview.wav',
  );
  return os.playWav(dst);
}

/// Склейка распознанных дорожек в одну расшифровку.
Transcript mergeTracks(List<({TrackChoice track, Transcript part})> parts) {
  final segments = <Segment>[];
  final previous = <SpeakerInfo>[];
  for (final (:track, :part) in parts) {
    final n = track.number;
    final voices = part.speakers.length > 1;
    if (voices) {
      for (final v in part.speakers) {
        previous.add(
          SpeakerInfo(id: 't$n:${v.id}', name: v.name, colorIndex: n - 1),
        );
      }
    } else {
      previous.add(SpeakerInfo(id: 't$n', name: track.name, colorIndex: n - 1));
    }
    for (final s in part.segments) {
      final id = voices && s.speaker != null ? 't$n:${s.speaker}' : 't$n';
      segments.add(
        Segment(
          s.from,
          s.to,
          s.text,
          replacements: s.replacements,
          speaker: id,
          overlap: s.overlap,
          track: n,
        ),
      );
    }
  }
  segments.sort((a, b) {
    final byFrom = a.from.compareTo(b.from);
    return byFrom != 0 ? byFrom : a.track!.compareTo(b.track!);
  });
  final roster = speakerRoster([
    for (final s in segments) (from: s.from, to: s.to, speaker: s.speaker),
  ], previous: previous);
  int talk(Transcript t) => t.segments.fold(0, (a, s) => a + (s.to - s.from));
  final lang = parts.isEmpty
      ? '?'
      : (parts.toList()..sort((a, b) => talk(b.part).compareTo(talk(a.part))))
            .first
            .part
            .lang;
  return Transcript(
    lang,
    segments,
    speakers: roster,
    diarization: parts
        .map((p) => p.part.diarization)
        .where((d) => d != null)
        .firstOrNull,
    tracks: [
      for (final p in parts) TranscriptTrack(p.track.number, p.track.name),
    ],
  );
}
