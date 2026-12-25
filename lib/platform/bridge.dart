import 'dart:async';
import 'dart:io' show stderr;
import 'dart:math' show max;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import '../core/app_locale.dart';
import '../core/app_theme.dart';
import '../core/cat_look.dart';
import '../core/whisper_server.dart';
import 'paste_check.dart';

/// Мост к родному коду приложения: перехват клавиш, запись с микрофона,
/// вставка текста, окна и панель у строки меню.
///
/// Этот файл платформы не знает: он весь — один MethodChannel, и на любой
/// системе выглядит одинаково. Разница живёт на той стороне канала:
/// сейчас это Swift (`macos/Runner`), на Windows будет C++ (`windows/runner`),
/// который должен отвечать на те же имена методов и слать те же события.
/// Отдельных реализаций в Dart для этого не нужно — и раньше здесь стояли
/// четыре абстрактных класса, у которых была ровно одна реализация и ни
/// одного места, где они использовались бы как типы.
///
/// То, что по-разному делается в самом Dart — пути, процессы, звук, —
/// живёт не здесь, а за границей `os.dart`.

/// Что случилось с назначенной клавишей.
enum HotkeyEdge { down, up }

class HotkeyEvent {
  const HotkeyEvent(this.id, this.edge, {this.cancel = false});

  /// 'hold', 'toggle', 'cancel' или 'send' — какое из сочетаний сработало.
  final String id;
  final HotkeyEdge edge;

  /// Сочетание разошлось не отпусканием, а лишней клавишей поверх:
  /// начатое надо не заканчивать, а отменять.
  final bool cancel;
}

/// Что показывает плавающая панель записи.
///
/// [failed] — записи не стало текстом, и она спасена в файл. [copied] —
/// текст есть, но вставить его в чужое окно не вышло, и он ждёт в буфере
/// обмена. [cancelled] — распознавание прервали сами, запись сохранена.
/// [silent] — записывать было нечего: клавишу отпустили раньше, чем
/// микрофон отдал первый отсчёт. Разные исходы, и подпись у них разная:
/// «не вставилось, текст в буфере» после пустой записи было бы прямой
/// неправдой, а молчание — обещанием, что всё вышло.
enum HudState {
  hidden,
  recording,
  transcribing,
  done,
  failed,
  copied,
  cancelled,
  silent,
}

/// Диктовки перед текущей записью; при распознавании сама текущая не считается.
int hudBacklogCount(HudState state, int pending, bool processing) {
  final outstanding = max(0, pending) + (processing ? 1 : 0);
  return max(0, outstanding - (state == HudState.recording ? 0 : 1));
}

/// Один канал на всё приложение.
///
/// Экземпляр должен быть один на изолят: конструктор вешает обработчик
/// на общий канал, и второй экземпляр молча отобрал бы его у первого.
class NativeBridge {
  NativeBridge() {
    assert(() {
      if (_installed) {
        throw StateError(
          'NativeBridge создан дважды в одном изоляте: '
          'второй экземпляр отбирает обработчик канала у первого.',
        );
      }
      _installed = true;
      return true;
    }());
    _channel.setMethodCallHandler(_onCall);
  }

  static const _channel = MethodChannel('tsukiko/dictation');

  /// Только для проверки в отладке — см. конструктор.
  static bool _installed = false;

  /// Забыть, что мост уже создавали. Нужно тестам: каждый берёт свежий
  /// мост, а в приложении он один на изолят и на весь запуск.
  @visibleForTesting
  static void debugReset() => _installed = false;

  final _hotkeys = StreamController<HotkeyEvent>.broadcast();
  final _shown = StreamController<void>.broadcast();
  final _hidden = StreamController<void>.broadcast();
  final _hudActions = StreamController<String>.broadcast();
  final _audioChunks = StreamController<Uint8List>.broadcast();
  Stream<Uint8List> get audioChunks => _audioChunks.stream;
  final _pasteTargets = StreamController<MarkedTarget>.broadcast();
  Stream<MarkedTarget> get pasteTargets => _pasteTargets.stream;
  final _systemSleep = StreamController<void>.broadcast();
  final _systemWake = StreamController<void>.broadcast();

