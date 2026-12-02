import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:tsukiko/core/transcript.dart';
import 'package:tsukiko/features/queue/widgets/tracks_section.dart';
import 'package:tsukiko/l10n/gen/app_localizations.dart';

const _t = Transcript(
  'ru',
  [
    Segment(0, 1000, 'ну давайте', speaker: 't1', track: 1),
    Segment(1000, 2000, 'да', speaker: 't2:S1', track: 2),
    Segment(2000, 3000, 'понял', speaker: 't1', track: 1),
  ],
  speakers: [
    SpeakerInfo(id: 't1', name: 'Юко', colorIndex: 0),
    SpeakerInfo(id: 't2:S1', name: 'S1', colorIndex: 1),
  ],
  tracks: [TranscriptTrack(1, 'Юко'), TranscriptTrack(2, 'Discord')],
);

Widget _app(Widget child) => MacosApp(
  locale: const Locale('ru'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: SizedBox(width: 280, child: child),
);

Finder _icon(IconData icon) =>
    find.byWidgetPredicate((w) => w is MacosIcon && w.icon == icon);

void main() {
  testWidgets('строка на дорожку; Enter переименовывает', (tester) async {
    final renamed = <(int, String)>[];
    await tester.pumpWidget(
      _app(
        TracksSection(
          transcript: _t,
          hidden: const {},
          onRename: (n, name) => renamed.add((n, name)),
          onToggleHidden: (_) {},
        ),
      ),
    );
    expect(find.text('ДОРОЖКИ'), findsOneWidget);
    expect(find.byType(MacosTextField), findsNWidgets(2));
    expect(
      find.bySemanticsLabel(RegExp('Скрыть реплики дорожки Discord')),
      findsOneWidget,
    );

    await tester.enterText(
      find.byType(MacosTextField).last,
      ' Discord, участники ',
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(renamed, [(2, 'Discord, участники')]);

    // Родитель сохранил новое имя: поле то же, текст не сбрасывается.
    final field = tester.state(find.byType(MacosTextField).last);
    await tester.pumpWidget(
      _app(
        TracksSection(
          transcript: _t.copyWith(
            tracks: const [
              TranscriptTrack(1, 'Юко'),
              TranscriptTrack(2, 'Discord, участники'),
            ],
          ),
          hidden: const {},
          onRename: (n, name) => renamed.add((n, name)),
          onToggleHidden: (_) {},
        ),
      ),
    );
    expect(tester.state(find.byType(MacosTextField).last), same(field));
    expect(renamed, hasLength(1));

    // Пустое имя не сохраняется: поле возвращает прежнее.
    await tester.enterText(find.byType(MacosTextField).first, '  ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(renamed, hasLength(1));
  });

  testWidgets('глаз прячет реплики дорожки', (tester) async {
    var hidden = <int>{};
    await tester.pumpWidget(
      _app(
        StatefulBuilder(
          builder: (context, setState) => TracksSection(
            transcript: _t,
            hidden: hidden,
            onRename: (_, _) {},
            onToggleHidden: (n) => setState(() => hidden = {...hidden, n}),
          ),
        ),
      ),
    );
    await tester.tap(_icon(CupertinoIcons.eye).first);
    await tester.pump();
    expect(hidden, {1});
    expect(_icon(CupertinoIcons.eye_slash), findsOneWidget);

    final left = visibleSegments(_t.segments, hidden: hidden);
    expect(left.map((s) => s.text), ['да']);
    expect(visibleSegments(_t.segments, query: 'да').map((s) => s.text), [
      'ну давайте',
      'да',
    ]);
  });
}
