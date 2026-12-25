// The core speaks English; what the user reads is said here.

import KonijnRust
import Foundation

enum Strings {
    static func button(_ a: BannerAction) -> String {
        switch a {
        case .openOther: "Открыть другую"
        case .useOther: "Взять другую"
        case .dismiss: "Скрыть"
        case .saveAgain: "Сохранить снова"
        case .discard: "Отказаться"
        case .retry: "Повторить"
        }
    }

    static func banner(_ s: String) -> String {
        if let name = between(s, "theirs is in “", "”") { return "Файл изменила другая программа, пока вы писали. Ваш текст остался здесь, другой лежит в «\(name)»." }
        if s.hasPrefix("This note was deleted") { return "Файл удалён с диска. Несохранённый текст ещё здесь." }
        if s.hasPrefix("This file isn’t UTF-8") { return "Файл не в UTF-8, поэтому его можно только читать." }
        if let why = after(s, "Couldn’t save: ") { return "Не удалось сохранить: \(why)" }
        if s.hasPrefix("The note changed on disk") { return "Файл изменился на диске, а его другой вариант не удалось сохранить рядом. Запись остановлена." }
        return s
    }

    static func notice(_ s: String) -> String {
        if s == "A file with that name already exists" { return "Такое имя уже есть" }
        if s == "Couldn’t move a folder into itself" { return "Папку нельзя переместить в неё саму" }
        if s == "Couldn’t move: no such file" { return "Такого файла уже нет" }
        if let why = after(s, "Couldn’t rename: ") { return "Не удалось переименовать: \(why)" }
        if let why = after(s, "Couldn’t move to the Trash: ") { return "Не удалось убрать в корзину: \(why)" }
        if let why = after(s, "Couldn’t save: ") { return "Не удалось сохранить: \(why)" }
        if let name = between(s, "Couldn’t attach “", "”") { return "Не удалось вложить «\(name)»" }
        if s == "No earlier daily note" { return "Более ранней ежедневной заметки нет" }
        if s == "No later daily note" { return "Более поздней ежедневной заметки нет" }
        if let link = after(s, "Copied ") { return "Скопировано: \(link)" }
        return s
    }

    private static func after(_ s: String, _ start: String) -> String? { s.hasPrefix(start) ? String(s.dropFirst(start.count)) : nil }
    private static func between(_ s: String, _ a: String, _ b: String) -> String? {
        guard let from = s.range(of: a), let to = s.range(of: b, range: from.upperBound..<s.endIndex) else { return nil }
        return String(s[from.upperBound..<to.lowerBound])
    }
}

/// `1 заметка`, `2 заметки`, `5 заметок`.
func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
    let d = n % 10, h = n % 100
    return "\(n) " + (d == 1 && h != 11 ? one : (2...4).contains(d) && !(12...14).contains(h) ? few : many)
}
