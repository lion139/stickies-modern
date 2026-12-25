import SwiftUI
import Foundation
import PencilKit

// MARK: - Note colour
// Original app default: pale yellow 255, 255, 208.
struct NoteColor: Identifiable, Hashable, Codable {
    var id: String { name }
    let name: String
    let red: Double
    let green: Double
    let blue: Double

    var color: Color { Color(red: red, green: green, blue: blue) }

    static let palette: [NoteColor] = [
        NoteColor(name: "淡黄", red: 1.0, green: 1.0, blue: 208.0 / 255.0),
        NoteColor(name: "白色", red: 1.0, green: 1.0, blue: 1.0),
        NoteColor(name: "粉色", red: 1.0, green: 0.85, blue: 0.88),
        NoteColor(name: "薄荷绿", red: 0.80, green: 0.97, blue: 0.88),
        NoteColor(name: "天蓝", red: 0.78, green: 0.90, blue: 1.0),
        NoteColor(name: "淡紫", red: 0.90, green: 0.85, blue: 1.0),
        NoteColor(name: "蜜桃", red: 1.0, green: 0.88, blue: 0.75),
        NoteColor(name: "柠檬", red: 1.0, green: 0.97, blue: 0.65),
    ]

    /// 新建便签默认白色（用户定的：打开默认白底，想换颜色自己在“便签颜色”里改；
    /// 淡黄还在调色盘里，第一位没动）。原版默认是淡黄，这里按用户的决定改成白色。
    static let `default` = palette[1]

    static func named(_ name: String) -> NoteColor {
        palette.first { $0.name == name } ?? .default
    }

    /// "255,255,208,1" — the original app's colorRGBA string shape.
    var colorRGBA: String {
        String(format: "%.1f,%.1f,%.1f,1.0", red * 255, green * 255, blue * 255)
    }
}

// MARK: - Group
// Original app stores groups as a plain ordered list of names (groups.json).
// We keep a UUID for SwiftUI identity, but the note refers to a group
// by name (groupName), exactly like the original.
struct StickyGroup: Identifiable, Hashable, Codable {
    var id: UUID
    var name: String
    var orderIndex: Int

    init(id: UUID = UUID(), name: String, orderIndex: Int) {
        self.id = id
        self.name = name
        self.orderIndex = orderIndex
    }

    static let defaultGroups: [StickyGroup] = [
        StickyGroup(name: "待办事项", orderIndex: 0),
        StickyGroup(name: "创意灵感", orderIndex: 1),
        StickyGroup(name: "购物清单", orderIndex: 2),
        StickyGroup(name: "其他", orderIndex: 3),
        StickyGroup(name: "备份", orderIndex: 4),
        StickyGroup(name: "删除", orderIndex: 5),
    ]
}

// MARK: - One handwritten character (HWChar)
//
// The original app does NOT store a note as one free-form canvas.
// A note is a sequence of characters; each character is one glyph
// written on the bottom board, then clipped into a tile and inserted
// into the note page at the cursor.
//
// type: 1 = handwritten char, 2 = space, 3 = line break (same as the original).
// A handwritten char's ink is a single-char PencilKit drawing, stored
// as PKDrawing data (base64 in JSON). Its bounds are the strokes'
// bounding box, so a tile renders it cropped, like the original's
// charRect / fullSize.
enum HWCharType: Int, Codable {
    case hand = 1
    case space = 2
    case lineBreak = 3
    case text = 4    // 插入的时间：一个逻辑字存整串时间，画成宽 2.5 字块的小印章
    case image = 5   // 插入的图片：压到最长边 800px、JPEG 0.85 后的数据，占一个字块，点开看大图
    case board = 6   // 插入的画板：画板笔画（PKDrawing 数据）+ 底色，占一个字块，点开放大看
    case video = 7   // 插入的视频：视频文件存在沙盒 Documents/StickiesModern/Media/，
                      // 字里只存 mediaId + 第一帧小图，占一个字块，点开播放
    case audio = 8   // 插入的录音：音频文件存在沙盒 Documents/StickiesModern/Media/，
                      // 字里只存 mediaId + 时长，占一个字块，点一下播放/暂停
    case typed = 9   // 语音输入的电子字：单个汉字（text 里存这一个字），占 1 个字块，
                      // 系统字体正常渲染，无灰底、无小戳。旧备份里没有这一类型，
                      // 解码时只会读到旧的 1...8，不会崩；新备份里有它也照常存取。
}

