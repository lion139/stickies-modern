import Foundation
import SwiftUI
import PencilKit
import UserNotifications

/// Local-only persistence. No server, no analytics, no account.
///
/// Files (in the app's Documents/StickiesModern/):
///   groups.json    — [StickyGroup] (ordered names, like the original's groups.json)
///   notes.json     — [StickyNote] (groupName, orderIndex, colorName, fontSize,
///                    reminderDate, chars: HWChar with PKDrawing data)
///   trash.json     — [TrashedNote] (notes moved to the trash, with fromGroup
///                    and deletedAt; restorable until permanently deleted)
///   settings.json  — AppSettings (warning tone, auto-complete delay)
///
/// Group rules (from the original GroupsViewController):
///   - At least one group must remain.
///   - A group that still has notes cannot be deleted:
///     "请先删除该分组中的全部便签".
///   - Renaming to an existing name fails: "该名称已存在".
@MainActor
final class NoteStore: ObservableObject {
    @Published var groups: [StickyGroup] = []
    @Published var notes: [StickyNote] = []
    @Published var trash: [TrashedNote] = []
    @Published var settings = AppSettings()

    private let fileManager = FileManager.default
    private var baseURL: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StickiesModern", isDirectory: true)
    }
    private var groupsFile: URL { baseURL.appendingPathComponent("groups.json") }
    /// 视频 / 录音文件目录（Documents/StickiesModern/Media/）。文件太大，
    /// 不能塞进 notes.json，所以单独存这里，字里只记 mediaId；
    /// 完整备份包会把这里被引用的文件一起打包（旧 .json 备份不含）。
    private var mediaURL: URL { baseURL.appendingPathComponent("Media", isDirectory: true) }
    private var notesFile: URL { baseURL.appendingPathComponent("notes.json") }
    private var settingsFile: URL { baseURL.appendingPathComponent("settings.json") }
    private var trashFile: URL { baseURL.appendingPathComponent("trash.json") }

    init() {
        load()
    }

    // MARK: - Load / save

    private func load() {
        try? fileManager.createDirectory(at: baseURL, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: groupsFile),
           let decoded = try? JSONDecoder().decode([StickyGroup].self, from: data),
           !decoded.isEmpty {
            groups = decoded.sorted { $0.orderIndex < $1.orderIndex }
        } else {
            groups = StickyGroup.defaultGroups
        }
        if let data = try? Data(contentsOf: notesFile),
           let decoded = try? JSONDecoder().decode([StickyNote].self, from: data) {
            // 上一版的时间是 16 个单字，这里合并成一个整串时间字
            notes = decoded.map { var n = $0; n.chars = HWChar.mergedTimeStamps(n.chars); return n }
        }
        if let data = try? Data(contentsOf: trashFile),
           let decoded = try? JSONDecoder().decode([TrashedNote].self, from: data) {
            trash = decoded.map { var item = $0; item.note.chars = HWChar.mergedTimeStamps(item.note.chars); return item }
        }
        if let data = try? Data(contentsOf: settingsFile),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = decoded
        }
        // 旧默认值迁移（只做一次判断，每次加载都算一遍也无害）：
        // 旧版默认是粗细 4 档 + 自动完成 0.7 秒，新版默认是 7 档 + 0.8 秒。
        // 只改 Models 里的默认值不够：覆盖安装时手机上已存的 settings.json
        // 还是旧值，恢复旧备份时 importBackup 更会把旧设置整个换回来，
        // 用户会以为没改。所以已存/导入的设置正好是旧默认值组合时，
        // 自动升到新默认值；用户以前自己调过（不是这组旧默认值）就一律不动。
        migrateLegacyHandwritingDefaults()
        save()
    }

    /// 旧默认值迁移：penLevel == 4 且 autoCompleteSeconds == 0.7（旧版默认值）
    /// 时，升到新默认值 7 档 + 0.8 秒。用户自己调过的任何其他组合都不动。
    /// 注意：按这条规则，“正好 4 档 + 0.7 秒”这个组合以后是留不住的——
    /// 用户如果真喜欢这么细、这么快，调回 4 档 + 0.7 秒后下次启动/恢复
    /// 还会再被升一次；想留细一点可以只调一处，例如 4 档 + 1.0 秒，
    /// 或 5 档 + 0.7 秒，这两种组合都不会被迁移。
    private func migrateLegacyHandwritingDefaults() {
        if settings.penLevel == 4 && settings.autoCompleteSeconds == 0.7 {
            settings.penLevel = 7
            settings.autoCompleteSeconds = 0.8
        }
    }

    func save() {
        try? fileManager.createDirectory(at: baseURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(groups) { try? data.write(to: groupsFile) }
        if let data = try? JSONEncoder().encode(notes) { try? data.write(to: notesFile) }
        if let data = try? JSONEncoder().encode(trash) { try? data.write(to: trashFile) }
        if let data = try? JSONEncoder().encode(settings) { try? data.write(to: settingsFile) }
    }

    private func touch(_ note: StickyNote) {
        guard let index = notes.firstIndex(where: { $0.id == note.id }) else { return }
        notes[index].modifiedAt = Date()
        save()
    }

    // MARK: - Notes

    func notes(inGroupNamed name: String) -> [StickyNote] {
        notes.filter { $0.groupName == name }.sorted { $0.orderIndex < $1.orderIndex }
    }

    @discardableResult
    func addNote(toGroupNamed groupName: String) -> StickyNote {
        // Never create a note inside the trash group ("删除" is the trash).
        let groupName = groupName == "删除" ? (groups.first?.name ?? "待办事项") : groupName
        let order = (notes(inGroupNamed: groupName).map(\.orderIndex).max() ?? -1) + 1
        let note = StickyNote(groupName: groupName, orderIndex: order)
        notes.append(note)
        save()
        return note
    }

    // MARK: - Trash （删便签 = 先移到回收站，可恢复；只有回收站里才是彻底删除）

    /// Move a note to the trash (never deletes it outright).
    func moveToTrash(_ note: StickyNote) {
        guard notes.contains(where: { $0.id == note.id }) else { return }
        ReminderManager.shared.cancelReminder(for: note)
        notes.removeAll { $0.id == note.id }
        trash.removeAll { $0.id == note.id }
        trash.append(TrashedNote(note: note))
        save()
    }

    /// Batch move to trash. Returns how many notes were moved.
    @discardableResult
    func moveToTrash(ids: Set<UUID>) -> Int {
        var n = 0
        for id in ids {
            if let note = notes.first(where: { $0.id == id }) { moveToTrash(note); n += 1 }
        }
        return n
    }

    /// Restore a trashed note to its original group (or the first group
    /// if that group was deleted). Returns false if it wasn't in the trash.
    @discardableResult
    func restoreFromTrash(noteID id: UUID) -> Bool {
        guard let index = trash.firstIndex(where: { $0.id == id }) else { return false }
        let item = trash[index]
        trash.remove(at: index)
        var note = item.note
        let target = groups.contains(where: { $0.name == item.fromGroup })
            ? item.fromGroup : (groups.first?.name ?? "待办事项")
        note.groupName = target
        note.orderIndex = (notes(inGroupNamed: target).map(\.orderIndex).max() ?? -1) + 1
        note.modifiedAt = Date()
        notes.append(note)
        save()
        return true
    }

    /// Batch restore. Returns how many notes were restored.
    @discardableResult
    func restoreFromTrash(ids: Set<UUID>) -> Int {
        var n = 0
        for id in ids { if restoreFromTrash(noteID: id) { n += 1 } }
        return n
    }

    /// Permanently delete a trashed note. Only call this from the trash.
    @discardableResult
    func deletePermanently(noteID id: UUID) -> Bool {
        guard let item = trash.first(where: { $0.id == id }) else { return false }
        deleteMediaFiles(for: item.note)
        trash.removeAll { $0.id == id }
        save()
        return true
    }

    /// Batch permanent delete. Returns how many notes were deleted.
    @discardableResult
    func deletePermanently(ids: Set<UUID>) -> Int {
        var n = 0
        for id in ids { if deletePermanently(noteID: id) { n += 1 } }
        return n
    }

    /// Empty the trash. Returns how many notes were permanently deleted.
    @discardableResult
    func emptyTrash() -> Int {
        let n = trash.count
        for item in trash { deleteMediaFiles(for: item.note) }
        trash.removeAll()
        if n > 0 { save() }
        return n
    }

    func moveNote(_ note: StickyNote, toGroupNamed groupName: String) {
        guard groupName != "删除" else { return } // "删除" is the trash, not a real group
        guard let index = notes.firstIndex(where: { $0.id == note.id }) else { return }
        notes[index].groupName = groupName
        notes[index].orderIndex = (notes(inGroupNamed: groupName).map(\.orderIndex).max() ?? -1) + 1
        notes[index].modifiedAt = Date()
        save()
    }

    func updateNoteColor(_ note: StickyNote, to color: NoteColor) {
        guard let index = notes.firstIndex(where: { $0.id == note.id }) else { return }
        notes[index].colorName = color.name
        notes[index].modifiedAt = Date()
        save()
    }

    func updateNoteFontSize(_ note: StickyNote, to fontSize: Double) {
        guard let index = notes.firstIndex(where: { $0.id == note.id }) else { return }
        notes[index].fontSize = fontSize
        notes[index].modifiedAt = Date()
        save()
    }

    func updateNoteChars(_ note: StickyNote, to chars: [HWChar]) {
        guard let index = notes.firstIndex(where: { $0.id == note.id }) else { return }
        notes[index].chars = chars
        notes[index].modifiedAt = Date()
        save()
    }

    func updateReminder(_ note: StickyNote, to date: Date?) {
        guard let index = notes.firstIndex(where: { $0.id == note.id }) else { return }
        notes[index].reminderDate = date
        save()
        if let date {
            ReminderManager.shared.scheduleReminder(for: notes[index], at: date)
        } else {
            ReminderManager.shared.cancelReminder(for: note)
        }
    }

    func restoreNote(_ snapshot: StickyNote) {
        if let index = notes.firstIndex(where: { $0.id == snapshot.id }) {
            notes[index] = snapshot
        } else {
            notes.append(snapshot)
        }
        save()
    }

    // MARK: - Groups (original rules)

    /// Returns an error message on failure, nil on success.
    @discardableResult
    func addGroup(named name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "分组名称不能为空" }
        guard !groups.contains(where: { $0.name == trimmed }) else { return "该名称已存在" }
        groups.append(StickyGroup(name: trimmed, orderIndex: (groups.map(\.orderIndex).max() ?? -1) + 1))
        save()
        return nil
    }

    /// Returns an error message on failure, nil on success.
    @discardableResult
    func renameGroup(_ group: StickyGroup, to name: String) -> String? {
        guard group.name != "删除" else { return "“删除”是回收站，不能改名" }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "分组名称不能为空" }
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return nil }
        if trimmed != group.name, groups.contains(where: { $0.name == trimmed }) {
            return "该名称已存在"
        }
        let oldName = groups[index].name
        groups[index].name = trimmed
        for i in notes.indices where notes[i].groupName == oldName {
            notes[i].groupName = trimmed
        }
        save()
        return nil
    }

    /// Returns an error message on failure, nil on success.
    @discardableResult
    func deleteGroup(_ group: StickyGroup) -> String? {
        guard group.name != "删除" else { return "“删除”是回收站，不能删除这个分组" }
        guard groups.count > 1 else { return "至少要保留一个分组" }
        guard notes(inGroupNamed: group.name).isEmpty else { return "请先删除该分组中的全部便签" }
        groups.removeAll { $0.id == group.id }
        save()
        return nil
    }

    func moveGroup(from source: IndexSet, to destination: Int) {
        groups.move(fromOffsets: source, toOffset: destination)
        for (index, group) in groups.enumerated() {
            if let i = groups.firstIndex(where: { $0.id == group.id }) { groups[i].orderIndex = index }
        }
        save()
    }

    // MARK: - 视频文件（沙盒 Media 目录，字里只存 mediaId）

    /// 把录音数据存进 Media 目录，文件名就是 mediaId + 扩展名。失败返回 nil。
    func saveAudioFile(data: Data, mediaId: String, ext: String) -> URL? {
        try? fileManager.createDirectory(at: mediaURL, withIntermediateDirectories: true)
        let url = mediaURL.appendingPathComponent("\(mediaId).\(ext)")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// 把视频数据存进 Media 目录，文件名就是 mediaId + 扩展名。失败返回 nil。
    func saveVideoFile(data: Data, mediaId: String, ext: String) -> URL? {
        try? fileManager.createDirectory(at: mediaURL, withIntermediateDirectories: true)
        let url = mediaURL.appendingPathComponent("\(mediaId).\(ext)")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// 按 mediaId 找到视频文件（扩展名不固定，按前缀找）。
    func videoURL(for mediaId: String) -> URL? {
        guard let files = try? fileManager.contentsOfDirectory(at: mediaURL, includingPropertiesForKeys: nil) else { return nil }
        return files.first { $0.lastPathComponent.hasPrefix(mediaId + ".") }
    }

    /// 删掉一张便签里所有视频 / 录音字对应的媒体文件（彻底删除便签时调用）。
    func deleteMediaFiles(for note: StickyNote) {
        for ch in note.chars where ch.type == .video || ch.type == .audio {
            guard let mediaId = ch.mediaId, let url = videoURL(for: mediaId) else { continue }
            try? fileManager.removeItem(at: url)
        }
    }

    // MARK: - Backup (完整备份包 .zip / 旧 .json)

    /// 横线开关在 UserDefaults 里的 key：开着横线的便签 UUID 字符串数组。
    /// 编辑器（NoteEditorView）和备份导出/恢复共用这一处定义，不要再写一份。
    nonisolated static let ruledLinesNoteIDsKey = "ruledLines.noteIDs"

    /// 完整备份包的固定文件名（不带时间戳）：每次导出/上传都是同一个名字，
    /// 存到同一位置就替换上一个，永远只有一个包，不会堆一堆。
    private static let backupPackageFileName = "手写便签-备份.zip"

    /// 正在恢复备份（恢复进行中不要跑夜间补备，免得包里是恢复前的数据）。
    private var isRestoringBackup = false
    /// 夜间完整包补备正在后台写（同一时间只跑一个）。
    private var nightlyPackageBackupRunning = false
    /// 数据代次：每次恢复替换全部数据就 +1。夜间补备在后台写包期间
    /// 如果发生了恢复，写完的包是恢复前的数据，直接丢弃、不替换，
    /// 不要让它变成“最新的自动备份”把恢复又顶回去。
    private var dataGeneration = 0

    /// 备份数据本体（分组 / 便签 / 回收站 / 设置 / 横线开关）的 JSON。
    /// 完整备份包里的 backup.json 就是它；快速自动备份也直接存它。
    /// 照片、定位、语音转文字、手写、画板本来就在 JSON 里；
    /// 视频、录音文件不在 JSON 里，由完整备份包的 Media/ 文件夹带上
    /// （旧版单独导出的 .json 没有 Media，恢复后视频播不出来、录音听不了）。
    func exportBackupData() -> Data? {
        var backup = StickiesBackup(groups: groups, notes: notes, trash: trash, settings: settings)
        let ruledLinesIDs: [String] = UserDefaults.standard.stringArray(forKey: Self.ruledLinesNoteIDsKey) ?? []
        backup.ruledLinesNoteIDs = ruledLinesIDs
        return try? JSONEncoder().encode(backup)
    }

    /// 全部便签和回收站引用的视频 / 录音文件（磁盘上还在的那些）。
    /// 引用的文件已经缺失的就跳过那一个，不要让整个备份失败。
    private func referencedMediaFiles() -> [URL] {
        var mediaIds = Set<String>()
        for note in notes {
            for ch in note.chars { if let mediaId = ch.mediaId { mediaIds.insert(mediaId) } }
        }
        for item in trash {
            for ch in item.note.chars { if let mediaId = ch.mediaId { mediaIds.insert(mediaId) } }
        }
        if mediaIds.isEmpty { return [] }
        guard let files = try? fileManager.contentsOfDirectory(at: mediaURL, includingPropertiesForKeys: nil) else {
            return []
        }
        var seen = Set<String>()
        var result: [URL] = []
        for file in files {
            var isReferenced = false
            for mediaId in mediaIds {
                if file.lastPathComponent.hasPrefix(mediaId + ".") {
                    isReferenced = true
                    break
                }
            }
            if isReferenced && seen.insert(file.lastPathComponent).inserted {
                result.append(file)
            }
        }
        result.sort { (a: URL, b: URL) -> Bool in
            return a.lastPathComponent < b.lastPathComponent
        }
        return result
    }

    /// 把完整备份包写到指定位置：先写同目录的临时文件，写完整了再替换，
    /// 不要写一半留一个坏包在那儿。成功返回 true。
    @discardableResult
    private func writeBackupPackage(to destination: URL) -> Bool {
        guard let jsonData = exportBackupData() else { return false }
        let mediaFiles = referencedMediaFiles()
        let tempURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".手写便签-备份包-临时-\(UUID().uuidString).zip")
        do {
            try BackupPackage.write(jsonData: jsonData, mediaFiles: mediaFiles, to: tempURL)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            return false
        }
        do {
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: destination)
            }
            return true
        } catch {
            try? fileManager.removeItem(at: tempURL)
            return false
        }
    }

    /// 生成完整备份包文件（临时目录里，固定名 手写便签-备份.zip），
    /// 给分享 / 上传 iCloud 用。固定名不带时间戳：存到同一位置就替换
    /// 上一个包，永远只有一个，不堆积。
    func makeBackupFileURL() -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(Self.backupPackageFileName)
        if writeBackupPackage(to: url) {
            return url
        }
        return nil
    }

    /// 从备份文件恢复（完整包 .zip 或旧 .json 都认，按文件头嗅探：
    /// PK 开头是 zip 包，其余按旧 .json 读）。返回报错信息，成功返回 nil。
    /// 恢复替换当前全部数据（分组 / 便签 / 回收站 / 设置 / 横线开关，
    /// 完整包还替换 Media 里的视频、录音文件）。先全部校验通过才动
    /// 现有数据；校验失败现有数据原封不动。
    @discardableResult
    func importBackup(fromFile url: URL) -> String? {
        guard !isRestoringBackup else { return "正在恢复，请稍等" }
        isRestoringBackup = true
        defer { isRestoringBackup = false }
        let head: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let headChunk: Data? = try handle.read(upToCount: 4)
            head = headChunk ?? Data()
        } catch {
            return "备份文件读不出来"
        }
        var isPackage = false
        if head.count >= 2 {
            let firstByte: UInt8 = head[head.startIndex]
            let secondByte: UInt8 = head[head.startIndex + 1]
            isPackage = firstByte == 0x50 && secondByte == 0x4B // "PK"
        }
        if isPackage {
            return importBackupPackage(fromFile: url)
        }
        // 旧 .json 备份：恢复行为和以前一样，不动 Media 目录。
        guard let data = try? Data(contentsOf: url) else {
            return "这不是手写便签的备份文件"
        }
        guard let backup = try? JSONDecoder().decode(StickiesBackup.self, from: data) else {
            return "这不是手写便签的备份文件"
        }
        guard !backup.groups.isEmpty else { return "备份里没有分组" }
        applyBackup(backup)
        return nil
    }

    /// 恢复完整备份包：先解到临时暂存目录、校验 backup.json，
    /// 全部通过才替换现有数据和 Media 目录。
    private func importBackupPackage(fromFile url: URL) -> String? {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("手写便签-恢复暂存-\(UUID().uuidString)", isDirectory: true)
        let stagingMediaDir = stagingDir.appendingPathComponent("Media", isDirectory: true)
        defer { try? fileManager.removeItem(at: stagingDir) }
        do {
            try fileManager.createDirectory(at: stagingMediaDir, withIntermediateDirectories: true)
        } catch {
            return "恢复失败，临时空间不够"
        }
        // 1. 读包目录、取 backup.json 并校验（这一步不动现有数据）。
        let entries: [BackupPackage.Entry]
        do {
            entries = try BackupPackage.entries(in: url)
        } catch {
            return "这不是手写便签的备份文件"
        }
        var foundJSONEntry: BackupPackage.Entry? = nil
        for entry in entries {
            if entry.name == "backup.json" {
                foundJSONEntry = entry
                break
            }
        }
        guard let jsonEntry = foundJSONEntry else {
            return "这不是手写便签的备份文件"
        }
        let jsonData: Data
        do {
            jsonData = try BackupPackage.readEntry(jsonEntry, from: url)
        } catch {
            return "备份包读不出来，可能已经损坏"
        }
        guard let backup = try? JSONDecoder().decode(StickiesBackup.self, from: jsonData) else {
            return "这不是手写便签的备份文件"
        }
        guard !backup.groups.isEmpty else { return "备份里没有分组" }
        // 2. 把 Media/ 里的文件解到暂存目录（还是不动现有数据）。
        for entry in entries {
            if !entry.name.hasPrefix("Media/") { continue }
            let fileName = String(entry.name.dropFirst("Media/".count))
            // 只认 Media/ 下面一层普通文件名，防包里藏 ../ 之类的路径。
            var fileNameOK = true
            if fileName.isEmpty { fileNameOK = false }
            if fileName.contains("/") { fileNameOK = false }
            if fileName.contains("..") { fileNameOK = false }
            guard fileNameOK else { continue }
            do {
                try BackupPackage.extractEntry(entry, from: url,
                                               to: stagingMediaDir.appendingPathComponent(fileName))
            } catch {
                return "备份包读不出来，可能已经损坏"
            }
        }
        // 3. 校验全过：换 Media 目录。旧的先改名挪开，新的移进来，
        //    成功后再删旧的；移失败尽量把旧的挪回去，
        //    不要出现媒体全没了的中间状态。
        let oldMediaDir = baseURL.appendingPathComponent("Media-恢复前暂存-\(UUID().uuidString)", isDirectory: true)
        var movedOldAside = false
        do {
            if fileManager.fileExists(atPath: mediaURL.path) {
                try fileManager.moveItem(at: mediaURL, to: oldMediaDir)
                movedOldAside = true
            }
            try fileManager.moveItem(at: stagingMediaDir, to: mediaURL)
        } catch {
            if movedOldAside {
                if !fileManager.fileExists(atPath: mediaURL.path) {
                    try? fileManager.moveItem(at: oldMediaDir, to: mediaURL)
                }
            }
            return "恢复失败，媒体文件没换成功"
        }
        // 4. 替换数据 + 横线开关 + 保存；最后删旧 Media。
        applyBackup(backup)
        if movedOldAside { try? fileManager.removeItem(at: oldMediaDir) }
        return nil
    }

    /// 把解码校验过的备份换到当前数据上（恢复的最后一步）。
    private func applyBackup(_ backup: StickiesBackup) {
        groups = backup.groups
        notes = backup.notes.map { var n = $0; n.chars = HWChar.mergedTimeStamps(n.chars); return n }
        trash = backup.trash.map { var item = $0; item.note.chars = HWChar.mergedTimeStamps(item.note.chars); return item }
        settings = backup.settings
        // 横线开关跟着备份走；旧 .json 没有这个字段就清空，
        // 和“恢复替换全部”一致。
        let ruledLinesIDs: [String] = backup.ruledLinesNoteIDs ?? []
        UserDefaults.standard.set(ruledLinesIDs, forKey: Self.ruledLinesNoteIDsKey)
        // 恢复旧备份时，备份里的设置也是旧默认值（4 档 + 0.7 秒）的话，
        // 同样升到新默认值 7 档 + 0.8 秒，不然恢复一下笔又变细了；
        // 备份里是用户自己调过的设置就不动。一键恢复、选文件恢复、
        // 从自动备份恢复都走这里，都一样处理。
        migrateLegacyHandwritingDefaults()
        dataGeneration += 1
        save()
    }

    // MARK: - 静默自动备份（退出写字页 / App 进后台时自动写 + 夜间完整包）

    /// 快速自动备份文件的位置：App 自己的 Documents/StickiesModern/AutoBackup/
    /// 手写便签-自动备份.json。每次自动备份都覆盖同一个文件（只留最新一份）。
    /// 这份只存数据本体（不含视频、录音文件），图的是快；
    /// 媒体文件本来就在本机，同机恢复不缺。完整包见下面夜间补备。
    private var autoBackupURL: URL {
        let dir = baseURL.appendingPathComponent("AutoBackup", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("手写便签-自动备份.json")
    }

    /// 夜间完整包的位置：AutoBackup/手写便签-自动备份包.zip，
    /// 每次补备替换上一个，只留最新一份。这份带视频、录音和横线设置，
    /// 恢复时全部回来。
    private var nightlyPackageURL: URL {
        let dir = baseURL.appendingPathComponent("AutoBackup", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("手写便签-自动备份包.zip")
    }

    /// 上次夜间完整包的快照时间（存 UserDefaults）。恢复时拿它和快速
    /// 自动备份比新旧：包里的数据是快照那一刻的，要按快照时间比，
    /// 不要按写完包的时间比——写包期间写的新便签在快速自动备份里，
    /// 那份更新。
    private static let nightlyPackageBackupAtKey = "nightlyPackageBackupAt"

    /// 有没有自动备份（快速 JSON 或夜间完整包任一存在即可）。
    var hasAutoBackup: Bool {
        let hasJSON: Bool = fileManager.fileExists(atPath: autoBackupURL.path)
        let hasPackage: Bool = fileManager.fileExists(atPath: nightlyPackageURL.path)
        return hasJSON || hasPackage
    }

    /// 静默写一份快速自动备份（全部便签 / 回收站 / 分组 / 设置 / 横线，
    /// 不含视频、录音文件）。不弹框、不出声、不打断用户，失败也不提示，
    /// 只是“上次自动备份”时间不更新。
    /// 注意：这份备份在 App 自己的沙盒里，删 App 会一起删掉；要防丢手机，
    /// 还得把完整备份包存到 iCloud 云盘（设置页 iCloud 卡片）。
    @discardableResult
    func autoBackup() -> Bool {
        guard let data = exportBackupData() else { return false }
        do {
            try data.write(to: autoBackupURL, options: .atomic)
        } catch { return false }
        settings.lastAutoBackupAt = Date()
        settings.lastAutoBackupNoteCount = notes.count
        save()
        return true
    }

    /// 每天夜里 11 点后第一次打开 App 时，静默补备一个完整包到沙盒。
    /// iOS 不让 App 定闹钟准时 11 点醒来（哪个 App 都做不到），所以改成
    /// 打开 App / 变活跃时检查：最近一个已过去的 23:00 之后还没补备过，
    /// 就在后台低优先级补备一次。不用 App 就没有新数据要备，不会漏。
    func maybeRunNightlyPackageBackup() {
        if nightlyPackageBackupRunning { return }
        if isRestoringBackup { return }
        let now = Date()
        let calendar = Calendar.current
        guard let todayElevenPM = calendar.date(bySettingHour: 23, minute: 0, second: 0, of: now) else { return }
        let lastElevenPM: Date
        if now >= todayElevenPM {
            lastElevenPM = todayElevenPM
        } else {
            let yesterdayElevenPM: Date? = calendar.date(byAdding: .day, value: -1, to: todayElevenPM)
            lastElevenPM = yesterdayElevenPM ?? todayElevenPM
        }
        let lastRunObject = UserDefaults.standard.object(forKey: Self.nightlyPackageBackupAtKey)
        if let lastRun = lastRunObject as? Date {
            if lastRun >= lastElevenPM {
                return
            }
        }
        // 主线程上先快照（备份 JSON + 要打包的媒体文件 + 数据代次），
        // 写包的活儿放后台，不卡界面。
        guard let jsonData = exportBackupData() else { return }
        let mediaFiles = referencedMediaFiles()
        let generation = dataGeneration
        let noteCount = notes.count
        let snapshotAt = now
        let destination = nightlyPackageURL
        let tempURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".手写便签-自动备份包-临时-\(UUID().uuidString).zip")
        // 清掉以前被系统杀掉时留下的半截临时包，免得越攒越多。
        if let leftovers = try? fileManager.contentsOfDirectory(at: destination.deletingLastPathComponent(),
                                                                includingPropertiesForKeys: nil) {
            for file in leftovers {
                if file.lastPathComponent.hasPrefix(".手写便签-自动备份包-临时-") {
                    try? fileManager.removeItem(at: file)
                }
            }
        }
        nightlyPackageBackupRunning = true
        Task { [weak self] in
            // 这个 Task 继承主 actor；写包本身放后台低优先级跑，
            // 写完回主 actor 再替换、记时间。
            let wrote: Bool = await Task.detached(priority: .utility) {
                do {
                    try BackupPackage.write(jsonData: jsonData, mediaFiles: mediaFiles, to: tempURL)
                    return true
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                    return false
                }
            }.value
            guard let self = self else { return }
            self.nightlyPackageBackupRunning = false
            // 写包期间发生过恢复：这个包是恢复前的数据，丢弃、不替换。
            let generationMatches: Bool = generation == self.dataGeneration
            let notRestoring: Bool = !self.isRestoringBackup
            guard wrote && generationMatches && notRestoring else {
                try? FileManager.default.removeItem(at: tempURL)
                return
            }
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: tempURL)
                } else {
                    try FileManager.default.moveItem(at: tempURL, to: destination)
                }
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                return
            }
            UserDefaults.standard.set(snapshotAt, forKey: Self.nightlyPackageBackupAtKey)
            // 设置页状态行显示较新的那份：快照比上次记录新才更新，
            // 不要把时间往回拨。
            let lastAutoBackupAt: Date = self.settings.lastAutoBackupAt ?? Date.distantPast
            if snapshotAt > lastAutoBackupAt {
                self.settings.lastAutoBackupAt = snapshotAt
                self.settings.lastAutoBackupNoteCount = noteCount
                self.save()
            }
        }
    }

    /// 从自动备份恢复（替换当前全部数据）：快速 JSON 和夜间完整包
    /// 恢复较新的那份。JSON 新就恢复 JSON（媒体本来就在本机）；
    /// 完整包新就恢复包，视频、录音、横线全部回来。
    /// 返回报错信息，成功返回 nil。
    func restoreFromAutoBackup() -> String? {
        let jsonDate = modificationDate(of: autoBackupURL)
        var packageDate = modificationDate(of: nightlyPackageURL)
        if packageDate != nil {
            let snapshotObject = UserDefaults.standard.object(forKey: Self.nightlyPackageBackupAtKey)
            if let snapshotAt = snapshotObject as? Date {
                packageDate = snapshotAt
            }
        }
        if jsonDate == nil && packageDate == nil {
            return "还没有自动备份"
        }
        if let packageDate = packageDate {
            let jsonDateOrPast: Date = jsonDate ?? Date.distantPast
            if packageDate > jsonDateOrPast {
                return importBackup(fromFile: nightlyPackageURL)
            }
        }
        return importBackup(fromFile: autoBackupURL)
    }

    private func modificationDate(of url: URL) -> Date? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
            return nil
        }
        let value = attributes[.modificationDate]
        return value as? Date
    }

    /// 上次上传到 iCloud 的备份的本地副本：App 自己的 Documents/StickiesModern/
    /// LastUploadedBackup/手写便签-上传备份.zip（完整包，和上传的那份相同）。
    /// 为什么留一份本地副本：iOS 没有 macOS 那种跨启动的安全范围书签
    /// （URL.bookmarkData 的 .withSecurityScope 在 iOS 上不可用），
    /// 上传时选的 iCloud 云盘位置 App 重启后读不到；所以上传成功时顺手
    /// 在本地留一份内容完全相同的副本，“从最近的 iCloud 备份恢复”就从
    /// 这份副本读，不用选文件、不用等下载。iCloud 云盘里的那份还是备份，
    /// 换设备时用“选择备份文件恢复”挑它。
    private var lastUploadedPackageURL: URL {
        let dir = baseURL.appendingPathComponent("LastUploadedBackup", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("手写便签-上传备份.zip")
    }

    /// v18 之前上传留下的旧副本（只有 .json，不含视频、录音文件）。
    /// 本地只有它时一键恢复照样能用；新包存好后把它删掉。
    private var lastUploadedLegacyJSONURL: URL {
        let dir = baseURL.appendingPathComponent("LastUploadedBackup", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("手写便签-上传备份.json")
    }

    /// 有没有上次上传的备份副本（完整包或旧 .json 任一存在即可）。
    var hasLastUploadedBackup: Bool {
        let hasPackage: Bool = fileManager.fileExists(atPath: lastUploadedPackageURL.path)
        let hasLegacyJSON: Bool = fileManager.fileExists(atPath: lastUploadedLegacyJSONURL.path)
        return hasPackage || hasLegacyJSON
    }

    /// 上传成功后顺手留一份本地副本：把刚上传的完整包文件拷过来
    /// （先拷到临时文件再替换，不要留半截副本），旧 .json 副本删掉。
    @discardableResult
    func saveLastUploadedBackup(from packageURL: URL) -> Bool {
        let destination = lastUploadedPackageURL
        let tempURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".手写便签-上传备份-临时-\(UUID().uuidString).zip")
        do {
            try fileManager.copyItem(at: packageURL, to: tempURL)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: tempURL)
            return false
        }
        try? fileManager.removeItem(at: lastUploadedLegacyJSONURL)
        return true
    }

    /// 从上次上传的备份副本恢复（替换当前全部数据）：有完整包就恢复包、
    /// 全部回来；只有 v18 之前的旧 .json 副本就恢复它（和以前一样）。
    /// 返回报错信息，成功返回 nil。
    func restoreFromLastUploadedBackup() -> String? {
        if fileManager.fileExists(atPath: lastUploadedPackageURL.path) {
            return importBackup(fromFile: lastUploadedPackageURL)
        }
        if fileManager.fileExists(atPath: lastUploadedLegacyJSONURL.path) {
            return importBackup(fromFile: lastUploadedLegacyJSONURL)
        }
        return "还没有上传过，请先点“立即上传到 iCloud”"
    }
}