  /// Состояние плавающей панели записи. Слушает её собственный изолят —
  /// тот, что её рисует. На macOS панель нарисована на SwiftUI, и этот
  /// поток там пуст: состояние ей передаёт родная сторона напрямую.
  final _hudStates = StreamController<HudState>.broadcast();
  final _hudModes = StreamController<String>.broadcast();
  Stream<String> get hudModes => _hudModes.stream;
  final _hudLayout = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get hudLayout => _hudLayout.stream;
  Future<Map<String, dynamic>> currentHudLayout() async =>
      await _channel.invokeMapMethod<String, dynamic>('getHudLayout') ?? {};
  Future<void> configureHud(Map<String, String> labels) =>
      _channel.invokeMethod('configureHud', labels);
  Future<void> resetHud() => _channel.invokeMethod('resetHud');
  Future<void> changeHudLayout(Map<String, dynamic> changes) =>
      _channel.invokeMethod('hudLayout', changes);

  final _hudQueue = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get hudQueue => _hudQueue.stream;
  Future<Map<String, dynamic>> currentHudQueue() async =>
      await _channel.invokeMapMethod<String, dynamic>('getHudQueue') ?? {};

  final _reload = StreamController<void>.broadcast();
  final _tab = StreamController<String>.broadcast();
  Completer<Hotkey?>? _capture;

  /// Спросили, чем занята диктовка, и попросили освободить память.
  /// Отвечает сторона диктовки: только она знает, говорит ли человек
  /// прямо сейчас. Нет обработчика — значит это не она, и отвечать некому.
  String Function()? onStatusAsked;
  Future<void> Function()? onReleaseAsked;
  Future<void> Function(bool active)? onCalibrationActive;
  Future<Map<String, dynamic>> Function(Map<String, dynamic> request)?
  onWakeDiagnostics;

