# Файлы с несколькими дорожками: спецификация

02.12.2026. Основа: `docs/multitrack-analysis.md` и макеты `docs/images/multitrack/tsukiko-tracks-dialog-final.png`, `docs/images/multitrack/tsukiko-tracks-transcript.png`. Код по этой спецификации пишут два исполнителя параллельно в `/Users/yuko/tsukiko-multitrack` (ветка `multitrack`): «Логика» и «Интерфейс». Их файлы не пересекаются (раздел 4.5).

Что проверено перед написанием:

- Живой файл `2026-12-01_22-28-33.mp4`: 1:07:03, видео HEVC и три потока AAC 48 кГц stereo. Теги у дорожек: `handler_name=OBS Audio Handler`, `name=Track1…Track3`, `title` нет. У контейнера `encoder=OBS Studio (32.0.4)`. Битрейт третьей дорожки 2 kb/s (тишина).
- Плеера в проекте нет: в `pubspec.yaml` нет audioplayers/just_audio, в `macos/Runner/*.swift` нет AVAudioPlayer, miniaudio в `windows/runner` используется только для записи с микрофона.
- `tsukiko-transcribe` собирается `dart compile exe` без Flutter и лежит в `Contents/Helpers` (см. `tool/sign.sh`). Значит, всё про дорожки, что нужно CLI, живёт в Dart без Flutter и в отдельных процессах. MethodChannel (`bridge.dart`) для этого не годится: CLI его не видит.
- ffmpeg для Windows собран минимальным (`tool/build-ffmpeg.sh`): фильтров `amix` и `volumedetect` в нём нет, `ffprobe` нет. Есть `-map`, `aresample`, `pcm_s16le`, вывод в WAV. Поэтому смешивание и громкость считаются в Dart по готовым WAV, ffmpeg пересобирать не нужно.

## 1. Поведение для пользователя

### 1.1 Когда показывается окно выбора

1. Человек добавляет файл в очередь (кнопка, перетаскивание, «Открыть»). Для файлов-контейнеров (`.mp4 .mov .m4v .m4a .m4b .mkv .webm .mka .avi .ts .mts .3gp .wmv`) очередь спрашивает систему о дорожках (`os.probeAudio`).
2. Одна дорожка или ответа нет: всё как сейчас, окно не появляется.
3. Две и больше: запись встаёт в очередь с пометкой «3 дорожки», в фоне все дорожки выкладываются в WAV 16 кГц моно за один проход по файлу и меряется их громкость. Сразу открывается окно «В файле 3 звуковые дорожки». Пока идёт подготовка, в окне видны строки дорожек с именами, вместо волн полоса хода «Готовлю дорожки… 40%», кнопка «Расшифровать» неактивна. Подготовленные WAV потом идут в распознавание без повторной перекодировки.
4. Несколько многодорожечных файлов за раз: окна идут по одному, в порядке очереди.
5. Пока окно не закрыто, очередь эту запись не берёт (остальные считает как обычно).

### 1.2 Что в окне по умолчанию

- Имена: `title` дорожки из файла, иначе «Дорожка N». Тег `name=TrackN`, который пишет OBS, именем не считается: он ничего не говорит человеку.
- Дорожки, где почти тишина, сняты и помечены тегом «тишина» и подписью «Дорожка 3 · почти тишина». Остальные включены.
- Режим «По дорожкам».
- «Разделять голоса» выключено. В первом этапе переключатель стоит у каждой включённой нетихой дорожки: сколько на ней голосов, до диаризации неизвестно. Подписи «один голос / несколько голосов» и цветные блоки S1/S2 на волне из макета переносятся во второй этап (раздел 5).
- Если для такого набора дорожек сохранена схема (1.5), окно открывается заполненным из неё: имена, галочки, «Разделять голоса», режим, а «Запомнить» отмечено.

Тишина: WAV дорожки режется на секунды, по каждой считается RMS в dBFS. Дорожка тихая, если громче −50 dBFS меньше 1 % секунд. На живом файле это −91 dB против −26 и −30, запас огромный. Константы `silenceDb = -50`, `silenceShare = 0.01` в `lib/core/tracks.dart`.

### 1.3 Окно: элементы и что они делают

По макету `tsukiko-tracks-dialog-final.png`:

- Заголовок «В файле N звуковые дорожки», под ним имя файла, длительность, «Выберите, какие расшифровать. Имена попадут в расшифровку.»
- Шкала времени на всю длину файла с плейхедом. Щелчок или перетаскивание по шкале ставит плейхед. Слева кнопка ▶ и «12:41 / 1:07:03».
- Строка дорожки: чекбокс, ▶ прослушать, поле имени, подпись «Дорожка N» (с « · почти тишина» у тихой), переключатель «Разделять голоса» (только в режиме «По дорожкам»), волна (огибающая громкости одним цветом на дорожку), тег «тишина».
- Переключатель «По дорожкам | Смешать в одну».
- Чекбокс «Запомнить для записей из OBS». Если файл не из OBS (ни `encoder`, ни `handler_name` не содержат «OBS»): «Запомнить для файлов с такими дорожками».
- «Отмена» и «Расшифровать N дорожки» (N включённых; в режиме смешивания «Смешать и расшифровать»). Ни одной включённой: кнопка неактивна.

### 1.4 Прослушивание

Плеера в проекте нет, заводить зависимость ради превью не нужно. Самый дешёвый путь на обеих ОС:

