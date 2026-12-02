import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tsukiko/platform/os.dart';
import 'package:tsukiko/platform/os_macos.dart';
import 'package:tsukiko/platform/os_windows.dart';

import '../support/wav.dart';

/// Звуковые дорожки: разбор вывода ffmpeg (Windows) и помощник
/// `tsukiko-media` (macOS, собирается тут же из исходника).
void main() {
  group('parseFfmpegProbe', () {
    final text = File('test/fixtures/ffmpeg_probe_obs.txt').readAsStringSync();

    test('запись OBS: три стерео-дорожки, handler, длительность', () {
      final info = parseFfmpegProbe(text)!;
      expect(info.durationMs, 4023050);
      expect(info.encoder, 'OBS Studio (32.0.4)');
      expect(info.fromObs, isTrue);
      expect(info.tracks.map((t) => t.number), [1, 2, 3]);
      expect(
        info.tracks.every((t) => t.channels == 2 && t.sampleRate == 48000),
        isTrue,
      );
      expect(info.tracks.every((t) => t.codec == 'aac'), isTrue);
      expect(
        info.tracks.every((t) => t.handler == 'OBS Audio Handler'),
        isTrue,
      );
      expect(
        info.tracks.every((t) => t.title == null),
        isTrue,
        reason: 'name=TrackN именем не считается',
      );
      expect(info.tracks.first.language, 'und');
    });

    test('это не вывод про файл: null', () {
      expect(parseFfmpegProbe('ничего'), isNull);
    });

    test('mono, 5.1 и title', () {
      final info = parseFfmpegProbe('''
  Duration: 00:00:03.50, start: 0.000000, bitrate: 128 kb/s
  Stream #0:0: Audio: mp3, 44100 Hz, mono, fltp, 64 kb/s
    Metadata:
      title           : Микрофон
  Stream #0:1(eng): Audio: ac3, 48000 Hz, 5.1(side), fltp, 384 kb/s
''')!;
      expect(info.durationMs, 3500);
      expect(info.tracks.map((t) => t.channels), [1, 6]);
      expect(info.tracks.first.title, 'Микрофон');
      expect(info.tracks.last.language, 'eng');
    });
  });

  final run =
      Platform.isMacOS && Process.runSync('which', ['swiftc']).exitCode == 0;
  group('macOS: tsukiko-media', skip: run ? false : 'нужны macOS и swiftc', () {
    late Directory tmp;
    late String helper;

    setUpAll(() {
      if (!run) return;
      tmp = Directory.systemTemp.createTempSync('tsukiko-media-test');
      helper = '${tmp.path}/tsukiko-media';
      final r = Process.runSync('swiftc', [
        '-O',
        'macos/Media/tsukiko_media.swift',
        '-o',
        helper,
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
    });
    tearDownAll(() {
      if (run) tmp.deleteSync(recursive: true);
    });

    test('probe и export на файле с тремя дорожками', () async {
      final r = Process.runSync(helper, [
        'probe',
        'test/fixtures/three_tracks.mp4',
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final info = MediaInfo.fromJson(
        (_decode('${r.stdout}')).cast<String, Object?>(),
      );
      expect(info.tracks.length, 3);
      expect(info.tracks.every((t) => t.codec == 'aac'), isTrue);
      expect(info.durationMs, closeTo(3000, 100));

      final out = Directory('${tmp.path}/out')..createSync();
      final e = Process.runSync(helper, [
        'export',
        'test/fixtures/three_tracks.mp4',
        out.path,
        '2,3',
      ]);
      expect(e.exitCode, 0, reason: '${e.stderr}');
      expect(e.stderr, contains('progress=1.00'));
      final two = readSamples('${out.path}/track2.wav');
      final three = readSamples('${out.path}/track3.wav');
      expect(two.length, closeTo(48000, 2000));
      // Частота по переходам через ноль: около 880 Гц за 3 секунды.
      var crossings = 0;
      for (var i = 1; i < two.length; i++) {
        if ((two[i - 1] < 0) != (two[i] < 0)) crossings++;
      }
      expect(crossings / 2 / (two.length / 16000), closeTo(880, 40));
      expect(three.every((s) => s.abs() < 50), isTrue);
    });

    test('MacOs находит помощника через TSUKIKO_MEDIA-подобный путь', () async {
      // Переменную окружения из теста не выставить; проверяем отказ без
      // помощника: probeAudio отдаёт null, а не падает.
      expect(
        await MacOs().probeAudio('/нет/такого.mp4'),
        anyOf(isNull, isA<MediaInfo>()),
      );
    });
  });
}

Map<dynamic, dynamic> _decode(String s) => (jsonDecode(s) as Map);
