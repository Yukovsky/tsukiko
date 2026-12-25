import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'logger.dart';

/// Куда выводится текст во время потоковой диктовки.
///
/// [liveTyping] — печатает подтверждённые фрагменты сразу в зафиксированное окно
/// (при переключении окна ставит вставку на паузу и буферизует в подложке).
/// [overlay] — держит поверх всех окон отдельную плавающую подложку с живым текстом
/// и вставляет готовый текст по остановке записи.
enum StreamingOutputMode {
  liveTyping,
  overlay;

  static StreamingOutputMode fromString(String? name) {
    if (name == null) return StreamingOutputMode.overlay;
    return StreamingOutputMode.values.firstWhere(
      (m) => m.name == name,
      orElse: () => StreamingOutputMode.overlay,
    );
  }
}

/// Что делать в режиме [StreamingOutputMode.liveTyping], если пользователь
/// переключился на другое окно во время потоковой диктовки.
enum StreamingWindowBehavior {
  pauseAndBuffer,
  followActiveWindow;

  static StreamingWindowBehavior fromString(String? name) {
    if (name == null) return StreamingWindowBehavior.pauseAndBuffer;
    return StreamingWindowBehavior.values.firstWhere(
      (m) => m.name == name,
      orElse: () => StreamingWindowBehavior.pauseAndBuffer,
    );
  }
}

/// Снимок распознанного текста из потоковой сессии.
class StreamingTranscriptUpdate {
  const StreamingTranscriptUpdate({
    required this.committed,
    required this.partial,
    this.isFinal = false,
  });

  /// Финализированные (подтверждённые) сегменты.
  final String committed;

  /// Текущий незавершённый хвост, который ещё может уточняться.
  final String partial;

  /// Сессия завершена (`completed` / `committed`).
  final bool isFinal;

  String get fullText {
    final c = committed.trim();
    final p = partial.trim();
    if (c.isEmpty) return p;
    if (p.isEmpty) return c;
    return '$c $p';
  }
}

/// Чистая машина состояний для отслеживания того, что уже напечатано в окно,
/// что буферизовано при переключении окна, и какой хвост нужно допечатать.
class StreamingDeltaTracker {
  String _emitted = '';
  String _buffered = '';

  String get emitted => _emitted;
  String get buffered => _buffered;
  bool get hasBuffered => _buffered.isNotEmpty;
  bool get hasEmitted => _emitted.isNotEmpty;

  /// Возвращает стабильный префикс до последнего пробела для живой печати по мере речи,
  /// чтобы недопечатанное текущее слово не дрожало, а завершённые слова появлялись сразу.
  static String stableWordPrefix(String fullText) {
    final lastSpace = fullText.lastIndexOf(RegExp(r'\s'));
    if (lastSpace <= 0) return '';
    return fullText.substring(0, lastSpace + 1);
  }

  /// Вычисляет новый фрагмент, который ещё не был ни напечатан, ни буферизован,
  /// относительно уже учтённого текста (`_emitted + _buffered`).
  String nextUnsent(String fullConfirmedText) {
    final accounted = _emitted + _buffered;
    if (fullConfirmedText.length <= accounted.length) return '';
    if (fullConfirmedText.startsWith(accounted)) {
      return fullConfirmedText.substring(accounted.length);
    }
    // Если движок слегка переписал пунктуацию/регистр на границе, находим
    // общий префикс по словам/символам, чтобы не дублировать уже напечатанное.
    final common = _commonPrefixLength(accounted, fullConfirmedText);
    if (common >= accounted.length - 3) {
      return fullConfirmedText.substring(accounted.length);
    }
    return '';
  }

  /// Пометить фрагмент как успешно напечатанный в целевое окно.
  void markEmitted(String delta) {
    if (delta.isEmpty) return;
    _emitted += delta;
  }

  /// Отложить фрагмент в буфер (когда пользователь переключил окно).
  void enqueueBuffer(String delta) {
    if (delta.isEmpty) return;
    _buffered += delta;
  }

  /// Забрать накопленный буфер для попытки допечатать.
  String takeBuffered() {
    final out = _buffered;
    _buffered = '';
    return out;
  }

