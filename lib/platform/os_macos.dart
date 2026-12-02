import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'os.dart';

/// macOS: как здесь устроено всё, что описано в `os.dart`.
///
/// Ничего, кроме этого файла, про `ps`, `pgrep`, `lsof`, `afconvert`,
/// `open` и `~/Library` знать не должно.
class MacOs implements Os {
  @override
  String get platformId => 'macos';

  @override
  String get home => Platform.environment['HOME'] ?? '/';

  @override
  String get supportDir => join(home, 'Library/Application Support', bundleId);

  @override
  String get defaultLibraryPath => join(home, 'Documents', appName);

  @override
  String get documentsDir => join(home, 'Documents');

  /// Общесистемный кеш whisper.cpp: туда модели кладут его собственные
  /// скрипты, и человек мог скачать модель мимо нас.
  @override
  List<String> get sharedModelDirs => [
        join(home, '.cache/whisper'),
        join(home, 'Library/Caches/NeMoSpeech/models'),
      ];

  @override
  String get modelsDir => join(supportDir, 'models');

  @override
  String join(String a, [String? b, String? c]) => [a, ?b, ?c].join('/');

  @override
  String basename(String path) {
    final at = path.lastIndexOf('/');
    return at < 0 ? path : path.substring(at + 1);
  }

  @override
  String dirname(String path) {
    final at = path.lastIndexOf('/');
    return at <= 0 ? path : path.substring(0, at);
  }

  // ── чем считать ───────────────────────────────────────────────────────────

  /// Homebrew на Apple Silicon и на Intel кладёт бинарники в разные места,
  /// а собранный вручную whisper.cpp — куда угодно. Поэтому сначала PATH:
  /// раньше проверялись только два жёстко записанных пути, и у человека
  /// со своей сборкой приложение говорило «whisper-cli не найден».
  @override
  String? findExecutable(String name) {
    for (final dir in [
      ...?Platform.environment['PATH']?.split(':'),
      '/opt/homebrew/bin',
      '/usr/local/bin',
    ]) {
      if (dir.isEmpty) continue;
      final path = join(dir, name);
      if (File(path).existsSync()) return path;
    }
    return null;
  }

  /// .../tsukiko.app/Contents/MacOS/tsukiko → .../Contents/Helpers.
  /// Helpers — то место, куда macOS велит класть вложенные программы:
  /// они подписываются вместе с приложением, и по правилам подписи
  /// ничего, кроме них, там лежать не должно.
  @override
  String get engineDir =>
      join(dirname(dirname(Platform.resolvedExecutable)), 'Helpers');

  @override
  ({List<String> mods, List<String> keys}) get defaultHold =>
      (mods: const ['fn', 'ctrl'], keys: const []);

  @override
  ({List<String> mods, List<String> keys}) get defaultToggle =>
      (mods: const ['fn'], keys: const ['space']);

  /// Сборка одна на все машины: Metal есть на каждом Mac, а универсальный
  /// бинарник покрывает и Apple Silicon, и Intel. Выбирать не из чего.
  @override
  List<String> engineNames(String base) =>
      base == 'nemo-speech' ? [join('nemo', 'bin', base)] : [base];

  /// Metal на Mac один, и выбирать устройство не из чего.
  @override
  Future<Map<String, String>?> engineEnvironment() async => null;

  /// На macOS за сиротами следит подметание по меткам (`sweepOurServers`).
  @override
  void bindToApp(int pid) {}

  /// Ничего не делаем: `execve` берёт байты довода как есть, и UTF-8
  /// доезжает до чужой программы целым. Преобразовывать здесь нечего.
  @override
  String processPath(String path) => path;

  // ── чем система рисует и что она спрашивает ───────────────────────────────

  @override
  bool get hasWindowMaterial => true;

  @override
  bool get hasSystemMenuBar => true;

  @override
  bool get needsAccessibilityPermission => true;

  // ── как система называет свои вещи ────────────────────────────────────────

  @override
  Future<void> openUrl(String url) async {
    await Process.run('open', [url]);
  }

  @override
  String get fileManagerName => 'Finder';

  static const _modSymbols = {
    'fn': 'fn',
    'ctrl': '⌃',
    'leftctrl': 'L⌃',
    'rightctrl': 'R⌃',
    'opt': '⌥',
    'leftopt': 'L⌥',
    'rightopt': 'R⌥',
    'shift': '⇧',
    'leftshift': 'L⇧',
    'rightshift': 'R⇧',
    'cmd': '⌘',
    'leftcmd': 'L⌘',
    'rightcmd': 'R⌘',
  };

