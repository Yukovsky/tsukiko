import Cocoa
import FlutterMacOS

/// Поповер у строки меню: выезжает под значком, прячется при потере
/// фокуса. Внутри — второй движок Flutter, тот же, на котором работает
/// диктовка, поэтому панель показывает её состояние без всяких мостов
/// между изолятами.

// ── панель у строки меню ────────────────────────────────────────────────────

private final class TrayPanel: NSPanel {
  // Безрамочное окно по умолчанию не становится ключевым, и в нём
  // не работали бы ни щелчки, ни ввод.
  override var canBecomeKey: Bool { true }
}

final class PanelController: NSObject, NSWindowDelegate {
  private var statusItem: NSStatusItem?
  private var panel: TrayPanel?
  private var controller: FlutterViewController?
  private var onShown: (() -> Void)?

  /// Панель уехала. Пока её нет на экране, считать уровень сигнала
  /// и спрашивать память сервера не для кого.
  private var onHidden: (() -> Void)?

  /// Пока открыто системное меню выбора, панель не закрывается: щелчок
  /// по меню и снятие фокуса монитор принял бы за «мимо панели».
  private var menuOpen = false

  /// Затемнение под содержимым, над стеклом. Материал сам по себе светлеет
  /// над белым окном, и серые подписи теряют контраст; чёрная подложка
  /// делает фон панели почти одинаковым над любым содержимым за окном.
  /// 0,35: ниже стекло ещё светится на белом, выше оно перестаёт быть стеклом.
  private static let dimAlpha: CGFloat = 0.35

  private var localClickMonitor: Any?
  private var outsideClickMonitor: Any?
  private var activationObserver: NSObjectProtocol?
  private var spaceObserver: NSObjectProtocol?
  private var showTime: Date?

  // Ширина поповера постоянна, высота — нет: её сообщает Flutter, померив
  // содержимое. Здесь только первое значение, до первого замера.
  private var size = NSSize(width: 320, height: 430)