// MARK: - 完整备份包（.zip，自己写的 stored 条目读写）

/// 完整备份包就是一个 .zip：backup.json + Media/ 下的视频、录音文件。
/// iOS 没有现成的 zip 接口，又不加第三方库，所以这里自己写读写：
/// 只用 stored（不压缩）条目——视频、录音、图片本来就是压缩过的，
/// 再压也压不小多少。写：local file header + central directory + EOCD；
/// 读：从尾部找 EOCD、读 central directory、按名取条目。
/// 读写都流式分块，视频再大也不把整个包读进内存。
/// 条目名只用 ASCII（backup.json、Media/<文件名>）。
/// 大小和偏移用 32 位字段（不用 ZIP64）：单个文件或整个包超过 4GB
/// 就报错、不写坏包——真到那一天再升级格式。
enum BackupPackage {
    enum PackageError: Error {
        case invalidFormat     // 不是 zip / 结构对不上
        case unsupportedMethod // 条目不是 stored（不是这个 App 写的包）
        case crcMismatch       // 解出来的内容和包里记的校验对不上
        case fileTooLarge      // 超过 4GB，32 位字段装不下
        case ioError           // 读写文件失败
    }

    struct Entry {
        var name: String
        var crc32: UInt32
        var size: UInt64
        var localHeaderOffset: UInt64
    }

