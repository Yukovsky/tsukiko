import 'dart:async';
import 'dart:io' show Process;
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/logger.dart';
import '../../../core/text.dart' show humanDuration;
import '../../../core/tracks.dart';
import '../../../design/design.dart';
import '../../../l10n/gen/app_localizations.dart';
import '../job.dart';
import '../queue_bloc.dart';
import '../queue_event.dart';
import '../queue_state.dart';
import 'speakers.dart' show speakerColor;

/// Окно выбора дорожек многодорожечного файла (запись OBS: микрофон,
/// Discord, игра). Пока окно открыто, очередь эту запись не берёт.
///
/// Закрылось «Расшифровать»: [TracksChosen]; «Отмена» или Esc:
/// [TracksDismissed]. Если запись сама перестала ждать выбора (дорожки не
/// прочитались, запись убрали), окно закрывается молча.
Future<void> showTracksDialog(BuildContext context, Job job) async {
  final bloc = context.read<QueueBloc>();
  final result = await showMacosSheet<Object>(
    context: context,
    builder: (_) => BlocProvider.value(
      value: bloc,
      child: TracksDialog(path: job.path),
    ),
  );
  if (identical(result, _gone)) return;
  bloc.add(
    result is TrackPlan
        ? TracksChosen(job.path, result)
        : TracksDismissed(job.path),
  );
}

/// Окно закрыто не человеком, а очередью: слать ничего не нужно.
const _gone = Object();

/// Ширина колонки с галкой, кнопкой и именем: волны начинаются за ней,
/// и шкала времени обязана начинаться там же.
const _controlsWidth = 260.0; // design-exempt: колонка управления по макету
const _maxWidth = 820.0; // design-exempt: ширина окна по макету

class TracksDialog extends StatefulWidget {
  const TracksDialog({super.key, required this.path});
  final String path;

  @override
  State<TracksDialog> createState() => _TracksDialogState();
}

class _TracksDialogState extends State<TracksDialog> {
  late TrackPlan _plan;
  late TrackPlan _suggested;
  final _names = <int, TextEditingController>{};

  /// Дорожки, которые человек уже трогал: пришедшая позже схема или
  /// тишина их не перезаписывает.
  final _touched = <int>{};
  bool _modeTouched = false, _rememberTouched = false, _closed = false;

  int _posMs = 0;
  Process? _proc;

