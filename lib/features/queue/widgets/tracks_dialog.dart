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
import 'chrome.dart' show EngineErrorBox;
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

/// Галка дорожки: размер MacosCheckbox по умолчанию, задан явно, чтобы
/// подпись под полем вставала ровно под ним.
const _checkSize = 14.0; // design-exempt: размер MacosCheckbox по умолчанию

/// ▶: значок кнопочной ступени и зона нажатия вокруг него.
const _playSize = IconSize.button + Gap.inner;

/// Отступ подписи и переключателя: галка, ▶ и промежутки за ними.
const _fieldIndent = _checkSize + Gap.inner + _playSize + Gap.inner;

/// Высота шкалы: строка меток и деления под ней.
/// Высота шкалы: строка меток и деления под ней.
const _rulerHeight = Gap.item + Gap.inner;
const _tickHeight = Gap.hint;

/// Волна: строка текста с запасом, не во всю высоту строки дорожки.
const _waveHeight = Gap.section + Gap.inner;

/// Карточка панели: как блок чтения в листе «Свой голос» и баннер
/// инспектора.
const _cardRadius = Gap.inner;

/// Стрелки двигают плейхед на длину одного прослушивания.
const _seekStepMs = previewMs;

class TracksDialog extends StatefulWidget {
  const TracksDialog({super.key, required this.path});
  final String path;

  /// Прослушивание; тесты подменяют, чтобы не звать системный плеер.
  @visibleForTesting
  static Future<Process?> Function(TrackSetup, List<int>, int) preview =
      playTrackPreview;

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

