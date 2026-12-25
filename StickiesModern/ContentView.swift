import SwiftUI
import AudioToolbox

/// Home (StickiesViewController in the original):
/// top bar = gear (settings) left, title 便签 centre, 选择 + + right.
/// Main area = grid of note thumbnails for ONE selected group only.
/// Bottom = horizontally scrollable group selector, in the original's
/// group order. Long-press a note to move it / move it to trash.
///
/// The "删除" group IS the trash: it shows trashed notes (with their
/// original group and deletion time), which can be restored or
/// permanently deleted. Deleting a note never deletes it outright —
/// it goes to the trash first. Tap 选择 to batch-select notes and
/// move several to the trash at once (or restore / permanently delete
/// several from the trash).
struct ContentView: View {
    @EnvironmentObject private var store: NoteStore
    @EnvironmentObject private var premiumGate: PremiumGate

    @State private var selectedGroupName: String?
    @State private var showSettings = false
    @State private var noteToMove: StickyNote?
    @State private var selectMode = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var trashItem: TrashedNote?
    @State private var showEmptyTrashConfirm = false
    @State private var showBatchDeleteConfirm = false
    @State private var navPath = NavigationPath() // 点 + 直接进写字页用的导航栈
    // 首页分组长按管理：正在改名的分组、改名输入框、正在删的分组、提示信息。
    @State private var groupToRename: StickyGroup?
    @State private var renameText = ""
    @State private var groupToDelete: StickyGroup?
    @State private var groupAlertMessage: String?

    private var selectedGroup: String {
        selectedGroupName ?? store.groups.first?.name ?? "待办事项"
    }

    private var isTrashView: Bool { selectedGroup == "删除" }

    private var visibleNotes: [StickyNote] {
        isTrashView ? [] : store.notes(inGroupNamed: selectedGroup)
    }