  /// Что звучит: номер дорожки или 0 для смеси.
  int? _playing;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    final setup = _setupOf(context.read<QueueBloc>().state);
    _suggested = _plan = setup?.suggested ?? const TrackPlan(tracks: []);
    for (final t in _plan.tracks) {
      _names[t.number] = TextEditingController(text: t.name);
    }
  }

  @override
  void dispose() {
    _stop();
    for (final c in _names.values) {
      c.dispose();
    }
    super.dispose();
  }

  TrackSetup? _setupOf(QueueState s) =>
      s.jobs.where((j) => j.path == widget.path).firstOrNull?.tracks;

  /// Схема или тишина пришли после открытия: нетронутое берёт новые
  /// умолчания.
  void _sync(TrackSetup s) {
    final next = s.suggested;
    if (next == _suggested) return;
    _suggested = next;
    setState(() {
      _plan = _plan.copyWith(
        mode: _modeTouched ? null : next.mode,
        remember: _rememberTouched ? null : next.remember,
        tracks: [
          for (final t in _plan.tracks)
            _touched.contains(t.number)
                ? t
                : next.tracks.where((n) => n.number == t.number).firstOrNull ??
                      t,
        ],
      );
      for (final t in _plan.tracks) {
        if (!_touched.contains(t.number)) _names[t.number]?.text = t.name;
      }
    });
  }

  void _close([Object? result]) {
    if (_closed) return;
    _closed = true;
    _stop();
    Navigator.of(context).pop(result);
  }

  void _edit(int number, TrackChoice Function(TrackChoice) change) {
    _touched.add(number);
    setState(() {
      _plan = _plan.copyWith(
        tracks: [
          for (final t in _plan.tracks) t.number == number ? change(t) : t,
        ],
      );
    });
  }

  TrackPlan get _result => _plan.copyWith(
    tracks: [
      for (final t in _plan.tracks)
        t.copyWith(name: _names[t.number]?.text.trim() ?? t.name),
    ],
  );

  // ── прослушивание ─────────────────────────────────────────────────────────

  void _stop() {
    _tick?.cancel();
    _tick = null;
    _proc?.kill();
    _proc = null;
    _playing = null;
  }

  Future<void> _play(TrackSetup setup, int key, List<int> numbers) async {
    final again = _playing == key;
    setState(_stop);
    if (again || numbers.isEmpty) return;
    final from = _posMs;
    try {
      final p = await playTrackPreview(setup, numbers, from);
      if (p == null) return;
      if (!mounted || _closed) {
        p.kill();
        return;
      }
      final clock = Stopwatch()..start();
      final end = math.min(from + previewMs, setup.info.durationMs);
      setState(() {
        _proc = p;
        _playing = key;
      });
      // Плейхед едет вслед за звуком и встаёт в конце куска.
      _tick = Timer.periodic(const Duration(milliseconds: 100), (_) {
        setState(
          () => _posMs = math.min(from + clock.elapsedMilliseconds, end),
        );
      });
      unawaited(
        p.exitCode.then((_) {
          if (mounted && identical(_proc, p)) setState(_stop);
        }),
      );
    } catch (e, stack) {
      Log.warn('Tracks', 'Preview failed: $e', e, stack);
    }
  }

  void _seek(double share, int durationMs) => setState(() {
    _stop();
    _posMs = (share.clamp(0, 1) * durationMs).round();
  });

  // ── вид ───────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) => BlocConsumer<QueueBloc, QueueState>(
    listenWhen: (was, now) => _setupOf(was) != _setupOf(now),
    listener: (context, s) {
      final setup = _setupOf(s);
      if (setup == null || !setup.pending) return _close(_gone);
      _sync(setup);
    },
    builder: (context, s) {
      final setup = _setupOf(s);
      if (setup == null) return const SizedBox.shrink();
      return CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
        child: Focus(
          autofocus: true,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: _maxWidth),
              child: MacosSheet(
                insetPadding: const EdgeInsets.all(Gap.section),
                child: _body(context, setup),
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget _body(BuildContext context, TrackSetup setup) {
    final l10n = AppLocalizations.of(context);
    final info = setup.info;
    final ready = !setup.analyzing && setup.error == null;
    final count = _plan.enabled.length;
    final mix = _plan.mode == TrackMode.mix;
    return Padding(
      padding: const EdgeInsets.all(Gap.section),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.tracksDialogTitle(info.tracks.length),
            style: Type.stateTitle,
          ),
          const SizedBox(height: Gap.hint),
          Text(
            l10n.tracksDialogSubtitle(
              widget.path.split(RegExp(r'[\\/]')).last,
              humanDuration(info.durationMs),
            ),
            style: Type.control.copyWith(color: Surface.secondaryText(context)),
          ),
          const SizedBox(height: Gap.item),
          Flexible(
            child: SingleChildScrollView(child: _panel(context, setup, ready)),
          ),
          if (setup.error case final error?) ...[
            const SizedBox(height: Gap.inner),
            Text(
              error,
              style: Type.caption.copyWith(color: MacosColors.systemRedColor),
            ),
          ],
          const SizedBox(height: Gap.item),
          Center(
            child: _ModeSwitch(
              mix: mix,
              onChanged: (v) => setState(() {
                _modeTouched = true;
                _plan = _plan.copyWith(
                  mode: v ? TrackMode.mix : TrackMode.separate,
                );
              }),
            ),
          ),
          const SizedBox(height: Gap.item),
          Row(
            children: [
              Expanded(
                child: Check(
                  info.fromObs
                      ? l10n.tracksRememberObs
                      : l10n.tracksRememberSame,
                  _plan.remember,
                  (v) => setState(() {
                    _rememberTouched = true;
                    _plan = _plan.copyWith(remember: v);
                  }),
                ),
              ),
              PushButton(
                controlSize: ControlSize.large,
                secondary: true,
                onPressed: _close,
                child: Text(l10n.buttonCancel),
              ),
              const SizedBox(width: Gap.control),
              PushButton(
                controlSize: ControlSize.large,
                onPressed: ready && count > 0 ? () => _close(_result) : null,
                child: Text(
                  mix ? l10n.tracksConfirmMix : l10n.tracksConfirm(count),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Шкала и дорожки одной панелью; плейхед проходит через всё сразу.
  Widget _panel(BuildContext context, TrackSetup setup, bool ready) {
    final duration = setup.info.durationMs;
    final share = duration == 0 ? 0.0 : _posMs / duration;
    final rows = <Widget>[
      _row(
        _PlayButton(
          playing: _playing == 0,
          onPressed: ready
              ? () => _play(setup, 0, [for (final t in _plan.enabled) t.number])
              : null,
        ),
        _seekable(
          duration,
          SizedBox(
            height: Gap.section + Gap.item,
            child: CustomPaint(
              painter: _RulerPainter(
                durationMs: duration,
                style: DefaultTextStyle.of(context).style
                    .merge(Type.timestamp)
                    .copyWith(color: Surface.secondaryText(context)),
              ),
            ),
          ),
        ),
        trailing: Text(
          '${humanDuration(_posMs)} / ${humanDuration(duration)}',
          style: Type.timestamp,
        ),
      ),
      for (var i = 0; i < setup.info.tracks.length; i++) ...[
        Container(height: 1, color: Surface.hairline(context)),
        _trackRow(context, setup, i, ready),
      ],
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: Surface.hairline(context)),
        borderRadius: BorderRadius.circular(Gap.inner),
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          final waveLeft = Gap.control + _controlsWidth + Gap.item;
          final waveWidth = box.maxWidth - waveLeft - Gap.control;
          return Stack(
            children: [
              Column(children: rows),
              Positioned(
                left: waveLeft + waveWidth * share.clamp(0, 1),
                top: Gap.control,
                bottom: 0,
                child: IgnorePointer(
                  child: Container(
                    width: 1,
                    color: MacosTheme.of(context).primaryColor,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Строка панели: управление слева фиксированной ширины, справа волна.
  Widget _row(Widget lead, Widget wave, {Widget? trailing}) => Padding(
    padding: const EdgeInsets.all(Gap.control),
    child: IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: _controlsWidth,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                lead,
                if (trailing != null) ...[
                  const SizedBox(width: Gap.inner),
                  Padding(
                    padding: const EdgeInsets.only(top: Gap.hint),
                    child: trailing,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: Gap.item),
          Expanded(child: wave),
        ],
      ),
    ),
  );

  Widget _trackRow(
    BuildContext context,
    TrackSetup setup,
    int index,
    bool ready,
  ) {
    final l10n = AppLocalizations.of(context);
    final number = setup.info.tracks[index].number;
    final choice =
        _plan.tracks.where((t) => t.number == number).firstOrNull ??
        TrackChoice(number: number);
    final analysis = index < setup.analysis.length
        ? setup.analysis[index]
        : null;
    final silent = analysis?.silent ?? false;
    final split = _plan.mode == TrackMode.separate && choice.enabled && !silent;
    final playing = _playing == number;
    return _row(
      Expanded(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: Gap.hint),
              child: MacosCheckbox(
                value: choice.enabled,
                onChanged: (v) => _edit(number, (t) => t.copyWith(enabled: v)),
              ),
            ),
            const SizedBox(width: Gap.inner),
            _PlayButton(
              playing: playing,
              onPressed: ready ? () => _play(setup, number, [number]) : null,
            ),
            const SizedBox(width: Gap.inner),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AppTextField(
                    controller: _names[number] ??= TextEditingController(),
                    placeholder: l10n.trackDefaultName(number),
                    onChanged: (_) => _touched.add(number),
                  ),
                  const SizedBox(height: Gap.hint),
                  Text(
                    silent
                        ? '${l10n.trackSubtitle(number)} · ${l10n.trackSilentNote}'
                        : l10n.trackSubtitle(number),
                    style: Type.caption.copyWith(
                      color: Surface.secondaryText(context),
                    ),
                  ),
                  if (split) ...[
                    const SizedBox(height: Gap.inner),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            l10n.trackSplitVoices,
                            style: Type.control,
                          ),
                        ),
                        MacosSwitch(
                          size: ControlSize.small,
                          value: choice.diarize,
                          onChanged: (v) =>
                              _edit(number, (t) => t.copyWith(diarize: v)),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
      _seekable(
        setup.info.durationMs,
        _Wave(
          analysis: analysis,
          color: speakerColor(number - 1),
          dim: !choice.enabled,
          progress: setup.error == null ? setup.progress : null,
        ),
      ),
    );
  }

  /// Щелчок и перетаскивание по шкале или волне ставят плейхед.
  Widget _seekable(int durationMs, Widget child) => Builder(
    builder: (context) {
      // Ширину берём в момент жеста: LayoutBuilder в IntrinsicHeight нельзя.
      void at(Offset p) => _seek(p.dx / context.size!.width, durationMs);
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (d) => at(d.localPosition),
        onHorizontalDragUpdate: (d) => at(d.localPosition),
        child: child,
      );
    },
  );
}

/// Плашка-отметка: «тишина» на волне, «3 дорожки» у записи в очереди.
class TrackBadge extends StatelessWidget {
  const TrackBadge(this.text, {super.key, this.color});
  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final fg = color ?? Surface.secondaryText(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Gap.hint),
      decoration: BoxDecoration(
        border: Border.all(color: fg.withValues(alpha: 0.4)),
        borderRadius: BorderRadius.circular(Gap.hint),
      ),
      child: Text(text, style: Type.caption.copyWith(color: fg)),
    );
  }
}

/// ▶ прослушать 15 секунд с плейхеда; пока звучит, ■ останавливает.
class _PlayButton extends StatelessWidget {
  const _PlayButton({required this.playing, required this.onPressed});
  final bool playing;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return MacosTooltip(
      message: playing ? l10n.trackStopTooltip : l10n.trackPlayTooltip,
      child: PushButton(
        controlSize: ControlSize.regular,
        secondary: true,
        onPressed: onPressed,
        child: MacosIcon(
          playing ? CupertinoIcons.stop_fill : CupertinoIcons.play_fill,
          size: IconSize.button,
          color: Surface.toolbarIcon(context, enabled: onPressed != null),
        ),
      ),
    );
  }
}

/// «По дорожкам | Смешать в одну».
class _ModeSwitch extends StatefulWidget {
  const _ModeSwitch({required this.mix, required this.onChanged});
  final bool mix;
  final ValueChanged<bool> onChanged;

  @override
  State<_ModeSwitch> createState() => _ModeSwitchState();
}

class _ModeSwitchState extends State<_ModeSwitch> {
  late final MacosTabController _tabs =
      MacosTabController(length: 2, initialIndex: widget.mix ? 1 : 0)
        ..addListener(() {
          // Смена извне (пришла схема) не должна звать обратно.
          final mix = _tabs.index == 1;
          if (mix != widget.mix) widget.onChanged(mix);
        });

  @override
  void didUpdateWidget(_ModeSwitch old) {
    super.didUpdateWidget(old);
    _tabs.index = widget.mix ? 1 : 0;
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return MacosSegmentedControl(
      controller: _tabs,
      tabs: [
        MacosTab(label: l10n.tracksModeSeparate),
        MacosTab(label: l10n.tracksModeMix),
      ],
    );
  }
}

/// Волна дорожки: огибающая громкости одним цветом. Пока дорожка
/// готовится, на её месте полоса хода.
class _Wave extends StatelessWidget {
  const _Wave({
    required this.analysis,
    required this.color,
    required this.dim,
    required this.progress,
  });
  final TrackAnalysis? analysis;
  final Color color;
  final bool dim;

  /// Ход подготовки 0..1; null, если подготовка сорвалась.
  final double? progress;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final a = analysis;
    if (a == null) {
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            progress == null
                ? l10n.tracksPreparing
                : l10n.jobDetailTracksPreparing((progress! * 100).round()),
            style: Type.caption.copyWith(color: Surface.secondaryText(context)),
          ),
          const SizedBox(height: Gap.hint),
          ProgressBar(value: ((progress ?? 0) * 100).clamp(0, 100)),
        ],
      );
    }
    final tint = a.silent || dim ? Surface.secondaryText(context) : color;
    return Stack(
      children: [
        Positioned.fill(
          child: CustomPaint(
            painter: _WavePainter(
              envelope: a.silent ? const [] : a.envelope,
              color: tint,
            ),
          ),
        ),
        if (a.silent)
          Positioned(
            top: Gap.hint,
            right: Gap.hint,
            child: TrackBadge(l10n.trackSilentTag),
          ),
      ],
    );
  }
}

class _WavePainter extends CustomPainter {
  const _WavePainter({required this.envelope, required this.color});
  final List<double> envelope;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final r = RRect.fromRectAndRadius(
      Offset.zero & size,
      const Radius.circular(6),
    );
    canvas.drawRRect(r, Paint()..color = color.withValues(alpha: 0.12));
    final mid = size.height / 2;
    final line = Paint()
      ..color = color
      ..strokeWidth = 1.5;
    if (envelope.isEmpty) {
      canvas.drawLine(
        Offset(6, mid),
        Offset(size.width - 6, mid),
        line..color = color.withValues(alpha: 0.5),
      );
      return;
    }
    final room = size.height / 2 - 4;
    for (var x = 2.0; x < size.width - 2; x += 2.5) {
      final i = (x / size.width * envelope.length).floor().clamp(
        0,
        envelope.length - 1,
      );
      final h = math.max(0.75, envelope[i].clamp(0, 1) * room);
      canvas.drawLine(Offset(x, mid - h), Offset(x, mid + h), line);
    }
  }

  @override
  bool shouldRepaint(_WavePainter old) =>
      old.envelope != envelope || old.color != color;
}

