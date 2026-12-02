import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tsukiko/core/transcript.dart';
import 'package:tsukiko/features/api/api_server.dart';
import 'package:tsukiko/features/queue/job.dart';
import 'package:tsukiko/features/queue/queue_state.dart';
import 'package:tsukiko/core/tracks.dart';
import 'package:tsukiko/core/whisper.dart';
import 'package:tsukiko/features/dictation/dictation_repository.dart';
import 'package:tsukiko/features/queue/queue_bloc.dart';
import 'package:tsukiko/features/queue/queue_event.dart';
import 'package:tsukiko/platform/bridge.dart';
import 'package:tsukiko/platform/os.dart';

import '../../support/fake_os.dart';
import '../../support/wav.dart';

/// Файлы с несколькими дорожками в очереди: окно выбора, проходы по
/// дорожкам, смешивание. Движок подменён скриптом, который отвечает
/// «said <имя wav>» и считает свои запуски.
void main() {
  // Движок в тестах это shell-скрипт.
  if (Platform.isWindows) return;
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  useTempSupportDir('tsukiko-queue-tracks');

  late Directory tmp;
  late File runs;
  final mic = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('tsukiko/dictation');

  final info = MediaInfo(
    durationMs: 2000,
    tracks: [for (var i = 1; i <= 3; i++) AudioTrack(number: i, channels: 2)],
  );

  // Подмена канала на весь файл: очередь сохраняет настройки в фоне и после
  // close(), и если снимать подмену в tearDown, это сохранение роняет
  // следующий тест (MissingPluginException settingsChanged).
  setUpAll(() => mic.setMockMethodCallHandler(channel, (call) async => null));
  tearDownAll(() => mic.setMockMethodCallHandler(channel, null));

  setUp(() {
    binding.platformDispatcher.localesTestValue = const [Locale('ru')];
    NativeBridge.debugReset();
    tmp = Directory.systemTemp.createTempSync('tsukiko-queue-tracks-files');
    runs = File('${tmp.path}/runs.txt')..writeAsStringSync('');
    final engine = File(os.join(os.engineDir, 'tsukiko-recognizer'));
    engine.parent.createSync(recursive: true);
    engine.writeAsStringSync('''#!/bin/sh
while [ \$# -gt 0 ]; do
  case "\$1" in -of) shift; OF="\$1";; esac
  LAST="\$1"; shift
done
echo "\$LAST" >> "${runs.path}"
[ -f "${tmp.path}/fail.flag" ] && exit 1
printf '{"result":{"language":"ru"},"transcription":[{"offsets":{"from":0,"to":1000},"text":" said %s"}]}' "\$(basename "\$LAST" .wav)" > "\$OF.json"
echo "progress = 100%"
''');
    Process.runSync('chmod', ['+x', engine.path]);
    fakeProbe = (src) async => info;
    fakeExport = (src, numbers, dir, _) async {
      for (final n in numbers) {
        writeWav(
          os.join(dir, 'track$n.wav'),
          seconds: 2,
          hz: 200.0 * n,
          amp: n == 3 ? 0 : 0.4,
        );
      }
    };
  });

  tearDown(() {
    tmp.deleteSync(recursive: true);
  });

  QueueBloc make() =>
      QueueBloc(NativeBridge(), dictation: _Away())
        ..add(const OptionsEdited(_chooseModel));

  Future<String> video(String name) async {
    final f = File('${tmp.path}/$name')..writeAsStringSync('mp4');
    return f.path;
  }

  Future<void> idle(QueueBloc b) => b.stream.firstWhere(
    (s) =>
        !s.running && s.jobs.every((j) => j.done || j.state == JobState.failed),
  );

  Future<QueueBloc> prepared(String path) async {
    final b = make();
    b.add(FilesAdded([path]));
    await b.stream.firstWhere(
      (s) => s.jobs.isNotEmpty && !(s.jobs.first.tracks?.analyzing ?? true),
    );
    return b;
  }

  test('три дорожки: окно ждёт выбора, тихая снята', () async {
    final b = await prepared(await video('a.mp4'));
    final job = b.state.trackPrompt!;
    expect(job.tracks!.info.tracks.length, 3);
    expect(job.tracks!.analysis.every((a) => a != null), isTrue);
    expect(job.tracks!.suggested.tracks.map((c) => c.enabled), [
      true,
      true,
      false,
    ]);
    expect(b.state.status, isNot(contains('Не удалось')));
    await b.close();
  });

  test('одна дорожка и askTracks: false идут как раньше', () async {
    final b = make();
    b.add(FilesAdded([await video('b.mp4')], askTracks: false));
    await b.stream.firstWhere((s) => s.jobs.isNotEmpty);
    expect(b.state.jobs.single.tracks, isNull);
    expect(b.state.trackPrompt, isNull);
    fakeProbe = (src) async =>
        MediaInfo(durationMs: 1, tracks: [AudioTrack(number: 1, channels: 2)]);
    b.add(FilesAdded([await video('c.mp4')]));
    await b.stream.firstWhere((s) => s.jobs.length == 2);
    expect(b.state.trackPrompt, isNull);
    await b.close();
  });

  test('TracksDismissed убирает запись и папку', () async {
    final b = await prepared(await video('d.mp4'));
    final job = b.state.trackPrompt!;
    final dir = job.tracks!.wavDir;
    expect(Directory(dir).existsSync(), isTrue);
    b.add(TracksDismissed(job.path));
    await b.stream.firstWhere((s) => s.jobs.isEmpty);
    expect(Directory(dir).existsSync(), isFalse);
    await b.close();
  });

  test('«по дорожкам»: движок дважды, расшифровка склеена, имена', () async {
    final b = await prepared(await video('e.mp4'));
    final job = b.state.trackPrompt!;
    b.add(
      TracksChosen(
        job.path,
        job.tracks!.suggested.copyWith(
          tracks: [
            job.tracks!.suggested.tracks[0].copyWith(name: 'Юко'),
            job.tracks!.suggested.tracks[1],
          ],
        ),
      ),
    );
    await b.stream.firstWhere((s) => s.trackPrompt == null);
    b.add(const RunRequested());
    await idle(b);
    final done = b.state.jobs.single;
    expect(
      done.transcript,
      isNotNull,
      reason: '${done.state} ${done.detail} ${done.error}',
    );
    expect(runs.readAsLinesSync().length, 2);
    final t = done.transcript!;
    expect(t.segments.map((s) => (s.text, s.track, s.speaker)), [
      ('said track1', 1, 't1'),
      ('said track2', 2, 't2'),
    ]);
    expect(t.tracks.map((k) => k.name), ['Юко', 'Дорожка 2']);
    expect(Directory(job.tracks!.wavDir).existsSync(), isFalse);

    b.add(TrackRenamed(done, 2, 'Discord'));
    await b.stream.firstWhere(
      (s) => s.jobs.single.transcript!.tracks.last.name == 'Discord',
    );
    await b.close();
  });

  test('«смешать»: движок один раз', () async {
    final b = await prepared(await video('f.mp4'));
    final job = b.state.trackPrompt!;
    b.add(
      TracksChosen(
        job.path,
        job.tracks!.suggested.copyWith(mode: TrackMode.mix),
      ),
    );
    await b.stream.firstWhere((s) => s.trackPrompt == null);
    b.add(const RunRequested());
    await idle(b);
    final t = b.state.jobs.single.transcript!;
    expect(runs.readAsLinesSync().length, 1);
    expect(t.tracks, isEmpty);
    expect(t.segments.single.track, isNull);
    await b.close();
  });

  test('без WAV (после перезапуска) дорожки выкладываются заново', () async {
    final b = await prepared(await video('g.mp4'));
    final job = b.state.trackPrompt!;
    b.add(TracksChosen(job.path, job.tracks!.suggested));
    await b.stream.firstWhere((s) => s.trackPrompt == null);
    for (final f in Directory(job.tracks!.wavDir).listSync()) {
      f.deleteSync();
    }
    b.add(const RunRequested());
    await idle(b);
    expect(b.state.jobs.single.transcript!.segments.length, 2);
    await b.close();
  });

  test('схема запоминается и открывает окно заполненным', () async {
    final b = await prepared(await video('h.mp4'));
    final job = b.state.trackPrompt!;
    b.add(
      TracksChosen(
        job.path,
        job.tracks!.suggested.copyWith(
          remember: true,
          tracks: [
            job.tracks!.suggested.tracks[0].copyWith(name: 'Я', diarize: true),
            ...job.tracks!.suggested.tracks.skip(1),
          ],
        ),
      ),
    );
    await b.stream.firstWhere((s) => s.trackPrompt == null);
    await b.flushSettings();
    b.add(const SelectedRemoved());
    await b.stream.firstWhere((s) => s.jobs.isEmpty);

    b.add(FilesAdded([await video('i.mp4')]));
    await b.stream.firstWhere((s) => s.trackPrompt != null);
    final again = b.state.trackPrompt!.tracks!.suggested;
    expect(again.remember, isTrue);
    expect(again.tracks.first.name, 'Я');
    expect(again.tracks.first.diarize, isTrue);
    await b.close();
  });

  group('ревью', () {
    test('FilesAdded не затирает чужие правки, пока файл пробуется', () async {
      final b = make();
      final x = await video('x.m4a');
      b.add(FilesAdded([x], askTracks: false));
      await b.stream.firstWhere((s) => s.jobs.isNotEmpty);
      final slow = Completer<MediaInfo?>();
      fakeProbe = (src) => slow.future;
      b.add(FilesAdded([await video('y.mp4')]));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      b.add(JobOptionsEdited(x, (o) => o.copyWith(lang: 'ru')));
      await b.stream.firstWhere((s) => s.jobs.first.overrides?.lang == 'ru');
      slow.complete(info);
      await b.stream.firstWhere((s) => s.jobs.length == 2);
      expect(b.state.jobs.first.overrides?.lang, 'ru');
      await b.close();
    });

    test('один путь дважды параллельно: одна запись', () async {
      final b = make();
      final slow = Completer<MediaInfo?>();
      fakeProbe = (src) => slow.future;
      final p = await video('z.mp4');
      b.add(FilesAdded([p]));
      b.add(FilesAdded([p]));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      slow.complete(info);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(b.state.jobs.length, 1);
      await b.close();
    });

    test('файл пробуется один раз за сессию', () async {
      var probes = 0;
      fakeProbe = (src) async {
        probes++;
        return info;
      };
      final b = await prepared(await video('p.mp4'));
      final job = b.state.trackPrompt!;
      b.add(TracksDismissed(job.path));
      await b.stream.firstWhere((s) => s.jobs.isEmpty);
      b.add(FilesAdded([job.path]));
      await b.stream.firstWhere((s) => s.jobs.isNotEmpty);
      expect(probes, 1);
      await b.close();
    });

    test('API: запись с планом сразу запускаема, без окна и проб', () async {
      var probes = 0;
      fakeProbe = (src) async {
        probes++;
        return info;
      };
      final b = make();
      final plan = TrackPlan(
        tracks: [
          const TrackChoice(number: 1, name: 'А'),
          const TrackChoice(number: 2, enabled: false),
          const TrackChoice(number: 3, enabled: false),
        ],
      );
      b.add(
        FilesAdded(
          [await video('api.mp4')],
          askTracks: false,
          plan: plan,
          info: info,
        ),
      );
      await b.stream.firstWhere((s) => s.jobs.isNotEmpty);
      final job = b.state.jobs.single;
      expect(job.tracks!.pending, isFalse);
      expect(b.state.trackPrompt, isNull);
      expect(probes, 0);
      b.add(const RunRequested());
      await idle(b);
      expect(b.state.jobs.single.transcript!.tracks.map((k) => k.name), ['А']);
      expect(runs.readAsLinesSync().length, 1);
      await b.close();
    });

    test(
      'validateTrackPlan: пустой план, все выключены, повторы, чужие номера',
      () {
        String? check(Map<String, Object?> j) => validateTrackPlan(j, info);
        expect(check({}), contains('непустой'));
        expect(check({'tracks': []}), contains('непустой'));
        expect(
          check({
            'tracks': [
              {'number': 1, 'enabled': false},
            ],
          }),
          contains('выключены'),
        );
        expect(
          check({
            'tracks': [
              {'number': 1},
              {'number': 1},
            ],
          }),
          contains('повторена'),
        );
        expect(
          check({
            'tracks': [
              {'number': 9},
            ],
          }),
          contains('нет дорожки 9'),
        );
        expect(
          check({
            'tracks': [
              {'name': 'x'},
            ],
          }),
          contains('number'),
        );
        expect(
          check({
            'tracks': [
              {'number': 2},
            ],
            'mode': 'x',
          }),
          contains('mode'),
        );
        expect(
          check({
            'tracks': [
              {'number': 1},
              {'number': 2},
            ],
            'mode': 'mix',
          }),
          isNull,
        );
      },
    );

    test(
      'отмена окна во время подготовки убивает выгрузку и не мешает новой записи',
      () async {
        final started = Completer<Process>();
        fakeExport = (src, numbers, dir, onProcess) async {
          final proc = await Process.start('sleep', ['30']);
          onProcess?.call(proc);
          started.complete(proc);
          await proc.exitCode;
          throw StateError('убили');
        };
        final b = make();
        final p = await video('cancel.mp4');
        b.add(FilesAdded([p]));
        final proc = await started.future;
        final old = b.state.jobs.single.tracks!.wavDir;
        b.add(TracksDismissed(p));
        await b.stream.firstWhere((s) => s.jobs.isEmpty);
        // Процесс убит: ждать 30 секунд не пришлось.
        await proc.exitCode.timeout(const Duration(seconds: 5));
        expect(Directory(old).existsSync(), isFalse);

        // Тот же файл добавлен заново: запоздалая ошибка старой подготовки
        // не должна снять дорожки у новой записи.
        fakeExport = (src, numbers, dir, _) async {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          for (final n in numbers) {
            writeWav(os.join(dir, 'track$n.wav'), seconds: 1);
          }
        };
        b.add(FilesAdded([p]));
        await b.stream.firstWhere(
          (s) => s.jobs.isNotEmpty && !(s.jobs.first.tracks?.analyzing ?? true),
        );
        expect(b.state.jobs.single.tracks, isNotNull);
        expect(b.state.status, isNot(contains('Не удалось')));
        await b.close();
      },
    );

    test('все выбранные дорожки пусты: запись падает как пустая', () async {
      fakeExport = (src, numbers, dir, _) async {
        for (final n in numbers) {
          writeWav(os.join(dir, 'track$n.wav'), seconds: 0);
        }
      };
      final b = await prepared(await video('quiet.mp4'));
      final job = b.state.trackPrompt!;
      b.add(
        TracksChosen(
          job.path,
          TrackPlan(
            tracks: [for (var i = 1; i <= 3; i++) TrackChoice(number: i)],
          ),
        ),
      );
      await b.stream.firstWhere((s) => s.trackPrompt == null);
      b.add(const RunRequested());
      await idle(b);
      expect(b.state.jobs.single.state, JobState.failed);
      expect(runs.readAsLinesSync(), isEmpty);
      await b.close();
    });

    test('упавшая запись не держит папку с дорожками', () async {
      File('${tmp.path}/fail.flag').writeAsStringSync('');
      final b = await prepared(await video('boom.mp4'));
      final job = b.state.trackPrompt!;
      b.add(TracksChosen(job.path, job.tracks!.suggested));
      await b.stream.firstWhere((s) => s.trackPrompt == null);
      b.add(const RunRequested());
      await idle(b);
      expect(b.state.jobs.single.state, JobState.failed);
      expect(Directory(job.tracks!.wavDir).existsSync(), isFalse);
      await b.close();
    });

    test(
      'забытые папки: чужой мёртвый процесс убирается, живой и свой остаются',
      () async {
        final tempRoot = Directory.systemTemp;
        final dead = Directory('${tempRoot.path}/tsukiko-tracks-99999999-1')
          ..createSync();
        final mine = Directory('${tempRoot.path}/tsukiko-tracks-$pid-1')
          ..createSync();
        final parent = Directory(
          '${tempRoot.path}/tsukiko-tracks-${_parentPid()}-1',
        )..createSync();
        addTearDown(() {
          for (final d in [dead, mine, parent]) {
            if (d.existsSync()) d.deleteSync(recursive: true);
          }
        });
        final b = make();
        expect(dead.existsSync(), isFalse);
        expect(mine.existsSync(), isTrue);
        expect(parent.existsSync(), isTrue);
        await b.close();
      },
    );

    test('запись из unfinished.json не создаёт папку заранее', () async {
      final video = File('${tmp.path}/restored.mp4')..writeAsStringSync('mp4');
      final plan = TrackPlan(
        tracks: [
          const TrackChoice(number: 1, name: 'А'),
          const TrackChoice(number: 2),
        ],
      );
      File(os.join(os.supportDir, 'unfinished.json')).writeAsStringSync(
        jsonEncode({
          'path': video.path,
          'resumeFrom': 0,
          'progress': 0,
          'tracks': {'plan': plan.toJson(), 'info': info.toJson()},
          'segments': [],
        }),
      );
      final b = make();
      final restored = b.state.jobs.single;
      expect(restored.tracks!.plan, isNotNull);
      expect(Directory(restored.tracks!.wavDir).existsSync(), isFalse);
      await b.close();
    });

    test('ConversationReceived не открывает окно дорожек', () async {
      final b = make();
      b.add(ConversationReceived(await video('talk.mp4')));
      await b.stream.firstWhere((s) => s.jobs.isNotEmpty);
      expect(b.state.jobs.single.tracks, isNull);
      expect(b.state.trackPrompt, isNull);
      // Разговор из диктовки сразу ставится в работу: закрывать очередь
      // посреди распознавания нельзя, её сохранение придёт после tearDown,
      // когда подмены канала уже нет.
      await b.stream.firstWhere(
        (s) =>
            s.jobs.single.state == JobState.done ||
            s.jobs.single.state == JobState.failed,
      );
      await b.close();
    });

    test('containerExt: m4a и m4b тоже контейнеры', () {
      expect(containerExt, containsAll(['.m4a', '.m4b', '.mp4', '.mkv']));
    });

    blocTest<QueueBloc, QueueState>(
      '«Определить голоса» у многодорожечной записи игнорируется',
      build: () => QueueBloc(NativeBridge(), dictation: _Away()),
      seed: () {
        final done = Job(
          File('${tmp.path}/d.mp4'),
          state: JobState.done,
          transcript: const Transcript('ru', [Segment(0, 1, 'раз')]),
          tracks: TrackSetup(
            info: info,
            wavDir: '${tmp.path}/none',
            analysis: const [],
            suggested: TrackPlan(tracks: [const TrackChoice(number: 1)]),
            plan: TrackPlan(tracks: [const TrackChoice(number: 1)]),
          ),
        );
        return QueueState(jobs: [done], whisperFound: true);
      },
      act: (b) => b.add(DiarizationRequested(b.state.jobs.single)),
      expect: () => const <QueueState>[],
    );

    blocTest<QueueBloc, QueueState>(
      'переименование дорожки обновляет файл рядом с исходником с подписью голоса',
      build: make,
      seed: () {
        final beside = File('${tmp.path}/talk.txt')
          ..writeAsStringSync('старое');
        final t = const Transcript(
          'ru',
          [
            Segment(0, 1000, 'а', track: 2, speaker: 't2:S1'),
            Segment(1000, 2000, 'б', track: 2, speaker: 't2:S2'),
          ],
          speakers: [
            SpeakerInfo(id: 't2:S1', name: 'Голос 1'),
            SpeakerInfo(id: 't2:S2', name: 'Голос 2'),
          ],
          tracks: [TranscriptTrack(1, 'Я'), TranscriptTrack(2, 'Discord')],
        );
        return QueueState(
          jobs: [
            Job(
              File('${tmp.path}/talk.mp4'),
              state: JobState.done,
              transcript: t,
              besideSource: beside.path,
            ),
          ],
        );
      },
      act: (b) => b.add(TrackRenamed(b.state.jobs.single, 2, 'Игра')),
      wait: const Duration(milliseconds: 300),
      verify: (b) {
        expect(
          File('${tmp.path}/talk.txt').readAsStringSync(),
          contains('Игра · Голос 1: а'),
        );
      },
    );
  });
}

RunOptions _chooseModel(RunOptions o) => o.copyWith(model: '/m.bin');

class _Away implements DictationRepository {
  @override
  Future<DictationStatus> status() async => DictationStatus.away;

  @override
  Future<void> release() async {}
}

/// pid родителя этого теста: живой чужой процесс.
int _parentPid() => int.parse(
  (Process.runSync('ps', ['-o', 'ppid=', '-p', '$pid']).stdout as String)
      .trim(),
);
