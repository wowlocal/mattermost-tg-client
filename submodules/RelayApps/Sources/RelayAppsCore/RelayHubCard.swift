import Foundation
import CoreGraphics

/// How wide a Hub card is (owner 2026-12-07, option B): a card whose headline does not fit half the row takes the whole
/// row, still one line. The headline is the value line, else the title (a card without a value line shows its title in
/// the value's style). Measured with a shared width table, not the font, so iOS and Android decide alike: the rules,
/// the table and their vectors are infra/relay-browser/hub/card_vectors.py and compact-lines.json (Android's
/// `HubCardFit` the same).
public enum RelayHubCardSpan: String, Equatable {
    case half
    case full
}

public enum RelayHubCardFit {
    /// The value line's font size (bold); the table is in 1/1000 em of it.
    public static let fontSize: Int = 15
    /// The card's text padding on each side, and the visual's slot with its gap before the text (half cards).
    public static let padding: CGFloat = 12.0
    public static let visualSize: CGFloat = 30.0
    public static let wideVisualSize: CGFloat = 34.0
    public static let visualGap: CGFloat = 10.0
    static let emojiUnits = 1400
    static let defaultUnits = 1000
    static let zeroWidth: [ClosedRange<UInt32>] = [0x0300 ... 0x036F, 0x200B ... 0x200F, 0x2060 ... 0x2064, 0xFE00 ... 0xFE0F, 0x1F3FB ... 0x1F3FF, 0xE0000 ... 0xE007F]
    static let emoji: [ClosedRange<UInt32>] = [0x1F000 ... 0x1FAFF, 0x2600 ... 0x27BF, 0x2B00 ... 0x2BFF]

