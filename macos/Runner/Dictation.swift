import AVFoundation
import Cocoa
import FlutterMacOS
import ServiceManagement

/// Прослойка диктовки: перехват клавиш, запись с микрофона, вставка текста
/// и панель у строки меню.
///
/// Всё это живёт на отдельном движке Flutter — том, что рисует панель.
/// Он работает и когда панель спрятана, поэтому диктовка не зависит от
/// того, открыто ли главное окно.

// ── сочетания клавиш ────────────────────────────────────────────────────────

private let modifierFlags: [(String, CGEventFlags)] = [
  ("fn", .maskSecondaryFn),
  ("ctrl", .maskControl),
  ("opt", .maskAlternate),
  ("shift", .maskShift),
  ("cmd", .maskCommand),
]

private let sidedModifierNames: [CGKeyCode: String] = [
  54: "rightcmd", 55: "leftcmd",
  56: "leftshift", 60: "rightshift",
  58: "leftopt", 61: "rightopt",
  59: "leftctrl", 62: "rightctrl",
  63: "fn",
]

private let sidedDeviceMasks: [CGKeyCode: UInt64] = [
  55: 0x08,       // leftcmd
  54: 0x10,       // rightcmd
  56: 0x02,       // leftshift
  60: 0x04,       // rightshift
  58: 0x20,       // leftopt
  61: 0x40,       // rightopt
  59: 0x01,       // leftctrl
  62: 0x20000000, // rightctrl
]

private func modifierFamily(_ raw: String) -> String {
  var name = raw.lowercased()
  if name.hasPrefix("left") { name.removeFirst(4) }
  if name.hasPrefix("right") { name.removeFirst(5) }
  switch name {
  case "alt": return "opt"
  case "win": return "cmd"
  default: return name
  }
}

private func isSidedModifier(_ name: String) -> Bool {
  name.hasPrefix("left") || name.hasPrefix("right")
}

private func modifiersCanCoincide(_ a: String, _ b: String) -> Bool {
  if a == b { return true }
  guard modifierFamily(a) == modifierFamily(b) else { return false }
  // Общее имя из настроек прежних версий — маска любого физического бока.
  return !isSidedModifier(a) || !isSidedModifier(b)
}

private func modifiersContain(_ current: Set<String>, _ expected: Set<String>) -> Bool {
  expected.allSatisfy { wanted in
    current.contains { modifiersCanCoincide(wanted, $0) }
  }
}

private func modifiersMatch(_ current: Set<String>, _ expected: Set<String>) -> Bool {
  current.count == expected.count && modifiersContain(current, expected)
    && modifiersContain(expected, current)
}

private func modNames(_ flags: CGEventFlags, physical: Set<String>) -> Set<String> {
  var out = physical
  // Если tap включился, когда модификатор уже держали, его физическая
  // сторона неизвестна. Оставляем старое общее имя: прежний бинд сработает,
  // а новый позиционный честно подождёт следующего полного нажатия.
  for (name, mask) in modifierFlags where flags.contains(mask) {
    if !physical.contains(where: { modifierFamily($0) == name }) {
      out.insert(name)
    }
  }
  return out
}

private let keyCodes: [String: CGKeyCode] = [
  "space": 49, "return": 36, "tab": 48, "escape": 53, "delete": 51,
  "forwarddelete": 117, "enter": 76,
  "left": 123, "right": 124, "down": 125, "up": 126,
  "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
  "-": 27, "=": 24, "[": 33, "]": 30, "\\": 42, ";": 41, "'": 39,
  ",": 43, ".": 47, "/": 44, "`": 50,
  "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8,
  "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
  "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45,
  "m": 46,
  "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28,
  "9": 25, "0": 29,
  "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98,
  "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105,
  "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80,
  "f20": 90,
]

private let keyNames: [CGKeyCode: String] = {
  var out = [CGKeyCode: String]()
  for (name, code) in keyCodes { out[code] = name }
  return out
}()

/// Имя клавиши для передачи в Dart и обратно. Незнакомую называем её
/// кодом — тогда назначить можно действительно любую, а не только ту,
/// что мы заранее перечислили.
/// За сколько должен уложиться второй стук. Столько же ждёт система
/// от своего «двойного fn»: короче — не успеть, длиннее — начнёт ловить
/// два независимых нажатия как одно двойное.
private let doubleTapWindow: TimeInterval = 0.4

/// Дольше этого держат, а не стукают. Затянувшееся нажатие двойным
/// не считается — иначе «держать и говорить» ловилось бы как стук.
private let tapMaxHold: TimeInterval = 0.25

/// Дольше этого «зажатая» обычная клавиша без автоповтора считается
/// залипшей. Самая долгая задержка до повтора в системе — две секунды.
private let staleKeyAfter: TimeInterval = 5

/// Клавиши-модификаторы: ⇧ ⌃ ⌥ ⌘ fn и их правые двойники, плюс Caps Lock.
///
/// Некоторые клавиатуры (глобус на новых Mac) шлют на модификатор ещё и
/// обычное нажатие клавиши. Если его засчитать, «fn» превращается в
/// «fn + #63»: модификатор и он же в виде клавиши. Считаем такие коды
/// только модификаторами — какие из них нажаты, и без того видно по флагам.
private let modifierKeyCodes = Set(sidedModifierNames.keys).union([57])

private func keyName(_ code: CGKeyCode) -> String {
  keyNames[code] ?? "#\(code)"
}

private func keyCode(_ name: String) -> CGKeyCode? {
  if let known = keyCodes[name] { return known }
  guard name.hasPrefix("#"), let raw = UInt16(name.dropFirst()) else { return nil }
  return CGKeyCode(raw)
}

/// Назначенное сочетание: набор модификаторов и набор обычных клавиш.
///
/// Именно набор, а не одна клавиша. Раньше сочетание было либо
/// «модификаторы плюс одна клавиша», либо «одни модификаторы», а обычную
/// клавишу в одиночку взять было нельзя вовсе — назначить «Y» или «X+Y»
/// не получалось. Теперь правило одно на все случаи.
private struct HotkeySpec {
  var mods = Set<String>()
  var keys = Set<CGKeyCode>()

  /// Сколько раз стукнуть. Двойное нажатие — это когда сочетание нажали
  /// и отпустили дважды подряд быстрее, чем за [doubleTapWindow].
  var taps = 1

  var isEmpty: Bool { mods.isEmpty && keys.isEmpty }
  var isDouble: Bool { taps >= 2 }

  init() {}

  init(mods: Set<String>, keys: Set<CGKeyCode>, taps: Int = 1) {
    self.mods = mods
    self.keys = keys
    self.taps = taps
  }

  init(_ raw: [String: Any]?) {
    guard let raw else { return }
    mods = Set((raw["mods"] as? [String]) ?? [])
    taps = (raw["taps"] as? Int) ?? 1
    if let names = raw["keys"] as? [String] {
      keys = Set(names.compactMap(keyCode))
    } else if let name = raw["key"] as? String, let code = keyCode(name) {
      // Настройки прежних сборок: там клавиша была одна.
      keys = [code]
    }
  }

  /// Сочетание зажато целиком.
  ///
  /// Совпадение строгое: fn+ctrl не должно срабатывать на fn+ctrl+cmd,
  /// иначе диктовка вклинивалась бы в чужие сочетания.
  func pressed(_ mods: Set<String>, _ held: Set<CGKeyCode>) -> Bool {
    !isEmpty && modifiersMatch(mods, self.mods) && held == keys
  }

  func contained(in mods: Set<String>, _ held: Set<CGKeyCode>) -> Bool {
    !isEmpty && modifiersContain(mods, self.mods) && held.isSuperset(of: keys)
  }

  /// Сочетание зажато, но сверху добавили лишнее.
  ///
  /// Нажать fn+ctrl+opt разом физически нельзя: по дороге набор проходит
  /// через fn+ctrl, и запись успевает начаться. Отпустить её как обычное
  /// окончание нельзя — человек этого сочетания не назначал и текста не
  /// диктовал. Такое отпускание — отмена: записанное выбрасывается,
  /// и панель уходит с экрана сразу.
  func exceeded(_ mods: Set<String>, _ held: Set<CGKeyCode>) -> Bool {
    contained(in: mods, held) && !pressed(mods, held)
  }

  /// Эта клавиша принадлежит сочетанию, и модификаторы сейчас те самые.
  /// По этому признаку событие поглощается, чтобы буква не попала в чужое
  /// поле ввода.
  func claims(_ code: CGKeyCode, _ mods: Set<String>) -> Bool {
    !isEmpty && keys.contains(code) && modifiersMatch(mods, self.mods)
  }
}

/// Что происходит с одним сочетанием.
///
/// Нужна память о нажатии: без неё каждое событие flagsChanged, где набор
/// модификаторов снова совпал, считалось бы новым нажатием — и у toggle
/// это стоило записи (нажали и отпустили лишний модификатор поверх, набор
/// вернулся к назначенному, запись остановилась сама).
///
/// Двойное нажатие живёт здесь же: первый короткий стук ничего не включает,
/// он только взводит; включает второе нажатие, если оно пришло вовремя.
/// Для «держать и говорить» это привычный жест «стук, стук-и-держать».
private struct TapState {
  private(set) var active = false
  private var suppressed = false
  private var pressedAt: Date?
  private var armedAt: Date?

