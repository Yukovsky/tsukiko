import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tsukiko/core/settings.dart';
import 'package:tsukiko/core/streaming_session.dart';
import 'package:tsukiko/core/whisper.dart';
import 'package:tsukiko/core/whisper_server.dart';
import 'package:tsukiko/features/dictation/dictation_cubit.dart';
import 'package:tsukiko/platform/bridge.dart';
import 'package:tsukiko/platform/os.dart';
import 'package:tsukiko/platform/paste_check.dart';

import '../../support/fake_os.dart';

class _FakeSocket implements RealtimeSocket {
  final incoming = StreamController<dynamic>.broadcast();
  final sent = <dynamic>[];
  bool closed = false;

  @override
  Stream<dynamic> get stream => incoming.stream;

  @override
  void add(dynamic data) => sent.add(data);

  @override
  Future<void> close() async {
    closed = true;
    if (!incoming.isClosed) await incoming.close();
  }
}

class _FakeServer extends WhisperServer {
  _FakeServer();

  @override
  int get port => 45678;

  @override
  bool get up => true;

  @override
  Future<void> ensureUp(RunOptions o) async {}

  @override
  Future<bool> waitReady({Duration timeout = const Duration(minutes: 2)}) async =>
      true;

  @override
  Future<String?> transcribe(String wav, {String lang = 'auto'}) async =>
      'Fallback batch text';
}

class _FakeBridge implements NativeBridge {
  final _events = StreamController<HotkeyEvent>.broadcast();
  final _hudActions = StreamController<String>.broadcast();
  final _hudModes = StreamController<String>.broadcast();
  final _hudLayout = StreamController<Map<String, dynamic>>.broadcast();
  final _hudQueue = StreamController<Map<String, dynamic>>.broadcast();
  final _hudStates = StreamController<HudState>.broadcast();
  final _pasteTargets = StreamController<MarkedTarget>.broadcast();
  final _shown = StreamController<void>.broadcast();
  final _hidden = StreamController<void>.broadcast();
  final _reload = StreamController<void>.broadcast();
  final _sleep = StreamController<void>.broadcast();
  final _wake = StreamController<void>.broadcast();
  final _tab = StreamController<String>.broadcast();
  final _audioChunks = StreamController<Uint8List>.broadcast();

  bool lastEchoCancellation = false;
  bool lastStreamPcm = false;
  final prewarmCalls = <bool>[];
  final typedChunks = <String>[];
  final pastedTexts = <String>[];
  final copiedTexts = <String>[];
  final hudCalls = <Map<String, dynamic>>[];
  PasteOutcome nextTypeOutcome = PasteOutcome.pasted;
  PasteOutcome nextPasteOutcome = PasteOutcome.pasted;
  String? nextWavPath;

  void emitAudioChunk(Uint8List chunk) => _audioChunks.add(chunk);
  void emitRetarget(MarkedTarget target) => _pasteTargets.add(target);

  @override
  Future<void> prewarmAudio({required bool echoCancellation}) async {
    prewarmCalls.add(echoCancellation);
  }

  @override
  Stream<HotkeyEvent> get events => _events.stream;
  @override
  Stream<String> get hudActions => _hudActions.stream;
  @override
  Stream<String> get hudModes => _hudModes.stream;
  @override
  Stream<Map<String, dynamic>> get hudLayout => _hudLayout.stream;
  @override
  Stream<Map<String, dynamic>> get hudQueue => _hudQueue.stream;
  @override
  Stream<HudState> get hudStates => _hudStates.stream;
  @override
  Stream<MarkedTarget> get pasteTargets => _pasteTargets.stream;
  @override
  Stream<void> get panelShown => _shown.stream;
  @override
  Stream<void> get panelHidden => _hidden.stream;
  @override
  Stream<void> get settingsReloaded => _reload.stream;
  @override
  Stream<void> get systemSleep => _sleep.stream;
  @override
  Stream<void> get systemWake => _wake.stream;
  @override
  Stream<String> get settingsTab => _tab.stream;
  @override
  Stream<Uint8List> get audioChunks => _audioChunks.stream;

