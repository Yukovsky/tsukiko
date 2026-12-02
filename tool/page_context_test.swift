import Foundation

@main
struct PageContextTests {
  static func main() {
    let claude = PageContext(
      url: "https://claude.ai/epitaxy/local_c750", title: "Организация работы - Claude Code")
    // Ссылка в боковой панели Claude называется без хвоста приложения.
    assert(claude.match(label: "Организация работы") == .exact)
    // У работающей сессии к ссылке приписан статус.
    assert(claude.match(label: "Организация работы Running") == .prefix)
    assert(claude.match(label: "Организация работы Started by Claude from X") == .prefix)
    assert(claude.match(label: "Организация работы2") == .none)
    assert(claude.match(label: "Организация работы - Claude Code") == .exact)
    // Соседние кнопки той же сессии не подходят.
    assert(claude.match(label: "More options for Организация работы") == .none)
    assert(claude.match(label: "Claude Code") == .none)

    // Вкладка Chrome: название страницы в кавычках внутри подписи.
    let tab = PageContext(url: "https://chatgpt.com/c/1", title: "ChatGPT")
    assert(tab.match(label: "Вкладка \"ChatGPT\" использует 433 МБ памяти") == .exact)
    assert(tab.match(label: "\"ChatGPT\" – элемент группы \"Работа\"") == .exact)
    assert(tab.match(label: "Вкладка \"ChatGPT Plus\" использует 10 МБ памяти") == .none)
    assert(PageContext(url: nil, title: "").match(label: "") == .none)

    // Сравнение страниц: только по адресу, #фрагмент не в счёт.
    assert(PageContext.normalize("https://a.b/c?x=1#part") == "https://a.b/c?x=1")
    let other = PageContext(url: "https://claude.ai/epitaxy/local_58d3", title: "Другая")
    assert(claude.differs(from: other))
    assert(!claude.differs(from: PageContext(url: claude.url, title: "Переименовали")))
    assert(!claude.differs(from: nil))
    assert(!claude.differs(from: PageContext(url: nil, title: "x")))
    assert(!PageContext(url: nil, title: "x").differs(from: other))
    print("Page context checks passed")
  }
}