  /// Отдаёт true, когда «сочетание работает» изменилось на этом событии.
  mutating func update(
    raw: Bool, double: Bool, baseHeld: Bool, now: Date = Date()
  ) -> Bool {
    if suppressed {
      if baseHeld { return false }
      suppressed = false
    }
    guard raw != (pressedAt != nil) else { return false }

    if raw {
      pressedAt = now
      let armed = armedAt.map { now.timeIntervalSince($0) < doubleTapWindow } ?? false
      let on = double ? armed : true
      guard on != active else { return false }
      active = on
      return true
    }

    let held = now.timeIntervalSince(pressedAt ?? now)
    pressedAt = nil
    // Короткое нажатие, которое ничего не включило, — это первый стук.
    // Затянувшееся или уже сработавшее взводит не больше, чем один раз.
    armedAt = (!active && held < tapMaxHold) ? now : nil
    guard active else { return false }
    active = false
    return true
  }

  mutating func suppressUntilRelease() {
    suppressed = true
    active = false
    pressedAt = nil
    armedAt = nil
  }
}

// ── мост ────────────────────────────────────────────────────────────────────

final class DictationBridge: NSObject {
  static let shared = DictationBridge()

  /// Автозапуск — отдельный launch-агент, а не SMAppService.mainApp: агент
  /// запускает тот же бинарник, но с флагом --login-item в argv, и по нему
  /// AppDelegate узнаёт о входе в систему, не трогая Apple Event.
  private static let loginAgent = SMAppService.agent(
    plistName: "app.yuko.tsukiko.login.plist")

  /// Прежний агент. Система хранит запись агента вместе с командой
  /// разработчика, под которой он был зарегистрирован, и после смены подписи
  /// launchd убивает приложение при каждом входе (Launch Constraint
  /// Violation), а перерегистрация под тем же именем запись не обновляет.
  /// Новое имя заводит свежую запись. Старую снимаем один раз и, если
  /// автозапуск был включён, включаем новую.
  private static let legacyLoginAgent = SMAppService.agent(
    plistName: "app.yuko.tsukiko.login-item.plist")

  static func migrateLoginAgent() {
    DispatchQueue.global(qos: .utility).async {
      let old = legacyLoginAgent
      guard old.status != .notFound, old.status != .notRegistered else { return }
      let wasOn = old.status == .enabled
      try? old.unregister()
      if wasOn { try? loginAgent.register() }
    }
  }