  /// Порядок значков в macOS закреплён: ⌃⌥⇧⌘, и никак иначе.
  static const _modOrder = [
    'fn',
    'leftctrl', 'rightctrl', 'ctrl',
    'leftopt', 'rightopt', 'opt',
    'leftshift', 'rightshift', 'shift',
    'leftcmd', 'rightcmd', 'cmd',
  ];

  @override
  String modifierLabel(String mod) => _modSymbols[mod.toLowerCase()] ?? mod;

  @override
  String get appIconAreaName => 'Dock';

  @override
  String get settingsShortcut => '⌘,';

  @override
  String shortcutLabel(List<String> mods, [List<String> keys = const []]) {
    // Порядок наводим сами: захват сочетания приходит множеством, у него
    // порядка нет вовсе, и подпись могла прочитаться как «⌘ + fn».
    final ordered = [
      ..._modOrder.where(mods.contains),
      ...mods.where((m) => !_modOrder.contains(m)),
    ];
    return [...ordered.map(modifierLabel), ...keys].join(' + ');
  }

  /// Клавиши, у которых в меню macOS свой значок вместо имени.
  static const _keySymbols = {
    'backspace': '⌫',
    'delete': '⌫',
    'enter': '↩',
    'return': '↩',
    'escape': '⎋',
    'tab': '⇥',
    'space': '␣',
  };

  @override
  String menuShortcut(List<String> mods, [String key = '']) {
    final ordered = [
      ..._modOrder.where(mods.contains),
      ...mods.where((m) => !_modOrder.contains(m)),
    ];
    return [
      ...ordered.map(modifierLabel),
      if (key.isNotEmpty) _keyLabel(key),
    ].join();
  }

  String _keyLabel(String key) =>
      _keySymbols[key.toLowerCase()] ??
      (key.length == 1 ? key.toUpperCase() : key);

  // ── звук ──────────────────────────────────────────────────────────────────

  /// Помощник `tsukiko-media` (macos/Media): AVFoundation умеет выбрать
  /// дорожку, afconvert нет. Нет помощника: null, и работаем по-старому.
  String? get _mediaHelper {
    final env = Platform.environment['TSUKIKO_MEDIA'];
    for (final p in [
      if (env != null && env.isNotEmpty) env,
      join(engineDir, 'tsukiko-media'),
      findExecutable('tsukiko-media'),
    ]) {
      if (p != null && File(p).existsSync()) return p;
    }
    return null;
  }