struct HWChar: Identifiable, Hashable, Codable {
    var id: UUID
    var type: HWCharType
    /// PKDrawing data for a handwritten char; nil for space / line break.
    var drawingData: Data?
    /// type == .text 时：一个字形（如 "2"、"-"、":"）。
    var text: String?
    /// type == .text 时：插入时的墨色，形如 "#111111"。
    var textColorHex: String?
    /// type == .image 时：压到最长边 800px、JPEG 0.85 后的图片数据。
    var imageData: Data?
    /// type == .image 时：压缩后的像素宽高，排版时按比例算高。
    var imageWidth: Int?
    var imageHeight: Int?
    /// type == .board 时：画板的底色，形如 "#ffffff"。
    var boardBgHex: String?
    /// type == .video 时：视频文件在沙盒 Media 目录下的 id（文件名，不含扩展名）。
    var mediaId: String?
    /// type == .video 时：视频的 MIME 类型，如 "video/mp4"。
    var videoMime: String?
    /// type == .video 时：第一帧压成的小图 JPEG 数据（字块封面）。
    var posterData: Data?
    /// type == .audio 时：录音时长（秒）。
    var durationSec: Double?
    /// type == .audio 时：录音的 MIME 类型，如 "audio/mp4"。
    var audioMime: String?
    /// type == .text 且是地点印章时：地点的纬度（GPS/WGS-84 坐标）。旧数据没有就是 nil。
    var latitude: Double?
    /// type == .text 且是地点印章时：地点的经度。
    var longitude: Double?
    /// type == .text 且是地点印章时：反编码出的短地名（或退回的经纬度文字）。
    var placeName: String?
    /// type == .text 且是地点印章时：反编码出的完整地址（如 display_name），导航仍用精确的经纬度。
    var fullAddress: String?
    /// type == .typed 时：一次按住说话的分组 id。同一按住说完的整句话共用一个 id，
    /// 渲染时归并成一个框；下一次按住再说就换一个新 id、另起一个框。
    /// 旧备份里没有这个字段，解码时默认为空，不崩；新备份照常存取。
    var voiceGroupId: UUID?

    init(id: UUID = UUID(), type: HWCharType, drawingData: Data? = nil,
         text: String? = nil, textColorHex: String? = nil,
         imageData: Data? = nil, imageWidth: Int? = nil, imageHeight: Int? = nil,
         boardBgHex: String? = nil, mediaId: String? = nil,
         videoMime: String? = nil, posterData: Data? = nil,
         durationSec: Double? = nil, audioMime: String? = nil,
         latitude: Double? = nil, longitude: Double? = nil, placeName: String? = nil,
         fullAddress: String? = nil, voiceGroupId: UUID? = nil) {
        self.id = id
        self.type = type
        self.drawingData = drawingData
        self.text = text
        self.textColorHex = textColorHex
        self.imageData = imageData
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.boardBgHex = boardBgHex
        self.mediaId = mediaId
        self.videoMime = videoMime
        self.posterData = posterData
        self.durationSec = durationSec
        self.audioMime = audioMime
        self.latitude = latitude
        self.longitude = longitude
        self.placeName = placeName
        self.fullAddress = fullAddress
        self.voiceGroupId = voiceGroupId
    }

    var drawing: PKDrawing? {
        guard let drawingData, type == .hand || type == .board else { return nil }
        return try? PKDrawing(data: drawingData)
    }

    /// type == .image 时的图片（解不出来就是 nil）。
    var uiImage: UIImage? {
        guard let imageData, type == .image else { return nil }
        return UIImage(data: imageData)
    }