    /// The headline's width in 1/1000 em: per code point, the table's (the wider of SF Pro Bold (UIKit) and Roboto Medium),
    /// else 0 for zero-width marks, 1400 for emoji, 1000 for anything else.
    public static func units(_ text: String) -> Int {
        var total = 0
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if let width = self.table[value] {
                total += width
            } else if self.zeroWidth.contains(where: { $0.contains(value) }) {
                continue
            } else if self.emoji.contains(where: { $0.contains(value) }) {
                total += self.emojiUnits
            } else {
                total += self.defaultUnits
            }
        }
        return total
    }

    /// The text's room on a half card of a `grid` points wide grid (two columns 8 apart), with or without a visual.
    public static func halfTextWidth(grid: CGFloat, visual: Bool) -> Int {
        let half = Int(floor((grid - RelayHubInlineMetrics.gap) / 2.0))
        return half - Int(self.padding) * 2 - (visual ? Int(self.visualSize + self.visualGap) : 0)
    }

    public static func fitsHalf(_ text: String, grid: CGFloat, visual: Bool) -> Bool {
        return self.units(text) * self.fontSize <= self.halfTextWidth(grid: grid, visual: visual) * 1000
    }

    public static func span(_ content: RelayHubCardContent, grid: CGFloat) -> RelayHubCardSpan {
        return self.fitsHalf(content.headline, grid: grid, visual: content.visual != nil) ? .half : .full
    }

    /// The shared table (compact-lines.json `widths`; HubInlineTests checks it is the same): code point → 1/1000 em.
    static let table: [UInt32: Int] = [
        0x0020: 261, 0x0021: 360, 0x0022: 572, 0x0023: 675, 0x0024: 675, 0x0025: 1039, 0x0026: 748, 0x0027: 351,
        0x0028: 432, 0x0029: 432, 0x002A: 488, 0x002B: 675, 0x002C: 351, 0x002D: 488, 0x002E: 351, 0x002F: 396,
        0x0030: 688, 0x0031: 569, 0x0032: 646, 0x0033: 672, 0x0034: 690, 0x0035: 667, 0x0036: 687, 0x0037: 608,
        0x0038: 697, 0x0039: 687, 0x003A: 351, 0x003B: 351, 0x003C: 675, 0x003D: 675, 0x003E: 675, 0x003F: 561,
        0x0040: 930, 0x0041: 736, 0x0042: 697, 0x0043: 745, 0x0044: 751, 0x0045: 625, 0x0046: 601, 0x0047: 764,
        0x0048: 787, 0x0049: 322, 0x004A: 604, 0x004B: 713, 0x004C: 598, 0x004D: 910, 0x004E: 771, 0x004F: 790,
        0x0050: 677, 0x0051: 790, 0x0052: 698, 0x0053: 678, 0x0054: 664, 0x0055: 764, 0x0056: 725, 0x0057: 1013,
        0x0058: 733, 0x0059: 711, 0x005A: 679, 0x005B: 432, 0x005C: 418, 0x005D: 432, 0x005E: 675, 0x005F: 631,
        0x0060: 503, 0x0061: 593, 0x0062: 655, 0x0063: 591, 0x0064: 655, 0x0065: 604, 0x0066: 411, 0x0067: 649,
        0x0068: 636, 0x0069: 291, 0x006A: 290, 0x006B: 605, 0x006C: 298, 0x006D: 936, 0x006E: 631, 0x006F: 623,
        0x0070: 650, 0x0071: 651, 0x0072: 438, 0x0073: 570, 0x0074: 416, 0x0075: 631, 0x0076: 586, 0x0077: 851,
        0x0078: 584, 0x0079: 601, 0x007A: 570, 0x007B: 432, 0x007C: 303, 0x007D: 432, 0x007E: 675, 0x00A0: 261,
        0x00A1: 360, 0x00A2: 675, 0x00A3: 675, 0x00A4: 703, 0x00A5: 675, 0x00A6: 303, 0x00A7: 676, 0x00A8: 503,
        0x00A9: 902, 0x00AA: 447, 0x00AB: 702, 0x00AC: 675, 0x00AD: 329, 0x00AE: 784, 0x00AF: 503, 0x00B0: 488,
        0x00B1: 675, 0x00B2: 388, 0x00B3: 403, 0x00B4: 503, 0x00B5: 670, 0x00B6: 676, 0x00B7: 351, 0x00B8: 503,
        0x00B9: 371, 0x00BA: 458, 0x00BB: 702, 0x00BC: 893, 0x00BD: 930, 0x00BE: 993, 0x00BF: 561, 0x00C0: 736,
        0x00C1: 736, 0x00C2: 736, 0x00C3: 736, 0x00C4: 736, 0x00C5: 736, 0x00C6: 1009, 0x00C7: 745, 0x00C8: 625,
        0x00C9: 625, 0x00CA: 625, 0x00CB: 625, 0x00CC: 322, 0x00CD: 322, 0x00CE: 322, 0x00CF: 322, 0x00D0: 779,
        0x00D1: 771, 0x00D2: 790, 0x00D3: 790, 0x00D4: 790, 0x00D5: 790, 0x00D6: 790, 0x00D7: 675, 0x00D8: 785,
        0x00D9: 764, 0x00DA: 764, 0x00DB: 764, 0x00DC: 764, 0x00DD: 711, 0x00DE: 676, 0x00DF: 686, 0x00E0: 593,
        0x00E1: 593, 0x00E2: 593, 0x00E3: 593, 0x00E4: 593, 0x00E5: 593, 0x00E6: 928, 0x00E7: 591, 0x00E8: 604,
        0x00E9: 604, 0x00EA: 604, 0x00EB: 604, 0x00EC: 291, 0x00ED: 291, 0x00EE: 291, 0x00EF: 291, 0x00F0: 625,
        0x00F1: 631, 0x00F2: 623, 0x00F3: 623, 0x00F4: 623, 0x00F5: 623, 0x00F6: 623, 0x00F7: 675, 0x00F8: 623,
        0x00F9: 631, 0x00FA: 631, 0x00FB: 631, 0x00FC: 631, 0x00FD: 601, 0x00FE: 650, 0x00FF: 601, 0x0100: 736,
        0x0101: 593, 0x0102: 736, 0x0103: 593, 0x0104: 736, 0x0105: 593, 0x0106: 745, 0x0107: 591, 0x0108: 745,
        0x0109: 591, 0x010A: 745, 0x010B: 591, 0x010C: 745, 0x010D: 591, 0x010E: 751, 0x010F: 781, 0x0110: 779,
        0x0111: 680, 0x0112: 625, 0x0113: 604, 0x0114: 625, 0x0115: 604, 0x0116: 625, 0x0117: 604, 0x0118: 625,
        0x0119: 604, 0x011A: 625, 0x011B: 604, 0x011C: 764, 0x011D: 649, 0x011E: 764, 0x011F: 649, 0x0120: 764,
        0x0121: 649, 0x0122: 764, 0x0123: 649, 0x0124: 787, 0x0125: 636, 0x0126: 843, 0x0127: 661, 0x0128: 322,
        0x0129: 291, 0x012A: 322, 0x012B: 291, 0x012C: 322, 0x012D: 291, 0x012E: 322, 0x012F: 291, 0x0130: 322,
        0x0131: 291, 0x0132: 926, 0x0133: 580, 0x0134: 604, 0x0135: 290, 0x0136: 713, 0x0137: 605, 0x0138: 607,
        0x0139: 598, 0x013A: 298, 0x013B: 598, 0x013C: 298, 0x013D: 598, 0x013E: 424, 0x013F: 598, 0x0140: 456,
        0x0141: 593, 0x0142: 361, 0x0143: 771, 0x0144: 631, 0x0145: 771, 0x0146: 631, 0x0147: 771, 0x0148: 631,
        0x0149: 737, 0x014A: 771, 0x014B: 631, 0x014C: 790, 0x014D: 623, 0x014E: 790, 0x014F: 623, 0x0150: 790,
        0x0151: 623, 0x0152: 1128, 0x0153: 987, 0x0154: 698, 0x0155: 438, 0x0156: 698, 0x0157: 438, 0x0158: 698,
        0x0159: 438, 0x015A: 678, 0x015B: 570, 0x015C: 678, 0x015D: 570, 0x015E: 678, 0x015F: 570, 0x0160: 678,
        0x0161: 570, 0x0162: 664, 0x0163: 416, 0x0164: 664, 0x0165: 416, 0x0166: 664, 0x0167: 441, 0x0168: 764,
        0x0169: 631, 0x016A: 764, 0x016B: 631, 0x016C: 764, 0x016D: 631, 0x016E: 764, 0x016F: 631, 0x0170: 764,
        0x0171: 631, 0x0172: 764, 0x0173: 631, 0x0174: 1013, 0x0175: 851, 0x0176: 711, 0x0177: 601, 0x0178: 711,
        0x0179: 679, 0x017A: 570, 0x017B: 679, 0x017C: 570, 0x017D: 679, 0x017E: 570, 0x017F: 411, 0x0400: 635,
        0x0401: 635, 0x0402: 883, 0x0403: 602, 0x0404: 764, 0x0405: 688, 0x0406: 332, 0x0407: 332, 0x0408: 614,
        0x0409: 1124, 0x040A: 1165, 0x040B: 929, 0x040C: 722, 0x040D: 799, 0x040E: 697, 0x040F: 794, 0x0410: 746,
        0x0411: 683, 0x0412: 707, 0x0413: 602, 0x0414: 792, 0x0415: 635, 0x0416: 1052, 0x0417: 669, 0x0418: 799,
        0x0419: 799, 0x041A: 722, 0x041B: 755, 0x041C: 920, 0x041D: 796, 0x041E: 800, 0x041F: 794, 0x0420: 687,
        0x0421: 754, 0x0422: 673, 0x0423: 697, 0x0424: 913, 0x0425: 743, 0x0426: 826, 0x0427: 748, 0x0428: 1027,
        0x0429: 1059, 0x042A: 820, 0x042B: 988, 0x042C: 684, 0x042D: 764, 0x042E: 1068, 0x042F: 712, 0x0430: 603,
        0x0431: 641, 0x0432: 605, 0x0433: 496, 0x0434: 670, 0x0435: 614, 0x0436: 872, 0x0437: 579, 0x0438: 651,
        0x0439: 651, 0x043A: 607, 0x043B: 624, 0x043C: 813, 0x043D: 645, 0x043E: 633, 0x043F: 640, 0x0440: 660,
        0x0441: 601, 0x0442: 536, 0x0443: 610, 0x0444: 821, 0x0445: 594, 0x0446: 668, 0x0447: 622, 0x0448: 890,
        0x0449: 921, 0x044A: 671, 0x044B: 840, 0x044C: 582, 0x044D: 603, 0x044E: 872, 0x044F: 594, 0x0450: 614,
        0x0451: 614, 0x0452: 670, 0x0453: 496, 0x0454: 603, 0x0455: 580, 0x0456: 300, 0x0457: 300, 0x0458: 300,
        0x0459: 908, 0x045A: 929, 0x045B: 670, 0x045C: 607, 0x045D: 651, 0x045E: 610, 0x045F: 640, 0x2026: 958,
        0x2014: 910, 0x2013: 646, 0x2212: 675, 0x2012: 675, 0x2010: 488, 0x2011: 488, 0x20AC: 705, 0x20BD: 687,
        0x20B4: 675, 0x20B8: 675, 0x20B9: 675, 0x2030: 1468, 0x2192: 947, 0x2190: 947, 0x2191: 819, 0x2193: 819,
        0x2197: 801, 0x2198: 801, 0x2248: 675, 0x2260: 675, 0x2264: 675, 0x2265: 675, 0x2116: 1226, 0x201E: 557,
        0x201C: 557, 0x201D: 557, 0x2018: 351, 0x2019: 351, 0x201A: 351, 0x2022: 488, 0x2023: 546, 0x2713: 914,
        0x2714: 847, 0x2717: 837, 0x2715: 763, 0x2716: 762, 0x2605: 1048, 0x2606: 1048, 0x2665: 1002, 0x26A0: 984,
        0x23F1: 781, 0x231B: 1400, 0x2009: 205, 0x202F: 250, 0x2007: 675, 0x2002: 510, 0x2003: 1021,
    ]
}