  @override
  String Function()? onStatusAsked;
  @override
  Future<void> Function()? onReleaseAsked;
  @override
  Future<void> Function(bool active)? onCalibrationActive;
  @override
  Future<Map<String, dynamic>> Function(Map<String, dynamic> request)?
  onWakeDiagnostics;

  @override
  Future<String?> startRecording({
    bool echoCancellation = false,
    bool streamPcm = false,
  }) async {
    lastEchoCancellation = echoCancellation;
    lastStreamPcm = streamPcm;
    return nextWavPath ?? '/tmp/fake-stream.wav';
  }

  @override
  Future<String?> stopRecording() async => nextWavPath ?? '/tmp/fake-stream.wav';

  @override
  Future<PasteOutcome> typeStreamingText(
    String text, {
    int? target,
    bool requireTarget = true,
  }) async {
    if (nextTypeOutcome == PasteOutcome.pasted) {
      typedChunks.add(text);
    }
    return nextTypeOutcome;
  }

  @override
  Future<PasteOutcome> insertChecked(
    String text, {
    int? target,
    bool requireTarget = false,
  }) async {
    if (nextPasteOutcome == PasteOutcome.pasted) {
      pastedTexts.add(text);
    }
    return nextPasteOutcome;
  }

  @override
  Future<void> copyText(String text) async => copiedTexts.add(text);

  @override
  Future<MarkedTarget?> markTarget({bool probe = false}) async =>
      const MarkedTarget(1, FieldState.yes);

  @override
  Future<void> forgetTarget(int? target) async {}