    static func space() -> HWChar { HWChar(type: .space) }
    static func lineBreak() -> HWChar { HWChar(type: .lineBreak) }
    static func hand(drawing: PKDrawing) -> HWChar {
        HWChar(type: .hand, drawingData: drawing.dataRepresentation())
    }
    static func text(_ glyph: String, colorHex: String) -> HWChar {
        HWChar(type: .text, text: glyph, textColorHex: colorHex)
    }
    /// 语音输入的电子字：单个汉字，占 1 字块，系统字体正常渲染（不是手写墨迹，不存录音）。
    /// voiceGroupId：本次按住说话的分组，同一句话的每个字都带同一个 id，渲染时归并成一个框。
    static func typed(_ glyph: String, colorHex: String, voiceGroupId: UUID? = nil) -> HWChar {
        HWChar(type: .typed, text: glyph, textColorHex: colorHex, voiceGroupId: voiceGroupId)
    }
    /// 插入时间：一个逻辑字存整串时间（"2026-12-09 15:51"），画成 2.5 字块宽的小印章。
    static func timeStamp(_ string: String, colorHex: String) -> HWChar {
        HWChar(type: .text, text: string, textColorHex: colorHex)
    }
    /// 插入地点：一个逻辑字存整串地名（"📍 萧山第十一高级中学"），画成 2.5 字块宽的小印章，
    /// 同时存下经纬度、地名和完整地址，点它就能打开高德导航。
    static func locationStamp(_ string: String, colorHex: String, latitude: Double, longitude: Double, placeName: String, fullAddress: String? = nil) -> HWChar {
        HWChar(type: .text, text: string, textColorHex: colorHex, latitude: latitude, longitude: longitude, placeName: placeName, fullAddress: fullAddress)
    }
    /// 插入画板：画板笔画 + 底色，占一个字块。
    static func board(drawing: PKDrawing, bgHex: String) -> HWChar {
        HWChar(type: .board, drawingData: drawing.dataRepresentation(), boardBgHex: bgHex)
    }
    /// 插入视频：视频文件存在沙盒 Media 目录，字里只存 mediaId + 第一帧小图。
    static func video(mediaId: String, mime: String, posterData: Data?) -> HWChar {
        HWChar(type: .video, mediaId: mediaId, videoMime: mime, posterData: posterData)
    }
    /// 插入录音：音频文件存在沙盒 Media 目录，字里只存 mediaId + 时长，占一个字块，点一下播放/暂停。
    static func audio(mediaId: String, mime: String, durationSec: Double) -> HWChar {
        HWChar(type: .audio, mediaId: mediaId, durationSec: durationSec, audioMime: mime)
    }
    /// type == .video 时的第一帧小图（解不出来就是 nil）。
    var posterImage: UIImage? {
        guard let posterData, type == .video else { return nil }
        return UIImage(data: posterData)
    }
    static func image(jpegData: Data, width: Int, height: Int) -> HWChar {
        HWChar(type: .image, imageData: jpegData, imageWidth: width, imageHeight: height)
    }

    /// 把上一版的 16 个单字时间字合并成一个整串时间字（网页版 load 时做同样的事）。
    /// 只合能对上 "2026-12-09 15:51" 这种格式的；合不上的原样保留。
    static func mergedTimeStamps(_ chars: [HWChar]) -> [HWChar] {
        guard let re = try? NSRegularExpression(pattern: "\\d{4}-\\d{2}-\\d{2} \\d{2}:\\d{2}") else { return chars }
        var out: [HWChar] = []
        var i = chars.startIndex
        while i < chars.endIndex {
            let ch = chars[i]
            let isOldGlyph = ch.type == .text && (ch.text ?? "").count == 1
            guard isOldGlyph else { out.append(ch); i = chars.index(after: i); continue }
            var run: [HWChar] = []
            var str = ""
            var j = i
            while j < chars.endIndex {
                let c = chars[j]
                if c.type == .text, (c.text ?? "").count == 1 { str += c.text ?? ""; run.append(c); j = chars.index(after: j) }
                else if c.type == .space { str += " "; run.append(c); j = chars.index(after: j) }
                else { break }
            }
            let ns = str as NSString
            let matches = re.matches(in: str, range: NSRange(location: 0, length: ns.length))
            var last = 0
            for m in matches {
                for k in last..<m.range.location { out.append(run[k]) }
                let color = run[m.range.location].textColorHex ?? "#111111"
                out.append(HWChar(type: .text, text: ns.substring(with: m.range), textColorHex: color))
                last = m.range.location + m.range.length
            }
            for k in last..<run.count { out.append(run[k]) }
            i = j
        }
        return out
    }
}