- Логика вырезает из уже готового WAV дорожки 15 секунд с позиции плейхеда в отдельный маленький WAV (заголовок плюс кусок байтов, Dart). Для верхней ▶ вырезается смесь включённых дорожек (среднее отсчётов).
- Проигрывает его системной программой отдельным процессом:
  - macOS: `/usr/bin/afplay <файл>` (есть в любой системе);
  - Windows: `powershell -NoProfile -Command "(New-Object Media.SoundPlayer '<файл>').PlaySync()"` (.NET, путь с кириллицей доходит целым, потому что PowerShell получает строку широкой).
- Остановить: `process.kill()`. Новая ▶ гасит предыдущий процесс. Закрытие окна гасит процесс.
- Плейхед во время звучания едет таймером (100 мс) и останавливается в конце куска. Звук 16 кГц моно: для «кто на этой дорожке» хватает.
- До конца подготовки дорожек ▶ неактивна.

### 1.5 «Запомнить для записей из OBS»

- Ключ схемы: `"<obs|file>|<число дорожек>|<каналы через запятую>|<handler_name через запятую>"`, например `obs|3|2,2,2|OBS Audio Handler,OBS Audio Handler,OBS Audio Handler`. Метка `obs` ставится, если в `encoder` или `handler_name` есть «OBS»: схема записи OBS не ложится на чужой файл с теми же дорожками. AVFoundation `handler_name` не отдаёт, поэтому `tsukiko-media` читает его сам из атомов `hdlr` в `moov` (MP4/MOV), и ключ на macOS совпадает с Windows. Ложное совпадение ничего не стоит: окно всё равно показывается, просто заполненным.
- Хранится в `settings.json` полем `trackSchemes: { "<ключ>": <TrackPlan.toJson()> }`. Пишет очередь через `Settings.save`, как остальные настройки.
- При «Расшифровать» с отмеченным чекбоксом схема записывается; со снятым удаляется, если была.

### 1.6 Отмена, одна дорожка, смешивание

- «Отмена» (и Esc): запись убирается из очереди, её временные WAV удаляются. Это то же, что не добавлять файл. Чтобы распознать первую дорожку «как раньше», человек добавляет файл снова и выбирает одну.
- Одна дорожка в файле: окна нет, всё как сейчас (`os.toWav`).
- «По дорожкам» и включена одна дорожка: расшифровка обычная, без подписей (один источник, подписывать некого), но в JSON остаётся поле `tracks`.
- «Смешать в одну»: включённые дорожки складываются в один WAV в Dart (среднее отсчётов, длина по самой длинной), дальше обычный путь, включая общую галку «Определять спикеров». Подписей дорожек нет. Переключатели «Разделять голоса» в этом режиме скрыты.
- Не вышло прочитать или выложить дорожки (нет помощника в отладочной сборке, битый файл): запись остаётся в очереди без окна, распознаётся по-старому первая дорожка, в строке состояния «Не удалось прочитать дорожки «…», будет распознана первая».

### 1.7 Что происходит при распознавании «по дорожкам»

1. Для каждой включённой дорожки по порядку: обычный проход движка по её WAV; если у неё «Разделять голоса», после него диаризация этой дорожки, как сейчас для целого файла. В подписи записи «Дорожка 2 из 3: Discord, участники».
2. Тихая, но включённая дорожка без звука (`wavHasAudio` ложно) пропускается, остальные идут дальше.
3. Готовые части склеиваются в одну расшифровку: сегменты всех дорожек сортируются по началу, при равенстве по номеру дорожки. Пересечения реплик остаются как есть.
4. Сохранение рядом с исходником, в библиотеку и экспорт идут как сейчас, один раз по склеенному результату.
5. Время растёт примерно в число включённых дорожек.
6. Пауза и уступка диктовке работают внутри текущей дорожки (`resumeFrom` как сейчас), готовые дорожки держатся в памяти записи. После перезапуска приложения недосчитанная многодорожечная запись начинает с первой дорожки (`ponytail:` сохранять готовые части на диск, если это начнёт мешать).
7. Во время счёта центральная часть показывает живые сегменты только текущей дорожки (уже с её подписью). Склеенный текст появляется в конце.

## 2. Готовая расшифровка

По макету `tsukiko-tracks-transcript.png`.

### 2.1 Первый этап

- Метки строк: у дорожки без разделения голосов имя дорожки («Юко, микрофон»), у дорожки с разделением «Имя дорожки · S2» («Discord · S2»), где S2 это имя голоса (после переименования «Discord · Иван»). Цвет метки один на дорожку: все голоса Discord зелёные, микрофон синий. Делается без нового виджета: существующий `SpeakerLabel` получает уже составное имя из `Transcript.displaySpeakers`, цвет из `colorIndex`.
- Те же составные метки во всех форматах экспорта (txt, txt-ts, srt, vtt, md, json): `renderAs` берёт `t.displaySpeakers` вместо `t.speakers`.
- Правая панель, раздел «Дорожки» над моделью: строка на дорожку с иконкой, полем имени (переименование по Enter и по уходу фокуса) и глазом «скрыть реплики». Под списком прежний раздел голосов («Переименовать S1…») для голосов внутри дорожек.
- Скрытие реплик: глаз прячет сегменты дорожки из списка в центре. Это состояние экрана, в файл и экспорт не попадает и сбрасывается при смене записи.
- В очереди у записи бейдж «2 дорожки» (число включённых) и «3 дорожки» у записи, ждущей выбора.
- «Определить голоса» по готовой многодорожечной расшифровке в первом этапе недоступно (кнопка скрыта): голоса задаются в окне выбора.
- Слияние голосов предлагается только внутри одной дорожки.