  Future<Object?> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'hotkey':
        final a = (call.arguments as Map).cast<String, dynamic>();
        _hotkeys.add(
          HotkeyEvent(
            a['id'] as String,
            a['down'] as bool ? HotkeyEdge.down : HotkeyEdge.up,
            cancel: (a['cancel'] as bool?) ?? false,
          ),
        );
      case 'captured':
        final a = (call.arguments as Map).cast<String, dynamic>();
        _capture?.complete(
          Hotkey(
            (a['mods'] as List).map((e) => '$e').toList(),
            keys: ((a['keys'] as List?) ?? const []).map((e) => '$e').toList(),
            taps: (a['taps'] as num?)?.toInt() ?? 1,
          ),
        );
        _capture = null;
      case 'panelShown':
        _shown.add(null);
      case 'panelHidden':
        _hidden.add(null);
      case 'hud':
        _hudActions.add(call.arguments as String);
      case 'audioChunk':
        final bytes = call.arguments;
        if (bytes is Uint8List && bytes.isNotEmpty) {
          _audioChunks.add(bytes);
        }
      case 'pasteTargetChanged':
        final target = MarkedTarget.parse(call.arguments);
        if (target != null) _pasteTargets.add(target);
      case 'hudMode':
        _hudModes.add(call.arguments as String);
      case 'hudLayout':
        _hudLayout.add((call.arguments as Map).cast<String, dynamic>());
      case 'hudQueue':
        _hudQueue.add((call.arguments as Map).cast<String, dynamic>());
      case 'hudState':
        final name = call.arguments as String;
        _hudStates.add(
          HudState.values.firstWhere(
            (s) => s.name == name,
            orElse: () => HudState.hidden,
          ),
        );
      case 'reload':
        // Язык и тему перечитываем здесь, а не в каждом блоке: окон
        // несколько, а правит настройки одно, и переключиться должны все сразу.
        refreshLocale();
        refreshTheme();
        refreshCatLook();
        _reload.add(null);
      case 'tab':
        _tab.add(call.arguments as String);
      case 'dictationStatus':
        return onStatusAsked?.call() ?? 'away';
      case 'releaseModel':
        await onReleaseAsked?.call();
      case 'calibrationActive':
        await onCalibrationActive?.call(call.arguments == true);
      case 'wakeDiagnostics':
        return await onWakeDiagnostics?.call(
          (call.arguments as Map).cast<String, dynamic>(),
        );
      case 'systemSleep':
        _systemSleep.add(null);
      case 'systemWake':
        _systemWake.add(null);
    }
    return null;
  }

  Stream<HotkeyEvent> get events => _hotkeys.stream;

  Stream<void> get panelShown => _shown.stream;

  Stream<void> get panelHidden => _hidden.stream;

  Stream<void> get systemSleep => _systemSleep.stream;

  Stream<void> get systemWake => _systemWake.stream;

  /// Убрать файл в Корзину, а не стереть насовсем. Промах по кнопке
  /// «Удалить» после часа речи иначе стоил бы этого часа: из Корзины
  /// запись возвращается средствами самой системы.
  ///
  /// С ограничением по времени. Ответ приходит из completion-обработчика
  /// системы, и однажды он уже приходил не с того потока — канал после
  /// такого замолкает, а окно, ждущее ответа, каменеет без единого следа.
  /// Пусть лучше действие честно не удастся, чем повиснет навсегда.
  Future<bool> trash(String path) async {
    try {
      return await _channel
              .invokeMethod<bool>('trash', {'path': path})
              .timeout(const Duration(seconds: 10)) ??
          false;
    } catch (e) {
      stderr.writeln('tsukiko: Корзина не ответила — $e');
      return false;
    }
  }

  Stream<String> get hudActions => _hudActions.stream;

  Stream<HudState> get hudStates => _hudStates.stream;

  /// Нажали кнопку на плавающей панели. Родная сторона переправит это
  /// диктовке: панель рисуется своим изолятом и до неё не достаёт.
  Future<void> showHudQueueMenu(Map<String, String> labels) =>
      _channel.invokeMethod('hudQueueMenu', labels);

  Future<void> hudAction(String action) =>
      _channel.invokeMethod('hudAction', action);

  Future<void> hud(
    HudState state, {
    int pending = 0,
    bool processing = false,
    IndicatorMode mode = IndicatorMode.panel,
    bool enter = false,
    bool fieldHint = false,
    int? target,
    FieldState field = FieldState.unknown,
    bool streaming = false,
    bool streamingOverlay = false,
    bool streamingPaused = false,
    String streamingText = '',
  }) {
    final l10n = currentL10n();
    return _channel.invokeMethod('hud', {
      'state': state.name,
      'mode': mode.name,
      'pending': pending,
      'processing': processing,
      'enter': enter,
      'fieldHint': fieldHint,
      'target': target,
      'field': field.name,
      'streaming': streaming,
      'streamingOverlay': streamingOverlay,
      'streamingPaused': streamingPaused,
      'streamingText': streamingText,
      'labels': {
        'fieldHint': l10n.hudFieldHint,
        'fieldUnknown': l10n.hudFieldUnknown,
        'fieldSaved': l10n.hudFieldSaved,
        'retarget': l10n.hudRetarget,
        'retargetHelp': l10n.hudRetargetHelp,
        'queueTitle': l10n.hudQueueCount(
          hudBacklogCount(state, pending, processing),
        ),
        'record': l10n.hudRecordNext,
        'abort': l10n.hudAbortCurrent,
        'clearQueue': l10n.hudClearQueue,
      },
    });
  }

  /// Пустое сочетание значит «не назначено»: родная сторона такое
  /// не перехватывает вовсе.
  Future<void> bind({
    required Hotkey hold,
    required Hotkey toggle,
    required Hotkey cancel,
    required Hotkey send,
  }) => _channel.invokeMethod('bind', {
    'hold': hold.toJson(),
    'toggle': toggle.toJson(),
    'cancel': cancel.toJson(),
    'send': send.toJson(),
  });

  Future<Hotkey?> capture() {
    // Прошлый захват мог уже завершиться по времени: его completer тогда
    // так и остался незакрытым, и второе `complete` бросило бы исключение.
    final previous = _capture;
    if (previous != null && !previous.isCompleted) previous.complete(null);

    final c = _capture = Completer<Hotkey?>();
    _channel.invokeMethod<void>('capture');
    // Ждать вечно нельзя: пользователь может передумать и уйти.
    return c.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        _channel.invokeMethod<void>('cancelCapture');
        // Только своё: пока мы ждали, человек мог щёлкнуть по чипу ещё раз,
        // и в поле уже лежит новый completer. Обнулив его здесь, мы оставили
        // бы второй захват висеть навсегда.
        if (identical(_capture, c)) _capture = null;
        return null;
      },
    );
  }

  Future<bool> permission() async =>
      await _channel.invokeMethod<bool>('permissions') ?? false;

  /// Тема системной части окон: 'light', 'dark' или пусто — как в системе.
  /// Заголовок на Windows, материал окон и плашку записи на macOS рисует
  /// не Flutter, а система, и о выбранной в приложении теме она сама не
  /// узнает. Экземпляр моста для этого не нужен: зовёт главный изолят,
  /// когда меняется настройка.
  static Future<void> setWindowTheme(String id) async {
    try {
      await _channel.invokeMethod('windowTheme', id);
    } on MissingPluginException {
      // Тестам и окнам без моста нечего красить.
    }
  }

  Future<void> requestPermission() =>
      _channel.invokeMethod('requestPermission');

  Future<void> openPermissionSettings() =>
      _channel.invokeMethod('openPermissionSettings');

  /// Спросить у диктовки, чем она занята. Отвечает изолят панели — только
  /// он и знает; без панели отвечать некому, и это «свободно».
  Future<String> dictationStatus() async =>
      await _channel.invokeMethod<String>('dictationStatus') ?? 'away';

  /// Попросить диктовку выгрузить модель из памяти.
  Future<void> releaseModel() => _channel.invokeMethod('releaseModel');

  /// Настройки диктовки правит и главное окно — панели надо перечитать файл.
  Future<void> settingsChanged() => _channel.invokeMethod('settingsChanged');

  /// Reserve the microphone for voice calibration across Flutter engines.
  Future<void> setCalibrationActive(bool active) =>
      _channel.invokeMethod('calibrationActive', active);

  Future<Map<String, dynamic>> wakeDiagnostics(
    String action, [
    String? word,
  ]) async {
    final request = <String, dynamic>{'action': action};
    if (word != null) request['word'] = word;
    return (await _channel.invokeMapMethod<String, dynamic>(
          'wakeDiagnostics',
          request,
        )) ??
        <String, dynamic>{};
  }

  Stream<void> get settingsReloaded => _reload.stream;

  Future<void> quit() => _channel.invokeMethod('quit');

  /// Сказать родной стороне, по каким признакам узнаётся наш whisper-server.
  ///
  /// На выходе из приложения сирот добивает именно она (обычное «Завершить»
  /// сигнала в Dart не шлёт), и признаки ей нужны те же самые. Раньше они
  /// были записаны в двух местах на двух языках и могли разойтись; теперь
  /// источник один — `ourServerMarks` в dictation.dart.
  Future<void> setServerMarks(List<String> marks) =>
      _channel.invokeMethod('serverMarks', {'marks': marks});

  Future<String?> startRecording({
    bool echoCancellation = false,
    bool streamPcm = false,
  }) {
    if (!echoCancellation && !streamPcm) {
      return _channel.invokeMethod<String>('record');
    }
    return _channel.invokeMethod<String>('record', {
      'echoCancellation': echoCancellation,
      'streamPcm': streamPcm,
    });
  }

  /// Pre-warm (or release) the native AEC audio engine in the background so mic
  /// startup with system audio cancellation is near-instant.
  Future<void> prewarmAudio({required bool echoCancellation}) async {
    try {
      await _channel.invokeMethod<void>('prewarmAudio', {
        'echoCancellation': echoCancellation,
      });
    } on MissingPluginException {
      // Optional optimization; platforms without a pre-warm step ignore it.
    }
  }

  Future<String?> stopRecording() =>
      _channel.invokeMethod<String>('stopRecord');

  /// Потоковая печать короткого фрагмента прямо в активное/зафиксированное окно
  /// без использования буфера обмена. Возвращает [PasteOutcome.pasted],
  /// [PasteOutcome.focusLost] (пользователь переключил окно) или [PasteOutcome.failed].
  Future<PasteOutcome> typeStreamingText(
    String text, {
    int? target,
    bool requireTarget = true,
  }) async {
    try {
      return PasteOutcome.parse(
        await _channel.invokeMethod<Object>('typeText', {
          'text': text,
          'target': ?target,
          'requireTarget': requireTarget,
        }),
      );
    } on MissingPluginException {
      return PasteOutcome.failed;
    }
  }

  Future<double> level() async =>
      await _channel.invokeMethod<double>('level') ?? 0;

  /// Микрофон уже отдаёт звук, а не нули прогрева. Спрашивает только
  /// плашка на Windows; там, где родная сторона этого не знает, считаем,
  /// что звук пошёл сразу, — как было до этого вопроса.
  Future<bool> micLive() async {
    try {
      return await _channel.invokeMethod<bool>('micLive') ?? true;
    } on MissingPluginException {
      return true;
    }
  }

  Future<void>? _pasteReady;

  /// Wait before changing the clipboard again, rather than blocking ASR after
  /// each paste. The receiving application reads it after the key event. The
  /// native side restores the previous clipboard 1.5 s after the paste; a
  /// paste that arrives earlier keeps the clipboard saved before the first.
  Future<void> waitForPaste() => _pasteReady ?? Future<void>.value();

  Future<void> copyText(String text) async {
    final previous = _pasteReady;
    final ready = Completer<void>();
    _pasteReady = ready.future;
    if (previous != null) await previous;
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } finally {
      ready.complete();
    }
  }

  /// Запомнить, где сейчас курсор, чтобы потом вставить именно туда.
  /// [probe] — заодно определить, стоит ли курсор в поле (с повтором через
  /// 150 мс, если дерево доступности ещё не построилось).
  Future<MarkedTarget?> markTarget({bool probe = false}) async {
    try {
      return MarkedTarget.parse(
        await _channel.invokeMethod<Object>('markTarget', {'probe': probe}),
      );
    } on MissingPluginException {
      return null;
    }
  }

  Future<void> forgetTarget(int? target) async {
    if (target == null) return;
    try {
      await _channel.invokeMethod<void>('forgetTarget', {'target': target});
    } on MissingPluginException {
      // Прежние сборки и Windows освобождают цели на родной стороне.
    }
  }

  Future<bool> insert(String text, {int? target}) async =>
      await insertChecked(text, target: target) == PasteOutcome.pasted;

  /// Как [insert], но различает «вставить нечем» и «курсор был не в поле».
  Future<PasteOutcome> insertChecked(
    String text, {
    int? target,
    bool requireTarget = false,
  }) async {
    final previous = _pasteReady;
    final ready = Completer<void>();
    _pasteReady = ready.future;
    if (previous != null) await previous;
    var sent = false;
    try {
      final outcome = PasteOutcome.parse(
        await _channel.invokeMethod<Object>('paste', {
          'text': text,
          'target': ?target,
          'requireTarget': requireTarget,
        }),
      );
      sent = outcome == PasteOutcome.pasted;
      return outcome;
    } finally {
      if (sent) {
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 450),
          ).then((_) => ready.complete()),
        );
      } else {
        ready.complete();
      }
    }
  }

  /// Нажать Enter в том окне, куда только что вставили. Родная сторона
  /// сверяет, что впереди всё то же приложение; нет — пропускает и
  /// отвечает false. Буфером не пользуется, поэтому `_pasteReady` не держит.
  Future<bool> pressReturn() async {
    try {
      return await _channel.invokeMethod<bool>('pressReturn') ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Значок в Dock. Выключенный переводит приложение в .accessory: оно
  /// пропадает и из Dock, и из ⌘Tab, а строка меню остаётся. Меняется
  /// на лету, перезапуск не нужен.
  Future<void> setDockIcon(bool visible) =>
      _channel.invokeMethod('dockIcon', {'visible': visible});

  /// Автозапуск при входе в систему. Состояние хранит сама macOS, поэтому
  /// и спрашиваем его у неё: автозапуск можно выключить в Системных
  /// настройках, и своя запись в settings.json об этом бы не узнала.
  /// Без аргумента — только спросить, с аргументом — переключить.
  Future<bool> loginItem([bool? enabled]) async =>
      await _channel.invokeMethod<bool>(
        'loginItem',
        enabled == null ? null : {'enabled': enabled},
      ) ??
      false;

  Future<void> setPanelHeight(double height) =>
      _channel.invokeMethod('panelHeight', {'height': height});

  /// Системное меню выбора под кнопкой панели. [x], [y] — левый нижний
  /// угол кнопки в логических пикселях окна, [width] — её ширина (меню не
  /// уже). Возвращает выбранное `value` или null при отмене. Без родной
  /// стороны бросает [MissingPluginException].
  static Future<String?> showMenu(
    List<Map<String, Object>> items, {
    required double x,
    required double y,
    required double width,
  }) => _channel.invokeMethod<String>('showMenu', {
    'items': items,
    'x': x,
    'y': y,
    'width': width,
  });

  Future<void> openMainWindow() => _channel.invokeMethod('openMainWindow');

  Future<void> openSettings([String tab = 'dictation']) =>
      _channel.invokeMethod('openSettings', {'tab': tab});

  /// Какую вкладку показать при открытии. Окно настроек спрашивает это
  /// само: сообщение об открытии приходит раньше, чем его изолят успевает
  /// подписаться на канал.
  Future<String> initialTab() async =>
      await _channel.invokeMethod<String>('initialTab') ?? 'dictation';

  /// Окно настроек уже открыто, и попросили другую вкладку.
  Stream<String> get settingsTab => _tab.stream;

  MethodChannel get channel => _channel;

  /// Спросить текущее состояние плавающей панели записи.
  /// Нужно на старте hudMain, чтобы не пропустить начальное состояние.
  Future<HudState?> currentHudState() async {
    final state = await _channel.invokeMethod<String>('getHudState');
    if (state == null) return null;
    return HudState.values.firstWhere(
      (s) => s.name == state,
      orElse: () => HudState.hidden,
    );
  }
}
