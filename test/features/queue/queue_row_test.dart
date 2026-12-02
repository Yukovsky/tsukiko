import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:tsukiko/core/tracks.dart';
import 'package:tsukiko/features/queue/job.dart';
import 'package:tsukiko/features/queue/widgets/queue_row.dart';
import 'package:tsukiko/l10n/gen/app_localizations.dart';
import 'package:tsukiko/platform/os.dart';

void main() {
  testWidgets('дата и время записи получают вторую строку в узкой очереди',
      (tester) async {
    const name = 'Диктовка 2026-09-09 10-42-37.wav';
    final job = Job(File('/tmp/$name'));

    await tester.pumpWidget(MacosApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: SizedBox(
        width: 248,
        child: QueueRow(
          job: job,
          selected: false,
          lead: true,
          customised: false,
          onTap: () {},
        ),
      ),
    ));

    final title = tester.widget<Text>(find.text(name));
    expect(title.maxLines, 2);
    expect(title.softWrap, isTrue);
    expect(
        find.byWidgetPredicate(
            (widget) => widget is MacosTooltip && widget.message == name),
        findsOneWidget,
        reason: 'даже очень длинное имя должно читаться целиком');
    expect(tester.takeException(), isNull);
  });

  testWidgets('у многодорожечной записи плашка с числом дорожек', (
    tester,
  ) async {
    const info = MediaInfo(
      durationMs: 1000,
      tracks: [
        AudioTrack(number: 1, channels: 2),
        AudioTrack(number: 2, channels: 2),
        AudioTrack(number: 3, channels: 2),
      ],
    );
    const waiting = TrackSetup(
      info: info,
      wavDir: '/tmp/x',
      analysis: [null, null, null],
      suggested: TrackPlan(tracks: []),
    );
    Future<void> show(Job job) => tester.pumpWidget(MacosApp(
      locale: const Locale('ru'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: SizedBox(
        width: 248,
        child: QueueRow(
          job: job,
          selected: false,
          lead: true,
          customised: false,
          onTap: () {},
        ),
      ),
    ));

    await show(Job(File('/tmp/obs.mp4'), tracks: waiting));
    expect(find.text('3 дорожки'), findsOneWidget);

    await show(Job(
      File('/tmp/obs.mp4'),
      tracks: waiting.copyWith(
        plan: const TrackPlan(tracks: [
          TrackChoice(number: 1),
          TrackChoice(number: 2),
          TrackChoice(number: 3, enabled: false),
        ]),
      ),
    ));
    expect(find.text('2 дорожки'), findsOneWidget);

    await show(Job(File('/tmp/plain.m4a')));
    expect(find.textContaining('дорож'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