/// Шкала времени на всю длину файла: метки через «круглый» шаг.
class _RulerPainter extends CustomPainter {
  const _RulerPainter({required this.durationMs, required this.style});
  final int durationMs;

  /// Стиль меток; его цвет и у делений.
  final TextStyle style;

  static const _steps = [
    1000,
    5000,
    10000,
    30000,
    60000,
    120000,
    300000,
    600000,
    900000,
    1800000,
    3600000,
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (durationMs <= 0) return;
    final step = _steps.firstWhere(
      (s) => durationMs / s <= 7,
      orElse: () => _steps.last,
    );
    final tick = Paint()
      ..color = style.color!
      ..strokeWidth = 1;
    final bottom = size.height;
    double xAt(int ms) => ms / durationMs * size.width;
    for (var t = 0; t <= durationMs; t += step ~/ 5) {
      final major = t % step == 0;
      final x = xAt(t);
      canvas.drawLine(
        Offset(x, bottom - (major ? 8 : 4)),
        Offset(x, bottom),
        tick,
      );
      if (!major) continue;
      final label = TextPainter(
        text: TextSpan(text: humanDuration(t), style: style),
        textDirection: TextDirection.ltr,
      )..layout();
      // Крайние метки не вылезают за шкалу.
      final left = (x - label.width / 2).clamp(0.0, size.width - label.width);
      label.paint(canvas, Offset(left, 0));
    }
  }

  @override
  bool shouldRepaint(_RulerPainter old) =>
      old.durationMs != durationMs || old.style != style;
}