  /// Номер текущего запуска прослушивания. Ответ, пришедший после нового
  /// нажатия или остановки, устарел: его процесс сразу гасится.
  int _playRun = 0;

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
    _playRun++;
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
    // Кнопка сразу показывает ■: второе нажатие до ответа остановит, а не
    // запустит второй процесс.
    setState(() => _playing = key);
    final run = _playRun;
    final from = _posMs;
    try {
      final p = await TracksDialog.preview(setup, numbers, from);
      if (p == null) {
        if (mounted && run == _playRun) setState(_stop);
        return;
      }
      if (!mounted || _closed || run != _playRun) {
        p.kill();
        return;
      }
      final clock = Stopwatch()..start();
      final end = math.min(from + previewMs, setup.info.durationMs);
      setState(() => _proc = p);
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
      if (mounted && run == _playRun) setState(_stop);
    }
  }

  void _seek(double share, int durationMs) =>
      _seekTo((share.clamp(0, 1) * durationMs).round(), durationMs);

  void _seekTo(int ms, int durationMs) => setState(() {
    _stop();
    _posMs = ms.clamp(0, durationMs);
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
      final duration = setup.info.durationMs;
      return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): _close,
          // Return, как у кнопки по умолчанию в окнах macOS.
          const SingleActivator(LogicalKeyboardKey.enter): _confirm,
          const SingleActivator(LogicalKeyboardKey.numpadEnter): _confirm,
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
              _seekTo(_posMs - _seekStepMs, duration),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
              _seekTo(_posMs + _seekStepMs, duration),
        },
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

  /// «Расшифровать» доступна: дорожки готовы и хоть одна включена.
  bool _canConfirm(TrackSetup s) =>
      !s.analyzing && s.error == null && _plan.enabled.isNotEmpty;

  void _confirm() {
    final setup = _setupOf(context.read<QueueBloc>().state);
    if (setup != null && _canConfirm(setup)) _close(_result);
  }

  /// Первая строка причины, без хвоста стека и путей на полэкрана.
  static String _reason(String error) {
    final line = error
        .split('\n')
        .map((l) => l.trim())
        .firstWhere((l) => l.isNotEmpty, orElse: () => error.trim());
    const max = 120;
    return line.length <= max ? line : '${line.substring(0, max)}…';
  }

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
            style: Type.emptyTitle,
          ),
          const SizedBox(height: Gap.hint),
          Text(
            l10n.tracksDialogSubtitle(
              widget.path.split(RegExp(r'[\\/]')).last,
              humanDuration(info.durationMs),
            ),
            style: Type.caption.copyWith(color: Surface.secondaryText(context)),
          ),
          const SizedBox(height: Gap.item),
          // Пояснение тем же стилем, что текст листа «Свой голос».
          Text(l10n.tracksDialogBody, style: Type.control),
          const SizedBox(height: Gap.item),
          Flexible(
            child: SingleChildScrollView(child: _panel(context, setup, ready)),
          ),
          if (setup.error case final error?) ...[
            const SizedBox(height: Gap.inner),
            EngineErrorBox(text: l10n.tracksPrepareFailed(_reason(error))),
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
          // Перед подвалом шаг раздела, как в остальных листах.
          const SizedBox(height: Gap.section),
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
                onPressed: _canConfirm(setup) ? _confirm : null,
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
          label: AppLocalizations.of(context).tracksPlayAllLabel,
          onPressed: ready
              ? () => _play(setup, 0, [for (final t in _plan.enabled) t.number])
              : null,
        ),
        _seekable(
          duration,
          Semantics(
            slider: true,
            label: AppLocalizations.of(context).tracksPositionLabel,
            value: humanDuration(_posMs),
            increasedValue: humanDuration(
              math.min(_posMs + _seekStepMs, duration),
            ),
            decreasedValue: humanDuration(math.max(_posMs - _seekStepMs, 0)),
            onIncrease: () => _seekTo(_posMs + _seekStepMs, duration),
            onDecrease: () => _seekTo(_posMs - _seekStepMs, duration),
            child: SizedBox(
              height: _rulerHeight,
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
        ),
        trailing: Text(
          '${humanDuration(_posMs)} / ${humanDuration(duration)}',
          style: Type.timestamp,
        ),
      ),
      for (var i = 0; i < setup.info.tracks.length; i++) ...[
        Container(
          height: 1,
          margin: const EdgeInsets.symmetric(horizontal: Gap.control),
          color: Surface.hairline(context),
        ),
        _trackRow(context, setup, i, ready),
      ],
    ];
    // Подложка без рамки, как у блоков в листах и в инспекторе.
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Surface.hover(context),
        borderRadius: BorderRadius.circular(_cardRadius),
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
                // Линия начинается у делений: метки над ней читаются.
                top: Gap.control + _rulerHeight - _tickHeight,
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
    final name = _names[number] ??= TextEditingController();
    return _row(
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                MacosCheckbox(
                  size: _checkSize,
                  semanticLabel: l10n.trackEnableLabel(number),
                  value: choice.enabled,
                  onChanged: (v) =>
                      _edit(number, (t) => t.copyWith(enabled: v)),
                ),
                const SizedBox(width: Gap.inner),
                _PlayButton(
                  playing: playing,
                  label: l10n.trackPlayLabel(
                    name.text.trim().isEmpty
                        ? l10n.trackDefaultName(number)
                        : name.text.trim(),
                  ),
                  onPressed: ready
                      ? () => _play(setup, number, [number])
                      : null,
                ),
                const SizedBox(width: Gap.inner),
                // То же поле, что в настройках; на подложке карточки оно
                // читается и в тёмной теме.
                Expanded(
                  child: AppTextField(
                    controller: name,
                    placeholder: l10n.trackDefaultName(number),
                    onChanged: (_) => _touched.add(number),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(left: _fieldIndent),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: Gap.hint),
                  Text(
                    silent
                        ? '${l10n.trackSubtitle(number)} · ${l10n.trackSilentNote}'
                        : l10n.trackSubtitle(number),
                    style: Type.caption.copyWith(
                      color: Surface.secondaryText(context),
                    ),
                  ),
                  // Галка с подписью, как настройки в инспекторе; стоит
                  // ровно под полем имени.
                  if (split) ...[
                    const SizedBox(height: Gap.hint),
                    Check(
                      l10n.trackSplitVoices,
                      choice.diarize,
                      (v) => _edit(number, (t) => t.copyWith(diarize: v)),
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
          height: _waveHeight,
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
  const _PlayButton({
    required this.playing,
    required this.label,
    required this.onPressed,
  });
  final bool playing;

  /// Что прозвучит, для VoiceOver: подсказка «15 секунд» этого не говорит.
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return MacosTooltip(
      message: playing ? l10n.trackStopTooltip : l10n.trackPlayTooltip,
      // Значок-кнопка без подложки, как в строках голосов инспектора;
      // подсветка только под указателем.
      child: MacosIconButton(
        semanticLabel: playing ? l10n.trackStopTooltip : label,
        hoverColor: Surface.hover(context),
        borderRadius: BorderRadius.circular(Gap.hint),
        boxConstraints: const BoxConstraints.tightFor(
          width: _playSize,
          height: _playSize,
        ),
        padding: EdgeInsets.zero,
        onPressed: onPressed,
        icon: MacosIcon(
          playing ? CupertinoIcons.stop_fill : CupertinoIcons.play_fill,
          size: IconSize.button,
          // Вторичным цветом, как значки строк инспектора: в списке из
          // нескольких ▶ полный чёрный тянул на себя взгляд.
          color: playing
              ? MacosTheme.of(context).primaryColor
              : onPressed == null
              ? Surface.toolbarIcon(context, enabled: false)
              : Surface.secondaryText(context),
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
    // Подписи сегментов берут шрифт окружения: ставим тот же кегль, что
    // у остальных элементов управления.
    return DefaultTextStyle.merge(
      style: Type.control,
      child: MacosSegmentedControl(
        controller: _tabs,
        tabs: [
          MacosTab(label: l10n.tracksModeSeparate),
          MacosTab(label: l10n.tracksModeMix),
        ],
      ),
    );
  }
}

/// Волна дорожки: огибающая громкости одним цветом. Пока дорожка
/// готовится, на её месте полоса хода.
class _Wave extends StatelessWidget {
  const _Wave({
    required this.height,
    required this.analysis,
    required this.color,
    required this.dim,
    required this.progress,
  });
  final double height;
  final TrackAnalysis? analysis;
  final Color color;
  final bool dim;

  /// Ход подготовки 0..1; null, если подготовка сорвалась (тогда ни
  /// полосы, ни «Готовлю дорожки…»).
  final double? progress;

  @override
  Widget build(BuildContext context) => Center(
    child: SizedBox(height: height, child: _content(context)),
  );

  Widget _content(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final a = analysis;
    if (a == null && progress == null) {
      // Подготовка сорвалась: причина под панелью, здесь спокойная полоса.
      return SizedBox.expand(
        child: CustomPaint(
          painter: _WavePainter(
            envelope: const [],
            color: Surface.secondaryText(context),
          ),
        ),
      );
    }
    if (a == null) {
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.jobDetailTracksPreparing((progress! * 100).round()),
            style: Type.caption.copyWith(color: Surface.secondaryText(context)),
          ),
          const SizedBox(height: Gap.hint),
          ProgressBar(value: (progress! * 100).clamp(0, 100)),
        ],
      );
    }
    // Цвет голоса приглушён: волна подсказывает, где речь, и не спорит
    // с текстом и кнопками окна.
    final tint = a.silent || dim
        ? Surface.secondaryText(context)
        : color.withValues(alpha: 0.7);
    final wave = SizedBox.expand(
      child: CustomPaint(
        painter: _WavePainter(
          envelope: a.silent ? const [] : a.envelope,
          color: tint,
        ),
      ),
    );
    if (!a.silent) return wave;
    // Тишина: черта и отметка рядом, черта под отметку не заходит.
    return Row(
      children: [
        Expanded(child: wave),
        const SizedBox(width: Gap.inner),
        TrackBadge(l10n.trackSilentTag),
      ],
    );
  }
}

class _WavePainter extends CustomPainter {
  const _WavePainter({required this.envelope, required this.color});
  final List<double> envelope;
  final Color color;

  // Внутри CustomPainter числа рисунка свои: это штрихи волны, не вёрстка.
  static const _stroke = 1.0; // design-exempt: волосяной штрих волны
  static const _pitch = 2.0; // design-exempt: шаг штрихов волны
  static const _minHalf = 0.5; // design-exempt: тишина видна тонкой чертой

  @override
  void paint(Canvas canvas, Size size) {
    final mid = size.height / 2;
    final line = Paint()
      ..color = color
      ..strokeWidth = _stroke;
    if (envelope.isEmpty) {
      canvas.drawLine(
        Offset(0, mid),
        Offset(size.width, mid),
        line..color = color.withValues(alpha: 0.4),
      );
      return;
    }
    final room = size.height / 2;
    for (var x = 0.0; x < size.width; x += _pitch) {
      final i = (x / size.width * envelope.length).floor().clamp(
        0,
        envelope.length - 1,
      );
      final h = math.max(_minHalf, envelope[i].clamp(0, 1) * room);
      canvas.drawLine(Offset(x, mid - h), Offset(x, mid + h), line);
    }
  }

  @override
  bool shouldRepaint(_WavePainter old) =>
      old.envelope != envelope || old.color != color;
}

/// Шкала времени на всю длину файла: метки через «круглый» шаг и метка
/// конца, как на макете.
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

  /// Не больше стольких меток на шкалу, иначе они слипаются.
  static const _maxLabels = 7;

  @override
  void paint(Canvas canvas, Size size) {
    if (durationMs <= 0) return;
    final step = _steps.firstWhere(
      (s) => durationMs / s <= _maxLabels,
      orElse: () => _steps.last,
    );
    final tick = Paint()
      ..color = style.color!
      ..strokeWidth = 1;
    final bottom = size.height;
    double xAt(int ms) => ms / durationMs * size.width;
    void drawTick(double x, double h) =>
        canvas.drawLine(Offset(x, bottom - h), Offset(x, bottom), tick);
    TextPainter label(int ms) => TextPainter(
      text: TextSpan(text: humanDuration(ms), style: style),
      textDirection: TextDirection.ltr,
    )..layout();

    // Метка конца прижата вправо; обычные, что на неё налезли бы, молчат.
    final end = label(durationMs);
    final endLeft = size.width - end.width;
    end.paint(canvas, Offset(endLeft, 0));
    drawTick(size.width, _tickHeight);

    // Только деления у меток: шкала здесь для ориентира, не для монтажа.
    // Метки идут от конца к началу: налезающая на следующую молчит,
    // так ранняя «0:00» уступает «10:00», а не наоборот.
    var nextLeft = endLeft;
    final last = (durationMs - 1) ~/ step * step;
    for (var t = last; t >= 0; t -= step) {
      final x = xAt(t);
      drawTick(x, _tickHeight);
      final text = label(t);
      // Не левее начала с зазором: у нуля стоит плейхед, метка за ним.
      final left = math.max(Gap.hint, x - text.width / 2);
      if (left + text.width > nextLeft - Gap.inner) continue;
      text.paint(canvas, Offset(left, 0));
      nextLeft = left;
    }
  }

  @override
  bool shouldRepaint(_RulerPainter old) =>
      old.durationMs != durationMs || old.style != style;
}
