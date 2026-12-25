import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tsukiko/core/recognition.dart';
import 'package:tsukiko/core/streaming_session.dart';
import 'package:tsukiko/core/whisper_server.dart';

import '../support/fake_os.dart';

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

void main() {
  group('recognitionModelSupportsStreaming', () {
    test('returns true for NeMo cache-aware streaming GGUF models', () {
      expect(
        recognitionModelSupportsStreaming(
          '/models/nemotron-3.5-asr-streaming-0.6b.q8_0.gguf',
        ),
        isTrue,
      );
      expect(
        recognitionModelSupportsStreaming(
          '/models/nemotron-speech-streaming-en-0.6b.q8_0.gguf',
        ),
        isTrue,
      );
    });

    test('returns false for whisper.cpp, Parakeet TDT, and empty paths', () {
      expect(
        recognitionModelSupportsStreaming('/models/ggml-large-v3-turbo.bin'),
        isFalse,
      );
      expect(
        recognitionModelSupportsStreaming('/models/parakeet-tdt-0.6b-v3.q8_0.gguf'),
        isFalse,
      );
      expect(recognitionModelSupportsStreaming(''), isFalse);
    });
  });

  group('StreamingDeltaTracker', () {
    test('tracks incremental additions cleanly without duplicating emitted text', () {
      final t = StreamingDeltaTracker();
      expect(t.nextUnsent('Привет'), 'Привет');
      t.markEmitted('Привет');
      expect(t.nextUnsent('Привет'), '');
      expect(t.nextUnsent('Привет мир'), ' мир');
      t.markEmitted(' мир');
      expect(t.emitted, 'Привет мир');
      expect(t.remainingForFinal('Привет мир!'), '!');
    });

    test('buffers deltas when window switches and flushes cleanly', () {
      final t = StreamingDeltaTracker();
      t.markEmitted('Один');
      final d1 = t.nextUnsent('Один два');
      expect(d1, ' два');
      t.enqueueBuffer(d1);
      expect(t.hasBuffered, isTrue);

      final d2 = t.nextUnsent('Один два три');
      expect(d2, ' три');
      t.enqueueBuffer(d2);

      final flushed = t.takeBuffered();
      expect(flushed, ' два три');
      expect(t.hasBuffered, isFalse);
      t.markEmitted(flushed);
      expect(t.emitted, 'Один два три');
      expect(t.remainingForFinal('Один два три'), '');
    });

    test('returns full text when nothing was emitted yet', () {
      final t = StreamingDeltaTracker();
      expect(t.remainingForFinal('Готовый текст'), 'Готовый текст');
    });
  });

  group('RealtimeTranscriptionSession', () {
    test('sends session.update, flushes pre-connect PCM, emits deltas and commits', () async {
      final sock = _FakeSocket();
      final session = RealtimeTranscriptionSession(
        port: 12345,
        punctuate: true,
        prompt: 'Цукико',
        connector: (_) async => sock,
      );

      final updates = <StreamingTranscriptUpdate>[];
      session.updates.listen(updates.add);

      // Enqueue audio before connect completes.
      final chunk1 = Uint8List.fromList([1, 2, 3, 4]);
      session.addPcm(chunk1);

      expect(await session.connect(), isTrue);
      expect(sock.sent.length, 2);
      final initMsg = jsonDecode(sock.sent[0] as String) as Map<String, dynamic>;
      expect(initMsg['type'], 'session.update');
      expect((initMsg['session'] as Map)['sample_rate'], 16000);
      expect((initMsg['session'] as Map)['automatic_punctuation'], isTrue);
      expect((initMsg['session'] as Map)['prompt'], 'Цукико');
      expect(sock.sent[1], chunk1);

      // Stream live PCM chunk.
      final chunk2 = Uint8List.fromList([5, 6, 7, 8]);
      session.addPcm(chunk2);
      expect(sock.sent[2], chunk2);

      // Receive delta and completed events.
      sock.incoming.add(
        jsonEncode({
          'type': 'conversation.item.input_audio_transcription.delta',
          'delta': 'Привет ',
        }),
      );
      sock.incoming.add(
        jsonEncode({
          'type': 'conversation.item.input_audio_transcription.completed',
          'transcript': 'Привет, мир!',
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(updates.length, 2);
      expect(updates[0].partial, 'Привет ');
      expect(updates[1].committed, 'Привет, мир!');
      expect(updates[1].partial, '');

      // Finish sends commit and waits for committed ack.
      final finishFuture = session.finish();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final commitMsg = jsonDecode(sock.sent.last as String) as Map<String, dynamic>;
      expect(commitMsg['type'], 'input_audio_buffer.commit');
      sock.incoming.add(jsonEncode({'type': 'input_audio_buffer.committed'}));

      final result = await finishFuture;
      expect(result, 'Привет, мир!');
      expect(sock.closed, isTrue);
    });

    test('cancel closes socket without sending commit', () async {
      final sock = _FakeSocket();
      final session = RealtimeTranscriptionSession(
        port: 12345,
        connector: (_) async => sock,
      );
      expect(await session.connect(), isTrue);
      await session.cancel();
      expect(sock.closed, isTrue);
      expect(
        sock.sent.whereType<String>().any((s) => s.contains('commit')),
        isFalse,
      );
    });
  });

  group('DictationSettings persistence for streaming and AEC', () {
    useTempSupportDir('tsukiko-streaming-settings');

    test('saves and loads streaming and systemAudioCancellation fields', () {
      final s = DictationSettings(
        streamingMode: true,
        streamingOutput: StreamingOutputMode.overlay,
        streamingWindowBehavior: StreamingWindowBehavior.followActiveWindow,
        systemAudioCancellation: true,
      );
      s.save();

      final loaded = DictationSettings.load();
      expect(loaded.streamingMode, isTrue);
      expect(loaded.streamingOutput, StreamingOutputMode.overlay);
      expect(
        loaded.streamingWindowBehavior,
        StreamingWindowBehavior.followActiveWindow,
      );
      expect(loaded.systemAudioCancellation, isTrue);
    });
  });
}