### 2.2 Второй этап (отложено, чтобы первый был выполним)

- Плеер с волной, ±15 с, позицией и выделением строки при проигрывании. Плеера в приложении нет вовсе, это отдельная работа с выбором зависимости.
- Мини-монтажка дорожек с блоками речи и метками S1/S2 над текстом, переход по щелчку.
- Наушники «слушать только эту дорожку» (требует плеера).
- «· 2 дорожки» в шапке записи.

## 3. CLI и скилл

### 3.1 Ключ `--tracks`

```
tsukiko-transcribe --tracks list file.mp4
tsukiko-transcribe --tracks 1:"Юко",2:"Discord"+speakers file.mp4
tsukiko-transcribe --tracks mix file.mp4
```

- `list`: выкладывает дорожки, меряет громкость (ход в stderr) и печатает в stdout JSON, распознавания нет:
  ```json
  {"file": "/…/2026-12-01_22-28-33.mp4", "durationMs": 4023050,
   "tracks": [{"number": 1, "channels": 2, "codec": "aac", "title": null,
               "handler": "OBS Audio Handler", "loudnessDb": -25.6, "silent": false}]}
  ```
- Список выбора: элементы через запятую, `N[:имя][+speakers]`. Номера с 1, как в окне. Кавычки снимает оболочка, программа видит `1:Юко,2:Discord+speakers`. Запятая в имени не поддерживается. Без имени берётся `title` или «Дорожка N». Номер больше числа дорожек: ошибка с подсказкой `--tracks list`.
- `mix`: все дорожки в одну.
- `+speakers` у дорожки, как и общий `--speakers`, работает только через запущенное приложение с API (своей диаризации у CLI нет). Без приложения та же ошибка, что сейчас у `--speakers`.
- Через приложение: CLI сам читает дорожки, собирает `TrackPlan` и отдаёт его в `POST /transcribe` полем `tracks` (раздел 4.3). Своим ходом: `os.exportTracks` во временную папку, `transcribeHere` по каждому WAV, `mergeTracks`, вывод.
- Без `--tracks`: как сейчас (первая дорожка). Если дорожек 2+, в stderr: «в файле 3 звуковые дорожки, распознана только первая; список: --tracks list», в `--json` поле `"warning"` с тем же текстом. Старые вызовы агентов не ломаются.

### 3.2 JSON

В нашем JSON (`--format json`, файлы библиотеки):

```json
{"language": "ru",
 "tracks": [{"number": 1, "name": "Юко"}, {"number": 2, "name": "Discord"}],
 "segments": [{"from": 631000, "to": 634000, "text": "ну давайте…", "track": 1,
               "speaker": "t1", "label": "Юко", "overlap": false}],
 "speakers": [{"id": "t1", "name": "Юко", "colorIndex": 0}, …]}
```

`track` это номер дорожки, `label` готовая подпись для чтения (при чтении файла обратно игнорируется), `tracks` с именами. Старые файлы без этих полей читаются как раньше.

### 3.3 Скилл

В `skills/tsukiko/SKILL.md` абзац «Записи из OBS и видео с несколькими дорожками»: если в stderr пришло предупреждение о дорожках или это запись созвона, сначала `--tracks list`, тихие дорожки не брать, остальным дать имена по смыслу (микрофон хозяина, собеседники), дорожке с несколькими собеседниками `+speakers`, затем распознать с `--tracks`.

## 4. Технический контракт

### 4.1 Платформа (`lib/platform/os.dart` и реализации)

В `os.dart` рядом с `ProcListing` (они то, что отдаёт система, поэтому живут здесь, а `core/tracks.dart` их импортирует; так нет круга импортов):

```dart
class AudioTrack {
  const AudioTrack({
    required this.number,
    required this.channels,
    this.sampleRate = 0,
    this.codec = '',
    this.title,
    this.handler,
    this.language,
  });
  final int number;      // 1, 2, 3: порядок среди звуковых потоков файла (ffmpeg 0:a:number-1)
  final int channels;
  final int sampleRate;
  final String codec;
  final String? title;   // тег title; OBS его не пишет
  final String? handler; // handler_name; на macOS из атома hdlr (MP4/MOV)
  final String? language;
  Map<String, Object?> toJson();
  static AudioTrack fromJson(Map<String, Object?> j);
}

class MediaInfo {
  const MediaInfo({required this.durationMs, required this.tracks, this.encoder});
  final int durationMs;
  final List<AudioTrack> tracks;
  final String? encoder;  // тег encoder контейнера («OBS Studio (32.0.4)»)
  bool get fromObs;       // encoder или любой handler содержит «OBS»
  String get schemeKey;   // см. 1.5
}
```

Новые методы `abstract class Os` (раздел «звук»). `toWav` не меняется: одна дорожка и старые вызовы идут через него как раньше, дорожки через новые методы.

```dart
/// Звуковые дорожки файла. null: прочитать не вышло, работаем по-старому.
Future<MediaInfo?> probeAudio(String src);

/// Выложить дорожки [numbers] в `[dir]/track<N>.wav` (16 кГц, моно, PCM 16 бит,
/// простой заголовок WAVE_FORMAT_PCM) за один проход по файлу.
/// [onProgress] получает долю 0..1. Не вышло: StateError.
Future<void> exportTracks(String src, List<int> numbers, String dir,
    {void Function(double share)? onProgress});

/// Проиграть WAV отдельным процессом. Остановить: kill() у результата.
Future<Process> playWav(String wav);
```