// MARK: - Colour helpers ("#RRGGBB" 字符串 ⇄ Color / UIColor)
extension Color {
    /// Color(hex: "#111111")，解析失败时是黑色。
    init(hex: String) {
        var h = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.hasPrefix("#") { h.removeFirst() }
        var rgb: UInt64 = 0
        Scanner(string: h).scanHexInt64(&rgb)
        let r = Double((rgb >> 16) & 0xFF) / 255
        let g = Double((rgb >> 8) & 0xFF) / 255
        let b = Double(rgb & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }
}

extension UIColor {
    /// "#111111" 这种形状，存插入时间的墨色用。
    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

// MARK: - Style B （柔和圆角）设计常量
/// 2026-12-09 用户定的 B 风格：暖米白底、大圆角卡片、柔和阴影、药丸分组、
/// 绿色主色、圆角软底图标钮。首页、写字页、设置页、选择模式都用同一套，
/// 别再各写一套颜色。
enum StyleB {
    static let background = Color(hex: "#FAF7F2") // 暖米白底
    static let card = Color(hex: "#FFFDF8")       // 卡片 / 按钮白底
    static let chipFill = Color(hex: "#F3EEE5")   // 图标钮的暖灰圆底
    static let sliderTrack = Color(hex: "#EFE7D8") // 滑动条轨道 / 分界线
    static let boardBackground = Color(hex: "#F2EDE6") // 手写板底：暖浅灰，比卡片白 #FFFDF8 深一点、比暖米白底 #FAF7F2 浅一点，有层次不抢眼
    static let green = Color(hex: "#34C759")      // 主绿（分组选中、填充）
    static let greenDark = Color(hex: "#1E9E4A")  // 深绿（图标、文字）
    static let red = Color(hex: "#E5484D")        // 删除红
    static let redFill = Color(hex: "#FDECEA")    // 删除钮的浅红底
    static let blue = Color(hex: "#2F80ED")       // iCloud 蓝
    static let blueFill = Color(hex: "#EAF2FF")   // iCloud 图标浅蓝底
    static let cardRadius: CGFloat = 24
}

// MARK: - Note (Sticky)
// Same shape as the original where it matters: groupName, orderIndex,
// colorRGBA (via colorName), fontSize (default 0.75), remindDate,
// and a list of characters.
struct StickyNote: Identifiable, Hashable, Codable {
    var id: UUID
    var groupName: String
    var orderIndex: Int
    var colorName: String
    var fontSize: Double
    var createdAt: Date
    var modifiedAt: Date
    var reminderDate: Date?
    var chars: [HWChar]

    init(id: UUID = UUID(), groupName: String, orderIndex: Int,
         colorName: String = NoteColor.default.name,
         fontSize: Double = 0.75,
         createdAt: Date = Date(), modifiedAt: Date = Date(),
         reminderDate: Date? = nil, chars: [HWChar] = []) {
        self.id = id
        self.groupName = groupName
        self.orderIndex = orderIndex
        self.colorName = colorName
        self.fontSize = fontSize
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.reminderDate = reminderDate
        self.chars = chars
    }

    var color: NoteColor { NoteColor.named(colorName) }
}

// MARK: - Trash (回收站)
/// A note in the trash, with where it came from and when it was deleted.
/// Deleting a note never deletes it outright — it lands here first and
/// can be restored. Only "彻底删除" in the trash removes it permanently.
struct TrashedNote: Identifiable, Hashable, Codable {
    var id: UUID
    var note: StickyNote
    var deletedAt: Date
    var fromGroup: String