/// The card's leading picture, from the bot's `visual` (plugin 0.16.4): an emoji, or a small chart drawn from the
/// template's fields (Android's `HubCardVisual` the same). Nil: no slot, the text starts at the padding. The bot's
/// avatar is not drawn on the card any more (its name is in the card's menu).
public enum RelayHubCardVisual: Equatable {
    case icon(String)
    /// The spark's points, 0…1 from its lowest to its highest (all equal: 0.5).
    case spark([Double])
    /// The bars' heights, 0…1 of the highest (negatives 0).
    case bars([Double])
    /// A progress ring, 0…1.
    case ring(Double)

    public var kind: String {
        switch self {
        case .icon: return "icon"
        case .spark: return "spark"
        case .bars: return "bars"
        case .ring: return "ring"
        }
    }

    /// The visual of `visual` (the widget's JSON text) for a widget with `template` and `fields` (the fields, or the
    /// data the server mirrors them into). `percent`: the progress percent the value line shows (the ring's).
    static func make(visual: String?, template: String?, fields: [String: Any], percent: Double?) -> RelayHubCardVisual? {
        guard let visual, let bytes = visual.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            return nil
        }
        if let icon = object["icon"] as? String {
            let text = icon.trimmingCharacters(in: .whitespacesAndNewlines)
            let count = text.unicodeScalars.count
            return count > 0 && count <= 8 ? .icon(text) : nil
        }
        guard let chart = object["chart"] as? String, template != nil else {
            return nil
        }
        let spark: [Double] = ((fields["spark"] as? [Any]) ?? []).compactMap { raw -> Double? in
            guard let number = raw as? NSNumber, !RelayHubCardContent.isBool(number), number.doubleValue.isFinite else {
                return nil
            }
            return number.doubleValue
        }.prefix(12).map { $0 }
        switch chart {
        case "spark":
            guard template == "stat", spark.count >= 2, let low = spark.min(), let high = spark.max() else {
                return nil
            }
            // Halved first: a range near ±1e308 would overflow to infinity (and the points to NaN).
            return .spark(spark.map { high == low ? 0.5 : ($0 / 2.0 - low / 2.0) / (high / 2.0 - low / 2.0) })
        case "bars":
            var values: [Double] = []
            if template == "stat" {
                values = spark
            } else if template == "list" {
                let rows = ((fields["rows"] as? [Any]) ?? []).compactMap { raw -> [String: Any]? in
                    guard let row = raw as? [String: Any], let label = row["label"] as? String, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return nil
                    }
                    return row
                }.prefix(RelayHubCardContent.maxRows)
                values = rows.compactMap { self.leadingNumber($0["value"]) }
            }
            guard values.count >= 2, let top = values.max(), top > 0.0 else {
                return nil
            }
            return .bars(values.map { max(0.0, $0) / top })
        case "ring":
            var value: Double?
            if template == "progress" {
                value = percent
            } else if template == "stat" {
                // As card_vectors.py: a string unit that trims to "%", or no unit at all (absent, null or "") and a
                // value written with its "%".
                let rawUnit = fields["unit"]
                let noUnit = rawUnit == nil || rawUnit is NSNull || (rawUnit as? String) == ""
                if let unit = rawUnit as? String, unit.trimmingCharacters(in: .whitespacesAndNewlines) == "%" {
                    value = self.leadingNumber(fields["value"])
                } else if noUnit, let text = fields["value"] as? String, text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("%") {
                    value = self.leadingNumber(text)
                }
            }
            guard let value else {
                return nil
            }
            return .ring(min(100.0, max(0.0, value)) / 100.0)
        default:
            return nil
        }
    }

    /// A number, or a string that starts with one ("54%", "-3.5 kg", "2,5"); else nil.
    static func leadingNumber(_ value: Any?) -> Double? {
        if let number = value as? NSNumber {
            if RelayHubCardContent.isBool(number) || !number.doubleValue.isFinite {
                return nil
            }
            return number.doubleValue
        }
        guard let text = value as? String else {
            return nil
        }
        var digits = ""
        var seenDigit = false
        var seenPoint = false
        for (index, character) in text.drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" }).enumerated() {
            if character == "-", index == 0 {
                digits.append(character)
            } else if character.isASCII, character.isNumber {
                digits.append(character)
                seenDigit = true
            } else if (character == "." || character == ","), seenDigit, !seenPoint {
                digits.append(".")
                seenPoint = true
            } else {
                break
            }
        }
        if digits.hasSuffix(".") {
            digits.removeLast()
        }
        return seenDigit ? Double(digits) : nil
    }
}
