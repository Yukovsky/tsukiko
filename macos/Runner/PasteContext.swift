import AppKit

/// Страница внутри окна: вкладка браузера, сессия Claude, чат в другом
/// Electron-приложении. Окно у них одно на все страницы, поэтому сверки
/// окна мало: человек переключил сессию, окно то же, а текст и Enter
/// ушли бы в чужой разговор. Страницу узнаём по адресу веб-области.
struct PageContext {
  /// Адрес без #фрагмента; nil: веб-области нет или адрес не отдают.
  let url: String?
  let title: String?

  static func normalize(_ url: String) -> String {
    url.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? url
  }

  /// true: точно другая страница. Без адреса с обеих сторон не судим:
  /// нечитаемое не повод отказывать (как и с окном).
  func differs(from other: PageContext?) -> Bool {
    guard let a = url, let b = other?.url else { return false }
    return a != b
  }

  enum Match: Int, Comparable {
    case none, prefix, exact
    static func < (a: Match, b: Match) -> Bool { a.rawValue < b.rawValue }
  }

  /// Подходит ли подпись ссылки или вкладки к этой странице. У Claude
  /// заголовок «Сессия - Claude Code», а ссылка в боковой панели «Сессия»,
  /// у работающей «Сессия Running» (prefix); у Chrome вкладка
  /// «Вкладка "Страница" использует 80 МБ памяти».
  func match(label: String) -> Match {
    guard let title, !title.isEmpty, !label.isEmpty else { return .none }
    var names = [title]
    for separator in [" - ", " – ", " \u{2014} ", " | "] {
      if let r = title.range(of: separator, options: .backwards) {
        names.append(String(title[..<r.lowerBound]))
      }
    }
    names = names.filter { !$0.isEmpty }
    if names.contains(where: { label == $0 || label.contains("\"\($0)\"") || label.contains("«\($0)»") }) {
      return .exact
    }
    return names.contains { label.hasPrefix($0 + " ") } ? .prefix : .none
  }
}

/// Поиск страницы, ссылки на неё и поля ввода в дереве доступности.
enum PageLocator {
  private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
  }

  private static func role(_ element: AXUIElement) -> String? {
    attribute(element, kAXRoleAttribute) as? String
  }

  private static func children(_ element: AXUIElement) -> [AXUIElement] {
    (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
  }

  /// Подпись элемента: заголовок, иначе описание.
  static func label(_ element: AXUIElement) -> String? {
    for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
      if let text = attribute(element, name) as? String, !text.isEmpty { return text }
    }
    return nil
  }

  private static func context(_ area: AXUIElement) -> PageContext {
    let url = (attribute(area, kAXURLAttribute) as? URL)?.absoluteString
    return PageContext(url: url.map(PageContext.normalize), title: attribute(area, kAXTitleAttribute) as? String)
  }

  /// Страница, на которой фокус. От поля идём вверх и берём самую внешнюю
  /// веб-область (iframe внутри страницы не другая страница). Фокуса
  /// нет (Chromium без дерева): ищем первую веб-область окна.
  static func page(focused: AXUIElement?, window: AXUIElement?) -> PageContext? {
    var outer: AXUIElement?
    var node = focused
    var steps = 0
    while let current = node, steps < 80 {
      if role(current) == "AXWebArea" { outer = current }
      node = attribute(current, kAXParentAttribute).map { $0 as! AXUIElement }
      steps += 1
    }
    if let outer { return context(outer) }
    // Фокус есть, но не на странице (нативное приложение, адресная строка):
    // страницы нет, окно не обходим.
    guard focused == nil, let window else { return nil }
    // ponytail: обход вширь с потолком по узлам; веб-область у Claude и Chrome
    // на глубине ~8–10, это десятки узлов.
    var page: PageContext?
    walk(window, limit: 1000) { element, role in
      guard role == "AXWebArea" else { return true }
      page = context(element)
      return false
    }
    return page
    return nil
  }

  /// Элементы окна, обход вширь. [visit] возвращает false, чтобы остановиться.
  private static func walk(_ root: AXUIElement, limit: Int, _ visit: (AXUIElement, String?) -> Bool) {
    var queue = [root]
    var index = 0
    while index < queue.count, index < limit {
      let current = queue[index]
      index += 1
      if !visit(current, role(current)) { return }
      queue.append(contentsOf: children(current))
    }
  }

  /// Нажать ссылку или вкладку, ведущую на [page]: сессию в боковой панели
  /// Claude, вкладку Chrome или Safari. Нажимаем только единственное
  /// совпадение: две сессии с одним названием не угадываем.
  static func open(_ page: PageContext, in window: AXUIElement) -> Bool {
    // Лучшее совпадение и сколько у него соперников: «Сервер» не должен
    // выиграть у «Сервер с заданиями» только потому, что тот нашёлся раньше.
    var best = PageContext.Match.none
    var found: [AXUIElement] = []
    // ponytail: до 4000 узлов на главном потоке, у Claude всё окно ~900.
    walk(window, limit: 4000) { element, role in
      guard role == "AXLink" || role == kAXRadioButtonRole, let label = label(element) else { return true }
      let match = page.match(label: label)
      if match > best { best = match; found = [element] } else if match == best, match != .none { found.append(element) }
      return true
    }
    guard best != .none, found.count == 1 else { return false }
    return AXUIElementPerformAction(found[0], kAXPressAction as CFString) == .success
  }

  /// Поле с той же ролью и подписью, что было у цели («Prompt» у Claude).
  /// После смены страницы старый AX-объект поля уже не живой.
  static func field(in window: AXUIElement, role wanted: String, label wantedLabel: String) -> AXUIElement? {
    var found: [AXUIElement] = []
    walk(window, limit: 4000) { element, role in
      guard role == wanted, label(element) == wantedLabel else { return true }
      found.append(element)
      return found.count < 2
    }
    return found.count == 1 ? found[0] : nil
  }
}