    private var visibleTrash: [TrashedNote] {
        store.trash.sorted { $0.deletedAt > $1.deletedAt }
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            VStack(spacing: 0) {
                // B 风格底色：整页暖米白，卡片和按钮是白底。
                // Top bar: gear left, title centre, 选择 / + right.
                // B 风格：三个钮是一套的——白底圆角软底、绿色。选择是小圆片，
                // 齿轮和加号是圆形钮，大小、阴影都一样。
                HStack {
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .frame(width: 36, height: 36)
                    .background(StyleB.card)
                    .clipShape(Circle())
                    .shadow(color: .black.opacity(0.08), radius: 4, x: 0, y: 2)
                    .foregroundStyle(StyleB.greenDark)
                    Spacer()
                    Text("便签")
                        .font(.largeTitle.bold())
                    Spacer()
                    Button(selectMode ? "取消" : "选择") {
                        selectMode.toggle()
                        selectedIDs.removeAll()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(StyleB.greenDark)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(StyleB.card)
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.08), radius: 4, x: 0, y: 2)
                    Button {
                        // 点 + 直接新建并进写字页，不用先在首页点一次卡片。
                        let note = store.addNote(toGroupNamed: selectedGroup)
                        navPath.append(note)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    .frame(width: 36, height: 36)
                    .background(StyleB.card)
                    .clipShape(Circle())
                    .shadow(color: .black.opacity(0.08), radius: 4, x: 0, y: 2)
                    .foregroundStyle(StyleB.greenDark)
                    .disabled(selectMode || isTrashView)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)

                // Trash header: count + empty trash.
                if isTrashView && !visibleTrash.isEmpty {
                    HStack {
                        Text("回收站里有 \(visibleTrash.count) 张便签")
                            .font(.subheadline)
                        Spacer()
                        Button("清空回收站", role: .destructive) {
                            showEmptyTrashConfirm = true
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                }

                // Grid for the selected group only (or the trash).
                if isTrashView {
                    if visibleTrash.isEmpty {
                        Spacer()
                        Text("回收站是空的，删掉的便签会先来这里，可以恢复。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding()
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                                ForEach(visibleTrash) { item in
                                    trashCard(item)
                                }
                            }
                            .padding()
                        }
                    }
                } else if visibleNotes.isEmpty {
                    Spacer()
                    Text("这个分组还没有便签，点右上角 ＋ 写一张。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding()
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                            ForEach(visibleNotes) { note in
                                noteCard(note)
                            }
                        }
                        .padding()
                    }
                }

                // Batch action bar (only in select mode): B 风格浮起的圆角操作条，
                // 移到回收站是红色药丸钮。
                if selectMode {
                    HStack {
                        Text(selectedIDs.isEmpty ? "未选便签" : "已选 \(selectedIDs.count) 张")
                            .font(.subheadline.bold())
                        Spacer()
                        if isTrashView {
                            Button("恢复") { restoreSelected() }
                                .font(.subheadline.bold())
                                .foregroundStyle(StyleB.greenDark)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(StyleB.chipFill)
                                .clipShape(Capsule())
                            Button("彻底删除", role: .destructive) {
                                showBatchDeleteConfirm = true
                            }
                            .font(.subheadline.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(StyleB.red)
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                        } else {
                            Button("移到回收站") { moveSelectedToTrash() }
                                .font(.subheadline.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(StyleB.red)
                                .foregroundStyle(.white)
                                .clipShape(Capsule())
                        }
                        Button("取消") {
                            selectMode = false
                            selectedIDs.removeAll()
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(StyleB.card)
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                    .shadow(color: .black.opacity(0.10), radius: 10, x: 0, y: 4)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    .confirmationDialog("彻底删除选中的 \(selectedIDs.count) 张便签？", isPresented: $showBatchDeleteConfirm, titleVisibility: .visible) {
                        Button("彻底删除", role: .destructive) { deleteSelectedPermanently() }
                        Button("取消", role: .cancel) {}
                    }
                }

                // Bottom: horizontally scrollable group selector.
                // B 风格药丸：选中的是绿色填充 + 白字，没选中的是白底卡片。
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.groups) { group in
                            Button(group.name) {
                                selectedGroupName = group.name
                                selectMode = false
                                selectedIDs.removeAll()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(selectedGroup == group.name ? StyleB.green : StyleB.card)
                            .foregroundStyle(selectedGroup == group.name ? Color.white : Color.primary)
                            .clipShape(Capsule())
                            .shadow(color: .black.opacity(0.06), radius: 3, x: 0, y: 1)
                            // 长按分组就能管它：重命名、删除、上移、下移。
                            // “删除”（回收站）是系统分组，长按不给菜单，不能改名、不能删。
                            .contextMenu {
                                if group.name != "删除" {
                                    Button("重命名") {
                                        groupToRename = group
                                        renameText = group.name
                                    }
                                    Button("删除", role: .destructive) {
                                        groupToDelete = group
                                    }
                                    Divider()
                                    Button("上移") { moveGroup(group, by: -1) }
                                        .disabled(isFirstGroup(group))
                                    Button("下移") { moveGroup(group, by: 1) }
                                        .disabled(isLastGroup(group))
                                }
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                }
            }
            .background(StyleB.background)
            .navigationDestination(for: StickyNote.self) { note in
                NoteEditorView(note: note)
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
                    .environmentObject(store)
                    .environmentObject(premiumGate)
            }
            .sheet(item: $noteToMove) { note in
                MoveNoteSheet(note: note) { noteToMove = nil }
            }
            .sheet(item: $trashItem) { item in
                TrashNoteSheet(item: item)
                    .environmentObject(store)
            }
            .alert("清空回收站？", isPresented: $showEmptyTrashConfirm) {
                Button("取消", role: .cancel) {}
                Button("清空", role: .destructive) { store.emptyTrash() }
            } message: {
                Text("里面的便签将全部彻底删除，无法恢复。")
            }
            // 首页分组长按菜单：重命名（带输入框）、删除确认、提示信息。
            .alert("重命名分组", isPresented: Binding(
                get: { groupToRename != nil },
                set: { if !$0 { groupToRename = nil } }
            )) {
                TextField("分组名称", text: $renameText)
                Button("取消", role: .cancel) {}
                Button("确定") {
                    guard let group = groupToRename else { return }
                    let oldName = group.name
                    if let error = store.renameGroup(group, to: renameText) {
                        groupAlertMessage = error
                    } else if selectedGroupName == oldName {
                        // 正在看的分组改了名，跟过去，别丢了选中态。
                        selectedGroupName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    groupToRename = nil
                }
            } message: {
                Text("给这个分组起个新名字。")
            }
            .alert("删除分组？", isPresented: Binding(
                get: { groupToDelete != nil },
                set: { if !$0 { groupToDelete = nil } }
            )) {
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) {
                    guard let group = groupToDelete else { return }
                    if let error = store.deleteGroup(group) {
                        groupAlertMessage = error
                    } else if selectedGroupName == group.name {
                        selectedGroupName = store.groups.first?.name
                    }
                    groupToDelete = nil
                }
            } message: {
                Text("分组里的便签要先移走或删除，才能删除这个分组。")
            }
            .alert("提示", isPresented: Binding(
                get: { groupAlertMessage != nil },
                set: { if !$0 { groupAlertMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(groupAlertMessage ?? "")
            }
            .onAppear {
                if selectedGroupName == nil { selectedGroupName = store.groups.first?.name }
            }
        }
    }

    // MARK: - Group management (long-press a group chip on home)

    /// 首页分组长按菜单里的“上移 / 下移”：把分组往前或往后挪一位。
    /// moveGroup 的 toOffset 是按原数组算的：上移一位传 idx-1，下移一位传 idx+2。
    private func moveGroup(_ group: StickyGroup, by offset: Int) {
        guard let idx = store.groups.firstIndex(where: { $0.id == group.id }) else { return }
        let to = offset < 0 ? idx - 1 : idx + 2
        guard to >= 0, to <= store.groups.count else { return }
        store.moveGroup(from: IndexSet(integer: idx), to: to)
    }

    private func isFirstGroup(_ group: StickyGroup) -> Bool {
        store.groups.first?.id == group.id
    }

    private func isLastGroup(_ group: StickyGroup) -> Bool {
        store.groups.last?.id == group.id
    }

    // MARK: - Cards

    private func cardContent(_ note: StickyNote, selected: Bool, showDelete: Bool = true) -> some View {
        NoteThumbnailView(note: note)
            .overlay(alignment: .topTrailing) {
                if selectMode {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .padding(8)
                } else if showDelete {
                    // 每张卡片右上角一个小删除叉：点一下进回收站（还能恢复），
                    // 不用再长按。选择模式下这个位置是选择圈，不冲突。
                    Button { deleteNoteFromHome(note) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(StyleB.red)
                            .frame(width: 22, height: 22)
                            .background(Color.white)
                            .clipShape(Circle())
                            .shadow(color: .black.opacity(0.15), radius: 2, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                }
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: StyleB.cardRadius)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
    }

    /// 卡片上的删除叉：移到回收站 + 删除音效（提示音开关控制）。
    private func deleteNoteFromHome(_ note: StickyNote) {
        store.moveToTrash(note)
        playDeleteSound()
    }

    /// 删除音效：短促的嗖声（提示音关了就不响）。
    private func playDeleteSound() {
        guard store.settings.warningTone else { return }
        AudioServicesPlaySystemSound(1001)
    }

    private func noteCard(_ note: StickyNote) -> some View {
        Group {
            if selectMode {
                Button { toggleSelect(note.id) } label: {
                    cardContent(note, selected: selectedIDs.contains(note.id))
                }
                .buttonStyle(.plain)
            } else {
                NavigationLink(value: note) {
                    cardContent(note, selected: false)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("移动到…") { noteToMove = note }
                    Button(role: .destructive) { deleteNoteFromHome(note) } label: {
                        Label("移到回收站", systemImage: "trash")
                    }
                }
            }
        }
    }

    private func trashCard(_ item: TrashedNote) -> some View {
        Button {
            if selectMode { toggleSelect(item.note.id) } else { trashItem = item }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                cardContent(item.note, selected: selectedIDs.contains(item.note.id), showDelete: false)
                Text("原分组：\(item.fromGroup)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(item.deletedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Batch selection

    private func toggleSelect(_ id: UUID) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }

    private func moveSelectedToTrash() {
        let n = store.moveToTrash(ids: selectedIDs)
        if n > 0 { playDeleteSound() }
        selectMode = false
        selectedIDs.removeAll()
    }

    private func restoreSelected() {
        store.restoreFromTrash(ids: selectedIDs)
        selectMode = false
        selectedIDs.removeAll()
    }

    private func deleteSelectedPermanently() {
        store.deletePermanently(ids: selectedIDs)
        selectMode = false
        selectedIDs.removeAll()
    }
}

// MARK: - Trash item sheet (restore / permanently delete one note)

struct TrashNoteSheet: View {
    @EnvironmentObject private var store: NoteStore
    @Environment(\.dismiss) private var dismiss
    let item: TrashedNote

    @State private var showDeleteConfirm = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                NoteThumbnailView(note: item.note)
                Text("原分组：\(item.fromGroup)")
                Text("删除时间：\(item.deletedAt.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(.secondary)
                Button("恢复这张便签") {
                    store.restoreFromTrash(noteID: item.note.id)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                Button("彻底删除", role: .destructive) { showDeleteConfirm = true }
                    .buttonStyle(.bordered)
                Spacer()
            }
            .padding()
            .navigationTitle("回收站里的便签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .alert("彻底删除这张便签？", isPresented: $showDeleteConfirm) {
                Button("取消", role: .cancel) {}
                Button("彻底删除", role: .destructive) {
                    store.deletePermanently(noteID: item.note.id)
                    dismiss()
                }
            } message: {
                Text("删除后无法恢复。")
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Thumbnail

/// Home card: fixed size (220:168, like the web version), content in
/// reading order filling the card. The renderer stops placing
/// characters once the next row would not fit, so a short note shows
/// fully and a long note shows only the first part that fits; the card
/// never grows taller, so the two-column grid stays aligned. Drawing
/// is at device scale, so it stays sharp on 3x screens. The meta row
/// below the image shows the last-modified date and, if set, the
/// reminder (same as the web card).
struct NoteThumbnailView: View {
    let note: StickyNote

    private var thumbnail: UIImage? {
        // 300 宽、229 高 = 220:168 的比例；minHeight 和 maxHeight 一样，
        // 图片永远是这个固定尺寸，短便签不会留大片空白，长便签只画前面装得下的部分
        guard let data = NotePageImageRenderer.pngData(note: note, width: 300, minHeight: 229, maxHeight: 229) else { return nil }
        return UIImage(data: data)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    note.color.color
                }
                if note.reminderDate != nil {
                    Image(systemName: "bell.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
            }
            .aspectRatio(220.0 / 168.0, contentMode: .fit)
            .clipped()
            HStack {
                Text(note.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if let date = note.reminderDate {
                    Text("🔔 \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
        .background(StyleB.card)
        .clipShape(RoundedRectangle(cornerRadius: StyleB.cardRadius))
        .shadow(color: .black.opacity(0.10), radius: 10, x: 0, y: 4)
    }
}

// MARK: - Move note sheet

struct MoveNoteSheet: View {
    @EnvironmentObject private var store: NoteStore
    @Environment(\.dismiss) private var dismiss
    let note: StickyNote
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            // "删除" is the trash, not a real group — it is not a move target.
            List(store.groups.filter { $0.name != "删除" }) { group in
                Button(group.name) {
                    store.moveNote(note, toGroupNamed: group.name)
                    onDone()
                    dismiss()
                }
            }
            .navigationTitle("移动到分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onDone(); dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
