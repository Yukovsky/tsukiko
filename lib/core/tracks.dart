import 'dart:io';

import 'package:equatable/equatable.dart';

import '../platform/os.dart';
import 'transcript.dart';

/// Дорожки многодорожечных файлов (запись OBS: микрофон, Discord, игра).
/// Файл без Flutter: его импортируют и приложение, и отдельная программа
/// расшифровки.

/// Дорожка тихая, если громче этого уровня (dBFS) меньше [silenceShare]
/// секунд.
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

  String wavFor(int number) => '$wavDir${Platform.pathSeparator}track$number.wav';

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
  List<Object?> get props => [info.schemeKey, wavDir, analysis, progress, error, suggested, plan];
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

/// Шаг 0: заглушки, настоящие тела пишутся дальше.
Future<TrackAnalysis> analyzeWav(String wav) =>
    throw UnimplementedError('analyzeWav');

/// Среднее по дорожкам, длина по самой длинной.
Future<void> mixWavs(List<String> wavs, String dst) =>
    throw UnimplementedError('mixWavs');

Future<String> sliceWavs(
  List<String> wavs,
  int fromMs,
  int lengthMs,
  String dst,
) => throw UnimplementedError('sliceWavs');

/// Кусок выбранных дорожек, смешанный и проигранный; null, если нечего.
Future<Process?> playTrackPreview(
  TrackSetup s,
  List<int> numbers,
  int fromMs, {
  int lengthMs = previewMs,
}) => throw UnimplementedError('playTrackPreview');

/// Склейка распознанных дорожек в одну расшифровку.
Transcript mergeTracks(
  List<({TrackChoice track, Transcript part})> parts,
) {
  final segments = <Segment>[];
  final previous = <SpeakerInfo>[];
  for (final (:track, :part) in parts) {
    final n = track.number;
    final voices = part.speakers.length > 1;
    if (voices) {
      for (final v in part.speakers) {
        previous.add(SpeakerInfo(id: 't$n:${v.id}', name: v.name, colorIndex: n - 1));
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
  final roster = speakerRoster(
    [for (final s in segments) (from: s.from, to: s.to, speaker: s.speaker)],
    previous: previous,
  );
  int talk(Transcript t) =>
      t.segments.fold(0, (a, s) => a + (s.to - s.from));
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
    tracks: [for (final p in parts) TranscriptTrack(p.track.number, p.track.name)],
  );
}