  /// Выданные права (Универсальный доступ) система привязывает к подписи.
  /// После смены сертификата запись в списке выглядит включённой, но не
  /// действует, и сбросить её можно только заново. Если подпись сменилась
  /// (или мы её ещё не запоминали) и права не работают, сбрасываем запись
  /// сами: приложение появится в списке заново по кнопке «Запросить».
  static func resetStaleAccessOnSignerChange() {
    var team = ""
    var code: SecCode?
    if SecCodeCopySelf([], &code) == errSecSuccess, let code {
      var staticCode: SecStaticCode?
      if SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode {
        var info: CFDictionary?
        if SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any]
        {
          team = dict[kSecCodeInfoTeamIdentifier as String] as? String ?? ""
        }
      }
    }
    let key = "signerTeam"
    let defaults = UserDefaults.standard
    guard !team.isEmpty, defaults.string(forKey: key) != team else { return }
    defaults.set(team, forKey: key)
    guard !AXIsProcessTrusted(), let id = Bundle.main.bundleIdentifier else { return }
    let tccutil = Process()
    tccutil.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
    tccutil.arguments = ["reset", "Accessibility", id]
    try? tccutil.run()
    tccutil.waitUntilExit()
  }

  /// Старая регистрация через SMAppService.mainApp (до перехода на
  /// launch-агента) указывает на путь внутри build/, который сносит
  /// flutter clean. Снимаем её один раз при обычном запуске, чтобы
  /// в системе не осталось мёртвой записи.
  static func retireStaleMainAppRegistration() {
    guard SMAppService.mainApp.status != .notRegistered else { return }
    DispatchQueue.global(qos: .utility).async {
      try? SMAppService.mainApp.unregister()
    }
  }

  private var channel: FlutterMethodChannel?
  private var engine: FlutterEngine?

  /// Тот же канал на движке главного окна. Обработчик один на приложение,
  /// но инспектор живёт в другом изоляте и до движка панели не достаёт.
  private var mainChannel: FlutterMethodChannel?

  private lazy var settings = SettingsWindow()

  /// Все живые каналы: настройки правит одно окно, а знать о правке
  /// должны все — у каждого своя копия в своём изоляте.
  private var channels: [FlutterMethodChannel] {
    [channel, mainChannel, settings.channel].compactMap { $0 }
  }

  private var hold = HotkeySpec()
  private var toggle = HotkeySpec()

  /// «Бросить начатое». Может быть пустым — тогда оно не назначено, и
  /// перехватывать здесь нечего: пустой HotkeySpec не срабатывает никогда
  /// (см. `pressed`).
  private var cancelKey = HotkeySpec()

  /// «Отправить (Enter)». Тоже может быть пустым.
  private var sendKey = HotkeySpec()

  /// Состояние каждого сочетания: нажато ли оно и ждёт ли второго стука.
  private var holdState = TapState()
  private var toggleState = TapState()
  private var cancelState = TapState()
  private var sendState = TapState()

  private var tap: CFMachPort?
  private var tapSource: CFRunLoopSource?
  private var lifecycleObservers: [NSObjectProtocol] = []
  private var watchdogTimer: Timer?

  /// Что зажато прямо сейчас и что мы поглотили как своё.
  private var heldModifiers = Set<String>()
  private var heldKeys = Set<CGKeyCode>()
  /// Когда от клавиши в [heldKeys] в последний раз пришло нажатие (с автоповтором).
  private var heldKeyAt = [CGKeyCode: Date]()
  private var swallowed = Set<CGKeyCode>()

  private var capturing = false

  /// Набранное за нынешний подход: пиковый набор модификаторов и все
  /// клавиши, которых коснулись, не отпуская остального.
  private var captureMods = Set<String>()
  private var captureKeys = Set<CGKeyCode>()
  private weak var captureChannel: FlutterMethodChannel?

  /// Когда начался нынешний подход и что набрано прошлым: короткий стук
  /// не отдаём сразу, а ждём, не повторят ли его, — иначе двойное
  /// нажатие назначить было бы нечем.
  private var captureStartedAt: Date?
  private var pendingCapture: (mods: Set<String>, keys: [String])?
  private var pendingTicket = 0

  private var recorder: AVAudioRecorder?
  private var recordStartedAt: Date?
  private var micHeard = false
  private var recordURL: URL?

  /// Индикатор уровня: оценка фона комнаты, сглаженный уровень и время
  /// прошлого замера — сглаживание считается по нему, а не по вызовам.
  private var noiseFloorDb: Double?
  private var meterLevel: Double = 0
  private var meterAt: Date?

  private lazy var panel = PanelController()

  /// Плавающая панель записи. Отмена и остановка мышью — это те же
  /// два действия, что и с клавиатуры, поэтому уходят они в тот же Dart.
  private lazy var hud: RecordingHUD = {
    let hud = RecordingHUD(
      onCancel: { [weak self] in self?.channel?.invokeMethod("hud", arguments: "cancel") },
      onStop: { [weak self] in self?.channel?.invokeMethod("hud", arguments: "stop") },
      onAbort: { [weak self] in self?.channel?.invokeMethod("hud", arguments: "abort") },
      onClearQueue: { [weak self] in self?.channel?.invokeMethod("hud", arguments: "clearQueue") },
      onRecord: { [weak self] in self?.channel?.invokeMethod("hud", arguments: "record") })
    hud.onModeChanged = { [weak self] mode in self?.channel?.invokeMethod("hudMode", arguments: mode) }
    hud.onPresentationChanged = { [weak self] model in self?.panel.updateDictationStatus(model) }
    panel.onCaptureDestination = { [weak self] id in
      guard let self, let destination = self.captureDestination() else { return nil }
      return { [weak self] in self?.retarget(id, to: destination) }
    }
    hud.onRetarget = { [weak self] id in self?.retarget(id) }
    hud.levelSource = { [weak self] in self?.currentLevel() ?? 0 }
    hud.liveSource = { [weak self] in self?.micLive() ?? true }
    return hud
  }()

  // MARK: запуск

  /// Позвать можно откуда угодно и сколько угодно раз: зовут из двух мест,
  /// потому что одно из них может не сработать (см. MainFlutterWindow).
  func start() {
    guard engine == nil else { return }
    let engine = FlutterEngine(
      name: "tsukiko-panel", project: nil, allowHeadlessExecution: true)
    engine.run(withEntrypoint: "panelMain")
    // macos_ui спрашивает у системы цвет выделения через свой плагин —
    // на незарегистрированном движке панель падала бы на первом кадре.
    RegisterGeneratedPlugins(registry: engine)
    self.engine = engine

    let channel = FlutterMethodChannel(
      name: "tsukiko/dictation", binaryMessenger: engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      self?.handle(call, reply, from: channel)
    }
    self.channel = channel

    panel.build(
      engine: engine,
      onShown: { [weak self] in
        self?.channel?.invokeMethod("panelShown", arguments: nil)
      },
      onHidden: { [weak self] in
        self?.channel?.invokeMethod("panelHidden", arguments: nil)
      })
    installTap()
    setupLifecycleObservers()
    startWatchdog()

    // Полтора гигабайта в памяти нельзя оставлять сиротой, а до
    // переопределений делегата приложения здесь не достучаться.
    NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { _ in
      DictationBridge.killWhisperServer()
      DictationBridge.killRecognizer()
    }
  }

  /// Подключить тот же обработчик к движку главного окна: инспектор просит
  /// убрать значок из Dock, а его изолят движка панели не видит.
  func attach(messenger: FlutterBinaryMessenger) {
    let extra = FlutterMethodChannel(name: "tsukiko/dictation", binaryMessenger: messenger)
    extra.setMethodCallHandler { [weak self] call, reply in
      self?.handle(call, reply, from: extra)
    }
    mainChannel = extra
  }

  private func handle(
    _ call: FlutterMethodCall, _ reply: @escaping FlutterResult,
    from source: FlutterMethodChannel
  ) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "bind":
      ensureTap()
      hold = HotkeySpec(args?["hold"] as? [String: Any])
      toggle = HotkeySpec(args?["toggle"] as? [String: Any])
      cancelKey = HotkeySpec(args?["cancel"] as? [String: Any])
      sendKey = HotkeySpec(args?["send"] as? [String: Any])
      // Защёлки относятся к прежним сочетаниям: с новыми они соврут
      // о том, что клавиша уже нажата.
      holdState = TapState()
      toggleState = TapState()
      cancelState = TapState()
      sendState = TapState()
      swallowed = []
      reply(nil)
    case "capture":
      ensureTap()
      // Назначенное сочетание ждёт то окно, которое его попросило:
      // инспектор и панель живут на разных движках.
      captureChannel = source
      capturing = true
      heldModifiers = []
      heldKeys = []
      captureMods = []
      captureKeys = []
      captureStartedAt = nil
      pendingCapture = nil
      pendingTicket += 1
      reply(nil)
    case "cancelCapture":
      capturing = false
      reply(nil)
    case "settingsChanged":
      // Настройки правит одно окно, а живут они в трёх изолятах: каждому
      // надо перечитать файл. Себе не шлём — правка пришла оттуда.
      for other in channels where other !== source {
        other.invokeMethod("reload", arguments: nil)
      }
      reply(nil)
    case "calibrationActive":
      // Wait for the dictation engine to release its microphone before the
      // settings window starts recording a calibration sample.
      guard let panel = channel else {
        reply(nil)
        return
      }
      panel.invokeMethod("calibrationActive", arguments: call.arguments, result: { _ in
        reply(nil)
      })
    case "wakeDiagnostics":
      guard let panel = channel else {
        reply(["recording": false, "error": "Dictation panel is unavailable"])
        return
      }
      panel.invokeMethod("wakeDiagnostics", arguments: call.arguments, result: { answer in
        reply(answer)
      })
    case "dictationStatus":
      // Спрашивает очередь, отвечает диктовка: только её изолят знает,
      // говорит ли человек прямо сейчас. Без панели отвечать некому —
      // значит, и модели в памяти нет.
      guard let panel = channel else {
        reply("away")
        return
      }
      panel.invokeMethod("dictationStatus", arguments: nil, result: { answer in
        reply((answer as? String) ?? "away")
      })
    case "releaseModel":
      guard let panel = channel else {
        reply(nil)
        return
      }
      panel.invokeMethod("releaseModel", arguments: nil, result: { _ in
        reply(nil)
      })
    case "openSettings":
      showSettings(tab: (args?["tab"] as? String) ?? "dictation")
      reply(nil)
    case "initialTab":
      reply(settings.tab)
    case "windowTheme":
      DictationBridge.applyTheme(call.arguments as? String)
      reply(nil)
    case "permissions":
      // Разрешение одно: «Универсальный доступ». Наш tap поглощает события
      // (fn+пробел не должен вставить пробел в чужое поле), а такому tap'у
      // «Мониторинга ввода» мало — macOS сводит ListenEvent к
      // Accessibility. Проверено: с одним «Универсальным доступом» tap
      // создаётся, без него — нет.
      ensureTap()
      reply(AXIsProcessTrusted())
    case "requestPermission":
      requestPermission()
      reply(nil)
    case "openPermissionSettings":
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
      {
        NSWorkspace.shared.open(url)
      }
      reply(nil)
    case "serverMarks":
      // Признаки «наш whisper-server» приходят из Dart: там они и живут
      // (ourServerMarks в lib/dictation.dart). Держать вторую копию здесь
      // значило бы разойтись с ней при первой же правке.
      if let marks = args?["marks"] as? [String], !marks.isEmpty {
        DictationBridge.serverMarks = marks
      }
      reply(nil)
    case "trash":
      // В Корзину, а не `unlink`: удаление записи должно оставаться
      // обратимым средствами самой системы.
      guard let path = args?["path"] as? String else {
        reply(false)
        return
      }
      NSWorkspace.shared.recycle([URL(fileURLWithPath: path)]) { _, error in
        if let error {
          NSLog("tsukiko: не удалось убрать в Корзину — \(error.localizedDescription)")
        }
        // Строго с главного потока: completion у recycle приходит с той
        // очереди, с какой ему удобно, а FlutterResult оттуда звать нельзя —
        // канал после этого перестаёт доставлять сообщения вовсе, и окно
        // молча каменеет.
        DispatchQueue.main.async { reply(error == nil) }
      }
    case "quit":
      NSApp.terminate(nil)
      reply(nil)
    case "record":
      startRecording(reply)
    case "stopRecord":
      reply(stopRecording())
    case "level":
      reply(currentLevel())
    case "paste":
      // Отвечаем настоящим результатом. Раньше здесь стояло `reply(true)`
      // всегда, и панель показывала «Готово» даже когда вставлять было
      // нечем и некуда: надиктованный текст пропадал вместе с буфером,
      // который через 0,4 с возвращался к прежнему содержимому.
      let text = (args?["text"] as? String) ?? ""
      if let id = args?["target"] as? Int {
        guard let target = targets.removeValue(forKey: id) else {
          reply(PasteResult.focus.reply); return
        }
        // Возвращаемся даже после «не поле»: оценка могла быть неточной.
        returnTo(target) { [weak self] inFront in
          guard let self else { return reply(false) }
          // Вслепую в другое окно не вставляем: Dart положит текст в буфер.
          guard inFront else { return reply(PasteResult.focus.reply) }
          self.paste(text, expecting: target) { reply($0.reply) }
        }
      } else if (args?["requireTarget"] as? Bool) == true {
        reply(PasteResult.focus.reply)
      } else {
        paste(text) { reply($0.reply) }
      }
    case "forgetTarget":
      if let id = args?["target"] as? Int { targets.removeValue(forKey: id) }
      reply(nil)
    case "pressReturn":
      reply(pressReturn())
    case "markTarget":
      markTarget(probe: (args?["probe"] as? Bool) ?? false, then: reply)
    case "configureHud":
      hud.configure(labels: (call.arguments as? [String: String]) ?? [:])
      reply(nil)
    case "resetHud":
      hud.resetPosition()
      reply(nil)
    case "hud":
      hud.setMode((args?["mode"] as? String) ?? "panel")
      hud.updateQueue(pending: (args?["pending"] as? Int) ?? 0, processing: (args?["processing"] as? Bool) ?? false, enter: (args?["enter"] as? Bool) ?? false, fieldHint: (args?["fieldHint"] as? Bool) ?? false, labels: (args?["labels"] as? [String: String]) ?? [:], target: args?["target"] as? Int, field: (args?["field"] as? String) ?? "unknown")
      switch (args?["state"] as? String) ?? "" {
      case "recording": hud.show()
      case "transcribing": hud.transcribing()
      case "done": hud.finish()
      case "failed": hud.failed()
      case "copied": hud.copied()
      case "cancelled": hud.cancelled()
      case "silent": hud.silent()
      default: hud.hide()
      }
      reply(nil)
    case "openMainWindow":
      panel.hide()
      DictationBridge.showMainWindow()
      reply(nil)
    case "panelHeight":
      panel.setHeight(CGFloat((args?["height"] as? Double) ?? 0))
      reply(nil)
    case "showMenu":
      panel.popUpMenu(
        items: (args?["items"] as? [[String: Any]]) ?? [],
        x: CGFloat((args?["x"] as? Double) ?? 0),
        y: CGFloat((args?["y"] as? Double) ?? 0),
        width: CGFloat((args?["width"] as? Double) ?? 0),
        reply: reply)
    case "dockIcon":
      NSApp.setActivationPolicy(
        (args?["visible"] as? Bool) ?? true ? .regular : .accessory)
      reply(nil)
    case "loginItem":
      // Состояние держит система, а не наш settings.json: автозапуск можно
      // выключить и в Системных настройках, и галка обязана это показывать.
      // Поэтому и на запись, и на чтение отвечает SMAppService.
      if let on = args?["enabled"] as? Bool {
        do {
          try on ? DictationBridge.loginAgent.register() : DictationBridge.loginAgent.unregister()
        } catch {
          NSLog("tsukiko: автозапуск не переключился — \(error.localizedDescription)")
        }
      }
      reply(DictationBridge.loginAgent.status == .enabled)
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  /// Настройки из строки меню: ⌘, в меню приложения. Кроме этого пути
  /// туда ведут кнопка в инспекторе и пункт поповера — все три приходят
  /// в одно место.
  static func openSettings(tab: String) {
    shared.showSettings(tab: tab)
  }

  private func showSettings(tab: String) {
    settings.show(tab: tab) { [weak self] call, reply in
      guard let self, let channel = self.settings.channel else {
        reply(nil)
        return
      }
      self.handle(call, reply, from: channel)
    }
  }

  // MARK: разрешения

  /// Запрос и открытие настроек — разные действия, и делать их одним
  /// движением нельзя: системный диалог асинхронный, а Настройки, выйдя
  /// вперёд, хоронят его под собой. Пользователь ничего не отвечает,
  /// macOS не заводит запись — и приложения нет в списке, включать нечего.
  /// Поэтому диалог показываем сам по себе; в списке приложение появляется
  /// выключенным, а «Открыть настройки» — отдельная кнопка рядом.
  ///
  /// Показывается диалог один раз за жизнь записи TCC: если запись уже
  /// есть, остаётся только кнопка в настройки.
  private func requestPermission() {
    guard !AXIsProcessTrusted() else { return }
    AXIsProcessTrustedWithOptions(
      [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
  }

  // MARK: перехват клавиш

  /// Полный сброс зажатых клавиш и состояний триггеров.
  /// Вызывается при переключении сессии, блокировке экрана, уходе в сон и пробуждении,
  /// чтобы устранить залипание «призрачных» модификаторов.
  private func resetKeyState() {
    heldModifiers.removeAll()
    heldKeys.removeAll()
    heldKeyAt.removeAll()
    swallowed.removeAll()
    holdState = TapState()
    toggleState = TapState()
    cancelState = TapState()
    sendState = TapState()
    captureKeys.removeAll()
    captureMods.removeAll()
    captureStartedAt = nil
    pendingCapture = nil
  }

  /// Без разрешения tap не создаётся вовсе. Раньше это значило «перезапустите
  /// приложение»: пробовали ровно один раз, на старте. Пробуем снова каждый
  /// раз, когда о разрешениях спрашивают, — а спрашивают, пока их нет.
  /// Также проверяет здоровье тап-порта: если порт инвалидирован или отключен WindowServer
  /// после сна, восстанавливает его или пересоздаёт заново.
  private func ensureTap() {
    if let currentTap = tap {
      guard CFMachPortIsValid(currentTap) else {
        NSLog("tsukiko: перехватчик ввода: CFMachPort невалиден, переустанавливаем...")
        reinstallTap()
        return
      }
      if !CGEvent.tapIsEnabled(tap: currentTap) {
        NSLog("tsukiko: перехватчик ввода: tap отключен WindowServer, включаем обратно...")
        CGEvent.tapEnable(tap: currentTap, enable: true)
      }
      return
    }
    installTap()
  }

  /// Полное удаление старого тапа из RunLoop перед повторной установкой.
  private func teardownTap() {
    if let source = tapSource {
      CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
      tapSource = nil
    }
    if let port = tap {
      CGEvent.tapEnable(tap: port, enable: false)
      CFMachPortInvalidate(port)
      tap = nil
    }
  }

  private func reinstallTap() {
    teardownTap()
    installTap()
  }

  private func installTap() {
    let mask =
      (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
      | (1 << CGEventType.flagsChanged.rawValue)

    let callback: CGEventTapCallBack = { _, type, event, refcon in
      guard let refcon else { return Unmanaged.passUnretained(event) }
      let me = Unmanaged<DictationBridge>.fromOpaque(refcon).takeUnretainedValue()
      return me.onEvent(type: type, event: event)
    }

    guard
      let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: CGEventMask(mask),
        callback: callback,
        userInfo: Unmanaged.passUnretained(self).toOpaque())
    else {
      NSLog("tsukiko: нет «Универсального доступа» — перехват клавиш не создан")
      // Диалог отсюда не показываем. На старте tapCreate не удаётся и при
      // выданном разрешении — процесс ещё не осел в системе, — а диалог
      // тогда всплывал каждый запуск у тех, кто всё давно разрешил.
      // В списке «Универсального доступа» приложение появляется от самого
      // обращения к нему, без всякого окна; спрашивать вслух будем только
      // по кнопке «Запросить».
      _ = AXIsProcessTrustedWithOptions(
        [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): false] as CFDictionary)
      return
    }
    self.tap = tap
    tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), tapSource, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    NSLog("tsukiko: перехватчик ввода успешно установлен и активирован")
  }

  // MARK: жизненный цикл и защита от сна

  private func setupLifecycleObservers() {
    guard lifecycleObservers.isEmpty else { return }

    let wsCenter = NSWorkspace.shared.notificationCenter
    let distCenter = DistributedNotificationCenter.default()

    // 1. Уход в сон и выключение дисплеев
    lifecycleObservers.append(
      wsCenter.addObserver(
        forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
      ) { [weak self] _ in
        self?.handleSystemSleepOrLock(reason: "willSleep")
      }
    )
    lifecycleObservers.append(
      wsCenter.addObserver(
        forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
      ) { [weak self] _ in
        self?.handleSystemSleepOrLock(reason: "screensDidSleep")
      }
    )
    lifecycleObservers.append(
      wsCenter.addObserver(
        forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        self?.handleSystemSleepOrLock(reason: "sessionDidResignActive")
      }
    )

    // 2. Блокировка экрана (при закрытии крышки или Cmd+Ctrl+Q)
    lifecycleObservers.append(
      distCenter.addObserver(
        forName: NSNotification.Name("com.apple.screenIsLocked"),
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.handleSystemSleepOrLock(reason: "screenIsLocked")
      }
    )

    // 3. Пробуждение системы и включение дисплеев
    lifecycleObservers.append(
      wsCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        self?.handleSystemWakeOrUnlock(reason: "didWake")
      }
    )
    lifecycleObservers.append(
      wsCenter.addObserver(
        forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        self?.handleSystemWakeOrUnlock(reason: "screensDidWake")
      }
    )
    lifecycleObservers.append(
      wsCenter.addObserver(
        forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        self?.handleSystemWakeOrUnlock(reason: "sessionDidBecomeActive")
      }
    )

    // 4. Разблокировка экрана
    lifecycleObservers.append(
      distCenter.addObserver(
        forName: NSNotification.Name("com.apple.screenIsUnlocked"),
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.handleSystemWakeOrUnlock(reason: "screenIsUnlocked")
      }
    )
  }

  private func handleSystemSleepOrLock(reason: String) {
    NSLog("tsukiko: перехватчик ввода: событие ухода в сон/блокировки (\(reason))")
    resetKeyState()
    for ch in channels {
      ch.invokeMethod("systemSleep", arguments: ["reason": reason])
    }
  }

  private func handleSystemWakeOrUnlock(reason: String) {
    NSLog("tsukiko: перехватчик ввода: событие пробуждения/разблокировки (\(reason))")
    resetKeyState()
    ensureTap()
    for ch in channels {
      ch.invokeMethod("systemWake", arguments: ["reason": reason])
    }
  }

  private func startWatchdog() {
    watchdogTimer?.invalidate()
    let timer = Timer(timeInterval: 30.0, repeats: true) { [weak self] _ in
      self?.ensureTap()
    }
    timer.tolerance = 10.0
    RunLoop.main.add(timer, forMode: .common)
    watchdogTimer = timer
  }

  private func onEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    // Система отключает tap, если он однажды задумался дольше положенного.
    // Не включить его заново — значит потерять хоткей до перезапуска
    // приложения; именно этим и болеют соседние диктовки.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      NSLog("tsukiko: перехватчик ввода: событие \(type.rawValue), восстанавливаем...")
      ensureTap()
      resetKeyState()
      return Unmanaged.passUnretained(event)
    }

    let flags = event.flags
    let code = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))

    // Флаги CGEvent говорят только «какой-то Control», а keyCode события
    // говорит, какой именно. Ведём физические стороны отдельно; простое
    // переключение не годится при двух одновременно зажатых Ctrl, поэтому
    // учитываем и общий флаг семейства.
    if type == .flagsChanged, let name = sidedModifierNames[code],
      let mask = modifierFlags.first(where: { $0.0 == modifierFamily(name) })?.1
    {
      if flags.contains(mask) {
        if let devMask = sidedDeviceMasks[code] {
          if (flags.rawValue & devMask) != 0 {
            heldModifiers.insert(name)
          } else {
            heldModifiers.remove(name)
          }
        } else {
          heldModifiers.insert(name)
        }
      } else {
        let family = modifierFamily(name)
        heldModifiers = Set(heldModifiers.filter { modifierFamily($0) != family })
      }
    }

    // Сверка с аппаратным источником истины: если в flags отсутствует
    // маска семейства, ни одного модификатора этого семейства в памяти быть не может.
    for (family, mask) in modifierFlags {
      if !flags.contains(mask) {
        heldModifiers = Set(heldModifiers.filter { modifierFamily($0) != family })
      }
    }

    let mods = modNames(flags, physical: heldModifiers)

    // Отпускание клавиши может не прийти вовсе, даже от самой системы: её
    // таблица тоже считает клавишу зажатой. Тогда «зажатая» клавиша ломает
    // каждое сочетание, пока на неё не нажмут снова. У настоящей зажатой
    // клавиши идёт автоповтор, у залипшей нет: молчащую забываем.
    let now = Date()
    for (key, at) in heldKeyAt where key != code && now.timeIntervalSince(at) > staleKeyAfter {
      heldKeys.remove(key)
      heldKeyAt[key] = nil
    }

    // Что зажато прямо сейчас. Без этого «сочетание» ограничивалось одной
    // клавишей: набор X+Y отследить по одному событию нельзя.
    switch type {
    // Модификаторы видно по флагам; клавишей тот же код считать нельзя —
    // иначе сочетание с fn перестало бы совпадать само с собой.
    case .keyDown where !modifierKeyCodes.contains(code):
      heldKeys.insert(code)
      heldKeyAt[code] = now
    case .keyUp:
      heldKeys.remove(code)
      heldKeyAt[code] = nil
    default: break
    }

    if capturing {
      return capture(type: type, mods: mods, code: code)
    }

    // Одно правило на все случаи: сочетание сработало, когда зажаты ровно
    // его модификаторы и ровно его клавиши. Раньше «модификаторы плюс
    // клавиша» и «одни модификаторы» разбирались двумя разными ветками.
    if holdState.update(
      raw: hold.pressed(mods, heldKeys), double: hold.isDouble,
      baseHeld: hold.contained(in: mods, heldKeys))
    {
      let cancelled = !holdState.active && hold.exceeded(mods, heldKeys)
      send(
        "hold", down: holdState.active,
        cancel: cancelled)
      if cancelled { holdState.suppressUntilRelease() }
    }

    // Отпускание само по себе ничего не переключает — оно лишь
    // разрешает следующему нажатию сработать. Кроме отмены: набрали
    // сверху лишнее — включённое той же клавишей выключается назад.
    if toggleState.update(
      raw: toggle.pressed(mods, heldKeys), double: toggle.isDouble,
      baseHeld: toggle.contained(in: mods, heldKeys))
    {
      if toggleState.active {
        send("toggle", down: true)
      } else if toggle.exceeded(mods, heldKeys) {
        send("toggle", down: false, cancel: true)
        toggleState.suppressUntilRelease()
      }
    }

    // «Бросить начатое» — одно нажатие, отпускание ничего не значит.
    if cancelState.update(
      raw: cancelKey.pressed(mods, heldKeys), double: cancelKey.isDouble,
      baseHeld: cancelKey.contained(in: mods, heldKeys))
    {
      if cancelState.active { send("cancel", down: true) }
      else if cancelKey.exceeded(mods, heldKeys) {
        cancelState.suppressUntilRelease()
      }
    }

    // «Отправить» — тоже одно нажатие; лишний модификатор поверх гасит его
    // так же, как «бросить».
    if sendState.update(
      raw: sendKey.pressed(mods, heldKeys), double: sendKey.isDouble,
      baseHeld: sendKey.contained(in: mods, heldKeys))
    {
      if sendState.active { send("send", down: true) }
      else if sendKey.exceeded(mods, heldKeys) {
        sendState.suppressUntilRelease()
      }
    }

    // Свою клавишу поглощаем, чтобы буква не попала в чужое поле ввода.
    // Отпускание поглощаем по памяти: к этому моменту модификаторы могли
    // уже отпустить, и признак «наша» перестал бы совпадать.
    switch type {
    case .keyDown:
      if hold.claims(code, mods) || toggle.claims(code, mods)
        || cancelKey.claims(code, mods) || sendKey.claims(code, mods)
      {
        swallowed.insert(code)
        return nil
      }
    case .keyUp:
      if swallowed.remove(code) != nil { return nil }
    default:
      break
    }

    // Модификаторы всегда пропускаем дальше: ⌃ и ⌘ нужны всей системе.
    return Unmanaged.passUnretained(event)
  }

  /// Назначение сочетания.
  ///
  /// Правило простое: пока клавиши держат, набор копится; отпустили всё —
  /// набранное и есть сочетание. Годится любая клавиша и любое их число,
  /// хоть «Y», хоть «X+Y», хоть «fn+O».
  ///
  /// Двойное нажатие назначается тем же стуком: набрали, отпустили быстро —
  /// ждём [doubleTapWindow], и если то же самое пришло второй раз, значит
  /// человек назначает двойное. Отдельной галочки для этого нет.
  ///
  /// Одна клавиша тоже годится: согласие на глобальный одиночный бинд
  /// спрашивает окно настроек уже после захвата, до сохранения.
  private func capture(
    type: CGEventType, mods: Set<String>, code: CGKeyCode
  ) -> Unmanaged<CGEvent>? {
    if captureStartedAt == nil, !mods.isEmpty || type == .keyDown {
      captureStartedAt = Date()
    }

    switch type {
    case .keyDown:
      if !modifierKeyCodes.contains(code) { captureKeys.insert(code) }
      captureMods.formUnion(mods)
      // Поглощаем: набираемая буква не должна попасть в чужое поле.
      return nil
    case .flagsChanged:
      captureMods.formUnion(mods)
    default:
      break
    }

    // Всё отпущено — сочетание набрано.
    guard heldKeys.isEmpty, mods.isEmpty, (!captureKeys.isEmpty || !captureMods.isEmpty)
    else { return nil }

    let quick = Date().timeIntervalSince(captureStartedAt ?? Date()) < tapMaxHold
    let combo = (mods: captureMods, keys: captureKeys.map(keyName).sorted())
    // Годится ли этот набор одиночным нажатием.
    let aloneIsEnough = !combo.keys.isEmpty || !combo.mods.isEmpty
    captureKeys = []
    captureMods = []
    captureStartedAt = nil

    if let pending = pendingCapture, pending.mods == combo.mods, pending.keys == combo.keys {
      // Тот же набор во второй раз и вовремя — это двойное нажатие.
      finishCapture(combo.mods, combo.keys, taps: 2)
      return nil
    }

    // Затянувшееся нажатие вторым стуком уже не станет: годное назначаем
    // сразу, одинокий модификатор просто ждёт дальше.
    if !quick {
      if aloneIsEnough { finishCapture(combo.mods, combo.keys, taps: 1) }
      return nil
    }

    // Короткий стук: ждём второго. Не дождались — годный набор назначаем
    // одиночным, а одинокий модификатор отпускаем: он без второго стука
    // не сочетание, и окно продолжает ждать.
    pendingCapture = combo
    pendingTicket += 1
    let ticket = pendingTicket
    DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow) { [weak self] in
      guard let self, self.pendingTicket == ticket, let pending = self.pendingCapture
      else { return }
      self.pendingCapture = nil
      if aloneIsEnough { self.finishCapture(pending.mods, pending.keys, taps: 1) }
    }
    return nil
  }

  private func finishCapture(_ mods: Set<String>, _ keys: [String], taps: Int) {
    capturing = false
    pendingCapture = nil
    pendingTicket += 1
    sendCaptured(mods: mods, keys: keys, taps: taps)
  }

  private func send(_ id: String, down: Bool, cancel: Bool = false) {
    DispatchQueue.main.async {
      self.channel?.invokeMethod(
        "hotkey", arguments: ["id": id, "down": down, "cancel": cancel])
    }
  }

  private func sendCaptured(mods: Set<String>, keys: [String], taps: Int) {
    let args = ["mods": Array(mods), "keys": keys, "taps": taps] as [String: Any]
    DispatchQueue.main.async {
      for ch in self.channels {
        ch.invokeMethod("captured", arguments: args)
      }
    }
  }

  // MARK: запись

  private func startRecording(_ reply: @escaping FlutterResult) {
    AVCaptureDevice.requestAccess(for: .audio) { granted in
      DispatchQueue.main.async {
        guard granted else {
          reply(nil)
          return
        }
        reply(self.beginRecording())
      }
    }
  }

  /// Пишем сразу в 16 кГц моно 16 бит — ровно то, что читает whisper.
  /// Ни afconvert, ни ffmpeg на пути диктовки не нужны.
  private func beginRecording() -> String? {
    stopRecorder()
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("tsukiko-\(UUID().uuidString).wav")
    let settings: [String: Any] = [
      AVFormatIDKey: Int(kAudioFormatLinearPCM),
      AVSampleRateKey: 16000.0,
      AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
    ]
    guard let rec = try? AVAudioRecorder(url: url, settings: settings) else {
      return nil
    }
    rec.isMeteringEnabled = true
    guard rec.record() else { return nil }
    recorder = rec
    recordURL = url
    recordStartedAt = Date()
    micHeard = false
    return url.path
  }

  private func stopRecording() -> String? {
    let url = recordURL
    stopRecorder()
    guard let url, FileManager.default.fileExists(atPath: url.path) else {
      return nil
    }
    return url.path
  }

  private func stopRecorder() {
    recorder?.stop()
    recorder = nil
    recordStartedAt = nil
    // Комната у каждой записи своя: с оценкой фона от прошлого раза
    // индикатор первые секунды врал бы.
    noiseFloorDb = nil
    meterLevel = 0
    meterAt = nil
  }

  /// Микрофон уже отдаёт звук, а не цифровой ноль прогрева (−160 дБ).
  /// Секунда нулей тоже считается: выключенный микрофон не должен вешать панель.
  private func micLive() -> Bool {
    if micHeard { return true }
    guard let rec = recorder, rec.isRecording else { return false }
    rec.updateMeters()
    if rec.averagePower(forChannel: 0) > -150
      || Date().timeIntervalSince(recordStartedAt ?? Date()) >= 1 { micHeard = true }
    return micHeard
  }

  /// Уровень для индикатора. Считается один раз здесь: его берут и панель
  /// записи, и поповер, и опрашивают они с разной частотой — поэтому
  /// сглаживание идёт по времени, а не по числу вызовов.
  ///
  /// Это не AGC: усиление сигнала не трогаем, иначе крик и шёпот выглядели
  /// бы одинаково. Двигаем только точку отсчёта и берём окно под речь.
  private func currentLevel() -> Double {
    guard let rec = recorder, rec.isRecording else { return 0 }
    rec.updateMeters()
    // Ниже −60 дБ считать нечего: это уже не комната, а цифровая тишина,
    // и фон, уехавший туда, растянул бы шкалу до бессмыслицы.
    let db = max(-60, Double(rec.averagePower(forChannel: 0)))
    let now = Date()
    let dt = min(0.25, now.timeIntervalSince(meterAt ?? now.addingTimeInterval(-1.0 / 30)))
    meterAt = now

    // Фон комнаты: вниз оценка идёт быстро, вверх — медленно, а громче
    // порога — почти никак. Иначе речь сама поднимает фон, от которого её
    // же и отсчитывают, и индикатор оседает за несколько секунд разговора.
    let was = noiseFloorDb ?? db
    let floorTau = db < was ? 0.5 : (db < was + 6 ? 3 : 60)
    let floor = was + (db - was) * (1 - exp(-dt / floorTau))
    noiseFloorDb = floor

    // Окно под речь, а не под весь тракт. Замер этой машины: тишина −33 дБ,
    // речь −18 дБ — весь размах 15 дБ, и на наивной шкале −60…0 это 0,45
    // против 0,7, то есть стрелка почти не шевелится. Порог — 4 дБ над
    // фоном (дыхание и вентилятор остаются внизу), потолок — 22 дБ над ним,
    // но не ниже −14 дБ: в очень тихой комнате фон уезжает так низко, что
    // от него любая речь упиралась бы в верх шкалы. На замеренных числах
    // обычная речь занимает около 0,6, а крик доходит до единицы.
    let bottom = floor + 4
    let top = max(floor + 22, -14)
    let target = max(0, min(1, (db - bottom) / (top - bottom)))

    // Баллистика: атака 20 мс, спад 300 мс. Быстрее атака — метр дрожит,
    // короче спад — глаз не успевает за всплесками; 300 мс — время
    // интеграции обычного VU-метра, к нему привыкло восприятие.
    let tau = target > meterLevel ? 0.02 : 0.3
    meterLevel += (target - meterLevel) * (1 - exp(-dt / tau))
    return meterLevel
  }

  // MARK: куда вставлять

  /// Где стоял курсор, когда запись остановили: приложение, окно, поле
  /// и выделение. Расшифровка идёт в фоне, человек тем временем уходит
  /// в другие окна, а текст всё равно должен лечь туда, где он говорил.
  private struct PasteTarget {
    let pid: pid_t
    var window: AXUIElement?
    var element: AXUIElement?
    var range: CFTypeRef?
    var field: FieldState = .unknown
    /// Вкладка или сессия внутри окна (см. [PageContext]).
    var page: PageContext?
    /// Роль и подпись поля: по ним находим его снова после смены страницы.
    var fieldRole: String?
    var fieldLabel: String?

    init(pid: pid_t, window: AXUIElement?, element: AXUIElement?, field: FieldState) {
      self.pid = pid
      self.window = window
      self.element = element
      self.field = field
      range = element.flatMap { DictationBridge.attribute($0, kAXSelectedTextRangeAttribute) }
      page = PageLocator.page(focused: element, window: window)
      if field == .yes, let element {
        fieldRole = DictationBridge.attribute(element, kAXRoleAttribute) as? String
        fieldLabel = PageLocator.label(element)
      }
    }
  }

  /// Стоит ли курсор в поле ввода. unknown — приложение ничего не
  /// рассказывает (терминалы, игры, Chromium без дерева доступности):
  /// тогда ведём себя как раньше и не блокируем.
  private enum FieldState: String { case yes, no, unknown }

  /// true — текст появился; unverified — нажатие ушло, результат не подтверждён.
  private enum PasteResult {
    case pasted, failed, focus
    case unverified(String)
    var reply: Any {
      switch self {
      case .pasted: return true
      case .unverified(let detail): return ["outcome": "unverified", "detail": detail]
      case .failed: return false
      case .focus: return "focus"
      }
    }
  }
  private var targets: [Int: PasteTarget] = [:]
  private var lastTarget = 0

  private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
  }

  private static let fieldRoles: Set<String> = [
    "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXTextView",
  ]
  /// Роли, которые точно не поле. AXGroup и AXWebArea сюда не входят: они
  /// «не поле» только у нативных приложений (см. [classify]).
  private static let notFieldRoles: Set<String> = [
    "AXStaticText", "AXButton", "AXImage", "AXLink", "AXMenuItem", "AXMenuButton",
    "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXRow", "AXCell", "AXColumn",
    "AXTable", "AXOutline", "AXList", "AXToolbar", "AXTabGroup", "AXScrollArea",
    "AXSplitGroup", "AXHeading",
  ]
  private static let browserIds = [
    "com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser",
    "company.thebrowser.Browser", "org.chromium.Chromium", "com.vivaldi.Vivaldi",
    "com.operasoftware.Opera",
  ]
  /// Свой движок (Rust, Java) почти ничего не рассказывает о поле: фокус
  /// у них AXGroup или пусто, хотя курсор в редакторе. Для них «не поле»
  /// не утверждаем. ponytail: список по bundle id, дополнять по жалобам.
  private static let opaqueEditorIds = [
    "dev.zed.Zed", "dev.warp.", "com.mitchellh.ghostty", "com.github.wez.wezterm",
    "net.kovidgoyal.kitty", "org.alacritty", "com.jetbrains.", "com.google.android.studio",
  ]
  private var chromiumPids: [pid_t: Bool] = [:]
  private var preparedPids: Set<pid_t> = []

  /// Chromium или Electron: сами дерево доступности не строят, пока
  /// им не скажут, что оно кому-то нужно. Узнаём по устройству пакета, а не
  /// по имени: движок лежит в «<Имя> Framework.framework» с папкой Helpers,
  /// и имя бывает любым (у Codex — «Codex Framework»).
  private func isChromium(_ pid: pid_t) -> Bool {
    if let known = chromiumPids[pid] { return known }
    var result = false
    if let app = NSRunningApplication(processIdentifier: pid) {
      let id = app.bundleIdentifier ?? ""
      result = Self.browserIds.contains { id.hasPrefix($0) }
      if !result, let dir = app.bundleURL?.appendingPathComponent("Contents/Frameworks"),
        let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path)
      {
        result = names.contains { name in
          name.hasSuffix(" Framework.framework") && FileManager.default.fileExists(
            atPath: dir.appendingPathComponent(name).appendingPathComponent("Helpers").path)
        }
      }
    }
    chromiumPids[pid] = result
    return result
  }

  /// Приложение, по дереву доступности которого «не поле» не докажешь.
  private func isOpaque(_ pid: pid_t) -> Bool {
    if isChromium(pid) { return true }
    let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
    return Self.opaqueEditorIds.contains { id.hasPrefix($0) }
  }

  /// Один раз на pid просим приложение построить дерево доступности.
  /// AXManualAccessibility безвреден для любого приложения; AXEnhancedUserInterface
  /// у обычных ломает анимацию окон, поэтому только для Chromium/Electron.
  private func prepareAccessibility(_ pid: pid_t) {
    guard preparedPids.insert(pid).inserted else { return }
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    if isChromium(pid) {
      AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }
  }

  private static func classify(_ element: AXUIElement, chromium: Bool) -> FieldState {
    guard let role = attribute(element, kAXRoleAttribute) as? String else { return .unknown }
    if fieldRoles.contains(role) { return .yes }
    var settable = DarwinBoolean(false)
    if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
      settable.boolValue, attribute(element, kAXSelectedTextRangeAttribute) != nil
    {
      return .yes
    }
    if (attribute(element, "AXEditable") as? Bool) == true { return .yes }
    // У contenteditable может быть доступна замена выделения, но не всего AXValue.
    if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
      settable.boolValue { return .yes }
    if role == "AXGroup" || role == "AXWebArea" { return chromium ? .unknown : .no }
    return notFieldRoles.contains(role) ? .no : .unknown
  }

  /// Что сейчас в фокусе у приложения [pid] и поле ли это.
  private func readFocus(_ pid: pid_t) -> (element: AXUIElement?, window: AXUIElement?, state: FieldState) {
    prepareAccessibility(pid)
    let root = AXUIElementCreateApplication(pid)
    // Зависшее приложение не должно вешать нас на шесть секунд, как по умолчанию.
    AXUIElementSetMessagingTimeout(root, 0.5)
    let chromium = isOpaque(pid)
    let window = Self.attribute(root, kAXFocusedWindowAttribute).map { $0 as! AXUIElement }
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &value)
    guard error == .success, let value else {
      // «Ничего не в фокусе» у нативного приложения с окном — точно не поле.
      // Любая другая ошибка (нет доступа, не отвечает) ничего не доказывает.
      return (nil, window, error == .noValue && window != nil && !chromium ? .no : .unknown)
    }
    let element = value as! AXUIElement
    return (element, window, Self.classify(element, chromium: chromium))
  }

  /// Меняем цель только явной кнопкой на неактивирующей плашке.
  /// Номер принадлежит конкретной записи; начавшуюся доставку менять уже нельзя.
  private func captureDestination() -> PasteTarget? {
    guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
      app.processIdentifier != getpid() else { return nil }
    let focus = readFocus(app.processIdentifier)
    guard focus.state != .no else { return nil }
    return PasteTarget(
      pid: app.processIdentifier, window: focus.window, element: focus.element, field: focus.state)
  }

  private func retarget(_ id: Int, to destination: PasteTarget? = nil) {
    guard targets[id] != nil, let destination = destination ?? captureDestination() else { return }
    targets[id] = destination
    channel?.invokeMethod("pasteTargetChanged", arguments: ["id": id, "field": destination.field.rawValue])
  }

  /// Впереди приложение и окно цели? Само поле не сравниваем: Chromium
  /// пересоздаёт AX-объекты при каждом рендере, сравнение давало ложные отказы.
  /// Окно, которое не читается, не повод отказывать.
  private func targetInFront(_ target: PasteTarget) -> Bool {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else { return false }
    if let was = target.window,
      let now = Self.attribute(AXUIElementCreateApplication(target.pid), kAXFocusedWindowAttribute),
      !CFEqual(was, now as! AXUIElement)
    { return false }
    return !pageMoved(target)
  }

  /// Окно то же, а вкладка или сессия в нём другая.
  private func pageMoved(_ target: PasteTarget) -> Bool {
    guard let page = target.page, page.url != nil else { return false }
    let focus = readFocus(target.pid)
    return page.differs(from: PageLocator.page(focused: focus.element, window: focus.window))
  }

  /// Запомнить место вставки. [probe] — заодно определить, поле ли это
  /// (при unknown один повтор через 150 мс: дерево доступности строится не
  /// сразу); тогда ответ — `{id, field}`, иначе просто номер.
  private func markTarget(probe: Bool, then reply: @escaping (Any?) -> Void) {
    guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication
    else { return reply(nil) }
    let pid = app.processIdentifier
    // При остановке из нашей панели пока нет внешней цели. Оставляем номер,
    // чтобы её можно было явно выбрать кнопкой во время расшифровки.
    var focus = pid == getpid()
      ? (element: Optional<AXUIElement>.none, window: Optional<AXUIElement>.none, state: FieldState.no)
      : readFocus(pid)
    func finish() {
      lastTarget += 1
      targets[lastTarget] = PasteTarget(
        pid: pid, window: focus.window, element: focus.element, field: focus.state)
      // Dart освобождает цель при завершении или отмене задания.
      reply(probe ? ["id": lastTarget, "field": focus.state.rawValue] : lastTarget)
    }
    guard probe, focus.state == .unknown else { return finish() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
      guard let self else { return reply(nil) }
      let again = self.readFocus(pid)
      if again.element != nil || focus.element == nil { focus = again }
      finish()
    }
  }

  /// Вывести приложение цели вперёд, поднять окно, вернуть фокус в поле
  /// и курсор на место. [then] получает, оказалась ли цель впереди.
  /// Уже активное приложение не активируем заново: Chromium от этого
  /// теряет фокус поля.
  private func returnTo(_ target: PasteTarget, then: @escaping (Bool) -> Void) {
    guard let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated else {
      return then(false)
    }
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid {
      if app.isHidden { app.unhide() }
      // Фоновому приложению macOS 14+ обычный activate часто отказывает;
      // через «Универсальный доступ» — нет. activate остаётся запасным.
      AXUIElementSetAttributeValue(AXUIElementCreateApplication(target.pid),
        kAXFrontmostAttribute as CFString, kCFBooleanTrue)
      app.activate(options: [])
    }
    func focusField() {
      if let window = target.window {
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
      }
      // Фокусируем только настоящее поле: контейнер Chromium от этого
      // забирает курсор у редактора, который приложение вернуло само.
      if target.field == .yes, let element = target.element {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if let range = target.range {
          AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, range)
        }
      }
    }
    // Курсор уже там, где его оставили: ждать нечего.
    let inPlace = targetInFront(target) && {
      guard let was = target.element, let now = readFocus(target.pid).element else { return false }
      return CFEqual(was, now)
    }()
    // Приложение впереди: поднимаем окно и поле, потом ждём, пока окно
    // цели действительно окажется впереди (до ~0,5 с).
    func settle(_ tries: Int) {
      if targetInFront(target) {
        if inPlace { return then(true) }
        // Фокусу нужно мгновение, чтобы дойти до поля раньше нажатия.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
          then(self?.targetInFront(target) ?? false)
        }
      } else if tries == 0 {
        then(false)
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { settle(tries - 1) }
      }
    }
    // Вкладка или сессия сменилась: открываем прежнюю ссылкой из того же
    // окна (боковая панель Claude, вкладки браузера) и ждём её до ~2 с.
    // Не вышло — then(false), и Dart положит текст в буфер.
    func openPage() {
      let root = AXUIElementCreateApplication(target.pid)
      guard let page = target.page,
        let window = target.window
          ?? Self.attribute(root, kAXFocusedWindowAttribute).map({ $0 as! AXUIElement }),
        PageLocator.open(page, in: window)
      else { return then(false) }
      func arrived(_ tries: Int) {
        // Прибыли, только когда адрес читается и совпадает: сразу после
        // нажатия веб-область бывает без адреса, это ещё не наша страница.
        let focus = readFocus(target.pid)
        if let url = target.page?.url,
          PageLocator.page(focused: focus.element, window: focus.window)?.url == url
        {
          // Старый AX-объект поля принадлежал прежней странице: ищем новое.
          if target.field == .yes {
            if let role = target.fieldRole, let label = target.fieldLabel,
              let field = PageLocator.field(in: window, role: role, label: label)
            {
              AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            // Поле не нашлось и фокус не в поле (например, на нажатой ссылке):
            // ⌘V и Enter ушли бы мимо, лучше в буфер.
            guard readFocus(target.pid).state == .yes else { return then(false) }
          }
          settle(25)
        } else if tries == 0 {
          then(false)
        } else {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { arrived(tries - 1) }
        }
      }
      arrived(40)
    }
    // Ждём активации приложения (до ~1,5 с).
    func wait(_ tries: Int) {
      if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid {
        if inPlace { return settle(25) }
        // Сначала окно цели, потом сверка страницы: впереди могло быть
        // другое окно того же приложения, а в нашем страница прежняя.
        if let window = target.window {
          AXUIElementPerformAction(window, kAXRaiseAction as CFString)
          AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
          guard let self else { return then(false) }
          if self.pageMoved(target) { return openPage() }
          focusField()
          settle(25)
        }
      } else if tries == 0 {
        then(false)
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { wait(tries - 1) }
      }
    }
    wait(50)
  }

  // MARK: вставка текста

  /// Буфер обмена — чужая вещь: положили своё, вставили, вернули как было.
  /// Сохраняем все типы данных, а не только строку, иначе скопированная
  /// картинка или файл после диктовки превращались бы в текст.
  ///
  /// В 1.4.3 возврат убирали: он шёл через 0,4 с, и занятое приложение
  /// успевало прочитать буфер уже после возврата — вставлялось старое
  /// содержимое вместо расшифровки. Цена той правки оказалась хуже беды:
  /// надиктованное оставалось в буфере последним, а скопированное до
  /// диктовки уезжало на второе место. Теперь обе стороны:
  ///
  /// - возврат ждёт [clipboardRestoreDelay] — на порядок дольше, чем
  ///   любое приложение читает буфер после ⌘V;
  /// - свой текст помечен «временным» (`org.nspasteboard.TransientType`,
  ///   соглашение nspasteboard.org): менеджеры истории буфера его не
  ///   записывают, и последней в истории остаётся прежняя копия. Своя
  ///   история диктовок у приложения есть — в панели строки меню;
  /// - если за это время буфер поменял кто-то другой, ничего не
  ///   возвращаем: свежая копия человека важнее нашей старой;
  /// - вторая диктовка до возврата не сохраняет «прежним» наш же текст,
  ///   а оставляет то, что было до первой.
  ///
  /// После ⌘V смотрим, изменилось ли поле. Не читается — верим нажатию,
  /// как все диктовки (VoiceInk, Superwhisper). Читается, но не изменилось —
  /// текст остаётся в буфере, Enter не жмём.
  private func paste(_ text: String, expecting target: PasteTarget? = nil,
                     then reply: @escaping (PasteResult) -> Void) {
    pasted = nil
    guard !hud.isEditing, !text.isEmpty, AXIsProcessTrusted() else { return reply(.failed) }
    guard let app = NSWorkspace.shared.frontmostApplication,
      app.processIdentifier != getpid() else { return reply(.focus) }
    if let target, !targetInFront(target) { return reply(.focus) }
    let pid = app.processIdentifier
    let before = fieldSnapshot(pid)

    let pb = NSPasteboard.general
    let stillOurs = pendingRestoreChange != nil && pb.changeCount == pendingRestoreChange
    if !stillOurs { savedPasteboard = snapshot(pb) }
    pendingRestore?.cancel()
    pendingRestore = nil
    pendingRestoreChange = nil

    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    Self.markTransient(item)
    pb.clearContents()
    pb.writeObjects([item])
    let change = pb.changeCount
    guard sendCommandV() else {
      savedPasteboard = []
      return reply(.failed)
    }
    let front = FrontWindow.current()

    // Один ⌘V, без повторов: иначе возможен дубль.
    func done(_ result: PasteResult) {
      if case .pasted = result {
        pasted = front
        pendingRestoreChange = change
        let work = DispatchWorkItem { [weak self] in self?.restorePasteboard() }
        pendingRestore = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.clipboardRestoreDelay, execute: work)
      } else {
        savedPasteboard = []  // буфер остаётся с текстом
      }
      reply(result)
    }
    func check(_ tries: Int) {
      switch PasteVerification.verdict(before: before, after: fieldSnapshot(pid)) {
      case .pasted: done(.pasted)
      case .unknown where tries == 0: done(.pasted)
      case .unchanged where tries == 0: done(.unverified("field unchanged after paste"))
      default:
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { check(tries - 1) }
      }
    }
    // Поле, которое не читается вовсе, ждать незачем.
    if before == nil { done(.pasted) } else { check(30) }
  }

  /// Текст поля в фокусе (или число символов, если текст не отдают).
  /// nil — приложение о поле не рассказывает.
  private func fieldSnapshot(_ pid: pid_t) -> String? {
    guard let element = readFocus(pid).element else { return nil }
    if let value = Self.attribute(element, kAXValueAttribute) as? String { return value }
    if let count = Self.attribute(element, "AXNumberOfCharacters") as? Int { return "#\(count)" }
    return nil
  }

  /// Что было впереди сразу после ⌘V: Enter уйдёт только туда же.
  private var pasted: FrontWindow?

  /// Приложение и окно впереди. Окно сравниваем, если оба удалось узнать:
  /// не у каждого приложения оно отдаётся через «Универсальный доступ».
  private struct FrontWindow {
    let pid: pid_t
    let window: AXUIElement?
    /// Вкладка или сессия: Enter не должен уйти в другую внутри того же окна.
    let page: PageContext?

    static func current() -> FrontWindow? {
      guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
      let root = AXUIElementCreateApplication(app.processIdentifier)
      let window = DictationBridge.attribute(root, kAXFocusedWindowAttribute).map { $0 as! AXUIElement }
      let focused = DictationBridge.attribute(root, kAXFocusedUIElementAttribute).map { $0 as! AXUIElement }
      return FrontWindow(
        pid: app.processIdentifier, window: window,
        page: PageLocator.page(focused: focused, window: window))
    }

    func sameAs(_ other: FrontWindow) -> Bool {
      guard pid == other.pid else { return false }
      if page?.differs(from: other.page) == true { return false }
      guard let a = window, let b = other.window else { return true }
      return CFEqual(a, b)
    }
  }

  /// Через сколько вернуть прежний буфер после ⌘V.
  private static let clipboardRestoreDelay: TimeInterval = 1.5

  private var savedPasteboard: [[NSPasteboard.PasteboardType: Data]] = []
  private var pendingRestore: DispatchWorkItem?
  /// Номер изменения буфера после нашей записи — пока ждём возврата.
  private var pendingRestoreChange: Int?

  /// Соглашение nspasteboard.org: «временное» и «сгенерированное»
  /// содержимое менеджеры истории буфера (Maccy, Paste, Raycast,
  /// Alfred) не записывают.
  private static let transientTypes = [
    NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
    NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
  ]

  private static func markTransient(_ item: NSPasteboardItem) {
    for type in transientTypes { item.setData(Data(), forType: type) }
  }

  private func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
    pb.pasteboardItems?.map { item in
      var bag = [NSPasteboard.PasteboardType: Data]()
      for type in item.types {
        if let data = item.data(forType: type) { bag[type] = data }
      }
      return bag
    } ?? []
  }

  private func restorePasteboard() {
    let pb = NSPasteboard.general
    let expected = pendingRestoreChange
    let saved = savedPasteboard
    pendingRestore = nil
    pendingRestoreChange = nil
    savedPasteboard = []
    // Кто-то скопировал своё, пока мы ждали, — его копию не трогаем.
    guard let expected, pb.changeCount == expected else { return }
    pb.clearContents()
    guard !saved.isEmpty else { return }
    let items = saved.map { bag -> NSPasteboardItem in
      let item = NSPasteboardItem()
      for (type, data) in bag { item.setData(data, forType: type) }
      // Возвращённое — не новая копия: менеджеру истории незачем
      // записывать его второй раз.
      Self.markTransient(item)
      return item
    }
    pb.writeObjects(items)
  }

  /// Возвращает, удалось ли отправить нажатие. Молча провалиться здесь
  /// нельзя: это единственный способ текста попасть в чужое окно.
  @discardableResult
  private func sendCommandV() -> Bool {
    let source = CGEventSource(stateID: .combinedSessionState)
    // Пользователь мог ещё держать fn+ctrl. Флаги задаём явно, иначе
    // получатель увидит ⌃⌘V вместо ⌘V.
    source?.setLocalEventsFilterDuringSuppressionState(
      [.permitLocalMouseEvents, .permitLocalKeyboardEvents],
      state: .eventSuppressionStateSuppressionInterval)
    let v = keyCodes["v"]!
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: false)
    else {
      NSLog("tsukiko: не удалось создать событие ⌘V — текст не вставлен")
      return false
    }
    down.flags = .maskCommand
    up.flags = .maskCommand
    down.post(tap: .cgAnnotatedSessionEventTap)
    up.post(tap: .cgAnnotatedSessionEventTap)
    return true
  }

  /// Enter после вставки. Сверяем, что впереди всё то же приложение и окно,
  /// что сразу после ⌘V: за паузу человек мог уйти, и тогда Enter попал бы
  /// в чужое поле. Возвращает, нажат ли он.
  private func pressReturn() -> Bool {
    defer { pasted = nil }
    guard AXIsProcessTrusted(), !hud.isEditing, let was = pasted,
      let now = FrontWindow.current(), was.sameAs(now)
    else { return false }
    let source = CGEventSource(stateID: .combinedSessionState)
    source?.setLocalEventsFilterDuringSuppressionState(
      [.permitLocalMouseEvents, .permitLocalKeyboardEvents],
      state: .eventSuppressionStateSuppressionInterval)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: false)
    else {
      NSLog("tsukiko: не удалось создать событие Return")
      return false
    }
    // Как и в ⌘V: удерживаемые модификаторы не наследуем, иначе вместо
    // Enter получатель увидит ⌘Enter или ⇧Enter.
    down.flags = []
    up.flags = []
    down.post(tap: .cgAnnotatedSessionEventTap)
    up.post(tap: .cgAnnotatedSessionEventTap)
    return true
  }

  // MARK: главное окно

  /// Политику активации здесь не трогаем: без значка в Dock приложение
  /// живёт в .accessory, и вернуть .regular значило бы отменять настройку
  /// каждым открытием окна. Окно в .accessory показывается и становится
  /// ключевым, но только после явной активации — сам по себе фоновый
  /// процесс на передний план не выходит.
  /// Тема из настроек: рамка, материал окон, панель в строке меню и
  /// плашка записи берут оформление у NSApp, а не у Flutter. nil — как
  /// в системе.
  ///
  /// Смена на лету перетекает: каждое видимое окно получает затухание
  /// Core Animation, и старый кадр растворяется в новом — вместе с рамкой,
  /// материалом и Flutter, который перерисуется уже внутри перехода.
  static func applyTheme(_ id: String?) {
    let target: NSAppearance? = switch id {
    case "light": NSAppearance(named: .aqua)
    case "dark": NSAppearance(named: .darkAqua)
    default: nil
    }
    guard NSApp.appearance?.name != target?.name else { return }
    for window in NSApp.windows where window.isVisible {
      guard let layer = window.contentView?.superview?.layer ?? window.contentView?.layer
      else { continue }
      let fade = CATransition()
      fade.type = .fade
      fade.duration = 0.35
      fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      layer.add(fade, forKey: "tsukiko.theme")
    }
    NSApp.appearance = target
  }

  /// Тема прямо из settings.json — до первого кадра Flutter, чтобы окно
  /// не появлялось сначала в системной теме и не перекрашивалось следом.
  static func applySavedTheme() {
    let url = URL(fileURLWithPath: NSHomeDirectory()
      + "/Library/Application Support/app.yuko.tsukiko/settings.json")
    guard let data = try? Data(contentsOf: url),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return }
    applyTheme(json["theme"] as? String)
  }

  static func showMainWindow() {
    NSApp.activate(ignoringOtherApps: true)
    if let window = NSApp.windows.first(where: { $0 is MainFlutterWindow }) {
      window.makeKeyAndOrderFront(nil)
    }
  }

  /// Сервер держит в памяти полтора гигабайта — оставлять его сиротой
  /// нельзя. Ищем по метке в аргументах, а не по pid-файлу: файла может
  /// не оказаться (падение, kill -9), и тогда процесс не найти уже ничем.
  ///
  /// SIGTERM whisper-server переживает — проверено, поэтому следом идёт
  /// SIGKILL. Чужие whisper-server без нашей метки не трогаем.
  /// По каким признакам сервер считается нашим. Присылает Dart сразу после
  /// старта; до первого сообщения — запасной вариант на случай падения,
  /// не успевшего дойти до `setServerMarks`.
  static var serverMarks: [String] = [
    NSHomeDirectory() + "/Library/Application Support/app.yuko.tsukiko"
  ]

  /// Погасить движок расшифровки, если очередь как раз считала.
  ///
  /// Раньше на выходе гас только сервер диктовки, а движок очереди
  /// оставался: ⌘Q мимо `dispose`, и полтора гигабайта продолжали жить
  /// сами по себе, досчитывая запись, которую уже некому показать.
  ///
  /// По номеру, а не по имени процесса. Имя `tsukiko-recognizer` носит и
  /// движок отдельной программы расшифровки, которая могла работать рядом
  /// и своего выхода не просила: гасить её значило бы отнимать чужой час
  /// счёта. Номер пишет очередь (`rememberRecognizerPid`) ровно на то
  /// время, пока движок её собственный.
  static func killRecognizer() {
    let path = NSHomeDirectory()
      + "/Library/Application Support/app.yuko.tsukiko/recognizer.pid"
    guard let text = try? String(contentsOfFile: path, encoding: .utf8),
      let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
      pid > 0, kill(pid, 0) == 0
    else {
      try? FileManager.default.removeItem(atPath: path)
      return
    }
    kill(pid, SIGTERM)
    usleep(150_000)
    if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    try? FileManager.default.removeItem(atPath: path)
  }

  static func killWhisperServer() {
    let marks = serverMarks

    let ps = Process()
    ps.executableURL = URL(fileURLWithPath: "/bin/ps")
    ps.arguments = ["-axo", "pid=,args="]
    let pipe = Pipe()
    ps.standardOutput = pipe
    guard (try? ps.run()) != nil else { return }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    ps.waitUntilExit()

    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
      let text = String(line)
      guard (text.contains("whisper-server") || text.contains("nemo-speech")),
        marks.contains(where: text.contains),
        let first = text.trimmingCharacters(in: .whitespaces).split(separator: " ").first,
        let pid = pid_t(first)
      else { continue }
      kill(pid, SIGTERM)
      usleep(150_000)
      if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }
    try? FileManager.default.removeItem(
      atPath: NSHomeDirectory()
        + "/Library/Application Support/app.yuko.tsukiko/whisper-server.pid")
  }
}