    /// 写包时待写的条目（backup.json 用 data，媒体文件用 fileURL）。
    private struct PendingEntry {
        var name: String
        var crc: UInt32
        var size: UInt64
        var data: Data?    // backup.json 用
        var fileURL: URL?  // 媒体文件用
    }

    /// 写包时的输出端：持有文件句柄和已写偏移，边写边记偏移，
    /// 超过 4GB（32 位字段装不下）就抛错。
    private final class PackageWriter {
        let out: FileHandle
        var offset: UInt64 = 0

        init(out: FileHandle) {
            self.out = out
        }

        func writeData(_ data: Data) throws {
            do { try out.write(contentsOf: data) } catch { throw PackageError.ioError }
            offset += UInt64(data.count)
            let maxOffset: UInt64 = UInt64(UInt32.max)
            if offset > maxOffset { throw PackageError.fileTooLarge }
        }
    }

    private static let chunkSize: Int = 256 * 1024

    // MARK: CRC32（查表法，IEEE 多项式 0xEDB88320）

    private static let crcTable: [UInt32] = makeCRCTable()

    private static func makeCRCTable() -> [UInt32] {
        var table: [UInt32] = []
        table.reserveCapacity(256)
        for i in 0...255 {
            var c: UInt32 = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = UInt32(0xEDB88320) ^ (c >> 1)
                } else {
                    c = c >> 1
                }
            }
            table.append(c)
        }
        return table
    }

    private static func crc32Update(_ crc: UInt32, _ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        var c = crc
        for b in bytes {
            let mixed: UInt32 = c ^ UInt32(b)
            let index: Int = Int(mixed & 0xFF)
            let tableValue: UInt32 = crcTable[index]
            c = tableValue ^ (c >> 8)
        }
        return c
    }

    private static func crc32(of data: Data) -> UInt32 {
        let initial: UInt32 = 0xFFFFFFFF
        let crc: UInt32 = data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> UInt32 in
            let bytes: UnsafeBufferPointer<UInt8> = rawBuffer.bindMemory(to: UInt8.self)
            return crc32Update(initial, bytes)
        }
        let result: UInt32 = crc ^ UInt32(0xFFFFFFFF)
        return result
    }

    /// 流式读一遍文件，算 CRC32 和大小。写包时先算好再写 header，
    /// 不用 data descriptor，写出来的包最标准（文件要读两遍，
    /// 一遍算 CRC、一遍写内容，闪存上这点代价可以接受）。
    private static func crc32AndSize(ofFile url: URL) throws -> (crc: UInt32, size: UInt64) {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw PackageError.ioError }
        defer { try? handle.close() }
        var crc: UInt32 = 0xFFFFFFFF
        var size: UInt64 = 0
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: chunkSize) } catch { throw PackageError.ioError }
            guard let chunk = chunk else { break }
            if chunk.isEmpty { break }
            size += UInt64(chunk.count)
            crc = chunk.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> UInt32 in
                let bytes: UnsafeBufferPointer<UInt8> = rawBuffer.bindMemory(to: UInt8.self)
                return crc32Update(crc, bytes)
            }
        }
        let finalCRC: UInt32 = crc ^ UInt32(0xFFFFFFFF)
        return (finalCRC, size)
    }

    /// zip 里的时间是 DOS 格式（1980 年起、秒数除以 2）。
    private static func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let rawYear: Int = c.year ?? 1980
        let yearAtLeast1980: Int = max(rawYear, 1980)
        let year: Int = min(yearAtLeast1980, 2107)
        let month: Int = c.month ?? 1
        let day: Int = c.day ?? 1
        let hour: Int = c.hour ?? 0
        let minute: Int = c.minute ?? 0
        let second: Int = c.second ?? 0
        let yearPart: Int = (year - 1980) << 9
        let monthPart: Int = month << 5
        let dateValue: Int = yearPart | monthPart | day
        let hourPart: Int = hour << 11
        let minutePart: Int = minute << 5
        let secondPart: Int = second / 2
        let timeValue: Int = hourPart | minutePart | secondPart
        let dosDate: UInt16 = UInt16(dateValue)
        let dosTime: UInt16 = UInt16(timeValue)
        return (dosTime, dosDate)
    }

    // MARK: 写包

    /// 写完整备份包：backup.json（内存里的数据）+ Media/ 下的媒体文件。
    /// 流式写，媒体文件分块读、分块写，不整包进内存。
    /// 写失败会抛错，destination 可能留半截文件——调用方写临时文件、
    /// 失败就删，不要直接写正式位置。
    static func write(jsonData: Data, mediaFiles: [URL], to destination: URL) throws {
        let pending: [PendingEntry] = try preparePendingEntries(jsonData: jsonData,
                                                                 mediaFiles: mediaFiles)

        let fileManager = FileManager.default
        try? fileManager.removeItem(at: destination)
        guard fileManager.createFile(atPath: destination.path, contents: nil) else {
            throw PackageError.ioError
        }
        let out: FileHandle
        do { out = try FileHandle(forWritingTo: destination) } catch { throw PackageError.ioError }
        defer { try? out.close() }
        let writer = PackageWriter(out: out)

        let (dosTime, dosDate) = dosDateTime(Date())
        var centralEntries: [(entry: PendingEntry, localHeaderOffset: UInt64)] = []

        for entry in pending {
            centralEntries.append((entry, writer.offset))
            try writeLocalHeader(writer: writer, entry: entry,
                                 dosTime: dosTime, dosDate: dosDate)
            try writeEntryContent(writer: writer, entry: entry)
        }

        let centralStart: UInt64 = writer.offset
        try writeCentralDirectory(writer: writer, centralEntries: centralEntries,
                                  dosTime: dosTime, dosDate: dosDate)
        let centralSize: UInt64 = writer.offset - centralStart
        try writeEndOfCentralDirectory(writer: writer, entryCount: centralEntries.count,
                                       centralSize: centralSize, centralStart: centralStart)
    }

    /// 准备待写条目：先算好每个条目的 CRC 和大小（写 header 时要用），
    /// 条目数和单文件大小超限就报错、不写坏包。
    private static func preparePendingEntries(jsonData: Data,
                                              mediaFiles: [URL]) throws -> [PendingEntry] {
        let jsonCRC: UInt32 = crc32(of: jsonData)
        let jsonSize: UInt64 = UInt64(jsonData.count)
        let jsonEntry = PendingEntry(name: "backup.json", crc: jsonCRC,
                                     size: jsonSize, data: jsonData, fileURL: nil)
        var pending: [PendingEntry] = [jsonEntry]
        for file in mediaFiles {
            let (crc, size) = try crc32AndSize(ofFile: file)
            pending.append(PendingEntry(name: "Media/" + file.lastPathComponent,
                                        crc: crc, size: size, data: nil, fileURL: file))
        }
        guard pending.count <= 65535 else { throw PackageError.fileTooLarge }
        let maxEntrySize: UInt64 = UInt64(UInt32.max)
        for entry in pending {
            if entry.size > maxEntrySize {
                throw PackageError.fileTooLarge
            }
        }
        return pending
    }

    /// 写一个条目的 local file header（条目内容紧跟在后面）。
    private static func writeLocalHeader(writer: PackageWriter, entry: PendingEntry,
                                         dosTime: UInt16, dosDate: UInt16) throws {
        let nameBytes = [UInt8](entry.name.utf8)
        var header = Data()
        header.appendLE(UInt32(0x04034b50)) // local file header 签名
        header.appendLE(UInt16(20))         // 需要的版本
        header.appendLE(UInt16(0x0800))     // 标志：条目名 UTF-8
        header.appendLE(UInt16(0))          // 压缩方式：0 = stored
        header.appendLE(dosTime)
        header.appendLE(dosDate)
        header.appendLE(entry.crc)
        header.appendLE(UInt32(entry.size)) // 压缩后大小（stored = 原大小）
        header.appendLE(UInt32(entry.size)) // 原始大小
        let headerNameLength: UInt16 = UInt16(nameBytes.count)
        header.appendLE(headerNameLength)
        header.appendLE(UInt16(0))          // extra 长度
        header.append(contentsOf: nameBytes)
        try writer.writeData(header)
    }

    /// 写一个条目的内容，边写边核对大小和 CRC：文件在写包期间被改/被删
    /// 就中止，不要写出一个 header 和内容对不上的包。
    private static func writeEntryContent(writer: PackageWriter,
                                          entry: PendingEntry) throws {
        var written: UInt64 = 0
        var crc: UInt32 = 0xFFFFFFFF
        if let data = entry.data {
            try writer.writeData(data)
            written = UInt64(data.count)
            crc = data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> UInt32 in
                let bytes: UnsafeBufferPointer<UInt8> = rawBuffer.bindMemory(to: UInt8.self)
                return crc32Update(crc, bytes)
            }
        } else if let fileURL = entry.fileURL {
            let input: FileHandle
            do { input = try FileHandle(forReadingFrom: fileURL) } catch { throw PackageError.ioError }
            defer { try? input.close() }
            while true {
                let chunk: Data?
                do { chunk = try input.read(upToCount: chunkSize) } catch { throw PackageError.ioError }
                guard let chunk = chunk else { break }
                if chunk.isEmpty { break }
                try writer.writeData(chunk)
                written += UInt64(chunk.count)
                crc = chunk.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> UInt32 in
                    let bytes: UnsafeBufferPointer<UInt8> = rawBuffer.bindMemory(to: UInt8.self)
                    return crc32Update(crc, bytes)
                }
            }
        }
        let finalCRC: UInt32 = crc ^ UInt32(0xFFFFFFFF)
        let sizeMatches: Bool = written == entry.size
        let crcMatches: Bool = finalCRC == entry.crc
        guard sizeMatches && crcMatches else {
            throw PackageError.ioError
        }
    }

    /// 写 central directory（条目表），每个条目一条记录，顺序和写
    /// local header 时一致。
    private static func writeCentralDirectory(
        writer: PackageWriter,
        centralEntries: [(entry: PendingEntry, localHeaderOffset: UInt64)],
        dosTime: UInt16, dosDate: UInt16) throws {
        for (entry, localOffset) in centralEntries {
            try writeCentralRecord(writer: writer, entry: entry,
                                   localOffset: localOffset,
                                   dosTime: dosTime, dosDate: dosDate)
        }
    }

    /// 写 central directory 里的一条记录。
    private static func writeCentralRecord(writer: PackageWriter, entry: PendingEntry,
                                           localOffset: UInt64,
                                           dosTime: UInt16, dosDate: UInt16) throws {
        let nameBytes = [UInt8](entry.name.utf8)
        var central = Data()
        central.appendLE(UInt32(0x02014b50)) // central directory 签名
        central.appendLE(UInt16(20))         // 制作版本
        central.appendLE(UInt16(20))         // 需要的版本
        central.appendLE(UInt16(0x0800))     // 标志：条目名 UTF-8
        central.appendLE(UInt16(0))          // 压缩方式：0 = stored
        central.appendLE(dosTime)
        central.appendLE(dosDate)
        central.appendLE(entry.crc)
        central.appendLE(UInt32(entry.size))
        central.appendLE(UInt32(entry.size))
        let centralNameLength: UInt16 = UInt16(nameBytes.count)
        central.appendLE(centralNameLength)
        central.appendLE(UInt16(0))          // extra 长度
        central.appendLE(UInt16(0))          // comment 长度
        central.appendLE(UInt16(0))          // 起始磁盘
        central.appendLE(UInt16(0))          // 内部属性
        central.appendLE(UInt32(0))          // 外部属性
        central.appendLE(UInt32(localOffset))
        central.append(contentsOf: nameBytes)
        try writer.writeData(central)
    }

    /// 写 EOCD（包尾记录）。central directory 的位置和大小超 32 位
    /// 字段就报错、不写坏包。
    private static func writeEndOfCentralDirectory(writer: PackageWriter, entryCount: Int,
                                                   centralSize: UInt64,
                                                   centralStart: UInt64) throws {
        let maxFieldValue: UInt64 = UInt64(UInt32.max)
        let centralStartOK: Bool = centralStart <= maxFieldValue
        let centralSizeOK: Bool = centralSize <= maxFieldValue
        guard centralStartOK && centralSizeOK else {
            throw PackageError.fileTooLarge
        }
        var eocd = Data()
        eocd.appendLE(UInt32(0x06054b50)) // EOCD 签名
        eocd.appendLE(UInt16(0))          // 本磁盘编号
        eocd.appendLE(UInt16(0))          // central directory 起始磁盘
        let entryCountValue: UInt16 = UInt16(entryCount)
        eocd.appendLE(entryCountValue)
        eocd.appendLE(entryCountValue)
        eocd.appendLE(UInt32(centralSize))
        eocd.appendLE(UInt32(centralStart))
        eocd.appendLE(UInt16(0))          // comment 长度
        try writer.writeData(eocd)
    }

    // MARK: 读包

    private static func readLE16(_ data: Data, at offset: Int) -> UInt16 {
        let i: Int = data.startIndex + offset
        let lowByte: UInt16 = UInt16(data[i])
        let highByte: UInt16 = UInt16(data[i + 1])
        let highShifted: UInt16 = highByte << 8
        let value: UInt16 = lowByte | highShifted
        return value
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        let i: Int = data.startIndex + offset
        let byte0: UInt32 = UInt32(data[i])
        let byte1: UInt32 = UInt32(data[i + 1])
        let byte2: UInt32 = UInt32(data[i + 2])
        let byte3: UInt32 = UInt32(data[i + 3])
        let shifted1: UInt32 = byte1 << 8
        let shifted2: UInt32 = byte2 << 16
        let shifted3: UInt32 = byte3 << 24
        var value: UInt32 = byte0
        value = value | shifted1
        value = value | shifted2
        value = value | shifted3
        return value
    }

    /// 读包的条目表（central directory）。只读目录，不解内容。
    static func entries(in packageURL: URL) throws -> [Entry] {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: packageURL) } catch { throw PackageError.ioError }
        defer { try? handle.close() }
        let fileSize: UInt64
        do { fileSize = try handle.seekToEnd() } catch { throw PackageError.ioError }
        guard fileSize >= 22 else { throw PackageError.invalidFormat }

        let tail: Data = try readTail(handle: handle, fileSize: fileSize)
        let eocdOffset: Int? = findEOCDOffset(in: tail)
        guard let eocd = eocdOffset else { throw PackageError.invalidFormat }
        let entryCount: Int = Int(readLE16(tail, at: eocd + 10))
        let centralSize: UInt64 = UInt64(readLE32(tail, at: eocd + 12))
        let centralOffset: UInt64 = UInt64(readLE32(tail, at: eocd + 16))
        let centralEnd: UInt64 = centralOffset + centralSize
        let maxCentralSize: UInt64 = UInt64(64 * 1024 * 1024)
        let centralInFile: Bool = centralEnd <= fileSize
        let centralSizeOK: Bool = centralSize <= maxCentralSize
        guard centralInFile && centralSizeOK else {
            throw PackageError.invalidFormat
        }

        let central: Data = try readCentralDirectoryData(handle: handle,
                                                         centralOffset: centralOffset,
                                                         centralSize: centralSize)
        let entries: [Entry] = try parseCentralDirectory(central, entryCount: entryCount)
        return entries
    }

    /// 读包文件尾巴（EOCD 在尾巴里；comment 最长 65535，
    /// 尾巴最多读 22+65535 字节）。
    private static func readTail(handle: FileHandle, fileSize: UInt64) throws -> Data {
        let maxTailLength: UInt64 = UInt64(22 + 65535)
        let tailLength: UInt64 = min(fileSize, maxTailLength)
        let tail: Data
        do {
            try handle.seek(toOffset: fileSize - tailLength)
            let tailChunk: Data? = try handle.read(upToCount: Int(tailLength))
            let tailBytes: Data = tailChunk ?? Data()
            tail = Data(tailBytes)
        } catch { throw PackageError.ioError }
        guard tail.count == Int(tailLength) else { throw PackageError.invalidFormat }
        return tail
    }

    /// 在包尾巴里从后往前找 EOCD 签名，comment 长度对得上才算找到。
    /// 找不到返回 nil。
    private static func findEOCDOffset(in tail: Data) -> Int? {
        var eocdOffset: Int? = nil
        let searchStart: Int = tail.count - 22
        for i in stride(from: searchStart, through: 0, by: -1) {
            let signature: UInt32 = readLE32(tail, at: i)
            if signature == UInt32(0x06054b50) {
                let commentLength: Int = Int(readLE16(tail, at: i + 20))
                let eocdEnd: Int = i + 22 + commentLength
                if eocdEnd == tail.count {
                    eocdOffset = i
                    break
                }
            }
        }
        return eocdOffset
    }

    /// 读 central directory 整段（条目表本身不大，整段读进内存）。
    private static func readCentralDirectoryData(handle: FileHandle,
                                                 centralOffset: UInt64,
                                                 centralSize: UInt64) throws -> Data {
        let central: Data
        do {
            try handle.seek(toOffset: centralOffset)
            let centralChunk: Data? = try handle.read(upToCount: Int(centralSize))
            let centralBytes: Data = centralChunk ?? Data()
            central = Data(centralBytes)
        } catch { throw PackageError.ioError }
        guard central.count == Int(centralSize) else { throw PackageError.invalidFormat }
        return central
    }

    /// 解析 central directory 的每条记录，结构对不上就报错。
    private static func parseCentralDirectory(_ central: Data,
                                              entryCount: Int) throws -> [Entry] {
        var entries: [Entry] = []
        var pos: Int = 0
        for _ in 0..<entryCount {
            let recordEnd: Int = pos + 46
            guard recordEnd <= central.count else { throw PackageError.invalidFormat }
            let signature: UInt32 = readLE32(central, at: pos)
            guard signature == UInt32(0x02014b50) else { throw PackageError.invalidFormat }
            let method: UInt16 = readLE16(central, at: pos + 10)
            guard method == 0 else { throw PackageError.unsupportedMethod }
            let crc: UInt32 = readLE32(central, at: pos + 16)
            let compressedSize: UInt64 = UInt64(readLE32(central, at: pos + 20))
            let size: UInt64 = UInt64(readLE32(central, at: pos + 24))
            guard compressedSize == size else { throw PackageError.invalidFormat }
            let nameLength: Int = Int(readLE16(central, at: pos + 28))
            let extraLength: Int = Int(readLE16(central, at: pos + 30))
            let commentLength: Int = Int(readLE16(central, at: pos + 32))
            let localOffset: UInt64 = UInt64(readLE32(central, at: pos + 42))
            let nameStart: Int = pos + 46
            let nameEnd: Int = nameStart + nameLength
            guard nameEnd <= central.count else { throw PackageError.invalidFormat }
            let nameData: Data = central.subdata(in: nameStart..<nameEnd)
            guard let name = String(data: nameData, encoding: .utf8) else {
                throw PackageError.invalidFormat
            }
            entries.append(Entry(name: name, crc32: crc, size: size, localHeaderOffset: localOffset))
            pos = nameEnd + extraLength + commentLength
        }
        return entries
    }

    /// 条目内容在包文件里的起始位置：local header 的 name / extra 长度
    /// 以包里实际写的为准（可能和 central directory 里记的不一样）。
    private static func entryDataOffset(_ entry: Entry, in handle: FileHandle) throws -> UInt64 {
        do { try handle.seek(toOffset: entry.localHeaderOffset) } catch { throw PackageError.ioError }
        let header: Data
        do {
            let headerChunk: Data? = try handle.read(upToCount: 30)
            let headerBytes: Data = headerChunk ?? Data()
            header = Data(headerBytes)
        } catch { throw PackageError.ioError }
        guard header.count == 30 else { throw PackageError.invalidFormat }
        let signature: UInt32 = readLE32(header, at: 0)
        guard signature == UInt32(0x04034b50) else { throw PackageError.invalidFormat }
        let nameLength: UInt64 = UInt64(readLE16(header, at: 26))
        let extraLength: UInt64 = UInt64(readLE16(header, at: 28))
        var dataOffset: UInt64 = entry.localHeaderOffset
        dataOffset = dataOffset + 30
        dataOffset = dataOffset + nameLength
        dataOffset = dataOffset + extraLength
        return dataOffset
    }

    /// 把一个条目读进内存（只给 backup.json 用；媒体文件用 extractEntry
    /// 流式解到文件）。读完核对 CRC。
    static func readEntry(_ entry: Entry, from packageURL: URL) throws -> Data {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: packageURL) } catch { throw PackageError.ioError }
        defer { try? handle.close() }
        let start = try entryDataOffset(entry, in: handle)
        do { try handle.seek(toOffset: start) } catch { throw PackageError.ioError }
        var data = Data()
        var remaining = entry.size
        var crc: UInt32 = 0xFFFFFFFF
        while remaining > 0 {
            let maxChunk: UInt64 = UInt64(chunkSize)
            let toRead: UInt64 = min(maxChunk, remaining)
            let chunk: Data?
            do { chunk = try handle.read(upToCount: Int(toRead)) }
            catch { throw PackageError.ioError }
            guard let chunk = chunk else { throw PackageError.invalidFormat }
            guard !chunk.isEmpty else { throw PackageError.invalidFormat }
            data.append(chunk)
            crc = chunk.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> UInt32 in
                let bytes: UnsafeBufferPointer<UInt8> = rawBuffer.bindMemory(to: UInt8.self)
                return crc32Update(crc, bytes)
            }
            remaining -= UInt64(chunk.count)
        }
        let finalCRC: UInt32 = crc ^ UInt32(0xFFFFFFFF)
        guard finalCRC == entry.crc32 else { throw PackageError.crcMismatch }
        return data
    }

    /// 把一个条目流式解到文件（媒体文件用，不整包进内存），解完核对 CRC，
    /// 对不上就删掉解出来的半截文件并报错。
    static func extractEntry(_ entry: Entry, from packageURL: URL, to destination: URL) throws {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: packageURL) } catch { throw PackageError.ioError }
        defer { try? handle.close() }
        let start = try entryDataOffset(entry, in: handle)
        do { try handle.seek(toOffset: start) } catch { throw PackageError.ioError }
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: destination)
        guard fileManager.createFile(atPath: destination.path, contents: nil) else {
            throw PackageError.ioError
        }
        let out: FileHandle
        do { out = try FileHandle(forWritingTo: destination) } catch { throw PackageError.ioError }
        defer { try? out.close() }
        var remaining = entry.size
        var crc: UInt32 = 0xFFFFFFFF
        while remaining > 0 {
            let maxChunk: UInt64 = UInt64(chunkSize)
            let toRead: UInt64 = min(maxChunk, remaining)
            let chunk: Data?
            do { chunk = try handle.read(upToCount: Int(toRead)) }
            catch { throw PackageError.ioError }
            guard let chunk = chunk else { throw PackageError.invalidFormat }
            guard !chunk.isEmpty else { throw PackageError.invalidFormat }
            do { try out.write(contentsOf: chunk) } catch { throw PackageError.ioError }
            crc = chunk.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> UInt32 in
                let bytes: UnsafeBufferPointer<UInt8> = rawBuffer.bindMemory(to: UInt8.self)
                return crc32Update(crc, bytes)
            }
            remaining -= UInt64(chunk.count)
        }
        let finalCRC: UInt32 = crc ^ UInt32(0xFFFFFFFF)
        guard finalCRC == entry.crc32 else {
            try? fileManager.removeItem(at: destination)
            throw PackageError.crcMismatch
        }
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        let lowByte: UInt8 = UInt8(value & 0xFF)
        append(lowByte)
        let shifted: UInt16 = value >> 8
        let highByte: UInt8 = UInt8(shifted & 0xFF)
        append(highByte)
    }

    mutating func appendLE(_ value: UInt32) {
        let byte0: UInt8 = UInt8(value & 0xFF)
        append(byte0)
        let shifted1: UInt32 = value >> 8
        let byte1: UInt8 = UInt8(shifted1 & 0xFF)
        append(byte1)
        let shifted2: UInt32 = value >> 16
        let byte2: UInt8 = UInt8(shifted2 & 0xFF)
        append(byte2)
        let shifted3: UInt32 = value >> 24
        let byte3: UInt8 = UInt8(shifted3 & 0xFF)
        append(byte3)
    }
}