**macOS.** `afconvert` и `afinfo` дорожку выбрать не умеют, MethodChannel не виден CLI. Поэтому маленькая программа на Swift `tsukiko-media` в `Contents/Helpers`, рядом с движком, по тому же образцу, что `tsukiko-transcribe`:

- Исходник `macos/Media/tsukiko_media.swift` (в цель Runner не входит, `project.pbxproj` не трогаем).
- Сборка в `tool/sign.sh`: `swiftc -O -target arm64-apple-macos13` и `-target x86_64-apple-macos13`, `lipo -create` в `$APP/Contents/Helpers/tsukiko-media`. Подпись подхватит существующий `find Helpers -perm -111`.
- `tsukiko-media probe <file>`: stdout JSON `{"durationMs":…, "encoder":…, "tracks":[{"number":1,"channels":2,"sampleRate":48000,"codec":"aac","title":null,"handler":"OBS Audio Handler","language":"und"}]}`. `AVURLAsset.loadTracks(withMediaType: .audio)`, каналы из `formatDescriptions`, `title` и `encoder` из метаданных, `handler` из атомов `hdlr` звуковых `trak` (читается только `moov`). Код выхода 0, иначе 2 и текст в stderr.
- `tsukiko-media export <file> <dir> <n1,n2,…>`: один `AVAssetReader`, по `AVAssetReaderAudioMixOutput(audioTracks: [track])` на дорожку (он сводит каналы в моно), настройки вывода: LinearPCM, 16000 Гц, 1 канал, 16 бит, little-endian, не float. Выходы читаются по кругу (`copyNextSampleBuffer` по очереди), иначе читатель встаёт. В stderr строки `progress=0.42`. Заголовок WAV пишется в начале, размеры дописываются в конце.
- `os_macos.dart` ищет помощник: `Platform.environment['TSUKIKO_MEDIA']` (тесты и отладка), затем `join(engineDir, 'tsukiko-media')`, затем `findExecutable('tsukiko-media')`. Не нашёл: `probeAudio` отдаёт null.
- `playWav`: `Process.start('/usr/bin/afplay', [wav])`.

**Windows.** ffmpeg уже в комплекте.

- `probeAudio`: `ffmpeg -hide_banner -i <src>` (код выхода 1 это норма), разбор stderr чистой функцией `parseFfmpegProbe(String text) → MediaInfo?` в `os_windows.dart` (верхний уровень, видна тестам): строка `Duration:`, строки `Stream #0:N…: Audio: <codec> …, <rate> Hz, <mono|stereo|5.1|N channels>`, блок `Metadata:` под каждой (`title`, `handler_name`, `language` из скобок), `encoder` контейнера.
- `exportTracks`: одна команда с несколькими выходами: `ffmpeg -y -i <src> -map 0:a:0 -vn -ac 1 -ar 16000 -c:a pcm_s16le track1.wav -map 0:a:1 … track2.wav`. Ход по `time=` в stderr относительно длительности. Путь с кириллицей обходится той же механикой, что в `toWav` (короткие имена или латинская копия): общую часть вынести из `toWav` в приватную функцию, не копировать.
- `playWav`: PowerShell `Media.SoundPlayer` (раздел 1.4).

### 4.2 Модель и чистые функции

**`lib/core/tracks.dart`** (новый, без Flutter; импортируют и приложение, и CLI):

```dart
const silenceDb = -50.0;
const silenceShare = 0.01;
const envelopeBuckets = 600;
const previewMs = 15000;

class TrackAnalysis {
  const TrackAnalysis({required this.loudnessDb, required this.silent, required this.envelope});
  final double loudnessDb;      // средний RMS, dBFS
  final bool silent;            // см. 1.2
  final List<double> envelope;  // 0..1, envelopeBuckets точек на всю длину
}

enum TrackMode { separate, mix }

class TrackChoice {
  const TrackChoice({required this.number, this.name = '', this.enabled = true, this.diarize = false});
  final int number;
  final String name;     // пусто: подставит очередь («Дорожка N»)
  final bool enabled;
  final bool diarize;    // «Разделять голоса»
  TrackChoice copyWith({String? name, bool? enabled, bool? diarize});
  Map<String, Object?> toJson();
  static TrackChoice fromJson(Map<String, Object?> j);
}

class TrackPlan {
  const TrackPlan({this.mode = TrackMode.separate, required this.tracks, this.remember = false});
  final TrackMode mode;
  final List<TrackChoice> tracks;  // все дорожки файла по номеру
  final bool remember;
  List<TrackChoice> get enabled;
  TrackPlan copyWith({TrackMode? mode, List<TrackChoice>? tracks, bool? remember});
  Map<String, Object?> toJson();   // remember не пишется
  static TrackPlan fromJson(Map<String, Object?> j);
}

/// Всё про дорожки одной записи очереди. Equatable.
class TrackSetup {
  const TrackSetup({
    required this.info,
    required this.wavDir,
    required this.analysis,
    required this.suggested,
    this.progress = 0,
    this.error,
    this.plan,
  });
  final MediaInfo info;
  final String wavDir;                   // systemTemp/tsukiko-tracks-XXXX
  final List<TrackAnalysis?> analysis;   // по позиции в info.tracks; null, пока считается
  final double progress;                 // подготовка 0..1
  final String? error;
  final TrackPlan suggested;             // что показать в окне (умолчания или схема)
  final TrackPlan? plan;                 // выбор человека; null, пока окно не закрыто
  bool get analyzing;                    // error == null && analysis.contains(null)
  bool get pending;                      // plan == null
  String wavFor(int number);             // '$wavDir/track$number.wav'
  TrackSetup copyWith({…});
}

TrackPlan suggestPlan(MediaInfo info, List<TrackAnalysis?> analysis, {TrackPlan? remembered});
Future<TrackAnalysis> analyzeWav(String wav);              // Isolate.run, читает кусками
Future<void> mixWavs(List<String> wavs, String dst);       // среднее, по самой длинной
Future<String> sliceWavs(List<String> wavs, int fromMs, int lengthMs, String dst);
Future<Process?> playTrackPreview(TrackSetup s, List<int> numbers, int fromMs,
    {int lengthMs = previewMs});                           // sliceWavs + os.playWav; null если нечего
Transcript mergeTracks(List<({TrackChoice track, Transcript part})> parts);
```