  /// Заменить учтённый напечатанный текст (например, после переноса текста в
  /// новое окно кнопкой «Сюда») и очистить буфер.
  void replaceEmitted(String fullText) {
    _emitted = fullText;
    _buffered = '';
  }

  /// Вернуть не отправленный при остановке хвост относительно финального текста.
  String remainingForFinal(String finalText) {
    if (_emitted.isEmpty) return finalText;
    if (finalText.startsWith(_emitted)) {
      return finalText.substring(_emitted.length);
    }
    if (finalText.length > _emitted.length) {
      final common = _commonPrefixLength(_emitted, finalText);
      if (common >= (_emitted.length * 0.7).floor()) {
        return finalText.substring(_emitted.length);
      }
    }
    return '';
  }

  void reset() {
    _emitted = '';
    _buffered = '';
  }

  static int _commonPrefixLength(String a, String b) {
    final len = a.length < b.length ? a.length : b.length;
    var i = 0;
    while (i < len && a.codeUnitAt(i) == b.codeUnitAt(i)) {
      i++;
    }
    return i;
  }
}

/// Абстракция транспорта WebSocket для модульного тестирования без реального сокета.
abstract class RealtimeSocket {
  Stream<dynamic> get stream;
  void add(dynamic data);
  Future<void> close();
}

class _IoRealtimeSocket implements RealtimeSocket {
  _IoRealtimeSocket(this._ws);
  final WebSocket _ws;

  @override
  Stream<dynamic> get stream => _ws;

  @override
  void add(dynamic data) => _ws.add(data);

  @override
  Future<void> close() => _ws.close();
}

typedef RealtimeSocketConnector = Future<RealtimeSocket> Function(Uri uri);

Future<RealtimeSocket> defaultRealtimeSocketConnector(Uri uri) async {
  final ws = await WebSocket.connect(uri.toString());
  return _IoRealtimeSocket(ws);
}

/// Клиент потокового распознавания `nemo-speech serve` по WebSocket `/v1/realtime`.
///
/// Протокол совместим с встроенным сервером `NeMo-Speech.cpp`:
/// - При открытии: JSON `session.update` с `sample_rate: 16000`, `automatic_punctuation`, `prompt`.
/// - В процессе: бинарные фреймы Int16 LE PCM 16 kHz моно.
/// - Входящие JSON: `*.delta` (инкрементальный кусок), `*.completed` (финализированный сегмент),
///   `input_audio_buffer.committed`, `error`.
/// - При остановке: JSON `{"type": "input_audio_buffer.commit"}` и ожидание финализации.
class RealtimeTranscriptionSession {
  RealtimeTranscriptionSession({
    required this.port,
    this.sampleRate = 16000,
    this.language = '',
    this.punctuate = true,
    this.prompt = '',
    RealtimeSocketConnector? connector,
  }) : _connector = connector ?? defaultRealtimeSocketConnector;

  final int port;
  final int sampleRate;
  final String language;
  final bool punctuate;
  final String prompt;
  final RealtimeSocketConnector _connector;

  final _updates = StreamController<StreamingTranscriptUpdate>.broadcast();
  Stream<StreamingTranscriptUpdate> get updates => _updates.stream;

  RealtimeSocket? _socket;
  StreamSubscription<dynamic>? _sub;
  final List<Uint8List> _preConnectQueue = [];
  final List<String> _finals = [];
  String _partial = '';
  bool _closed = false;
  bool _stopping = false;
  String? _lastError;
  Completer<void>? _commitDone;

  String? get lastError => _lastError;
  bool get isConnected => _socket != null && !_closed;

  String get currentCommitted => _finals.join(' ').trim();
  String get currentPartial => _partial;
  String get currentFullText {
    final c = currentCommitted;
    final p = _partial.trim();
    if (c.isEmpty) return p;
    if (p.isEmpty) return c;
    return '$c $p';
  }

