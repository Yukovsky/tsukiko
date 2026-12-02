import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'dart:async';

import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:tsukiko/core/tracks.dart';
import 'package:tsukiko/features/queue/job.dart';
import 'package:tsukiko/features/queue/queue_bloc.dart';
import 'package:tsukiko/features/queue/queue_event.dart';
import 'package:tsukiko/features/queue/queue_state.dart';
import 'package:tsukiko/features/queue/widgets/tracks_dialog.dart';
import 'package:tsukiko/l10n/gen/app_localizations.dart';
import 'package:tsukiko/platform/os.dart';

/// Процесс прослушивания: помнит, погасили ли его.
class _FakeProcess implements Process {
  bool killed = false;
  final _exit = Completer<int>();

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    if (!_exit.isCompleted) _exit.complete(0);
    return true;
  }

  @override
  Future<int> get exitCode => _exit.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Очередь без логики: помнит, что ей прислали, и отдаёт то состояние,
/// которое задал тест.
class _FakeQueue extends Cubit<QueueState> implements QueueBloc {
  _FakeQueue(super.initial);
  final sent = <QueueEvent>[];

  @override
  void add(QueueEvent event) => sent.add(event);

  void push(QueueState s) => emit(s);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _path = '/tmp/2026-12-01_22-28-33.mp4';

const _info = MediaInfo(
  durationMs: 4023050,
  encoder: 'OBS Studio (32.0.4)',
  tracks: [
    AudioTrack(number: 1, channels: 2),
    AudioTrack(number: 2, channels: 2),
    AudioTrack(number: 3, channels: 2),
  ],
);

List<double> _envelope(int seed) {
  final r = math.Random(seed);
  return [
    for (var i = 0; i < envelopeBuckets; i++)
      (math.sin(i / 9).abs() * 0.6 + r.nextDouble() * 0.4) *
          ((i ~/ 70) % 3 == 2 ? 0.05 : 1),
  ];
}

final _analysis = [
  TrackAnalysis(loudnessDb: -26, silent: false, envelope: _envelope(1)),
  TrackAnalysis(loudnessDb: -30, silent: false, envelope: _envelope(2)),
  const TrackAnalysis(loudnessDb: -91, silent: true, envelope: []),
];

TrackSetup _setup({bool ready = true, TrackPlan? suggested}) => TrackSetup(
  info: _info,
  wavDir: '/tmp/tsukiko-tracks-test',
  analysis: ready ? _analysis : const [null, null, null],
  progress: ready ? 1 : 0.4,
  suggested:
      suggested ??
      TrackPlan(
        tracks: [
          const TrackChoice(number: 1, name: 'Юко, микрофон'),
          const TrackChoice(number: 2, name: 'Discord, участники'),
          TrackChoice(number: 3, name: 'Игра', enabled: !ready),
        ],
      ),
);

QueueState _state(TrackSetup s) =>
    QueueState(jobs: [Job(File(_path), tracks: s)]);

Future<_FakeQueue> _open(
  WidgetTester tester,
  TrackSetup setup, {
  Brightness brightness = Brightness.dark,
  Key? boundary,
}) async {
  tester.view.physicalSize = const Size(1100, 760);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final bloc = _FakeQueue(_state(setup));
  addTearDown(bloc.close);
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: MacosApp(
        debugShowCheckedModeBanner: false,
        // В тестах шрифт по умолчанию Ahem; снимку нужен системный.
        builder: (_, child) => DefaultTextStyle.merge(
          style: const TextStyle(fontFamily: '.AppleSystemUIFont'),
          child: child!,
        ),
        // Как в lib/main.dart: тему строит сам MacosApp, с isMainWindow.
        themeMode: brightness == Brightness.dark
            ? ThemeMode.dark
            : ThemeMode.light,
        locale: const Locale('ru'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: BlocProvider<QueueBloc>.value(
          value: bloc,
          child: Builder(
            builder: (context) => Center(
              child: PushButton(
                controlSize: ControlSize.large,
                onPressed: () => showTracksDialog(
                  context,
                  context.read<QueueBloc>().state.jobs.single,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return bloc;
}

/// Галки дорожек «Включить дорожку N», без «Разделять голоса» и «Запомнить».
final _trackBoxes = find.byWidgetPredicate(
  (w) => w is MacosCheckbox && (w.semanticLabel ?? '').startsWith('Включить'),
);

Finder _button(String text) =>
    find.ancestor(of: find.text(text), matching: find.byType(PushButton));

bool _enabled(WidgetTester tester, String text) =>
    tester.widget<PushButton>(_button(text)).onPressed != null;

void main() {
  testWidgets('строка на дорожку, тихая снята и помечена', (tester) async {
    await _open(tester, _setup());

    expect(find.text('В файле 3 звуковые дорожки'), findsOneWidget);
    final boxes = tester
        .widgetList<MacosCheckbox>(_trackBoxes)
        .map((c) => c.value)
        .toList();
    expect(boxes, [true, true, false]);
    expect(find.text('тишина'), findsOneWidget);
    expect(find.text('Дорожка 3 · почти тишина'), findsOneWidget);
    expect(find.text('Запомнить для записей из OBS'), findsOneWidget);
    expect(_enabled(tester, 'Расшифровать 2 дорожки'), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('пока дорожки готовятся, расшифровать нельзя', (tester) async {
    final bloc = await _open(tester, _setup(ready: false));

    expect(find.text('Готовлю дорожки… 40%'), findsNWidgets(3));
    expect(_enabled(tester, 'Расшифровать 3 дорожки'), isFalse);

    // Тишина досчиталась: нетронутая третья дорожка снимается сама,
    // а тронутую первую очередь не перезаписывает.
    await tester.tap(_trackBoxes.first);
    await tester.pump();
    bloc.push(
      _state(
        _setup(
          suggested: const TrackPlan(
            tracks: [
              TrackChoice(number: 1),
              TrackChoice(number: 2),
              TrackChoice(number: 3, enabled: false),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(_enabled(tester, 'Расшифровать 1 дорожку'), isTrue);
  });

  testWidgets('число в кнопке следует за галками', (tester) async {
    await _open(tester, _setup());

    await tester.tap(_trackBoxes.at(1));
    await tester.pump();
    expect(find.text('Расшифровать 1 дорожку'), findsOneWidget);

    await tester.tap(_trackBoxes.first);
    await tester.pump();
    expect(_enabled(tester, 'Расшифровать 0 дорожек'), isFalse);
  });

  testWidgets('«Смешать в одну» прячет «Разделять голоса»', (tester) async {
    await _open(tester, _setup());
    expect(find.text('Разделять голоса'), findsNWidgets(2));

    await tester.tap(find.text('Смешать в одну'));
    await tester.pump();
    expect(find.text('Разделять голоса'), findsNothing);
    expect(find.text('Смешать и расшифровать'), findsOneWidget);
  });

  testWidgets('«Расшифровать» шлёт выбор человека', (tester) async {
    final bloc = await _open(tester, _setup());

    await tester.enterText(find.byType(MacosTextField).at(1), ' Discord ');
    await tester.tap(find.text('Разделять голоса').at(1));
    await tester.tap(find.text('Запомнить для записей из OBS'));
    await tester.pump();
    await tester.tap(find.text('Расшифровать 2 дорожки'));
    await tester.pumpAndSettle();

    expect(bloc.sent, [
      const TracksChosen(
        _path,
        TrackPlan(
          remember: true,
          tracks: [
            TrackChoice(number: 1, name: 'Юко, микрофон'),
            TrackChoice(number: 2, name: 'Discord', diarize: true),
            TrackChoice(number: 3, name: 'Игра', enabled: false),
          ],
        ),
      ),
    ]);
    expect(find.byType(TracksDialog), findsNothing);
  });

  testWidgets('«Отмена» и Esc шлют TracksDismissed', (tester) async {
    final bloc = await _open(tester, _setup());
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(bloc.sent, [const TracksDismissed(_path)]);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(bloc.sent, [
      const TracksDismissed(_path),
      const TracksDismissed(_path),
    ]);
  });

  testWidgets('запись перестала ждать выбора: окно закрывается молча', (
    tester,
  ) async {
    final bloc = await _open(tester, _setup(ready: false));
    bloc.push(const QueueState());
    await tester.pumpAndSettle();
    expect(find.byType(TracksDialog), findsNothing);
    expect(bloc.sent, isEmpty);
  });

  testWidgets('два быстрых ▶: звучит только последний', (tester) async {
    final asked = <Completer<Process?>>[];
    TracksDialog.preview = (_, _, _) {
      final c = Completer<Process?>();
      asked.add(c);
      return c.future;
    };
    addTearDown(() => TracksDialog.preview = playTrackPreview);
    await _open(tester, _setup());

    final play = find.bySemanticsLabel(RegExp('Прослушать дорожку'));
    await tester.tap(play.at(0));
    await tester.pump();
    await tester.tap(play.at(1));
    await tester.pump();
    final first = _FakeProcess(), second = _FakeProcess();
    asked[0].complete(first);
    asked[1].complete(second);
    await tester.pump();
    expect(first.killed, isTrue, reason: 'устаревший ответ гасится сразу');
    expect(second.killed, isFalse);

    // Закрытие окна гасит и то, что звучит.
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(second.killed, isTrue);
  });

  testWidgets('Return подтверждает, стрелки двигают плейхед', (tester) async {
    final bloc = await _open(tester, _setup());
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(find.text('0:15 / 1:07:03'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(find.text('0:00 / 1:07:03'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(bloc.sent.single, isA<TracksChosen>());
  });

  testWidgets('сбой подготовки: понятная причина, без полосы хода', (
    tester,
  ) async {
    final setup = TrackSetup(
      info: _info,
      wavDir: '/tmp/x',
      analysis: const [null, null, null],
      progress: 0.4,
      error: 'StateError: ffmpeg exited 1\n  at line 2',
      suggested: const TrackPlan(tracks: [TrackChoice(number: 1)]),
    );
    final bloc = await _open(tester, setup);
    expect(
      find.text('Не удалось подготовить дорожки: StateError: ffmpeg exited 1'),
      findsOneWidget,
    );
    expect(find.textContaining('Готовлю'), findsNothing);
    expect(find.byType(ProgressBar), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(bloc.sent, isEmpty, reason: 'Return при неактивной кнопке молчит');
  });

  // Снимок окна для глаз: TSUKIKO_RENDER=<папка> flutter test …
  final out = Platform.environment['TSUKIKO_RENDER'];
  for (final b in Brightness.values) {
    testWidgets('снимок окна, ${b.name}', skip: out == null, (tester) async {
      await tester.runAsync(_loadFonts);
      // Цвет акцента macos_ui спрашивает у AppKit; в тесте отвечаем синим.
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('appkit_ui_element_colors'),
        (_) async => {'hueComponent': 0.58},
      );
      final key = GlobalKey();
      await _open(tester, _setup(), brightness: b, boundary: key);
      final render =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final bytes = await tester.runAsync(() async {
        final image = await render.toImage(pixelRatio: 2);
        return image.toByteData(format: ui.ImageByteFormat.png);
      });
      File(
        '$out/tracks_dialog_${b.name}.png',
      ).writeAsBytesSync(bytes!.buffer.asUint8List());
    });
  }
}

/// Системный шрифт и значки вместо квадратиков Ahem.
Future<void> _loadFonts() async {
  Future<void> load(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    final bytes = f.readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.view(bytes.buffer)))).load();
  }

  await load('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  final home = Platform.environment['HOME'];
  await load(
    'packages/cupertino_icons/CupertinoIcons',
    '$home/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf',
  );
}