WAV на час одной дорожки весит около 115 МБ, поэтому `analyzeWav`, `mixWavs`, `sliceWavs` читают файл кусками через `RandomAccessFile` и не грузят его целиком (`wavToSamples` для этого не годится). `analyzeWav` и `mixWavs` идут в `Isolate.run`, чтобы не морозить окно.

`mergeTracks`:

- сегменты части дорожки N получают `track: N` и `speaker`: `t{N}` без голосов или `t{N}:{id}` с голосами (`t2:S1`);
- голоса: `SpeakerInfo(id: 't{N}', name: <имя дорожки>)` или `SpeakerInfo(id: 't{N}:S1', name: <имя голоса из части>)`, `colorIndex = N - 1` у всех голосов дорожки, `talkMs/turns/firstMs/lastMs` как в `speakerRoster`;
- `tracks` = `TranscriptTrack(N, имя)` по всем частям; `lang` у части с наибольшим `talkMs`; `diarization` из первой части, где он есть;
- сортировка по `from`, затем по номеру дорожки.

**`lib/core/transcript.dart`** (меняет Логика):

```dart
class TranscriptTrack {
  const TranscriptTrack(this.number, this.name);
  final int number;
  final String name;
  Map<String, Object> toJson();
  static TranscriptTrack? fromJson(Object? v);
}

// Segment: новое поле
final int? track;  // номер дорожки; null у записи без дорожек
// конструктор `this.track`, перенос в withText/withSpeaker, разбор в _parseOwnJson,
// склейка соседних сегментов (около строки 452) переносит track.

// Transcript: новое поле
final List<TranscriptTrack> tracks;   // const [] по умолчанию; copyWith(tracks:)
String trackName(int number);
/// Голоса с готовыми подписями: 't2' → имя дорожки, 't2:S1' → «Discord · S1».
/// Без дорожек это те же speakers.
List<SpeakerInfo> get displaySpeakers;
```

`renderAs` и `api_server.dart` подписывают через `displaySpeakers`. `renderJson` пишет `tracks`, `track` и `label` (раздел 3.2). `speakerRoster` после слияния и переназначения сохраняет имена через `previous`, поэтому ids вида `t2:S1` ему подходят без правки.

### 4.3 Очередь

**`job.dart`:**

```dart
final TrackSetup? tracks;          // null у обычной записи
final List<Transcript> trackParts; // готовые дорожки текущего прохода, в памяти
```

`copyWith(tracks:, trackParts:, clearTracks:)`, оба в `props`. `reset` сохраняет `tracks` (с `plan`), очищает `trackParts`.

**`queue_event.dart`:**

```dart
FilesAdded(Iterable<String> paths, {bool askTracks = true})  // API передаёт false: без окна, как раньше
class TracksChosen extends QueueEvent   { const TracksChosen(this.path, this.plan); final String path; final TrackPlan plan; }
class TracksDismissed extends QueueEvent { const TracksDismissed(this.path); final String path; }
class TrackRenamed extends QueueEvent   { const TrackRenamed(this.job, this.number, this.name); final Job job; final int number; final String name; }
// внутреннее, интерфейс не шлёт:
class TracksPrepared extends QueueEvent { const TracksPrepared(this.path, this.setup); final String path; final TrackSetup setup; }
```

**`queue_state.dart`:** новых полей нет, один геттер:

```dart
/// Запись, для которой ждут выбора дорожек. Окно показывается, пока она есть.
Job? get trackPrompt => jobs.where((j) => j.tracks?.pending ?? false).firstOrNull;
```

**`queue_bloc.dart`:**

- `_onFilesAdded`: для контейнеров при `askTracks` зовёт `os.probeAudio`. 2+ дорожки: `Job(tracks: TrackSetup(analysis: [null…], suggested: suggestPlan(info, [], remembered: <схема из settings>)))`, затем в фоне `os.exportTracks` во `wavDir` и `analyzeWav` по каждой; ход и итог приходят событием `TracksPrepared` (после анализа `suggested` пересчитывается с учётом тишины, если схемы нет). Ошибка: `tracks` снимается, статус `statusTracksUnreadable`.
- `TracksChosen`: пустые имена заменяются на `trackDefaultName(n)`, `plan` пишется в `tracks`, схема пишется или удаляется (`Settings.save`), статус «Файл добавлен».
- `TracksDismissed`: запись убирается, `wavDir` удаляется.
- `TrackRenamed`: правит `transcript.tracks`, пересохраняет рядом с исходником и в библиотеке, как `SpeakerRenamed`. `SpeakerRenamed` с id `t{N}` переводится в `TrackRenamed`.
- `_run`: пропускает записи с `tracks?.pending == true`.
- `_runOne`: середину (движок, пауза, разбор JSON, `_diarizeStep`) вынести в `Future<Transcript?> _recognizeWav(Job it, String wav, RunOptions opts, String base, Emitter emit)`. Тогда:
  - `tracks == null`: `os.toWav` и `_recognizeWav`, как сейчас;
  - `mix`: `mixWavs(enabled → wavFor)` в `$base.wav`, затем `_recognizeWav` с общими `opts`;
  - `separate`: по `plan.enabled`, начиная с `trackParts.length`: нет WAV (после перезапуска или «распознать заново»): `os.exportTracks` заново; `opts.copyWith(diarize: choice.diarize)`; детали «Дорожка i из k: имя»; часть в `trackParts`. В конце `mergeTracks`, дальше общее окончание (рядом с исходником, библиотека, `JobState.done`).
