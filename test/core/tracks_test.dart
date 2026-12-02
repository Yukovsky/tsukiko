import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tsukiko/core/tracks.dart';
import 'package:tsukiko/core/transcript.dart';
import 'package:tsukiko/platform/os.dart';

import '../support/wav.dart';

MediaInfo _info({
  List<String?> titles = const [null, null, null],
  String? handler,
}) => MediaInfo(
  durationMs: 4000,
  encoder: 'OBS Studio (32.0.4)',
  tracks: [
    for (var i = 0; i < titles.length; i++)
      AudioTrack(
        number: i + 1,
        channels: 2,
        title: titles[i],
        handler: handler,
      ),
  ],
);

TrackAnalysis _an({bool silent = false}) => TrackAnalysis(
  loudnessDb: silent ? -90 : -20,
  silent: silent,
  envelope: const [],
);

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('tsukiko-tracks-test'));
  tearDown(() => tmp.deleteSync(recursive: true));
  String wav(String name) => '${tmp.path}/$name';

  group('JSON', () {
    test('план туда и обратно, remember не пишется', () {
      const plan = TrackPlan(
        mode: TrackMode.mix,
        remember: true,
        tracks: [
          TrackChoice(number: 1, name: 'Юко', diarize: true),
          TrackChoice(number: 2, enabled: false),
        ],
      );
      final back = TrackPlan.fromJson(plan.toJson());
      expect(back, plan.copyWith(remember: false));
      expect(plan.toJson().containsKey('remember'), isFalse);
      expect(plan.enabled.map((c) => c.number), [1]);
    });

    test('MediaInfo и схема', () {
      final info = MediaInfo.fromJson(
        _info(handler: 'OBS Audio Handler').toJson(),
      );
      expect(info.tracks.length, 3);
      expect(info.fromObs, isTrue);
      expect(
        info.schemeKey,
        'obs|3|2,2,2|OBS Audio Handler,OBS Audio Handler,OBS Audio Handler',
      );
      expect(_info().schemeKey, 'obs|3|2,2,2|,,');
      // Схема записи OBS не ложится на чужой файл с теми же дорожками.
      final other = MediaInfo(durationMs: 1, tracks: _info().tracks);
      expect(other.fromObs, isFalse);
      expect(other.schemeKey, 'file|3|2,2,2|,,');
    });
  });

  group('suggestPlan', () {
    test('имя из title, тихая снята', () {
      final plan = suggestPlan(_info(titles: ['Микрофон', null, null]), [
        _an(),
        _an(),
        _an(silent: true),
      ]);
      expect(plan.mode, TrackMode.separate);
      expect(plan.tracks.map((c) => c.name), ['Микрофон', '', '']);
      expect(plan.tracks.map((c) => c.enabled), [true, true, false]);
      expect(plan.tracks.any((c) => c.diarize), isFalse);
    });

    test('пока тишина не посчитана, все включены', () {
      final plan = suggestPlan(_info(), const []);
      expect(plan.tracks.every((c) => c.enabled), isTrue);
    });

    test('схема важнее умолчаний', () {
      const saved = TrackPlan(
        tracks: [
          TrackChoice(number: 1, name: 'Я'),
          TrackChoice(number: 2, name: 'Они', diarize: true),
          TrackChoice(number: 3, enabled: false),
        ],
      );
      final plan = suggestPlan(_info(), [
        _an(),
        _an(),
        _an(),
      ], remembered: saved);
      expect(plan.tracks[1].diarize, isTrue);
      expect(plan.remember, isTrue);
      expect(plan.tracks[2].enabled, isFalse);
    });
  });

  group('WAV', () {
    test(
      'analyzeWav: синус громкий, нули тихие, огибающая нужной длины',
      () async {
        writeWav(wav('a.wav'), seconds: 3);
        writeWav(wav('z.wav'), seconds: 3, amp: 0);
        final loud = await analyzeWav(wav('a.wav'));
        final quiet = await analyzeWav(wav('z.wav'));
        expect(loud.silent, isFalse);
        expect(loud.loudnessDb, closeTo(-9, 1));
        expect(loud.envelope.length, envelopeBuckets);
        expect(loud.envelope.every((v) => v > 0.5), isTrue);
        expect(quiet.silent, isTrue);
        expect(quiet.envelope.every((v) => v == 0), isTrue);
      },
    );

    test('mixWavs: среднее, длина по самой длинной', () async {
      writeWav(wav('a.wav'), seconds: 2, hz: 100);
      writeWav(wav('b.wav'), seconds: 1, hz: 100);
      await mixWavs([wav('a.wav'), wav('b.wav')], wav('m.wav'));
      final a = readSamples(wav('a.wav')), m = readSamples(wav('m.wav'));
      expect(m.length, 32000);
      expect(m[40], (a[40] + a[40]) ~/ 2);
      // Где b закончилась, остаётся половина a.
      expect(m[20000], a[20000] ~/ 2);
    });

    test('sliceWavs: кусок и граница конца', () async {
      writeWav(wav('a.wav'), seconds: 2, hz: 100);
      final a = readSamples(wav('a.wav'));
      await sliceWavs([wav('a.wav')], 500, 1000, wav('s.wav'));
      final s = readSamples(wav('s.wav'));
      expect(s.length, 16000);
      expect(s.first, a[8000]);
      await sliceWavs([wav('a.wav')], 1500, 15000, wav('t.wav'));
      expect(readSamples(wav('t.wav')).length, 8000);
      await sliceWavs([wav('a.wav')], 5000, 1000, wav('u.wav'));
      expect(readSamples(wav('u.wav')), isEmpty);
    });
  });

  group('mergeTracks', () {
    final c1 = const TrackChoice(number: 1, name: 'Юко');
    final c2 = const TrackChoice(number: 2, name: 'Discord');

    test('порядок, ids, track, подписи, цвета', () {
      final t1 = const Transcript('ru', [
        Segment(0, 2000, 'раз'),
        Segment(5000, 6000, 'три'),
      ]);
      final t2 = const Transcript('en', [Segment(0, 1000, 'two')]);
      final m = mergeTracks([(track: c1, part: t1), (track: c2, part: t2)]);
      expect(m.segments.map((s) => (s.text, s.track, s.speaker)), [
        ('раз', 1, 't1'),
        ('two', 2, 't2'),
        ('три', 1, 't1'),
      ]);
      expect(m.lang, 'ru', reason: 'у дорожки, где говорили дольше');
      expect(m.tracks.map((t) => t.name), ['Юко', 'Discord']);
      expect(m.speakers.map((v) => v.colorIndex), [0, 1]);
      expect(m.speakers.first.talkMs, 3000);
      expect(m.displaySpeakers.map((v) => v.name), ['Юко', 'Discord']);
    });

    test('голоса внутри дорожки: t2:S1 и «Discord · Голос 1»', () {
      final voiced = Transcript(
        'ru',
        const [
          Segment(0, 1000, 'а', speaker: 'S1'),
          Segment(1000, 2000, 'б', speaker: 'S2'),
        ],
        speakers: const [
          SpeakerInfo(id: 'S1', name: 'Голос 1'),
          SpeakerInfo(id: 'S2', name: 'Голос 2'),
        ],
      );
      final m = mergeTracks([
        (track: c1, part: const Transcript('ru', [Segment(500, 900, 'я')])),
        (track: c2, part: voiced),
      ]);
      expect(m.segments.map((s) => s.speaker), ['t2:S1', 't1', 't2:S2']);
      expect(m.speakers.map((v) => v.id), ['t1', 't2:S1', 't2:S2']);
      expect(m.speakers.map((v) => v.colorIndex), [0, 1, 1]);
      expect(m.displaySpeakers.map((v) => v.name), [
        'Юко',
        'Discord · Голос 1',
        'Discord · Голос 2',
      ]);
    });
  });
}