// MARK: - iCloud backup plan (接口 + 说明，未实现——不要假装已实现)
/// v1 has NO automatic iCloud sync. The user asked whether backup to
/// iCloud should be considered: yes, for a later version, like this:
///
/// 1. In Xcode: target → Signing & Capabilities → add the **iCloud**
///    capability, turn on **CloudKit**, and add a container
///    (e.g. `iCloud.com.<your-domain>.stickiesmodern`).
/// 2. The user must be signed in with an Apple ID on the device.
/// 3. Mirror the local data (groups / notes / trash / settings) into the
///    CloudKit **private database** (one CKRecord per note, or one record
///    holding the whole backup JSON), keyed by the note/group id.
/// 4. Use `CKDatabaseSubscription` / `CKQuerySubscription` (or
///    `NSPersistentCloudKitContainer` if the store moves to Core Data)
///    so a change on one device appears on the others.
/// 5. Conflicts: last-write-wins by `modifiedAt`, and never silently
///    overwrite the trash — a restore must win over a delete.
/// 6. Until that ships, backup = the complete .zip package above
///    (backup.json + Media/ video & audio files + ruled-lines setting,
///    fixed name 手写便签-备份.zip, each upload replaces the previous):
///    the user saves it to iCloud Drive by hand (share sheet / document
///    picker → iCloud Drive) and imports it on the other device.
///
/// This protocol is the seam where that work plugs in. There is NO
/// conforming implementation in v1 — do not ship a half-working one.
protocol CloudKitBackupService {
    func uploadBackup(_ data: Data) async throws
    func downloadLatestBackup() async throws -> Data
}

// MARK: - Reminders (local notifications only)
final class ReminderManager {
    static let shared = ReminderManager()
    private init() {}

    func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func scheduleReminder(for note: StickyNote, at date: Date) {
        let content = UNMutableNotificationContent()
        content.title = "手写便签"
        content.body = "你有一张便签提醒，打开看看吧。"
        content.sound = .default
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let request = UNNotificationRequest(identifier: note.id.uuidString, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request)
    }

    func cancelReminder(for note: StickyNote) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [note.id.uuidString])
    }
}