- `wavDir` удаляется после успешного распознавания, при удалении записи из очереди и при отмене окна. При старте очередь удаляет забытые `systemTemp/tsukiko-tracks-*`.
- `DiarizationRequested` по расшифровке с `tracks.length > 1`: ничего не делает (первый этап).
- `_persistPaused` добавляет `tracks.plan` и `info`, чтобы после перезапуска запись не спрашивала дорожки заново (готовые части не сохраняются, см. 1.7).

**`api_server.dart`:** `POST /transcribe` принимает необязательное `"tracks": <TrackPlan.toJson()>`. Есть: `FilesAdded([path], askTracks: false)`, `os.probeAudio`, `TracksChosen`. Нет и дорожек 2+: распознаётся первая, в ответе `"warning"`. Подписи голосов в отчёте через `displaySpeakers`.

**Строки, которые нужны логике** (добавляет Логика на шаге 0, раздел 4.6):

| ключ | ru | en |
|---|---|---|
| `trackDefaultName(n)` | Дорожка {n} | Track {n} |
| `jobDetailTrackOf(n, total, name)` | Дорожка {n} из {total}: {name} | Track {n} of {total}: {name} |
| `jobDetailTracksPreparing(percent)` | Готовлю дорожки… {percent}% | Preparing tracks… {percent}% |
| `statusTracksUnreadable(name)` | Не удалось прочитать дорожки «{name}», будет распознана первая | Couldn't read the tracks of “{name}”, the first one will be transcribed |

### 4.4 Интерфейс

- `widgets/tracks_dialog.dart` (новый): `Future<void> showTracksDialog(BuildContext context, Job job)`. Внутри `BlocBuilder` по этой записи (`state.jobs` по `job.path`), чтобы подхватывать ход подготовки. Своё состояние: правка плана (от `tracks.suggested`), позиция плейхеда, текущий процесс превью. Шлёт `TracksChosen` или `TracksDismissed`. Превью через `playTrackPreview`, процесс гасится в `dispose`. Волна: `CustomPainter` по `envelope`. Если после открытия окна пришла схема или тишина, а человек эту дорожку ещё не трогал, умолчания этой дорожки обновляются из `suggested`.
- `widgets/tracks_section.dart` (новый): раздел «Дорожки» правой панели. Вход: `Transcript`, `Set<int> hidden`, `onRename(int number, String name)`, `onToggleHidden(int number)`. Показывается, когда `transcript.tracks.length > 1`.
- `home_page.dart`: `BlocListener` по `state.trackPrompt?.path` открывает окно; список сегментов фильтрует скрытые дорожки (`Set<int>` в состоянии страницы на запись) и передаёт `SegmentRow` `transcript.displaySpeakers`; правая панель ставит `TracksSection` над разделами настроек; `SpeakersSection` получает `onDiarize: null` для многодорожечной расшифровки.
- `widgets/queue_row.dart`: бейдж «N дорожки».
- `widgets/speakers.dart`: в многодорожечной расшифровке список голосов без `t{N}` (это сами дорожки, их переименовывают в «Дорожках»), имена из `displaySpeakers`, слияние только внутри одной дорожки (одинаковый префикс `t{N}:`).
- `widgets/segment_row.dart`: правок не ждём, метка приходит готовой. Если понадобится, файл за Интерфейсом.
- Строки окна и панели (ru/en), добавляет Интерфейс:
  `tracksDialogTitle(count)` (ICU plural «В файле {count} звуковые дорожки»), `tracksDialogSubtitle(file, duration)`, `trackSubtitle(n)` «Дорожка {n}», `trackSilentNote` «почти тишина», `trackSilentTag` «тишина», `trackSplitVoices` «Разделять голоса», `tracksModeSeparate` «По дорожкам», `tracksModeMix` «Смешать в одну», `tracksRememberObs` «Запомнить для записей из OBS», `tracksRememberSame` «Запомнить для файлов с такими дорожками», `tracksConfirm(count)` (plural «Расшифровать {count} дорожки»), `tracksConfirmMix` «Смешать и расшифровать», `tracksPreparing` «Готовлю дорожки…», `trackPlayTooltip` «Прослушать 15 секунд», `trackStopTooltip` «Остановить», `tracksBadge(count)` (plural «{count} дорожки»), `tracksSectionTitle` «Дорожки», `trackHideTooltip` «Скрыть реплики», `trackShowTooltip` «Показать реплики». «Отмена» берётся из существующей строки.

### 4.5 Файлы каждого исполнителя

