import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Settings (SettingsViewController in the original) + group management
/// (GroupsViewController).
///
/// Group rules, exactly as in the original:
/// - At least one group must remain.
/// - A group that still has notes cannot be deleted:
///   "请先删除该分组中的全部便签".
/// - Renaming to an existing name fails: "该名称已存在".
struct SettingsView: View {
    @EnvironmentObject private var store: NoteStore
    @EnvironmentObject private var premiumGate: PremiumGate
    @Environment(\.dismiss) private var dismiss

    @State private var newGroupName = ""
    @State private var renamingGroup: StickyGroup?
    @State private var renameText = ""
    @State private var message = ""
    @State private var backupURL: URL?
    @State private var importFromICloud = false // 这次导入是从“从 iCloud 恢复”点的，还是从“导入备份”点的（决定提示写在哪）
    @State private var importMessage = ""
    @State private var iCloudMessage = ""
    /// 文件选择器（导入 / 上传）直接走 UIKit 弹，不经过 SwiftUI 的 sheet
    /// （见下面 DocumentPickerPresenter）。
    @StateObject private var pickerPresenter = DocumentPickerPresenter()

    var body: some View {
        NavigationStack {
            Form {
                Section("手写") {
                    Toggle(isOn: Binding(
                        get: { store.settings.warningTone },
                        set: { store.settings.warningTone = $0; store.save() }
                    )) {
                        HStack { rowIcon("bell.fill"); Text("提示音") }
                    }
                    Toggle(isOn: Binding(
                        get: { store.settings.autoCompleteSeconds > 0 },
                        set: {
                            store.settings.autoCompleteSeconds = $0 ? 0.8 : 0
                            store.save()
                        }
                    )) {
                        HStack { rowIcon("checkmark.circle"); Text("自动完成") }
                    }
                    Picker(selection: Binding(
                        get: { store.settings.autoCompleteSeconds },
                        set: { store.settings.autoCompleteSeconds = $0; store.save() }
                    )) {
                        Text("关（返回时上屏）").tag(0.0)
                        Text("0.5 秒").tag(0.5)
                        Text("0.6 秒").tag(0.6)
                        Text("0.7 秒").tag(0.7)
                        Text("0.8 秒").tag(0.8)
                        Text("1.0 秒").tag(1.0)
                        Text("1.2 秒").tag(1.2)
                        Text("1.5 秒").tag(1.5)
                        Text("2 秒").tag(2.0)
                        Text("3 秒").tag(3.0)
                    } label: {
                        HStack { rowIcon("clock"); Text("自动完成延时") }
                    }
                    .disabled(store.settings.autoCompleteSeconds == 0)
                }
                .listRowBackground(StyleB.card)

                Section("备份与同步") {
                    Toggle(isOn: Binding(
                        get: { store.settings.iCloudBackupEnabled },
                        set: { store.settings.iCloudBackupEnabled = $0; store.save() }
                    )) {
                        HStack { rowIcon("cloud.fill", tint: StyleB.blue, fill: StyleB.blueFill); Text("iCloud 备份") }
                    }
                    Button {
                        uploadToICloud()
                    } label: {
                        HStack {
                            Spacer()
                            Image(systemName: "arrow.up")
                            Text("立即上传到 iCloud")
                                .font(.headline)
                            Spacer()
                        }
                        .foregroundStyle(.white)
                        .padding(.vertical, 11)
                        .background(store.settings.iCloudBackupEnabled ? StyleB.green : Color.secondary.opacity(0.4))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.settings.iCloudBackupEnabled)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(StyleB.green)
                        Text(iCloudStatusText())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    // 恢复分两步：先给一键恢复——从最近一次上传的备份直接恢复，
                    // 不用选文件；再给选文件恢复——到文件里挑一个备份来恢复。
                    Button {
                        restoreFromLatestICloud()
                    } label: {
                        HStack {
                            rowIcon("clock.arrow.circlepath", tint: StyleB.blue, fill: StyleB.blueFill)
                            Text("从最近的 iCloud 备份恢复")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button {
                        importFromICloud = true
                        pickerPresenter.onImportPicked = { url in handleImportPicked(url) }
                        pickerPresenter.presentImport()
                    } label: {
                        HStack {
                            rowIcon("arrow.down", tint: StyleB.blue, fill: StyleB.blueFill)
                            Text("选择备份文件恢复")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("上传会打开系统文件选择器，把完整备份包（.zip，含视频、录音和横线设置）存到 iCloud 云盘；包名固定，每次存到同一位置就替换上一个，不会堆一堆。“从最近的恢复”不用选文件，直接从上次上传的副本读回来；“选择备份文件恢复”是在 iCloud 云盘里挑一个备份包（或旧 .json 备份）导入。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !iCloudMessage.isEmpty {
                        Text(iCloudMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .listRowBackground(StyleB.card)

                Section("分组管理") {
                    ForEach(store.groups) { group in
                        HStack {
                            Text(group.name)
                            Spacer()
                            Text("\(store.notes(inGroupNamed: group.name).count) 张")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .swipeActions {
                            Button("改名") {
                                renamingGroup = group
                                renameText = group.name
                            }
                            .tint(.blue)
                            Button(role: .destructive) {
                                if let error = store.deleteGroup(group) { message = error }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                    .onMove { store.moveGroup(from: $0, to: $1) }
                    HStack {
                        TextField("新分组名称", text: $newGroupName)
                        Button("添加") {
                            if let error = store.addGroup(named: newGroupName) {
                                message = error
                            } else {
                                message = ""
                                newGroupName = ""
                            }
                        }
                        .disabled(newGroupName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if !message.isEmpty {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    Text("删除分组前请先删除该分组中的全部便签；至少要保留一个分组。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .listRowBackground(StyleB.card)

                Section("备份") {
                    Button {
                        backupURL = store.makeBackupFileURL()
                        if backupURL == nil { importMessage = "导出备份失败" }
                    } label: {
                        HStack { rowIcon("square.and.arrow.up"); Text("导出备份") }
                    }
                    if let backupURL {
                        ShareLink("分享 / 保存完整备份包（.zip）", item: backupURL)
                    }
                    Button {
                        importFromICloud = false
                        pickerPresenter.onImportPicked = { url in handleImportPicked(url) }
                        pickerPresenter.presentImport()
                    } label: {
                        HStack { rowIcon("square.and.arrow.down"); Text("导入备份") }
                    }
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(StyleB.green)
                        Text(autoBackupStatusText())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        if let error = store.restoreFromAutoBackup() {
                            importMessage = error
                        } else {
                            importMessage = "已从自动备份恢复"
                        }
                    } label: {
                        HStack { rowIcon("arrow.clockwise"); Text("从自动备份恢复") }
                    }
                    Text("每次退出写字页、App 进后台时都会静默自动备份一次，不用点、不用弹框；每天夜里 11 点后第一次打开 App，还会静默补备一个完整包（带视频、录音）。数据丢了、误删了，点“从自动备份恢复”就能拿回来。这份自动备份存在 App 自己的沙盒里，删 App 会一起删掉；要防丢手机，还得把完整备份包存到 iCloud 云盘（上面 iCloud 卡片）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("备份是完整包（.zip，固定名“手写便签-备份.zip”），里面有全部便签、回收站、分组、设置、视频、录音和横线开关，恢复时全部回来。导入会替换当前全部数据，导入前请先导出一份现在的备份。旧版的 .json 备份也能导入，只是里面没有视频、录音文件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !importMessage.isEmpty {
                        Text(importMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .listRowBackground(StyleB.card)

                Section("其他") {
                    Button {
                        message = "问题反馈：请在 App 上架后通过 App Store 页面联系我们。"
                    } label: {
                        HStack { rowIcon("bubble.left"); Text("问题反馈") }
                    }
                    Button {
                        message = "上架后可以在 App Store 为应用评分。"
                    } label: {
                        HStack { rowIcon("star"); Text("给应用评分") }
                    }
                }
                .listRowBackground(StyleB.card)

                Section("关于") {
                    Text("手写便签 Modern — v1 免费版")
                    Text("手写便签，分组整理，本地保存。所有数据只保存在这台设备上，不上传服务器。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    // TODO (post-v1): add a privacy-policy link here once the
                    // privacy policy URL is finalised. App Store review requires
                    // a privacy policy URL for apps that collect no data too —
                    // see README.md submission checklist.
                }
                .listRowBackground(StyleB.card)
            }
            .scrollContentBackground(.hidden)
            .background(StyleB.background)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("改名", isPresented: Binding(
                get: { renamingGroup != nil },
                set: { if !$0 { renamingGroup = nil } }
            )) {
                TextField("新名称", text: $renameText)
                Button("取消", role: .cancel) { renamingGroup = nil }
                Button("保存") {
                    if let group = renamingGroup {
                        if let error = store.renameGroup(group, to: renameText) {
                            message = error
                        } else {
                            message = ""
                        }
                    }
                    renamingGroup = nil
                }
            }
        }
    }

    // MARK: - iCloud helpers

    /// 设置行的小圆图标（B 风格：暖灰圆底 + 绿字；iCloud 用蓝底蓝字）。
    private func rowIcon(_ systemName: String, tint: Color = StyleB.greenDark, fill: Color = StyleB.chipFill) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .background(fill)
            .clipShape(Circle())
    }

    /// “立即上传到 iCloud”：先在本地生成完整备份包（固定名
    /// 手写便签-备份.zip，含视频、录音、横线设置），再打开系统文件
    /// 选择器，让用户把它存到 iCloud 云盘；存到同一位置就替换上一个包，
    /// 永远只有一个。不用加 iCloud 能力文件也能用（走“文件”App），
    /// 所以不会动到签名。选好位置后才记上次备份时间。
    /// 选择器直接走 UIKit 弹（DocumentPickerPresenter）：设置页本身就是一个
    /// sheet，再用 SwiftUI 的 .sheet 从里面弹选择器，在真机上时灵时不灵。
    private func uploadToICloud() {
        guard let url = store.makeBackupFileURL() else {
            iCloudMessage = "导出备份失败"
            return
        }
        pickerPresenter.onExportPicked = { urls in
            guard let destURL = urls?.first else {
                iCloudMessage = "已取消，没有上传"
                return
            }
            _ = destURL // 只要用户选了位置、文件传过去了，就算上传成功。
            store.settings.lastICloudBackupAt = Date()
            store.settings.lastICloudBackupNoteCount = store.notes.count
            // 顺手在本地留一份和上传的包完全相同的副本：一键恢复就从这份
            // 读，不用选文件、不用等下载（iOS 没有跨启动的安全范围书签，
            // 上传时选的 iCloud 位置 App 重启后读不到，见 NoteStore 说明）。
            store.saveLastUploadedBackup(from: url)
            store.save()
            iCloudMessage = ""
        }
        pickerPresenter.presentExport(url: url)
    }

    /// 一键恢复：从最近一次上传到 iCloud 的备份直接恢复，不用选文件。
    /// 读的是上传时在本地留的那份完整包副本（全部回来）；只有旧版
    /// .json 副本时恢复它；没上传过就提示先上传。
    private func restoreFromLatestICloud() {
        if let error = store.restoreFromLastUploadedBackup() {
            iCloudMessage = error
        } else {
            iCloudMessage = "已从最近的 iCloud 备份恢复"
        }
    }

    /// 导入选择器选好文件（或取消）后的处理：读文件、导入备份。
    /// 提示要写对地方：从“从 iCloud 恢复”进来的，提示写在 iCloud 卡片里；
    /// 从“导入备份”进来的，提示写在备份那一节里（两边都写导入结果，
    /// 免得用户在 iCloud 卡片里点了恢复、结果却要到下面去找）。
    private func handleImportPicked(_ url: URL?) {
        guard let url else {
            let msg = "没有选到备份文件"
            importMessage = msg
            if importFromICloud { iCloudMessage = msg }
            return
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        // 用 NSFileCoordinator 读：从 iCloud 云盘选的文件可能还没下载到本机，
        // 直接读会读不出来（上传能成功、恢复却不行，就是这个原因）；
        // 协调读取会先把文件下载下来再读。完整包可能很大（带视频），
        // 所以流式拷一份到临时文件，再交给 store 按文件恢复，
        // 不要把整个包读进内存。
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("手写便签-恢复文件-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        var copied = false
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { coordinatedURL in
            copied = copyFileStreaming(from: coordinatedURL, to: tempURL)
        }
        guard copied else {
            let msg = "备份文件读不出来，请选正确的备份包（.zip）或旧备份（.json）"
            importMessage = msg
            if importFromICloud { iCloudMessage = msg }
            return
        }
        if let error = store.importBackup(fromFile: tempURL) {
            importMessage = error
            if importFromICloud { iCloudMessage = error }
        } else {
            importMessage = "备份已导入"
            if importFromICloud { iCloudMessage = "备份已导入" }
        }
    }

    /// 流式拷文件（分块读写），完整包再大也不占内存。
    private func copyFileStreaming(from source: URL, to destination: URL) -> Bool {
        guard let input = try? FileHandle(forReadingFrom: source) else { return false }
        defer { try? input.close() }
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil),
              let output = try? FileHandle(forWritingTo: destination) else { return false }
        defer { try? output.close() }
        while true {
            let chunk: Data?
            do { chunk = try input.read(upToCount: 256 * 1024) } catch { return false }
            guard let chunk, !chunk.isEmpty else { break }
            do { try output.write(contentsOf: chunk) } catch { return false }
        }
        return true
    }

    /// 设置页里 iCloud 卡片下的状态行。
    private func iCloudStatusText() -> String {
        guard let at = store.settings.lastICloudBackupAt else { return "还没有上传过" }
        let formatter = DateFormatter()
        if Calendar.current.isDateInToday(at) {
            formatter.dateFormat = "'今天' HH:mm"
        } else {
            formatter.dateFormat = "M月d日 HH:mm"
        }
        return "上次备份：\(formatter.string(from: at)) · \(store.settings.lastICloudBackupNoteCount) 条便签已同步"
    }

    /// 设置页里备份那一节的自动备份状态行。
    private func autoBackupStatusText() -> String {
        guard let at = store.settings.lastAutoBackupAt else { return "还没有自动备份过" }
        let formatter = DateFormatter()
        if Calendar.current.isDateInToday(at) {
            formatter.dateFormat = "'今天' HH:mm"
        } else {
            formatter.dateFormat = "M月d日 HH:mm"
        }
        return "上次自动备份：\(formatter.string(from: at)) · \(store.settings.lastAutoBackupNoteCount) 条便签"
    }
}

// MARK: - 系统文件选择器（导入 / 上传），直接走 UIKit 弹
/// 设置页本身就是一个 sheet，再用 SwiftUI 的 .sheet / .fileImporter 从里面
/// 弹 UIDocumentPickerViewController，在真机上时灵时不灵：导入点了没反应，
/// 上传也弹不出来（.fileImporter 和 sheet 装着的 UIKit 选择器都试过）。
/// 改成直接找到最顶上的 view controller，用 UIKit 弹选择器，绕开 SwiftUI
/// 的弹层，稳得多。导入选完整备份包（.zip）或旧 .json 备份，
/// 上传把完整备份包存到用户选的位置（固定名，替换上一个）。
final class DocumentPickerPresenter: NSObject, ObservableObject, UIDocumentPickerDelegate {
    private enum Mode { case importing, exporting }
    private var mode: Mode = .importing
    /// 导入选好文件回 URL，取消回 nil。
    var onImportPicked: ((URL?) -> Void)?
    /// 上传选好位置回目的文件 URL（没选回 nil）。
    var onExportPicked: (([URL]?) -> Void)?

    func presentImport() {
        mode = .importing
        // asCopy: true——让系统先把选中的文件拷一份到 App 能直接读的临时位置
        // 再回调。以前不拷，点 iCloud 云盘里还没下载到本机的文件时，
        // 系统只在后台慢慢下载，点上去半天没反应、也不回调，恢复就卡住了；
        // 拷一份就由系统负责先下载好再回，点一下就能恢复。
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.zip, .json], asCopy: true)
        picker.delegate = self
        present(picker)
    }

    func presentExport(url: URL) {
        mode = .exporting
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = self
        present(picker)
    }

    private func present(_ picker: UIDocumentPickerViewController) {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let window = scene.windows.first(where: { $0.isKeyWindow }),
              var top = window.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        top.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if mode == .importing { onImportPicked?(urls.first) } else { onExportPicked?(urls) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        if mode == .importing { onImportPicked?(nil) } else { onExportPicked?(nil) }
    }
}

// Kept for compatibility with older references.
typealias GroupManagerView = SettingsView

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("关于") {
                    Text("手写便签 Modern — v1 免费版")
                    Text("手写便签，分组整理，本地保存。所有数据只保存在这台设备上，不上传服务器。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Section("数据") {
                    Text("便签、分组和手写笔迹保存在本机 Documents/StickiesModern/。删除应用会删除这些数据，请自行备份。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("关于")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
