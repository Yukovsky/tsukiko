import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tsukiko/cli/transcribe.dart';
import 'package:tsukiko/core/tracks.dart';
import 'package:tsukiko/core/whisper.dart';
import 'package:tsukiko/platform/os.dart';

import '../support/fake_os.dart';
import '../support/wav.dart';

/// `tsukiko-transcribe` — расшифровка без приложения.
///
/// Сам счёт здесь не проверяется: он идёт теми же `buildArgs` и тем же
/// разбором, что и в приложении, и проверен в `test/core/engine_test.dart`
/// на настоящем движке. Проверяется то, что у этой программы своё:
/// разбор командной строки, откуда берутся настройки и как она отвечает
/// на «а всё ли готово».
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTempSupportDir('tsukiko-cli');

  test('ядро расшифровки собирается без Flutter', () {
    // Не педантизм, а условие существования: `dart compile exe` не
    // соберёт ничего, что тянет package:flutter, а из этих файлов растёт
    // tsukiko-transcribe. Стоит кому-нибудь дописать сюда подпись через
    // currentL10n() — и программа расшифровки перестанет собираться.
    // Узнать об этом лучше здесь, чем на выпуске.
    final pure = [
      'lib/core/whisper.dart',
      'lib/core/transcript.dart',
      'lib/core/tracks.dart',
      'lib/core/speakers.dart',
      'lib/core/diarization/wav_samples.dart',
      'lib/core/library.dart',
      'lib/core/recognition.dart',
      'lib/cli/transcribe.dart',
      'lib/platform/os.dart',
      'lib/platform/os_macos.dart',
      'lib/platform/os_windows.dart',
    ];
    for (final f in pure) {
      // Именно импорт, а не любое упоминание: про Flutter в этих файлах
      // написано прозой, и как раз затем, чтобы его сюда не втащили.
      expect(
        File(f).readAsStringSync(),
        isNot(contains("import 'package:flutter")),
        reason: '$f тянет Flutter: tsukiko-transcribe больше не соберётся',
      );
      // Нативной библиотеки sherpa у программы расшифровки тоже нет:
      // разметка голосов живёт в `core/diarization/diarizer.dart`.
      expect(
        File(f).readAsStringSync(),
        isNot(contains("import 'package:sherpa")),
        reason: '$f тянет sherpa-onnx: ему не место в tsukiko-transcribe',
      );
    }
  });

  group('командная строка', () {
    test('файл и формат', () {
      final a = parseArgs(['--format', 'srt', '/tmp/раз.m4a']);
      expect(a.problem, isNull);
      expect(a.format, 'srt');
      expect(a.files, ['/tmp/раз.m4a']);
    });

    test('молчаливого отказа не бывает: на каждую беду своя жалоба', () {
      expect(parseArgs([]).problem, contains('какой файл'));
      expect(
        parseArgs(['--format', 'docx', 'а.m4a']).problem,
        contains('docx'),
      );
      expect(parseArgs(['--выдумка', 'а.m4a']).problem, contains('незнакомый'));
      expect(parseArgs(['а.m4a', 'б.m4a']).problem, contains('один файл'));
      expect(parseArgs(['--lang']).problem, isNotNull);
    });

    test('--speakers: флаг, «auto» по старой памяти, числа нет', () {
      expect(parseArgs(['а.m4a']).speakers, isFalse);
      expect(parseArgs(['--speakers', 'а.m4a']).speakers, isTrue);
      final legacy = parseArgs(['--speakers', 'auto', 'а.m4a']);
      expect(legacy.speakers, isTrue);
      expect(legacy.problem, isNull);
      expect(legacy.files, ['а.m4a']);
      expect(
        parseArgs(['--speakers', '3', 'а.m4a']).problem,
        contains('--speakers'),
      );
    });

    test('--status и --help файла не требуют', () {
      expect(parseArgs(['--status']).problem, isNull);
      expect(parseArgs(['--help']).problem, isNull);
    });
  });

  group('настройки', () {
    test('ключ командной строки главнее файла настроек', () {
      File(os.join(os.supportDir, 'settings.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('{"lang":"ru","threads":8,"model":"/нет.bin"}');
      final o = optionsFrom(parseArgs(['--lang', 'en', 'а.m4a']));
      expect(o.lang, 'en');
      expect(o.threads, 8);
    });

    test('ключ --prompt дополняет подсказку модели', () {
      final o = optionsFrom(parseArgs(['--prompt', 'Gemini, Claude', 'а.m4a']));
      expect(o.prompt, 'Gemini, Claude');
    });

    test('без файла настроек программа всё равно знает, чем считать', () {
      final o = optionsFrom(parseArgs(['а.m4a']));
      expect(o.lang, 'auto');
      expect(o.threads, greaterThanOrEqualTo(2));
    });

    test('выбранная в приложении модель берётся, если она на месте', () {
      final model = File(os.join(os.modelsDir, 'ggml-tiny.bin'))
        ..writeAsStringSync('модель');
      File(os.join(os.supportDir, 'settings.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('{"model": ${_json(model.path)}}');
      expect(optionsFrom(parseArgs(['а.m4a'])).model, model.path);
    });

    test('пропавшая модель заменяется той, что лежит в папке', () {
      File(os.join(os.modelsDir, 'ggml-base.bin')).writeAsStringSync('модель');
      // Модель распознавания пауз речью не занимается — в замену не годится.
      File(
        os.join(os.modelsDir, 'ggml-silero-v5.1.2.bin'),
      ).writeAsStringSync('пауза');
      File(os.join(os.supportDir, 'settings.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('{"model":"/которой/нет.bin"}');
      expect(
        optionsFrom(parseArgs(['а.m4a'])).model,
        os.join(os.modelsDir, 'ggml-base.bin'),
      );
    });

    test('GGUF-модель NeMo тоже берётся из папки приложения', () {
      final model = File(os.join(os.modelsDir, 'parakeet.gguf'))
        ..writeAsStringSync('GGUF');
      File(os.join(os.supportDir, 'settings.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('{"model":"/которой/нет.bin"}');
      expect(optionsFrom(parseArgs(['а.m4a'])).model, model.path);
    });
  });

  test('«что установлено» отвечает и без модели, и без приложения', () async {
    final s = await status();
    // Главное — что ответ есть и он про готовность: скилл по нему
    // объясняет человеку, чего не хватает.
    expect(s['app'], appName);
    expect(s.containsKey('ready'), isTrue);
    expect(s.containsKey('engineKind'), isTrue);
    expect(s['modelExists'], isFalse);
    expect(s['appApi'], isFalse);
  });
  group('--tracks', () {
    final info = MediaInfo(
      durationMs: 1000,
      tracks: [for (var i = 1; i <= 3; i++) AudioTrack(number: i, channels: 2)],
    );

    test('ключ попадает в разбор командной строки', () {
      expect(parseArgs(['--tracks', 'list', 'a.mp4']).tracks, 'list');
      expect(parseArgs(['--tracks']).problem, contains('нет значения'));
    });

    test('mix: все дорожки смешиваются', () {
      final p = parseTracksSpec('mix', info);
      expect(p.mode, TrackMode.mix);
      expect(p.enabled.length, 3);
    });

    test('выбор с именами и +speakers, остальные отключены', () {
      final p = parseTracksSpec('1:Юко,2:Discord+speakers', info);
      expect(p.mode, TrackMode.separate);
      expect(p.tracks.map((c) => (c.number, c.name, c.enabled, c.diarize)), [
        (1, 'Юко', true, false),
        (2, 'Discord', true, true),
        (3, '', false, false),
      ]);
      expect(parseTracksSpec('3', info).enabled.single.number, 3);
    });

    test('ошибки: номер вне списка, пустой элемент, дубль, не число', () {
      for (final bad in ['4:X', '1:A,,2:B', '1,1', 'x:y', '']) {
        expect(
          () => parseTracksSpec(bad, info),
          throwsFormatException,
          reason: bad,
        );
      }
    });

    test('подпись предупреждения склоняется', () {
      expect(tracksWarning(3), startsWith('в файле 3 звуковые дорожки'));
      expect(tracksWarning(5), contains('5 звуковых дорожек'));
      expect(tracksWarning(3), contains('--tracks list'));
    });

    test('list: JSON с громкостью, тишиной и handler', () {
      final withHandler = MediaInfo(
        durationMs: 1000,
        tracks: [
          AudioTrack(number: 1, channels: 2, handler: 'OBS Audio Handler'),
          AudioTrack(number: 2, channels: 2),
        ],
      );
      final json =
          jsonDecode(
                describeTracks(
                  withHandler,
                  file: 'a.mp4',
                  analysis: const [
                    TrackAnalysis(
                      loudnessDb: -25.64,
                      silent: false,
                      envelope: [],
                    ),
                    TrackAnalysis(loudnessDb: -91, silent: true, envelope: []),
                  ],
                ),
              )
              as Map;
      final tracks = json['tracks'] as List;
      expect(json['durationMs'], 1000);
      expect(tracks[0]['handler'], 'OBS Audio Handler');
      expect(tracks[0]['loudnessDb'], -25.6);
      expect(tracks[0]['silent'], isFalse);
      expect(tracks[1]['silent'], isTrue);
    });

    test('имя без «:имя» берётся из title, handler именем не считается', () {
      final titled = MediaInfo(
        durationMs: 1,
        tracks: [
          AudioTrack(
            number: 1,
            channels: 2,
            title: 'Микрофон',
            handler: 'OBS Audio Handler',
          ),
          AudioTrack(number: 2, channels: 2, handler: 'OBS Audio Handler'),
        ],
      );
      final p = parseTracksSpec('1,2', titled);
      expect(p.tracks.map((c) => c.name), ['Микрофон', '']);
    });

    group(
      'свой ход по дорожкам',
      skip: Platform.isWindows ? 'движок подменён shell-скриптом' : false,
      () {
        late Directory tmp;
        setUp(() {
          tmp = Directory.systemTemp.createTempSync('tsukiko-cli-tracks');
          fakeProcesses = const [];
          // Движок падает, если его WAV уже убрали: так видно, что папку
          // с дорожками удалили до распознавания.
          final engine = File(os.join(os.engineDir, 'tsukiko-recognizer'));
          engine.parent.createSync(recursive: true);
          engine.writeAsStringSync('''#!/bin/sh
while [ \$# -gt 0 ]; do
  case "\$1" in -of) shift; OF="\$1";; esac
  LAST="\$1"; shift
done
[ -f "\$LAST" ] || exit 3
printf '{"result":{"language":"ru"},"transcription":[{"offsets":{"from":0,"to":1000},"text":" said %s"}]}' "\$(basename "\$LAST" .wav)" > "\$OF.json"
''');
          Process.runSync('chmod', ['+x', engine.path]);
          fakeExport = (src, numbers, dir, _) async {
            for (final n in numbers) {
              writeWav(
                os.join(dir, 'track$n.wav'),
                seconds: n == 3 ? 0 : 1,
                hz: 200.0 * n,
              );
            }
          };
        });
        tearDown(() => tmp.deleteSync(recursive: true));

        final info = MediaInfo(
          durationMs: 1000,
          tracks: [
            for (var i = 1; i <= 3; i++) AudioTrack(number: i, channels: 2),
          ],
        );
        const opts = RunOptions(model: '/m.bin', lang: 'ru', threads: 2);

        test('mix: смешанный WAV доживает до движка', () async {
          final t = await transcribeTracks(
            '/a.mp4',
            parseTracksSpec('mix', info),
            opts,
            (_) {},
          );
          expect(t.segments.single.text, 'said mix');
        });

        test('по дорожкам: пустая пропускается', () async {
          final t = await transcribeTracks(
            '/a.mp4',
            parseTracksSpec('1:А,2:Б,3:В', info),
            opts,
            (_) {},
          );
          expect(t.tracks.map((k) => k.name), ['А', 'Б']);
          expect(t.segments.map((s) => s.track), [1, 2]);
        });

        test('все выбранные дорожки пусты: ошибка про тишину', () async {
          expect(
            transcribeTracks(
              '/a.mp4',
              parseTracksSpec('3', info),
              opts,
              (_) {},
            ),
            throwsA(predicate((e) => '$e'.contains('тишина'))),
          );
        });
      },
    );
  });
}

String _json(String s) =>
    '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