**Логика** создаёт:
- `lib/core/tracks.dart`
- `macos/Media/tsukiko_media.swift`
- `test/core/tracks_test.dart`
- `test/features/queue/queue_tracks_test.dart`
- `test/fixtures/three_tracks.mp4` (3 с, три дорожки: 440 Гц, 880 Гц, тишина; `ffmpeg -f lavfi -i sine=440:d=3 -f lavfi -i sine=880:d=3 -f lavfi -i anullsrc=d=3 -map 0 -map 1 -map 2 -c:a aac -shortest three_tracks.mp4`)
- `test/fixtures/ffmpeg_probe_obs.txt` (вывод `ffmpeg -hide_banner -i` живого файла, только текст)

**Логика** меняет:
- `lib/platform/os.dart`, `lib/platform/os_macos.dart`, `lib/platform/os_windows.dart`
- `lib/core/transcript.dart` (и `lib/core/speakers.dart`, если понадобится)
- `lib/features/queue/job.dart`, `queue_bloc.dart`, `queue_event.dart`, `queue_state.dart`
- `lib/features/api/api_server.dart`
- `lib/cli/transcribe.dart` (`--tracks`, `transcribeHere(…, {String? wav})`, предупреждение)
- `skills/tsukiko/SKILL.md`, `docs/architecture.md`
- `tool/sign.sh`
- `lib/l10n/app_ru.arb`, `lib/l10n/app_en.arb`: только на шаге 0, четыре ключа из 4.3
- тесты: `test/support/fake_os.dart` (заглушки новых методов), `test/core/models_test.dart`, `test/platform/engine_paths_test.dart`, `test/platform/os_test.dart` (если их фейки `implements Os`), `test/platform/os_windows_test.dart`, `test/platform/os_macos_test.dart`, `test/core/speaker_render_test.dart`, `test/cli/transcribe_test.dart`, `test/features/queue/queue_bloc_test.dart` (если сломается от `FilesAdded`)

**Интерфейс** создаёт:
- `lib/features/queue/widgets/tracks_dialog.dart`
- `lib/features/queue/widgets/tracks_section.dart`
- `test/features/queue/tracks_dialog_test.dart`
- `test/features/queue/tracks_section_test.dart`

**Интерфейс** меняет:
- `lib/features/queue/home_page.dart`
- `lib/features/queue/widgets/queue_row.dart`, `widgets/speakers.dart`, `widgets/segment_row.dart` (если нужно)
- `lib/l10n/app_ru.arb`, `lib/l10n/app_en.arb` после шага 0
- `test/features/queue/queue_row_test.dart`, `test/features/queue/speakers_queue_test.dart`, `test/features/queue/segment_row_test.dart`

`job.dart` за Логикой, `home_page.dart` за Интерфейсом. Нужна правка в чужом файле: написать ведущему, не править самому.

### 4.6 Порядок

1. **Шаг 0, Логика (1–2 часа).** Заготовка контракта, которая собирается: `AudioTrack`, `MediaInfo` и три метода в `os.dart` (в реализациях пока `null` / `UnsupportedError`), `lib/core/tracks.dart` с классами целиком и функциями-заглушками, `TranscriptTrack`, `Segment.track`, `Transcript.tracks`, `displaySpeakers`, поля `Job`, события, геттер `trackPrompt`, четыре строки в arb, заглушки в `test/support/fake_os.dart`. `flutter analyze` чистый, коммит «Multitrack: contract skeleton». После этого arb переходит Интерфейсу.
2. Дальше параллельно. Интерфейс строит окно на `TrackSetup`, собранном руками в тестах, и не ждёт настоящей платформы.
3. Коммитит каждый только свои файлы (`git add <путь>`, без `git add -A`). Тесты гонять только свои файлы: `flutter test test/…`.

**Шаг 0 выполнен** (коммит `multitrack: contract skeleton`). Уточнения к контракту, как он лёг в код:

- Реализованы сразу: `AudioTrack`/`MediaInfo` (с `toJson`/`fromJson`, `fromObs`, `schemeKey`), все классы `tracks.dart` (`TrackChoice`, `TrackPlan`, `TrackSetup`, `TrackAnalysis` на Equatable), `suggestPlan`, `mergeTracks`, `TranscriptTrack`, `Segment.track`, `Transcript.tracks/trackName/displaySpeakers`, JSON и `renderAs` с подписями через `displaySpeakers`, поля `Job.tracks/trackParts/clearTracks`, события, `QueueState.trackPrompt`, четыре строки arb.
- Заглушки (`UnimplementedError`): `analyzeWav`, `mixWavs`, `sliceWavs`, `playTrackPreview`. В `os_macos.dart` и `os_windows.dart`: `probeAudio` отдаёт null, `exportTracks` и `playWav` бросают `UnsupportedError`. `FilesAdded.askTracks` пока очередью не читается, `TracksChosen/Dismissed/Renamed/Prepared` не обрабатываются.
- `TrackSetup.copyWith({analysis, progress, error, suggested, plan})`: сбросить `error` или `plan` в null нельзя, пересоздавай `TrackSetup`. `suggestPlan` с `remembered` возвращает схему с `remember: true`, если число дорожек совпало.
- `Transcript.trackName(n)` без имени отдаёт «Дорожка N» по-русски (в `core` нет переводов); очередь обязана заполнять `TranscriptTrack.name` через `trackDefaultName`.
- В JSON `label` пишется для сегментов, чей голос есть в `displaySpeakers`. `collapseRepeats` не склеивает повторы из разных дорожек.

### 4.7 Тесты

