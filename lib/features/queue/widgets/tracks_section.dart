import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/transcript.dart';
import '../../../design/design.dart';
import '../../../l10n/gen/app_localizations.dart';
import 'speakers.dart' show speakerColor;

/// Фрагменты, которые остаются в списке: без спрятанных дорожек и, если
/// есть запрос [query] (уже в нижнем регистре), только совпавшие.
List<Segment> visibleSegments(
  List<Segment> all, {
  String query = '',
  Set<int> hidden = const {},
}) => [
  for (final s in all)
    if (!hidden.contains(s.track) &&
        (query.isEmpty || s.text.toLowerCase().contains(query)))
      s,
];

/// Раздел правой панели «Дорожки»: имя каждой дорожки и глаз, который
/// прячет её реплики из списка. Скрытие живёт только на экране: в файл
/// и экспорт оно не попадает.
class TracksSection extends StatelessWidget {
  const TracksSection({
    super.key,
    required this.transcript,
    required this.hidden,
    required this.onRename,
    required this.onToggleHidden,
  });

  final Transcript transcript;
  final Set<int> hidden;
  final void Function(int number, String name) onRename;
  final ValueChanged<int> onToggleHidden;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SectionTitle(AppLocalizations.of(context).tracksSectionTitle),
      for (final t in transcript.tracks)
        _TrackRow(
          // Ключ только по номеру: сохранённое имя не пересоздаёт поле
          // и не сбрасывает фокус. Новое имя извне подхватывает
          // didUpdateWidget.
          key: ValueKey(t.number),
          number: t.number,
          name: transcript.trackName(t.number),
          hidden: hidden.contains(t.number),
          onRename: (name) => onRename(t.number, name),
          onToggleHidden: () => onToggleHidden(t.number),
        ),
    ],
  );
}

class _TrackRow extends StatefulWidget {
  const _TrackRow({
    super.key,
    required this.number,
    required this.name,
    required this.hidden,
    required this.onRename,
    required this.onToggleHidden,
  });

  final int number;
  final String name;
  final bool hidden;
  final ValueChanged<String> onRename;
  final VoidCallback onToggleHidden;

  @override
  State<_TrackRow> createState() => _TrackRowState();
}

class _TrackRowState extends State<_TrackRow> {
  late final _controller = TextEditingController(text: widget.name);

  /// Последнее отправленное имя: Enter и уход фокуса не шлют его дважды.
  late String _sent = widget.name;
  bool _editing = false;

  @override
  void didUpdateWidget(_TrackRow old) {
    super.didUpdateWidget(old);
    if (widget.name != old.name && !_editing) {
      _controller.text = _sent = widget.name;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _commit() {
    final name = _controller.text.trim();
    if (name.isEmpty) {
      _controller.text = _sent;
    } else if (name != _sent) {
      _sent = name;
      widget.onRename(name);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: Gap.inner),
      child: Row(
        children: [
          MacosIcon(
            CupertinoIcons.waveform,
            size: IconSize.button,
            color: speakerColor(widget.number - 1),
          ),
          const SizedBox(width: Gap.inner),
          Expanded(
            // Enter в однострочном поле снимает с него фокус, поэтому
            // и Enter, и уход фокуса сохраняют одним путём.
            child: Focus(
              skipTraversal: true,
              onFocusChange: (has) {
                _editing = has;
                if (!has) _commit();
              },
              child: AppTextField(controller: _controller),
            ),
          ),
          MacosTooltip(
            message: widget.hidden
                ? l10n.trackShowTooltip
                : l10n.trackHideTooltip,
            child: MacosIconButton(
              semanticLabel: widget.hidden
                  ? l10n.trackShowLabel(widget.name)
                  : l10n.trackHideLabel(widget.name),
              icon: MacosIcon(
                widget.hidden ? CupertinoIcons.eye_slash : CupertinoIcons.eye,
                size: IconSize.button,
                color: Surface.secondaryText(context),
              ),
              onPressed: widget.onToggleHidden,
            ),
          ),
        ],
      ),
    );
  }
}