  Future<bool> connect() async {
    if (_closed) return false;
    final uri = Uri(
      scheme: 'ws',
      host: '127.0.0.1',
      port: port,
      path: '/v1/realtime',
    );
    try {
      final sock = await _connector(uri);
      if (_closed) {
        await sock.close();
        return false;
      }
      _socket = sock;
      final sessionConfig = <String, dynamic>{
        'sample_rate': sampleRate,
        'automatic_punctuation': punctuate,
        if (language.isNotEmpty && language != 'auto') 'language': language,
        if (prompt.trim().isNotEmpty) 'prompt': prompt.trim(),
      };
      sock.add(
        jsonEncode({
          'type': 'session.update',
          'session': sessionConfig,
        }),
      );

      _sub = sock.stream.listen(
        _onMessage,
        onError: (Object e) {
          _lastError = '$e';
          Log.warn('Streaming', 'WebSocket error: $e');
          _completeCommit();
        },
        onDone: () {
          _completeCommit();
        },
      );

      // Отправляем кадры, которые успели прийти с микрофона до установления соединения.
      for (final chunk in _preConnectQueue) {
        sock.add(chunk);
      }
      _preConnectQueue.clear();
      return true;
    } catch (e, st) {
      _lastError = '$e';
      Log.error('Streaming', 'Failed to connect to /v1/realtime on port $port', e, st);
      return false;
    }
  }

  void addPcm(Uint8List pcm16Bytes) {
    if (_closed || _stopping || pcm16Bytes.isEmpty) return;
    final sock = _socket;
    if (sock == null) {
      // Ограничиваем буфер до ~10 секунд аудио (320 КБ), чтобы не раздувать память.
      if (_preConnectQueue.length < 100) {
        _preConnectQueue.add(pcm16Bytes);
      }
      return;
    }
    try {
      sock.add(pcm16Bytes);
    } catch (e) {
      _lastError = '$e';
    }
  }

  void _onMessage(dynamic raw) {
    if (_closed || raw is! String) return;
    try {
      final msg = jsonDecode(raw);
      if (msg is! Map) return;
      final type = msg['type']?.toString() ?? '';
      if (type.endsWith('.delta')) {
        final delta = msg['delta']?.toString() ?? '';
        if (delta.isNotEmpty) {
          _partial += delta;
          _emitUpdate(isFinal: false);
        }
      } else if (type.endsWith('.completed')) {
        final transcript = (msg['transcript']?.toString() ?? '').trim();
        if (transcript.isNotEmpty) {
          _finals.add(transcript);
        }
        _partial = '';
        _emitUpdate(isFinal: _stopping);
      } else if (type == 'input_audio_buffer.committed') {
        _completeCommit();
      } else if (type == 'error') {
        final err = msg['error'];
        _lastError = err is Map
            ? (err['message']?.toString() ?? err.toString())
            : err?.toString();
        Log.warn('Streaming', 'Server error: $_lastError');
        if (_stopping) _completeCommit();
      }
    } catch (e) {
      Log.warn('Streaming', 'Malformed WS message: $e');
    }
  }

  void _emitUpdate({required bool isFinal}) {
    if (_updates.isClosed) return;
    _updates.add(
      StreamingTranscriptUpdate(
        committed: currentCommitted,
        partial: _partial,
        isFinal: isFinal,
      ),
    );
  }

  void _completeCommit() {
    final c = _commitDone;
    if (c != null && !c.isCompleted) c.complete();
  }

  /// Завершить потоковую сессию, дождаться финализации буфера на сервере
  /// и вернуть итоговый текст.
  Future<String> finish({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    if (_closed) return currentFullText;
    _stopping = true;
    final sock = _socket;
    if (sock != null) {
      _commitDone = Completer<void>();
      try {
        sock.add(jsonEncode({'type': 'input_audio_buffer.commit'}));
        await _commitDone!.future.timeout(timeout, onTimeout: () {});
      } catch (_) {}
    }
    final result = currentFullText;
    await close();
    return result;
  }

  Future<void> cancel() async {
    _stopping = true;
    await close();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _preConnectQueue.clear();
    _completeCommit();
    await _sub?.cancel();
    _sub = null;
    final sock = _socket;
    _socket = null;
    try {
      await sock?.close();
    } catch (_) {}
    if (!_updates.isClosed) {
      await _updates.close();
    }
  }
}