Логика:
- `tracks_test.dart`: `TrackPlan`/`TrackChoice` JSON туда-обратно; `schemeKey`; `suggestPlan` (тишина снята, `title` в имени, схема важнее умолчаний); `analyzeWav` на синтетических WAV (синус против нулей, длина огибающей); `mixWavs` разной длины; `sliceWavs` у границ; `mergeTracks` (порядок, ids `t1`/`t2:S1`, `track`, `displaySpeakers`, `colorIndex`).
- `speaker_render_test.dart`: метки во всех форматах; `parseTranscriptJson(renderJson(t))` сохраняет `track` и `tracks`.
- `os_windows_test.dart`: `parseFfmpegProbe` на `ffmpeg_probe_obs.txt` (3 дорожки, stereo, handler, длительность 4023050 мс).
- `os_macos_test.dart` (только на macOS, пропуск без `swiftc`): собрать помощник во временную папку, `TSUKIKO_MEDIA`, `probeAudio(three_tracks.mp4)` даёт 3 дорожки, `exportTracks` даёт WAV, где у дорожки 2 частота около 880 Гц (по переходам через ноль), у дорожки 3 тишина.
- `queue_tracks_test.dart` (фейковый `os` и движок как в `queue_bloc_test.dart`): 3 дорожки → `trackPrompt`; `TracksDismissed` убирает запись; `separate` на двух дорожках зовёт движок дважды и склеивает; `mix` зовёт один раз; `TrackRenamed`; `askTracks: false` идёт старым путём.
- `transcribe_test.dart`: разбор `--tracks list|mix|1:Юко,2:Discord+speakers`, ошибки (номер вне списка, пустой элемент).

Интерфейс:
- `tracks_dialog_test.dart`: строк по числу дорожек; тихая снята и с тегом; во время подготовки кнопка неактивна; число в «Расшифровать N дорожки» следует за галочками; «Смешать в одну» прячет «Разделять голоса»; «Расшифровать» шлёт `TracksChosen` с планом; «Отмена» шлёт `TracksDismissed`.
- `tracks_section_test.dart`: переименование шлёт `TrackRenamed`; глаз прячет сегменты дорожки.
- `queue_row_test.dart`: бейдж; `segment_row_test.dart`: составная метка.

Проверка на живом файле (Логика, в конце): вырезать 2 минуты с 10-й минуты с сохранением всех дорожек (`ffmpeg -ss 600 -t 120 -i … -map 0:a -c copy` в scratchpad), прогнать CLI с `--tracks list` и `--tracks 1:Юко,2:Discord`, сверить с ручной расшифровкой Codex, кусок удалить.

## 5. Этапы

**Первый этап** (около 5 дней на двоих):
- `probeAudio`, `exportTracks`, `playWav` на macOS (помощник `tsukiko-media`) и Windows (ffmpeg);
- окно выбора: имена, галочки, тишина, огибающая, плейхед, прослушивание 15 с, «Разделять голоса», «По дорожкам | Смешать в одну», «Запомнить»;
- конвейер по дорожкам и смешивание в очереди, склейка, составные метки во всех форматах и в JSON;
- раздел «Дорожки» в правой панели с переименованием и скрытием реплик, бейдж в очереди;
- CLI `--tracks list|mix|выбор`, предупреждение без ключа, поле `tracks` в API, абзац в скилле.

**Второй этап:**
- плеер в окне расшифровки, мини-монтажка с блоками и S1/S2, наушники «только эта дорожка», «· 2 дорожки» в шапке;
- подсказка «один голос / несколько голосов» в окне: быстрая диаризация куска на 2–3 минуты речи каждой нетихой дорожки, по ней умолчание «Разделять голоса» и цветные блоки S1/S2 на волне;
- сменить выбор дорожек у записи, уже стоящей в очереди или готовой;
- «Определить голоса» по готовой многодорожечной расшифровке;
- сохранение готовых дорожек на диск для продолжения после перезапуска;
- гашение эха (одна фраза в двух дорожках).

## 6. Риски и вопросы владельцу

1. **Подготовка до окна занимает время.** На часовом файле выложить три дорожки займёт, по оценке, от 15 до 60 секунд; окно открывается сразу, но «Расшифровать» ждёт. Устраивает, или кнопку разрешить сразу, а тишину досчитывать перед распознаванием?
2. **Отмена убирает файл из очереди.** Альтернатива: «Отмена» оставляет запись с распознаванием первой дорожки, как раньше. Что удобнее?
3. **Новый помощник в `Contents/Helpers`.** Ещё одна подписанная программа на Swift в сборке macOS; без неё выбор дорожек на Mac невозможен. Проверяется только в CI-сборке `[build-macos]`.
4. **Диск.** Временные WAV около 115 МБ на час на дорожку (350 МБ на трёхдорожечный час), удаляются после распознавания и при отмене.
5. **«Разделять голоса» по умолчанию выключено** в первом этапе, до подсказки из второго. Для Discord-дорожки человек включает его один раз и ставит «Запомнить». Так годится?
6. **Сдвиг дорожек и mkv на macOS (не исправлено).** AVFoundation при чтении через `AVAssetReader` не добирает начальный сдвиг дорожки (`start_time` больше нуля): такая дорожка окажется короче и сместится относительно остальных, а метки времени склеенной расшифровки поедут. У OBS-записей сдвиг нулевой, поэтому на них не проявляется. Контейнер mkv AVFoundation не читает вовсе: на macOS окно дорожек для mkv не откроется, файл распознаётся как раньше (первая дорожка через afconvert, если он вообще открывается). На Windows ffmpeg читает оба случая.
