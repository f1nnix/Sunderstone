// The core speaks English; what the user reads is said here.

import SunderstoneBlocks
import SunderstoneCore
import SunderstoneRust
import Foundation

enum Strings {
    static func button(_ a: BannerAction) -> String {
        switch a {
        case .openOther: tr("Открыть другую")
        case .useOther: tr("Взять другую")
        case .dismiss: tr("Скрыть")
        case .saveAgain: tr("Сохранить снова")
        case .discard: tr("Отказаться")
        case .retry: tr("Повторить · ещё раз")
        }
    }

    static func banner(_ s: String) -> String {
        if let name = between(s, "theirs is in “", "”") { return tr("Файл изменила другая программа, пока вы писали. Ваш текст остался здесь, другой лежит в «\(name)».") }
        if s.hasPrefix("This note was deleted") { return tr("Файл удалён с диска. Несохранённый текст ещё здесь.") }
        if s.hasPrefix("This file isn’t UTF-8") { return tr("Файл не в UTF-8, поэтому его можно только читать.") }
        if let why = after(s, "Couldn’t save: ") { return tr("Не удалось сохранить: \(why)") }
        if s.hasPrefix("The note changed on disk") { return tr("Файл изменился на диске, а его другой вариант не удалось сохранить рядом. Запись остановлена.") }
        return s
    }

    static func notice(_ s: String) -> String {
        if s == "A file with that name already exists" { return tr("Такое имя уже есть") }
        if s == "Couldn’t move a folder into itself" { return tr("Папку нельзя переместить в неё саму") }
        if s == "Couldn’t move: no such file" { return tr("Такого файла уже нет") }
        if let why = after(s, "Couldn’t rename: ") { return tr("Не удалось переименовать: \(why)") }
        if let why = after(s, "Couldn’t move to the Trash: ") { return tr("Не удалось убрать в корзину: \(why)") }
        if let why = after(s, "Couldn’t save: ") { return tr("Не удалось сохранить: \(why)") }
        if let name = between(s, "Couldn’t attach “", "”") { return tr("Не удалось вложить «\(name)»") }
        if s == "No earlier daily note" { return tr("Более ранней ежедневной заметки нет") }
        if s == "No later daily note" { return tr("Более поздней ежедневной заметки нет") }
        if let link = after(s, "Copied ") { return tr("Скопировано: \(link)") }
        return s
    }

    /// Why a folder didn't open.
    static func why(_ e: any Error) -> String {
        switch e as? VaultLocationError {
        case .iCloudUnavailable: tr("iCloud Drive выключен")
        case .bookmarkUnresolved, .notAFolder: tr("её больше нет на прежнем месте")
        case nil: e.localizedDescription
        }
    }

    private static func after(_ s: String, _ start: String) -> String? { s.hasPrefix(start) ? String(s.dropFirst(start.count)) : nil }
    private static func between(_ s: String, _ a: String, _ b: String) -> String? {
        guard let from = s.range(of: a), let to = s.range(of: b, range: from.upperBound..<s.endIndex) else { return nil }
        return String(s[from.upperBound..<to.lowerBound])
    }
}