  @override
  Future<MediaInfo?> probeAudio(String src) async {
    final helper = _mediaHelper;
    if (helper == null) return null;
    try {
      final r = await Process.run(helper, ['probe', src]);
      if (r.exitCode != 0) return null;
      return MediaInfo.fromJson(
        (jsonDecode('${r.stdout}') as Map).cast<String, Object?>(),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> exportTracks(
    String src,
    List<int> numbers,
    String dir, {
    void Function(double share)? onProgress,
    void Function(Process process)? onProcess,
  }) async {
    final helper = _mediaHelper;
    if (helper == null) throw StateError('tsukiko-media не найден');
    final proc = await Process.start(helper, [
      'export',
      src,
      dir,
      numbers.join(','),
    ]);
    onProcess?.call(proc);
    unawaited(proc.stdout.drain<void>());
    final log = StringBuffer();
    await for (final line
        in proc.stderr.transform(utf8.decoder).transform(const LineSplitter())) {
      final p = RegExp(r'^progress=([\d.]+)').firstMatch(line);
      if (p != null) {
        onProgress?.call((double.tryParse(p[1]!) ?? 0).clamp(0.0, 1.0));
      } else {
        log.writeln(line);
      }
    }
    final code = await proc.exitCode;
    if (code != 0) {
      throw StateError('tsukiko-media не выложил дорожки ($code): ${log.toString().trim()}');
    }
  }

  @override
  Future<Process> playWav(String wav) => Process.start('/usr/bin/afplay', [wav]);

  /// Штатный afconvert, ffmpeg не нужен. whisper-cli сам читает только
  /// wav/mp3/ogg-vorbis/flac и падает на opus, поэтому перекладываем всегда.
  @override
  Future<String> toWav(String src, String dst) async {
    try {
      final r = await Process.run(
          'afconvert', ['-f', 'WAVE', '-d', 'LEI16@16000', '-c', '1', src, dst]);
      if (r.exitCode != 0 || !File(dst).existsSync()) {
        throw StateError('afconvert не преобразовал аудио: ${r.stderr}');
      }
      plainPcmTag(dst);
      return dst;
    } catch (error) {
      throw StateError('Не удалось подготовить звук из $src: $error');
    }
  }

  // ── процессы ──────────────────────────────────────────────────────────────

  @override
  bool isAlive(int pid) {
    try {
      final r = Process.runSync('ps', ['-o', 'pid=', '-p', '$pid']);
      return (r.stdout as String).trim().isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  @override
  void signal(int pid, {bool force = false}) {
    try {
      Process.killPid(
          pid, force ? ProcessSignal.sigkill : ProcessSignal.sigterm);
    } catch (_) {}
  }

  static final _listingLine = RegExp(r'^\s*(\d+)\s+(\d+)\s+(.*)$');

  @override
  Future<List<ProcListing>> listProcesses() async {
    try {
      final ps = await Process.run('ps', ['-axo', 'pid=,rss=,args=']);
      final out = <ProcListing>[];
      for (final line in (ps.stdout as String).split('\n')) {
        final m = _listingLine.firstMatch(line);
        if (m == null) continue;
        out.add((
          pid: int.parse(m.group(1)!),
          rssKb: int.parse(m.group(2)!),
          args: m.group(3)!,
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// `ps -o rss` занижает всё, что пришло через mmap, а модель приходит
  /// именно так; Мониторинг системы показывает phys_footprint, и в панели
  /// должно стоять то же число.
  @override
  Future<int> footprintMb(int pid) async {
    try {
      final r = await Process.run('footprint', ['-p', '$pid']);
      final m =
          RegExp(r'phys_footprint:\s*(\d+)\s*MB').firstMatch(r.stdout as String);
      if (m != null) return int.parse(m.group(1)!);
    } catch (_) {}
    return 0;
  }

  // ── система ───────────────────────────────────────────────────────────────

  /// Папку открываем, файл — показываем в папке и выделяем. Раньше и то
  /// и другое шло через `open`, и щелчок по файлу запускал его в проигрывателе.
  @override
  Future<bool> reveal(String path) async {
    try {
      final type = FileSystemEntity.typeSync(path);
      if (type == FileSystemEntityType.notFound) return false;
      await Process.run(
          'open', type == FileSystemEntityType.directory ? [path] : ['-R', path]);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  void onTerminate(void Function() onSignal) {
    ProcessSignal.sigterm.watch().listen((_) => onSignal());
    ProcessSignal.sigint.watch().listen((_) => onSignal());
  }
}

/// «69:20.60», «1:02:03.4», «2-03:04:05» → секунды.
///
/// Формат поля TIME в выводе `ps` — то есть вещь юниксовая, и живёт она
/// здесь, а не в общем коде.
double? cpuSeconds(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return null;
  var days = 0;
  final dash = text.indexOf('-');
  if (dash > 0) {
    days = int.tryParse(text.substring(0, dash)) ?? 0;
    text = text.substring(dash + 1);
  }
  final parts = text.split(':');
  var total = double.tryParse(parts.last);
  if (total == null) return null;
  if (parts.length > 1) total += (int.tryParse(parts[parts.length - 2]) ?? 0) * 60;
  if (parts.length > 2) total += (int.tryParse(parts[parts.length - 3]) ?? 0) * 3600;
  return total + days * 86400;
}

/// afconvert из Opus (голосовые Telegram) пишет WAVE_FORMAT_EXTENSIBLE:
/// внутри тот же 16-битный PCM, но метка формата 0xFFFE. whisper её
/// читает, а `nemo-speech diarize` — нет («unsupported WAV encoding»),
/// и голоса не размечались. Флаги раскладки каналов afconvert не
/// помогают, поэтому меняем метку на 1 прямо в файле: блок fmt остаётся
/// в 40 байт, лишний хвост читатели пропускают по его длине.
void plainPcmTag(String path) {
  final file = File(path).openSync(mode: FileMode.append);
  try {
    file.setPositionSync(0);
    final head = file.readSync(46);
    if (head.length < 46) return;
    final fmt = String.fromCharCodes(head.sublist(12, 16));
    final extensible = head[20] == 0xFE && head[21] == 0xFF;
    // Первые байты GUID подформата: 1 — обычный PCM.
    final pcm = head[44] == 1 && head[45] == 0;
    if (fmt != 'fmt ' || !extensible || !pcm) return;
    file.setPositionSync(20);
    file.writeFromSync(const [1, 0]);
  } finally {
    file.closeSync();
  }
}