  /// Высота содержимого из Flutter. Окно растёт вниз от значка: верхний
  /// край привязан к строке меню, и уезжать ему некуда.
  func setHeight(_ height: CGFloat) {
    guard let panel else { return }
    // Выше экрана окно не имеет смысла: не влезшее прокручивается внутри.
    let limit = (panel.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
    let wanted = max(120, min(height, limit - 24))
    guard abs(wanted - size.height) > 0.5 else { return }
    size.height = wanted

    guard panel.isVisible else { return }
    let frame = panel.frame
    let grown = NSRect(
      x: frame.minX, y: frame.maxY - wanted, width: size.width, height: wanted)
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      panel.setFrame(grown, display: true)
      return
    }
    // Предупреждение появилось или ушло — высота меняется движением,
    // а не подменой кадра.
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.22
      context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
      panel.animator().setFrame(grown, display: true)
    }
  }

  /// Тот же канал жизненного цикла, что у окна настроек: движок здесь
  /// тоже свой, и после потери фокуса кадры для него не возобновляются.
  private var lifecycle: FlutterBasicMessageChannel?

  private func setLifecycle(_ state: String) {
    lifecycle?.sendMessage("AppLifecycleState.\(state)")
  }

  func build(
    engine: FlutterEngine, onShown: @escaping () -> Void,
    onHidden: @escaping () -> Void
  ) {
    self.onShown = onShown
    self.onHidden = onHidden
    lifecycle = FlutterBasicMessageChannel(
      name: "flutter/lifecycle",
      binaryMessenger: engine.binaryMessenger,
      codec: FlutterStringCodec.sharedInstance())

    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    // Свой силуэт вместо системного символа. Картинка шаблонная: чёрный
    // и альфа, всё остальное система рисует сама — под светлую и тёмную
    // строку меню и под выделение.
    if let icon = NSImage(named: "MenuBarIcon") {
      icon.isTemplate = true
      icon.accessibilityDescription = "tsukiko"
      item.button?.image = icon
    } else {
      // Без картинки и без заголовка кнопка нулевой ширины, и значка
      // в строке меню просто не видно.
      item.button?.title = "тс"
    }
    item.button?.target = self
    item.button?.action = #selector(clicked(_:))
    item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
    statusItem = item

    let controller = FlutterViewController(engine: engine, nibName: nil, bundle: nil)

    let panel = TrayPanel(
      contentRect: NSRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
      backing: .buffered, defer: false)
    panel.isFloatingPanel = true
    panel.level = .popUpMenu
    panel.collectionBehavior = [
      .canJoinAllSpaces, .ignoresCycle, .fullScreenAuxiliary,
    ]
    panel.hidesOnDeactivate = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isMovable = false
    panel.delegate = self
    panel.animationBehavior = .utilityWindow

    // Настоящий материал системы под содержимым: панель должна выглядеть
    // как поповер, а не как окно с закрашенным фоном. Материал тот же,
    // что у панели записи: две плавающие поверхности одного приложения,
    // и стекло у них обязано быть одним и тем же.
    let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
    effect.material = .hudWindow
    // Тёмный «HUD» всегда, а не по теме системы: читаемость панели не
    // должна зависеть от того, светлая она у человека или тёмная.
    let dark = NSAppearance(named: .vibrantDark)
    panel.appearance = dark
    effect.appearance = dark
    effect.blendingMode = .behindWindow
    effect.state = .active
    effect.wantsLayer = true
    effect.layer?.cornerRadius = 12
    effect.layer?.masksToBounds = true
    effect.autoresizingMask = [.width, .height]

    let dim = ClickThroughView(frame: effect.bounds)
    dim.wantsLayer = true
    dim.layer?.backgroundColor = NSColor.black.withAlphaComponent(Self.dimAlpha).cgColor
    dim.autoresizingMask = [.width, .height]
    effect.addSubview(dim)

    controller.view.frame = effect.bounds
    controller.view.autoresizingMask = [.width, .height]
    controller.backgroundColor = .clear
    effect.addSubview(controller.view)

    panel.contentView = effect
    self.panel = panel
    self.controller = controller
  }

  /// Системное меню выбора под кнопкой Flutter. Рисует его macOS (стекло,
  /// шрифт, галочка), а не Flutter, поэтому вид совпадает с остальными
  /// меню. Координаты — логические пиксели окна панели, начало слева сверху.
  /// Ответ — выбранное `value` или nil при отмене.
  func popUpMenu(
    items: [[String: Any]], x: CGFloat, y: CGFloat, width: CGFloat,
    reply: @escaping FlutterResult
  ) {
    guard let panel, let view = controller?.view else {
      reply(nil)
      return
    }
    let menu = NSMenu()
    menu.autoenablesItems = false
    menu.minimumWidth = width
    for item in items {
      guard let title = item["title"] as? String else { continue }
      let entry = NSMenuItem(title: title, action: #selector(menuPicked(_:)), keyEquivalent: "")
      entry.target = self
      entry.representedObject = item["value"]
      entry.state = (item["checked"] as? Bool) == true ? .on : .off
      menu.addItem(entry)
    }
    pickedValue = nil
    menuOpen = true
    // Выходим из обработчика вызова: popUp держит свой цикл событий.
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      // Окно считает снизу вверх, Flutter — сверху вниз; convert учтёт и
      // перевёрнутость самого вида.
      let inWindow = NSPoint(x: x, y: panel.contentLayoutRect.height - y)
      menu.popUp(positioning: nil, at: view.convert(inWindow, from: nil), in: view)
      reply(self.pickedValue)
      self.pickedValue = nil
      // Щелчок, закрывший меню мимо пунктов, доходит до мониторов уже после
      // popUp; флаг снимаем на следующем витке, иначе панель схлопнется.
      DispatchQueue.main.async { self.menuOpen = false }
    }
  }

  private var pickedValue: Any?

  @objc private func menuPicked(_ sender: NSMenuItem) {
    pickedValue = sender.representedObject
  }

  func setRecordingIndicator(_ active: Bool) {
    guard let button = statusItem?.button else { return }
    if active, let symbol = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Идёт запись") {
      let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
        symbol.draw(in: rect)
        NSColor.systemRed.setFill()
        rect.fill(using: .sourceAtop)
        return true
      }
      image.isTemplate = false
      button.image = image
      button.toolTip = "tsukiko — идёт запись"
    } else {
      let image = NSImage(named: "MenuBarIcon")
      image?.isTemplate = true
      button.image = image
      button.toolTip = "tsukiko"
    }
    button.setAccessibilityLabel(active ? "tsukiko — идёт запись" : "tsukiko")
  }

  @objc private func clicked(_ sender: NSStatusBarButton) {
    let rightClick = NSApp.currentEvent?.type == .rightMouseUp
    let isVisible = panel?.isVisible ?? false
    let isOnActiveSpace = panel?.isOnActiveSpace ?? false
    NSLog("[TrayPanel] clicked (rightClick: \(rightClick), isVisible: \(isVisible), onActiveSpace: \(isOnActiveSpace))")
    if rightClick {
      showMenu()
    } else if isVisible && isOnActiveSpace {
      hide()
    } else {
      show()
    }
  }

  private func showMenu() {
    let menu = NSMenu()
    menu.addItem(
      NSMenuItem(
        title: "Открыть tsukiko", action: #selector(openMain), keyEquivalent: ""))
    menu.items.last?.target = self
    menu.addItem(.separator())
    menu.addItem(
      NSMenuItem(
        title: "Завершить tsukiko", action: #selector(NSApplication.terminate(_:)),
        keyEquivalent: "q"))
    statusItem?.menu = menu
    statusItem?.button?.performClick(nil)
    statusItem?.menu = nil
  }

  @objc private func openMain() {
    hide()
    DictationBridge.showMainWindow()
  }

  func show() {
    guard let panel, let button = statusItem?.button,
      let buttonWindow = button.window
    else {
      NSLog("[TrayPanel] show aborted: panel or button window missing")
      return
    }

    let anchor = buttonWindow.convertToScreen(button.frame)
    guard anchor.midX.isFinite, anchor.minY.isFinite else {
      NSLog("[TrayPanel] show aborted: non-finite anchor frame")
      return
    }
    let anchorCenter = NSPoint(x: anchor.midX, y: anchor.midY)
    let screen =
      NSScreen.screens.first { $0.frame.contains(anchorCenter) }
      ?? buttonWindow.screen
      ?? NSScreen.main
    var x = anchor.midX - size.width / 2
    if let visible = screen?.visibleFrame {
      x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
    }
    let y = anchor.minY - size.height - 6

    // Появление: панель выезжает из-под иконки на несколько точек и
    // проявляется — то же движение, что у системных поповеров.
    // Пока панель ни разу не показывали, слой Flutter не имеет поверхности
    // для рисования. Задаём размер до появления, иначе первый показ пустой.
    panel.setFrame(NSRect(x: x, y: y + 8, width: size.width, height: size.height), display: false)
    if let content = panel.contentView, let view = controller?.view {
      view.frame = content.bounds
      content.layoutSubtreeIfNeeded()
    }

    showTime = Date()
    let hostApp = NSWorkspace.shared.frontmostApplication
    NSLog(
      "[TrayPanel] showing at (\(Int(x)), \(Int(y))), hostApp: \(hostApp?.bundleIdentifier ?? "nil") (pid \(hostApp?.processIdentifier ?? 0))")

    panel.alphaValue = 0
    // Поднимаем панель прямо на текущее пространство (включая Fullscreen)
    // и делаем ключевой без NSApp.activate(), чтобы macOS не переключала Space
    // к открытому главному окну на соседнем рабочем столе.
    panel.orderFrontRegardless()
    panel.makeKey()
    installDismissMonitors(hostApp: hostApp)
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.16
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().alphaValue = 1
      panel.animator().setFrame(
        NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }
    setLifecycle("resumed")
    onShown?()
  }

  func hide() {
    guard let panel, panel.isVisible else { return }
    NSLog("[TrayPanel] hide requested")
    showTime = nil
    removeDismissMonitors()
    // Говорим сразу, а не в конце анимации: за эти 120 мс считать уже
    // нечего, а лишний кадр уровня стоит целого замера.
    onHidden?()
    NSAnimationContext.runAnimationGroup(
      { context in
        context.duration = 0.12
        panel.animator().alphaValue = 0
      },
      completionHandler: { [weak self, weak panel] in
        guard let panel, self?.showTime == nil else { return }
        panel.orderOut(nil)
        NSLog("[TrayPanel] ordered out")
      })
  }

  private func installDismissMonitors(hostApp: NSRunningApplication?) {
    removeDismissMonitors()
    guard let panel else { return }
    let mouseEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]

    localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseEvents) { [weak self, weak panel] event in
      guard let self, let panel, panel.isVisible, !self.menuOpen else { return event }
      if let st = self.showTime, Date().timeIntervalSince(st) < 0.15 {
        return event
      }
      if event.window !== panel, !self.mouseIsInside(panel) {
        if self.isClickOnStatusItem() {
          return event
        }
        NSLog("[TrayPanel] Hiding due to local click outside")
        self.hide()
      }
      return event
    }

    outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseEvents) { [weak self, weak panel] event in
      guard let self, let panel, panel.isVisible, !self.menuOpen else { return }
      if let st = self.showTime, Date().timeIntervalSince(st) < 0.15 {
        return
      }
      if event.windowNumber != panel.windowNumber, !self.mouseIsInside(panel) {
        if self.isClickOnStatusItem() {
          return
        }
        NSLog("[TrayPanel] Hiding due to outside click outside")
        self.hide()
      }
    }

    // Если поповер открыли поверх другого окна (в том числе в полноэкранном
    // режиме), повторная активация этого приложения не должна закрывать панель.
    // Закрываем только при переключении на третье приложение или смене пространства.
    activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      guard let self,
        !self.menuOpen,
        let st = self.showTime, Date().timeIntervalSince(st) > 0.35,
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
        app.bundleIdentifier != Bundle.main.bundleIdentifier,
        app.processIdentifier != hostApp?.processIdentifier
      else { return }
      NSLog("[TrayPanel] Hiding due to app activation: \(app.bundleIdentifier ?? "nil") (host was \(hostApp?.bundleIdentifier ?? "nil"))")
      self.hide()
    }

    spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.activeSpaceDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self,
        !self.menuOpen,
        let st = self.showTime, Date().timeIntervalSince(st) > 0.35
      else { return }
      NSLog("[TrayPanel] Hiding due to active space change")
      self.hide()
    }
  }

  private func removeDismissMonitors() {
    if let monitor = localClickMonitor {
      NSEvent.removeMonitor(monitor)
      localClickMonitor = nil
    }
    if let monitor = outsideClickMonitor {
      NSEvent.removeMonitor(monitor)
      outsideClickMonitor = nil
    }
    if let observer = activationObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
      activationObserver = nil
    }
    if let observer = spaceObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
      spaceObserver = nil
    }
  }

  private func mouseIsInside(_ panel: NSPanel) -> Bool {
    panel.frame.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
  }

  private func isClickOnStatusItem() -> Bool {
    guard let button = statusItem?.button, let window = button.window else { return false }
    let screenRect = window.convertToScreen(button.frame)
    let mouse = NSEvent.mouseLocation
    return screenRect.insetBy(dx: -4, dy: -4).contains(mouse)
      || window.frame.insetBy(dx: -4, dy: -4).contains(mouse)
  }

  func windowDidBecomeKey(_ notification: Notification) {
    // Панель — nonactivating: приложение от неё «активным» не становится,
    // и Flutter считает вид невидимым, останавливая кадры. Внешне это
    // выглядит как замерший интерфейс: состояние меняется, а не рисуется.
    setLifecycle("resumed")
  }

  func windowDidResignKey(_ notification: Notification) {
    // Не гасим панель по resignKey: в полноэкранном режиме и при открытии
    // меню системный фокус прыгает между вспомогательными окнами, из-за чего
    // панель моментально схлопывалась. Закрытием управляют click-мониторы.
  }
}


/// Затемнение под содержимым не должно принимать мышь: иначе щелчки
/// достаются ему, а не Flutter-кнопкам над ним.
private final class ClickThroughView: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