    init(note: StickyNote, deletedAt: Date = Date(), fromGroup: String? = nil) {
        self.id = note.id
        self.note = note
        self.deletedAt = deletedAt
        self.fromGroup = fromGroup ?? note.groupName
    }
}

// MARK: - Backup (完整备份包里的 backup.json，或旧版单独导出的 .json)
/// One backup's data, written by export and read by import (both the web
/// version and this native version use the same field names, but the
/// shapes differ — web groups are plain names, native groups carry
/// ids/orderIndex — so a web backup cannot be imported into the native
/// app directly, and vice versa.
/// v18 起导出的是完整备份包（.zip）：这个 JSON 在包里叫 backup.json，
/// 包里另有 Media/ 文件夹装视频、录音文件；旧版单独导出的 .json
/// 没有 Media，恢复后视频播不出来、录音听不了，旧 .json 仍可恢复。
struct StickiesBackup: Codable {
    var app: String = "手写便签 Modern"
    var kind: String = "stickies-modern-backup"
    var version: Int = 2
    var exportedAt: Date = Date()
    var groups: [StickyGroup]
    var notes: [StickyNote]
    var trash: [TrashedNote]
    var settings: AppSettings
    /// 横线开关开着的便签 id（v18 起带进备份；旧备份没有这个键，
    /// 解码为 nil，恢复时横线设置清空，和“恢复替换全部”一致）。
    var ruledLinesNoteIDs: [String]? = nil
}

// MARK: - App settings (SettingsViewController)
struct AppSettings: Codable {
    var warningTone: Bool = false
    /// Auto-complete delay in seconds (0 = off: the character commits when going back, since there is no 完成 button; 0.5 / 0.6 / 0.7 / 0.8 / 1.0 / 1.2 / 1.5 / 2.0 / 3.0). Default 0.8.
    /// 统一停笔空闲延时：只看抬笔后多久没写新笔画，不按笔画数自适应。
    /// 以前默认 0.7 秒 + 笔画数×0.2，“道”刚写 2 笔时只等 0.7 秒，停一下想第三笔就劈开。
    /// 默认 0.8 秒是按商店版逐帧核的：商店版“法”6 秒写完、7 秒已上屏，
    /// “道”47 秒写完、48 秒已上屏，“藏”90 秒写完、91 秒已上屏，
    /// 停笔后约 0.7–1.0 秒就上屏；1.5 秒写完一字要等太久，连续写会觉得拖。
    /// 另外还有“写下一字就立即提交上一字”：下一笔落在横向新位置就不用等 0.8 秒。
    var autoCompleteSeconds: Double = 0.8
    /// iCloud 备份开关（设置页里的 iCloud 卡片）。关了就不能点“立即上传”。
    var iCloudBackupEnabled: Bool = false
    /// 上次上传到 iCloud 的时间（本地记的，设置页里显示“上次备份：…”）。
    var lastICloudBackupAt: Date? = nil
    /// 上次上传时便签的数量（设置页里显示“…条便签已同步”）。
    var lastICloudBackupNoteCount: Int = 0
    /// 上次静默自动备份的时间（退出写字页 / App 进后台时自动写，设置页里显示）。
    var lastAutoBackupAt: Date? = nil
    /// 上次自动备份时便签的数量。
    var lastAutoBackupNoteCount: Int = 0
    /// 粗细档位 1...10（写字板滑动条）。以前只存在编辑页的 @State 里，
    /// 一退出编辑页就回到默认 4，用户调到最粗也没用；现在存在设置里，
    /// 调一次就一直是那个粗细。默认 7：商店版就是这么粗、这么浓，
    /// 笔宽 1.0 + 7×1.2 = 9.4pt（以前默认 4 只有 5.8pt，太细、太飘）。
    /// 滑杆 1...10、公式都不变，用户以后还能自己调回细的。
    /// 注意：这只是新安装的默认值；手机上已存过设置的老用户，
    /// 如果存的正好是旧默认值（4 档 + 0.7 秒），NoteStore 加载 /
    /// 恢复备份时会按 migrateLegacyHandwritingDefaults 自动升到 7 档 + 0.8 秒；
    /// 只有以前自己调过其他组合的，才按他调过的来，不动。
    var penLevel: Int = 7
}

/// 录音时长显示：秒 -> "0:12" / "2:00"。
func formatAudioDuration(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded()))
    return "\(s / 60):\(String(format: "%02d", s % 60))"
}