  @override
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
  }) async {
    hudCalls.add({
      'state': state,
      'streaming': streaming,
      'streamingOverlay': streamingOverlay,
      'streamingPaused': streamingPaused,
      'streamingText': streamingText,
    });
  }

  @override
  Future<bool> permission() async => true;
  @override
  Future<void> bind({
    required Hotkey hold,
    required Hotkey toggle,
    required Hotkey cancel,
    required Hotkey send,
  }) async {}
  @override
  Future<void> setServerMarks(List<String> marks) async {}
  @override
  Future<void> setDockIcon(bool visible) async {}
  @override
  Future<void> settingsChanged() async {}
  @override
  Future<double> level() async => 0.2;
  @override
  Future<bool> pressReturn() async => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTempSupportDir('tsukiko-dictation-stream');

  test('setStreamingMode and setSystemAudioCancellation update state and persist', () async {
    final modelPath = os.join(
      os.modelsDir,
      'nemotron-3.5-asr-streaming-0.6b.q8_0.gguf',
    );
    DictationSettings(model: modelPath).save();

    final bridge = _FakeBridge();
    final cubit = DictationCubit(
      bridge,
      server: _FakeServer(),
      initialHistory: const [],
      historyWriter: (_) async {},
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(cubit.state.streamingSupported, isTrue);
    expect(cubit.state.streamingMode, isFalse);
    expect(cubit.state.systemAudioCancellation, isFalse);

    cubit.setStreamingMode(true);
    cubit.setSystemAudioCancellation(true);
    expect(cubit.state.streamingActive, isTrue);
    expect(cubit.state.systemAudioCancellation, isTrue);

    final saved = DictationSettings.load();
    expect(saved.streamingMode, isTrue);
    expect(saved.systemAudioCancellation, isTrue);

    await cubit.close();
  });

  test('liveTyping mode types deltas, pauses on window switch, and flushes on retarget', () async {
    final modelPath = os.join(
      os.modelsDir,
      'nemotron-3.5-asr-streaming-0.6b.q8_0.gguf',
    );
    DictationSettings(
      model: modelPath,
      streamingMode: true,
      streamingOutput: StreamingOutputMode.liveTyping,
      streamingWindowBehavior: StreamingWindowBehavior.pauseAndBuffer,
      systemAudioCancellation: true,
    ).save();

    final sock = _FakeSocket();
    final connected = Completer<void>();
    final bridge = _FakeBridge();
    final cubit = DictationCubit(
      bridge,
      server: _FakeServer(),
      initialHistory: const [],
      historyWriter: (_) async {},
      streamingSessionFactory: ({required port, required punctuate, required prompt}) =>
          RealtimeTranscriptionSession(
            port: port,
            punctuate: punctuate,
            prompt: prompt,
            connector: (_) async {
              if (!connected.isCompleted) connected.complete();
              return sock;
            },
          ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    await cubit.start();
    await connected.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(bridge.lastEchoCancellation, isTrue);
    expect(bridge.lastStreamPcm, isTrue);

    // Emit PCM chunk and receive first completed segment -> typed directly.
    bridge.emitAudioChunk(Uint8List.fromList([1, 2, 3, 4]));
    sock.incoming.add(
      jsonEncode({
        'type': 'conversation.item.input_audio_transcription.completed',
        'transcript': 'Привет',
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(bridge.typedChunks, ['Привет']);
    expect(cubit.state.streamingPaused, isFalse);

    // User switches window -> focusLost -> pauses and buffers!
    bridge.nextTypeOutcome = PasteOutcome.focusLost;
    sock.incoming.add(
      jsonEncode({
        'type': 'conversation.item.input_audio_transcription.completed',
        'transcript': 'мир',
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(cubit.state.streamingPaused, isTrue);
    expect(bridge.typedChunks, ['Привет']);

    // User clicks "Сюда" (retarget) -> focus restored -> buffered text flushes!
    bridge.nextTypeOutcome = PasteOutcome.pasted;
    bridge.emitRetarget(const MarkedTarget(1, FieldState.yes));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(cubit.state.streamingPaused, isFalse);
    expect(bridge.typedChunks, ['Привет', ' мир']);

    // Stop streaming -> commits and finishes cleanly.
    final stopFuture = cubit.stop();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    sock.incoming.add(jsonEncode({'type': 'input_audio_buffer.committed'}));
    await stopFuture;

    expect(cubit.state.last, 'Привет мир');
    await cubit.close();
  });

  test('overlay mode shows live text on HUD and inserts full text on stop', () async {
    final modelPath = os.join(
      os.modelsDir,
      'nemotron-3.5-asr-streaming-0.6b.q8_0.gguf',
    );
    DictationSettings(
      model: modelPath,
      streamingMode: true,
      streamingOutput: StreamingOutputMode.overlay,
    ).save();

    final sock = _FakeSocket();
    final connected = Completer<void>();
    final bridge = _FakeBridge();
    final cubit = DictationCubit(
      bridge,
      server: _FakeServer(),
      initialHistory: const [],
      historyWriter: (_) async {},
      streamingSessionFactory: ({required port, required punctuate, required prompt}) =>
          RealtimeTranscriptionSession(
            port: port,
            punctuate: punctuate,
            prompt: prompt,
            connector: (_) async {
              if (!connected.isCompleted) connected.complete();
              return sock;
            },
          ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    await cubit.start();
    await connected.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    sock.incoming.add(
      jsonEncode({
        'type': 'conversation.item.input_audio_transcription.delta',
        'delta': 'Тест подложки',
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(bridge.typedChunks, isEmpty);
    expect(cubit.state.streamingText, 'Тест подложки');
    expect(
      bridge.hudCalls.any(
        (c) => c['streamingOverlay'] == true && c['streamingText'] == 'Тест подложки',
      ),
      isTrue,
    );

    final stopFuture = cubit.stop();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    sock.incoming.add(
      jsonEncode({
        'type': 'conversation.item.input_audio_transcription.completed',
        'transcript': 'Тест подложки.',
      }),
    );
    sock.incoming.add(jsonEncode({'type': 'input_audio_buffer.committed'}));
    await stopFuture;

    expect(bridge.pastedTexts, ['Тест подложки.']);
    expect(cubit.state.last, 'Тест подложки.');
    await cubit.close();
  });

  test('liveTyping streams completed words from partial .delta events immediately', () async {
    final modelPath = os.join(
      os.modelsDir,
      'nemotron-3.5-asr-streaming-0.6b.q8_0.gguf',
    );
    DictationSettings(
      model: modelPath,
      streamingMode: true,
      streamingOutput: StreamingOutputMode.liveTyping,
    ).save();

    final sock = _FakeSocket();
    final connected = Completer<void>();
    final bridge = _FakeBridge();
    final cubit = DictationCubit(
      bridge,
      server: _FakeServer(),
      initialHistory: const [],
      historyWriter: (_) async {},
      streamingSessionFactory: ({required port, required punctuate, required prompt}) =>
          RealtimeTranscriptionSession(
            port: port,
            punctuate: punctuate,
            prompt: prompt,
            connector: (_) async {
              if (!connected.isCompleted) connected.complete();
              return sock;
            },
          ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    await cubit.start();
    await connected.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Stream incremental partial deltas just like real nemo-speech /v1/realtime.
    for (final d in ['При', 'вет,', ' это', ' про', 'верка']) {
      sock.incoming.add(
        jsonEncode({
          'type': 'conversation.item.input_audio_transcription.delta',
          'delta': d,
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    // Completed words before the last space ("Привет, это ") must already be typed!
    expect(bridge.typedChunks.join(), 'Привет, это ');

    final stopFuture = cubit.stop();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    sock.incoming.add(
      jsonEncode({
        'type': 'conversation.item.input_audio_transcription.completed',
        'transcript': 'Привет, это проверка.',
      }),
    );
    sock.incoming.add(jsonEncode({'type': 'input_audio_buffer.committed'}));
    await stopFuture;

    // Only the final tail ("проверка.") is pasted on stop — zero duplication!
    expect(bridge.pastedTexts, ['проверка.']);
    expect(cubit.state.last, 'Привет, это проверка.');
    await cubit.close();
  });

  test('streaming applies vocabulary replacements live and supports HUD copy action', () async {
    final modelPath = os.join(
      os.modelsDir,
      'nemotron-3.5-asr-streaming-0.6b.q8_0.gguf',
    );
    DictationSettings(
      model: modelPath,
      streamingMode: true,
      streamingOutput: StreamingOutputMode.overlay,
    ).save();
    // Save a vocabulary replacement rule into Settings.
    Settings.save({
      'vocabularyDictationEnabled': true,
      'vocabulary': [
        {
          'id': 'v1',
          'phrase': 'катсуки',
          'replacement': 'Цукико',
          'enabled': true,
        },
      ],
    });

    final sock = _FakeSocket();
    final connected = Completer<void>();
    final bridge = _FakeBridge();
    final cubit = DictationCubit(
      bridge,
      server: _FakeServer(),
      initialHistory: const [],
      historyWriter: (_) async {},
      streamingSessionFactory: ({required port, required punctuate, required prompt}) =>
          RealtimeTranscriptionSession(
            port: port,
            punctuate: punctuate,
            prompt: prompt,
            connector: (_) async {
              if (!connected.isCompleted) connected.complete();
              return sock;
            },
          ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    await cubit.start();
    await connected.future.timeout(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    sock.incoming.add(
      jsonEncode({
        'type': 'conversation.item.input_audio_transcription.delta',
        'delta': 'Привет, катсуки работает',
      }),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Vocabulary replacement must appear immediately in live overlay text!
    expect(cubit.state.streamingText, 'Привет, Цукико работает');

    // Clicking "Копировать" on the HUD copies the live text without stopping.
    bridge._hudActions.add('copy');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(bridge.copiedTexts, ['Привет, Цукико работает']);
    expect(cubit.state.recording, isTrue);

    await cubit.cancel();
    await cubit.close();
  });
}
