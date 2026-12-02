import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import '../../../core/diarization/diarization_models.dart';
import '../../../core/models.dart' show sizeLabelMb;
import '../../../core/text.dart' show humanDuration;
import '../../../core/transcript.dart';
import '../../../core/whisper.dart';
import '../../../design/design.dart';
import '../../../l10n/gen/app_localizations.dart';

/// Цвета голосов — системные, чтобы в тёмной и светлой теме они
/// оставались различимы так же, как остальные цветные отметки окна.
/// Цвет — не единственный признак: рядом всегда стоит имя, иначе
/// голоса не различить тем, кто не различает цвета.
const _palette = [
  MacosColors.systemBlueColor,
  MacosColors.systemOrangeColor,
  MacosColors.systemGreenColor,
  MacosColors.systemPurpleColor,
  MacosColors.systemPinkColor,
  MacosColors.systemTealColor,
  MacosColors.systemYellowColor,
  MacosColors.systemRedColor,
  MacosColors.systemIndigoColor,
  MacosColors.systemBrownColor,
];

Color speakerColor(int index) => _palette[index % _palette.length];

/// Дорожка голоса: `t2` у `t2` и `t2:S1`, пусто у записи без дорожек.
/// Голоса разных дорожек не сливаются и не меняются местами.
String voiceTrack(String id) =>
    RegExp(r'^t\d+(?=:|$)').firstMatch(id)?.group(0) ?? '';

/// Метка голоса над фрагментом: цветная точка, имя и, если реплика
/// началась поверх чужой, знак ⇄.
class SpeakerLabel extends StatelessWidget {
  const SpeakerLabel({super.key, required this.speaker, this.overlap = false});
  final SpeakerInfo speaker;
  final bool overlap;

  @override
  Widget build(BuildContext context) {
    final color = speakerColor(speaker.colorIndex);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (overlap) ...[
          MacosTooltip(
            message: AppLocalizations.of(context).speakerOverlapTooltip,
            child: Text(
              overlapMark,
              style: Type.caption.copyWith(
                color: Surface.secondaryText(context),
              ),
            ),
          ),
          const SizedBox(width: Gap.tight),
        ],
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: Gap.tight),
        Flexible(
          child: Text(
            speaker.name,
            overflow: TextOverflow.ellipsis,
            style: Type.caption.copyWith(
              color: color,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}

/// Раздел инспектора «Несколько голосов»: включить режим, сколько
/// голосов ждать, и — когда у записи голоса уже есть — их список
/// с переименованием и слиянием.
class SpeakersSection extends StatelessWidget {
  const SpeakersSection({
    super.key,
    required this.options,
    required this.transcript,
    required this.onToggle,
    required this.onRename,
    required this.onMerge,
    this.onDiarize,
  });

  final RunOptions options;

  /// Готовая расшифровка ведущей записи — если она есть.
  final Transcript? transcript;

  final ValueChanged<bool> onToggle;
  final void Function(String id, String name) onRename;
  final void Function(String from, String into) onMerge;

  /// Определить голоса в готовой расшифровке. null — нельзя (нет
  /// готового текста, очередь занята, это открытый файл без звука).
  final VoidCallback? onDiarize;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final t = transcript;
    final voices = t == null || !t.hasSpeakers
        ? const <SpeakerInfo>[]
        : t.tracks.isEmpty
        ? t.speakers
        // Сами дорожки (`t2`) переименовывают в «Дорожках»; здесь только
        // голоса внутри них, с составными подписями.
        : [
            for (final v in t.displaySpeakers)
              if (v.id.contains(':')) v,
          ];
    // Пока модель голосов едет, режим и разметку не трогают: выключить
    // посреди загрузки можно её же кнопкой «Отменить».
    return ListenableBuilder(
      listenable: DiarizationModels.percent,
      builder: (context, _) => _build(
        context,
        l10n,
        voices,
        downloading: DiarizationModels.current != null,
      ),
    );
  }

  Widget _build(
    BuildContext context,
    AppLocalizations l10n,
    List<SpeakerInfo> voices, {
    required bool downloading,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionTitle(l10n.sectionSpeakers),
        Check(
          l10n.checkDiarize,
          options.diarize,
          downloading ? null : onToggle,
        ),
        Hint(l10n.hintDiarize, under: true),
        if (options.diarize) const _SpeakerModel(),
        if (voices.isNotEmpty) ...[
          SectionTitle(l10n.panelVoices),
          for (final v in voices)
            _VoiceRow(
              voice: v,
              others: voices
                  .where(
                    (o) => o.id != v.id && voiceTrack(o.id) == voiceTrack(v.id),
                  )
                  .toList(),
              onRename: () => _rename(context, v),
              onMerge: (into) => onMerge(v.id, into),
            ),
          Hint(l10n.hintOverlap),
        ],
        if (onDiarize != null) ...[
          const SizedBox(height: Gap.item),
          PushButton(
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: downloading ? null : onDiarize,
            child: Text(
              voices.isEmpty ? l10n.buttonDiarizeNow : l10n.buttonDiarizeAgain,
            ),
          ),
        ],
      ],
    );
  }

  Future<void> _rename(BuildContext context, SpeakerInfo voice) async {
    final name = await showMacosAlertDialog<String>(
      context: context,
      // Подпись «Discord · S1» составная; правится только имя голоса.
      builder: (dialogContext) => _RenameDialog(
        initial: transcript?.speakerName(voice.id) ?? voice.name,
      ),
    );
    if (name != null) onRename(voice.id, name);
  }
}

/// Модель голосов: загрузка с полоской, пока едет; беда и «Загрузить»,
/// если не доехала; иначе одна строка, что всё на месте.
class _SpeakerModel extends StatelessWidget {
  const _SpeakerModel();

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      DiarizationModels.percent,
      DiarizationModels.failure,
    ]),
    builder: (context, _) {
      final l10n = AppLocalizations.of(context);
      if (DiarizationModels.current case final download?) {
        return Padding(
          padding: const EdgeInsets.only(top: Gap.inner),
          child: ModelDownload(
            title: l10n.speakerModelTitle,
            progress: download.progressLabel,
            percent: download.percent,
            onCancel: download.cancel,
          ),
        );
      }
      final mb = DiarizationModels.downloadMb();
      if (mb == 0) return Hint(l10n.speakerModelsReady);
      final failure = DiarizationModels.failure.value;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Hint(
            failure == null
                ? l10n.speakerModelsMissing(sizeLabelMb(mb))
                : l10n.speakerModelsFailedDetail(failure),
          ),
          const SizedBox(height: Gap.inner),
          PushButton(
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: DiarizationModels.prefetch,
            child: Text(
              failure == null ? l10n.buttonDownload : l10n.buttonRetry,
            ),
          ),
        ],
      );
    },
  );
}

