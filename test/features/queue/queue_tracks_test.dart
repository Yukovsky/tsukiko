import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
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

  setUp(() {
    binding.platformDispatcher.localesTestValue = const [Locale('ru')];
    mic.setMockMethodCallHandler(channel, (call) async => null);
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
printf '{"result":{"language":"ru"},"transcription":[{"offsets":{"from":0,"to":1000},"text":" said %s"}]}' "\$(basename "\$LAST" .wav)" > "\$OF.json"
echo "progress = 100%"
''');
    Process.runSync('chmod', ['+x', engine.path]);
    fakeProbe = (src) async => info;
    fakeExport = (src, numbers, dir) async {
      for (final n in numbers) {
        writeWav(os.join(dir, 'track$n.wav'), seconds: 2, hz: 200.0 * n, amp: n == 3 ? 0 : 0.4);
      }
    };
  });

  tearDown(() {
    mic.setMockMethodCallHandler(channel, null);
    tmp.deleteSync(recursive: true);
  });

  QueueBloc make() =>
      QueueBloc(NativeBridge(), dictation: _Away())
        ..add(const OptionsEdited(_chooseModel));

  Future<String> video(String name) async {
    final f = File('${tmp.path}/$name')..writeAsStringSync('mp4');
    return f.path;
  }

  Future<void> idle(QueueBloc b) =>
      b.stream.firstWhere((s) => !s.running && s.jobs.every((j) => j.done || j.state == JobState.failed));

  Future<QueueBloc> prepared(String path) async {
    final b = make();
    b.add(FilesAdded([path]));
    await b.stream.firstWhere((s) => s.jobs.isNotEmpty && !(s.jobs.first.tracks?.analyzing ?? true));
    return b;
  }

  test('три дорожки: окно ждёт выбора, тихая снята', () async {
    final b = await prepared(await video('a.mp4'));
    final job = b.state.trackPrompt!;
    expect(job.tracks!.info.tracks.length, 3);
    expect(job.tracks!.analysis.every((a) => a != null), isTrue);
    expect(job.tracks!.suggested.tracks.map((c) => c.enabled), [true, true, false]);
    expect(b.state.status, isNot(contains('Не удалось')));
    await b.close();
  });

  test('одна дорожка и askTracks: false идут как раньше', () async {
    final b = make();
    b.add(FilesAdded([await video('b.mp4')], askTracks: false));
    await b.stream.firstWhere((s) => s.jobs.isNotEmpty);
    expect(b.state.jobs.single.tracks, isNull);
    expect(b.state.trackPrompt, isNull);
    fakeProbe = (src) async => MediaInfo(durationMs: 1, tracks: [AudioTrack(number: 1, channels: 2)]);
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
    b.add(TracksChosen(job.path, job.tracks!.suggested.copyWith(
      tracks: [
        job.tracks!.suggested.tracks[0].copyWith(name: 'Юко'),
        job.tracks!.suggested.tracks[1],
      ],
    )));
    await b.stream.firstWhere((s) => s.trackPrompt == null);
    b.add(const RunRequested());
    await idle(b);
    final done = b.state.jobs.single;
    expect(done.transcript, isNotNull, reason: '${done.state} ${done.detail} ${done.error}');
    expect(runs.readAsLinesSync().length, 2);
    final t = done.transcript!;
    expect(t.segments.map((s) => (s.text, s.track, s.speaker)), [
      ('said track1', 1, 't1'),
      ('said track2', 2, 't2'),
    ]);
    expect(t.tracks.map((k) => k.name), ['Юко', 'Дорожка 2']);
    expect(Directory(job.tracks!.wavDir).existsSync(), isFalse);

    b.add(TrackRenamed(done, 2, 'Discord'));
    await b.stream.firstWhere((s) => s.jobs.single.transcript!.tracks.last.name == 'Discord');
    await b.close();
  });

  test('«смешать»: движок один раз', () async {
    final b = await prepared(await video('f.mp4'));
    final job = b.state.trackPrompt!;
    b.add(TracksChosen(job.path, job.tracks!.suggested.copyWith(mode: TrackMode.mix)));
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
    b.add(TracksChosen(
      job.path,
      job.tracks!.suggested.copyWith(
        remember: true,
        tracks: [
          job.tracks!.suggested.tracks[0].copyWith(name: 'Я', diarize: true),
          ...job.tracks!.suggested.tracks.skip(1),
        ],
      ),
    ));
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
}

RunOptions _chooseModel(RunOptions o) => o.copyWith(model: '/m.bin');

class _Away implements DictationRepository {
  @override
  Future<DictationStatus> status() async => DictationStatus.away;

  @override
  Future<void> release() async {}
}