class _VoiceRow extends StatelessWidget {
  const _VoiceRow({
    required this.voice,
    required this.others,
    required this.onRename,
    required this.onMerge,
  });

  final SpeakerInfo voice;
  final List<SpeakerInfo> others;
  final VoidCallback onRename;
  final ValueChanged<String> onMerge;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: Gap.inner),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SpeakerLabel(speaker: voice),
                const SizedBox(height: Gap.hint),
                Text(
                  l10n.speakerStats(
                    humanDuration(voice.talkMs),
                    l10n.turnsLabel(voice.turns),
                  ),
                  style: Type.caption.copyWith(
                    color: Surface.secondaryText(context),
                  ),
                ),
              ],
            ),
          ),
          MacosTooltip(
            message: l10n.buttonRenameSpeaker,
            child: MacosIconButton(
              icon: const MacosIcon(
                CupertinoIcons.pencil,
                size: IconSize.toolbar,
              ),
              onPressed: onRename,
            ),
          ),
          if (others.isNotEmpty)
            MacosTooltip(
              message: l10n.mergeSpeakerTitle(voice.name),
              child: MacosPulldownButton(
                icon: CupertinoIcons.arrow_merge,
                items: [
                  for (final other in others)
                    MacosPulldownMenuItem(
                      title: Text(other.name),
                      onTap: () => onMerge(other.id),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.initial});
  final String initial;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _controller = TextEditingController(text: widget.initial)
    ..selection = TextSelection(
      baseOffset: 0,
      extentOffset: widget.initial.length,
    );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _done() => Navigator.pop(context, _controller.text);

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return MacosAlertDialog(
      appIcon: const MacosIcon(CupertinoIcons.person_2, size: IconSize.hero),
      title: Text(l10n.renameSpeakerTitle, style: Type.emptyTitle),
      message: Padding(
        padding: const EdgeInsets.only(top: Gap.inner),
        child: MacosTextField(
          controller: _controller,
          autofocus: true,
          onSubmitted: (_) => _done(),
        ),
      ),
      primaryButton: PushButton(
        controlSize: ControlSize.large,
        onPressed: _done,
        child: Text(l10n.buttonDone),
      ),
      secondaryButton: PushButton(
        controlSize: ControlSize.large,
        secondary: true,
        onPressed: () => Navigator.pop(context),
        child: Text(l10n.buttonCancel),
      ),
    );
  }
}
