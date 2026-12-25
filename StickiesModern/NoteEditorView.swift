import SwiftUI
import UIKit
import PencilKit
import PhotosUI
import AVFoundation
import AVKit
import Speech
import AudioToolbox
import UniformTypeIdentifiers
import CoreLocation

/// Editor (StickyViewController + HWPageView + HWBoardView in the original).
///
/// Top: the note page — characters in reading flow (left-to-right,
/// top-to-bottom, wrapping, scaled by fontSize). Tap a character to
/// place the cursor after it. The page area is large (min. 360 pt) so
/// more of the note is visible above the board.
/// Bottom: the handwriting board — one character at a time, single or
/// dual board (two independent PencilKit boards side by side, each
/// committing its own character). When the user stops writing
/// (auto-complete timer from Settings, default 0.7 s; off means the
/// character commits when going back), the board's strokes become one
/// HWChar, inserted at the cursor, and the board clears. The previous
/// 1–2 characters are shown next to the board as previews.
/// Board actions are icons only: delete (⌫, deletes the character
/// before the cursor, with an undo stack to restore it), restore (↩),
/// space, newline. There is no 完成 button — going back saves directly.
/// No box is drawn around any character; only the blinking cursor shows.
/// 取一次当前位置（CoreLocation）：先拿经纬度，调用方再用 CLGeocoder 反编码。
/// 权限被拒时走失败回调（nil），不静默失败。
private final class LocationFetcher: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var completion: ((CLLocation?) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest // 插入地点要精确坐标，用最高精度
    }

    func fetch(completion: @escaping (CLLocation?) -> Void) {
        self.completion = completion
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
            // 等系统弹窗结果：locationManagerDidChangeAuthorization 里会再 requestLocation
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        default:
            completion(nil)
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        completion?(locations.last)
        completion = nil
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        completion?(nil)
        completion = nil
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            if completion != nil { manager.requestLocation() }
        case .denied, .restricted:
            completion?(nil)
            completion = nil
        default:
            break
        }
    }
}

/// v17：上屏等号算式分词——数字 / 运算符 / 量词标签（带量纲：长度
/// 指数 l、钱指数 m）/ 其他（等号等，截断算式）。
private enum CalcUploadToken {
    case number(Double)
    case op(Character)
    case word(l: Int, m: Int)
    case other
}

/// v17：便签横线——一行淡虚线，横贯整行宽。
private struct DashedLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

struct NoteEditorView: View {
    @EnvironmentObject private var store: NoteStore
    @EnvironmentObject private var premiumGate: PremiumGate
    @Environment(\.dismiss) private var dismiss

    let note: StickyNote

    @State private var chars: [HWChar] = []
    @State private var snapshot: StickyNote?
    @State private var isNewNote = false
    @State private var cursorIndex = 0
    @State private var dirty = false

    @State private var boardDrawingA = PKDrawing()
    @State private var boardDrawingB = PKDrawing()
    @State private var penStyle: PenStyle = .pen
    @State private var penColor: Color = .black
    // 粗细档位存在设置里（store.settings.penLevel），调一次就一直是那个粗细；
    // 以前是编辑页的 @State，一退出就回到默认 4，调到最粗也没用。
    @State private var isEraser = false
    @State private var boardVisible = true
    @State private var showRuledLines = false // v17：当前便签横线开关（存 UserDefaults，按便签 id 记；v18 起备份会带上）
    @State private var isFullscreen = false
    @State private var dualBoard = false // 单板 / 双板（本页内有效）
    @State private var deletedStack: [(char: HWChar, index: Int)] = [] // 只针对删字的撤销栈

    // MARK: - 悬浮计算器（v8 加的，只是一个浮在便签页上的工具，不存进便签数据）
    // v9：钮改成深绿实底白字的“计算器”小药丸（分界线那一排右端）；面板
    // 改挂到最外层 VStack，浮在所有内容上面，约 200×250pt，可拖动、
    // × 关闭；分享图只画 chars，计算器天然不进图。
    @State private var calcVisible = false // 计算器卡片是不是打开着
    @State private var calcOffset = CGSize.zero // 拖动后的偏移（相对右上角初始位置）
    @State private var calcDragBase = CGSize.zero // 本次拖动开始时的偏移，用来累加
    @State private var calcDisplay = "0" // 显示区：当前输入的数字 / 算出的结果 / 出错提示
    @State private var calcExpression = "" // 显示区小字：正在算的算式，比如 12+
    @State private var calcAccumulator: Double? // 已算好的左操作数（等号 / 下一个运算符时用）
    @State private var calcPendingOp: String? // 待算的运算符：+ − × ÷ 之一
    @State private var calcTypingNew = true // 下一个数字是不是新起一个数（刚按完运算符 / 等号后就是）
    @State private var calcError = false // 出错状态（比如除以 0）：显示提示，按数字 / C 恢复
    @State private var calcUploadMode = false // v13：计算器“上屏”模式是否点亮（点亮后数字键不再算数，点哪个数字就上哪个）
    @State private var calcUploadGroupId: UUID? // v13：本次点亮期间上屏的一组数字/量词共用的 voiceGroupId，一个框
    @State private var calcUploadText = "" // v13：本次点亮期间已上屏的内容拼起来，显示区点亮时显示它

    @State private var showPhotoPicker = false // 从相册选照片或视频
    @State private var photoItem: PhotosPickerItem?
    @State private var showCamera = false // 拍照或录像（系统相机）
    @State private var viewerChar: HWChar? // 点图片 / 视频 / 画板字块后放大看 / 播放
    @State private var showBoardSheet = false // 插入画板

    @State private var audioRecorder: AVAudioRecorder? // 录音机
    @State private var audioPlayer: AVAudioPlayer? // 录音播放器
    @State private var playingAudioId: UUID? // 正在播的录音字
    @State private var playingSeconds = 0 // 正在播的录音已经播了几秒（字块上走动的秒数）
    @State private var playingTask: Task<Void, Never>?
    @State private var isRecording = false
    @State private var recordingSeconds = 0
    @State private var recordingTask: Task<Void, Never>?
    @State private var showMicDeniedAlert = false // 麦克风权限被拒
    @State private var showSpeechDeniedAlert = false // 语音识别权限被拒（语音输入用）
    @StateObject private var locationFetcher = LocationFetcher() // 取当前位置
    @State private var showLocationDeniedAlert = false // 定位权限被拒
    @State private var showLocationNoCoordsAlert = false // 地点字没有保存坐标，点它导航不了
    @State private var showLocationInaccurateAlert = false // 定位误差太大
    @State private var locationInaccuracyText = ""

    @State private var showReminder = false
    @State private var reminderEnabled = false
    @State private var reminderDate = Date().addingTimeInterval(3600)
    @State private var autoCompleteTaskA: Task<Void, Never>? // 左板（单板就是这块板）的自动完成定时器
    @State private var autoCompleteTaskB: Task<Void, Never>? // 右板的自动完成定时器
    @State private var penDownA = false // 左板（单板就是这块板）上笔是不是还按着
    @State private var penDownB = false // 右板上笔是不是还按着

    // MARK: - 语音输入（按住说话，松手结束；转文字，不存录音）
    // 和 🎙️ 录音是两个功能：录音存音频文件、最长 120 秒、点一下回放；
    // 语音输入只出电子字，不生成 audio 字、不存音频文件。
    @State private var isVoiceInputting = false // 正在按住说话
    @State private var voicePressHeld = false // 手指还在语音输入按钮上按着
    @State private var voicePressed = false // 手指正按在语音键上（不管识别是否已开始）：一按上去按钮就变红，让用户看得到按到了
    @State private var voiceRipple = false // 波纹动画开关：波纹出现时置真，触发扩散动画；松手消失时置假
    @State private var voiceBarsOn = false // 浮动“正在听”指示里声波竖条的跳动开关：出现时置真，消失时置假
    @State private var voiceStatusText: String? // 不打断说话的状态提示（没网 / 引擎失败等），显示在工具栏中间
    @State private var showVoiceUnavailableAlert = false // 语音识别不可用（recognizer 为 nil / isAvailable 为 false）
    @State private var voiceUnavailableMessage = ""
    // 语音权限预申请只做一次：进编辑器第一次就申请，系统只会弹一次框；
    // 之后再进编辑器直接读 authorizationStatus，不再重复申请。
    private static var voicePermissionPreRequested = false
    @State private var voiceEngine = AVAudioEngine()
    @State private var voiceRequest: SFSpeechAudioBufferRecognitionRequest?
    @State private var voiceTask: SFSpeechRecognitionTask?
    @State private var voiceBaseIndex = 0 // 本次按住说话开始时，光标的位置
    @State private var voiceGroupId: UUID? // 本次按住说话的分组 id：这次说完的整句话共用一个，松手下次再说换新的
    @State private var voiceInsertedCount = 0 // 本次按住说话已插进便签的电子字数
    @State private var voiceStarting = false // 正在等权限回调、还没真正开始听

    private var tileSize: CGFloat { 30 * CGFloat(fontSize / 0.75) } // user: want 11-12 chars per line
    private var groupName: String { store.notes.first { $0.id == note.id }?.groupName ?? note.groupName }
    private var noteColor: NoteColor { store.notes.first { $0.id == note.id }?.color ?? note.color }
    private var fontSize: Double { store.notes.first { $0.id == note.id }?.fontSize ?? note.fontSize }
    var body: some View {
        VStack(spacing: 0) {
            if !isFullscreen {
                editorToolbar
            }

            // ---- Note page (top, made taller so more of the note shows) ----
            // 边距修过：横向 padding 放在 GeometryReader 外面，proxy.size.width
            // 就是真正能用的宽度，pageRows 不会算宽 32pt，第一字不会被挤到屏幕外。
            GeometryReader { proxy in
                // v16：打开便签直接跳到底（最后一个字的位置），不用自己往下滑。
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ZStack(alignment: .topLeading) {
                                noteColor.color
                                pageRows(width: proxy.size.width - 28)
                                    .padding(14)
                            }
                            // v16：内容底部锚点，打开时 scrollTo 这里
                            Color.clear
                                .frame(height: 1)
                                .id("notePageBottom")
                        }
                    }
                    .background(noteColor.color)
                    .clipShape(RoundedRectangle(cornerRadius: StyleB.cardRadius))
                    .shadow(color: .black.opacity(0.10), radius: 10, x: 0, y: 4)
                    .onAppear {
                        // onAppear 时 chars 可能还没装好、布局还没完成，
                        // 推到下一轮 runloop 再跳，不要动画、直接跳，保证准。
                        DispatchQueue.main.async {
                            scrollProxy.scrollTo("notePageBottom", anchor: .bottom)
                        }
                    }
                }
            }
            .frame(minHeight: 360)
            .padding(.horizontal, 16)
            .padding(.top, 8)

            if !isFullscreen {
                // ---- Handwriting board (bottom) ----
                // v13：只藏写字板画布本身；分界线那排（带计算器图标）和
                // 工具栏卡片一直显示，板子隐藏时便签页往下放大到工具栏上面。
                VStack(spacing: 8) {
                    boardDividerRow
                    if boardVisible {
                        boardCanvasArea
                    }
                    boardToolbarCard
                }
                .background(StyleB.background)
            }
        }
        .background(StyleB.background)
        .overlay(alignment: .topTrailing) {
            // 全屏时右上角浮一个“✕ 退出全屏”按钮（和网页版一样），
            // 不然全屏了只能点返回退出整张便签，回不到编辑器
            if isFullscreen {
                Button("✕ 退出全屏") { isFullscreen = false }
                    .font(.subheadline.bold())
                    .foregroundStyle(StyleB.greenDark)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(StyleB.card)
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.10), radius: 6, x: 0, y: 2)
                    .padding([.top, .trailing], 12)
            }
        }
        .overlay(alignment: .topTrailing) {
            // v9：计算器面板改挂到编辑器最外层 VStack（v8 挂在便签页的
            // GeometryReader 上，层级不保险，出来时也不显眼）。现在它浮在
            // 所有内容上面、不被裁。面板本身的 × 关闭、拖动、按键逻辑不动，
            // 大小 v10 改成约 220×300pt。只是覆盖层，分享渲染只画 chars，
            // 不会进分享图。
            // v13：面板出现/消失不要淡入淡出、立即出现消失——v12 的
            // .transition(.opacity) + .animation(..., value: calcVisible)
            // 会在按键改 calcDisplay 时跟着闪。这里不再挂任何 animation。
            if calcVisible {
                calculatorPanel
                    .offset(calcOffset)
                    .padding(.top, 10)
                    .padding(.trailing, 10)
                    .zIndex(100)
            }
        }
        .navigationTitle(groupName)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { onBack() } label: { Image(systemName: "chevron.left") }
            }
        }
        .onAppear {
            chars = note.chars
            snapshot = note
            cursorIndex = note.chars.count
            loadRuledLinesSetting() // v17：读当前便签的横线开关（UserDefaults）
            deletedStack = []
            reminderEnabled = note.reminderDate != nil
            if let date = note.reminderDate { reminderDate = date }
            // 语音权限预申请：进编辑器就申请一次语音识别 + 麦克风，系统只弹一次；
            // 按住语音键时权限已经定了，直接开始听，不用再等双重异步回调。
            // 上一版是按住时才申请，手指等不及先松开就永远开始不了，还连权限框都不弹。
            requestVoicePermissionsIfNeeded()
        }
        // 自动完成定时器：只在笔抬起后排。画是经 DispatchQueue.main.async
        // 回传的，抬笔那一刻 boardDrawing 可能还没拿到最后一笔，所以
        // onPenDownChanged（抬笔）会先试排一次，画到齐时 onChange 再重排一次；
        // 笔还按着的时候 onChange 只取消、不排，写到一半绝不上屏。
        .onChange(of: boardDrawingA) { _ in
            if penDownA {
                autoCompleteTaskA?.cancel()
                maybeCommitPreviousChars(which: 0)
            }
            else { scheduleAutoComplete(which: 0) }
        }
        .onChange(of: boardDrawingB) { _ in
            if penDownB {
                autoCompleteTaskB?.cancel()
                maybeCommitPreviousChars(which: 1)
            }
            else { scheduleAutoComplete(which: 1) }
        }
        .sheet(isPresented: $showReminder) {
            ReminderView(
                enabled: $reminderEnabled,
                date: $reminderDate,
                onApply: {
                    store.updateReminder(note, to: reminderEnabled ? reminderDate : nil)
                }
            )
            .presentationDetents([.medium])
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .any(of: [.images, .videos]))
        .onChange(of: photoItem) { newItem in insertMediaItem(newItem) }
        .sheet(isPresented: $showCamera) {
            CameraPickerView { result in
                showCamera = false
                if let result { insertCameraResult(result) }
            }
        }
        .sheet(isPresented: $showBoardSheet) {
            BoardInsertView { drawing, bgHex in
                showBoardSheet = false
                let char = HWChar.board(drawing: drawing, bgHex: bgHex)
                chars.insert(char, at: min(cursorIndex, chars.count))
                cursorIndex += 1; dirty = true
            }
        }
        .sheet(item: $viewerChar) { char in
            MediaViewerView(char: char)
        }
        .alert("麦克风权限被拒了", isPresented: $showMicDeniedAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请在系统设置里允许本应用使用麦克风，再试一次。")
        }
        .alert("语音识别权限被拒了", isPresented: $showSpeechDeniedAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请在系统设置里允许本应用使用语音识别，再按住语音输入按钮试一次。")
        }
        .alert("语音识别不可用", isPresented: $showVoiceUnavailableAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text(voiceUnavailableMessage)
        }
        .alert("定位权限被拒了", isPresented: $showLocationDeniedAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请在系统设置里允许本应用使用定位，再试一次。")
        }
        .alert("这个地点没有保存坐标", isPresented: $showLocationNoCoordsAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text("重新插一次就能导航。")
        }
        .alert("定位不太准", isPresented: $showLocationInaccurateAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text(locationInaccuracyText)
        }
    }

    // MARK: - Toolbar (colour / font size / group / reminder / share / board / fullscreen)

    // 顶栏：7 个动作各装一个药丸框（B 风格），一排刚好放得下，不用横着滑——
    // 以前是横滑的，滑过之后第一项会被切掉一半。字小一点（12pt），间距 6。
    private var editorToolbar: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(NoteColor.palette) { c in
                    Button(c.name) { store.updateNoteColor(note, to: c) }
                }
                // v17：横线开关，只对当前便签生效，开着时带勾；点一下
                // 开/关，状态存 UserDefaults（按便签 id 记，备份会带上）。
                Divider()
                Button {
                    toggleRuledLines()
                } label: {
                    if showRuledLines {
                        Label("横线", systemImage: "checkmark")
                    } else {
                        Text("横线")
                    }
                }
            } label: {
                topPillLabel("颜色")
            }
            Menu {
                Button("小") { store.updateNoteFontSize(note, to: 0.6) }
                Button("中") { store.updateNoteFontSize(note, to: 0.75) }
                Button("大") { store.updateNoteFontSize(note, to: 1.0) }
            } label: {
                topPillLabel("字号")
            }
            Menu {
                // “删除”是回收站，不能移过去（和网页版的移动弹窗一样，不列出来）
                ForEach(store.groups.filter { $0.name != "删除" }) { group in
                    Button(group.name) { store.moveNote(note, toGroupNamed: group.name) }
                }
            } label: {
                topPillLabel("分组")
            }
            Button { showReminder = true } label: { topPillLabel("提醒") }
            Button { shareNote() } label: { topPillLabel("分享") }
            Button { boardVisible.toggle() } label: {
                topPillLabel(boardVisible ? "隐藏手写板" : "显示手写板")
            }
            Button { isFullscreen = true } label: { topPillLabel("全屏") }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    /// 顶栏药丸框：白底 + 柔和阴影 + 绿字，和首页的选择钮是一套。
    private func topPillLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(StyleB.greenDark)
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .background(StyleB.card)
            .clipShape(Capsule())
            .shadow(color: .black.opacity(0.08), radius: 3, x: 0, y: 1)
    }

    // MARK: - 横线开关（v17，只对当前便签生效）

    /// 横线状态存 UserDefaults（一个字符串数组，存开着横线的便签
    /// UUID），不动便签模型；v18 起备份会带上它，恢复时一起回来。
    /// key 的定义在 NoteStore（备份导出/恢复共用），这里只引用。
    private func loadRuledLinesSetting() {
        let ids = UserDefaults.standard.stringArray(forKey: NoteStore.ruledLinesNoteIDsKey) ?? []
        showRuledLines = ids.contains(note.id.uuidString)
    }

    private func toggleRuledLines() {
        showRuledLines.toggle()
        var ids = UserDefaults.standard.stringArray(forKey: NoteStore.ruledLinesNoteIDsKey) ?? []
        if showRuledLines {
            if !ids.contains(note.id.uuidString) { ids.append(note.id.uuidString) }
        } else {
            ids.removeAll { $0 == note.id.uuidString }
        }
        UserDefaults.standard.set(ids, forKey: NoteStore.ruledLinesNoteIDsKey)
    }

    // MARK: - Note page: characters in reading flow

    private enum PageItem: Hashable {
        case char(Int)
        case cursor
        /// 一次按住说话说完的整句话（同一 voiceGroupId、连续的一段 typed 字），
        /// 渲染时共用一个框；太长时按行拆成多个 chunk，每行一段框。
        case voiceGroup([Int])
    }

    /// v12：typed 小字按字算宽（pt），和分享渲染共用同一张字宽表
    ///（PencilKitCanvas.swift 的 typedGlyphWidthFactor）。
    private func typedWidth(of text: String, tile: CGFloat) -> CGFloat {
        text.reduce(0) { $0 + typedGlyphWidthFactor($1) * tile }
    }

    private func pageRows(width: CGFloat) -> some View {
        let tile = tileSize
        var rows: [[PageItem]] = [[]]
        var x: CGFloat = 0
        func place(_ item: PageItem, width w: CGFloat) {
            if x + w > width, !rows.last!.isEmpty {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append(item)
            x += w + 2
        }
        var index = 0
        while index < chars.count {
            if index == cursorIndex { place(.cursor, width: 2) }
            let char = chars[index]
            if char.type == .typed, let gid = char.voiceGroupId {
                // 同一分组连续的一段：收成一个 run；光标落在 run 中间就
                // 在光标处劈成两段，中间插光标；太长就按行宽拆成多段，
                // 每段一行一个框接着排，不把一行撑爆。
                var run: [Int] = []
                var j = index
                while j < chars.count, chars[j].type == .typed, chars[j].voiceGroupId == gid {
                    run.append(j); j += 1
                }
                var segments: [[Int]] = [run]
                if cursorIndex > index, cursorIndex < j {
                    let cut = cursorIndex - index
                    segments = [Array(run[0..<cut]), Array(run[cut...])]
                }
                for (si, seg) in segments.enumerated() {
                    if si == 1 { place(.cursor, width: 2) }
                    var rest = seg
                    while !rest.isEmpty {
                        let w = rest.reduce(0) { $0 + typedWidth(of: chars[$1].text ?? "", tile: tile) }
                        if x + w <= width {
                            place(.voiceGroup(rest), width: w)
                            rest = []
                        } else {
                            // 行首也按行宽拆（fit 至少 1 字），不让整句溢出行外；
                            // v12：按字累加算宽，装得下几个字就取几个字，不再用除法算
                            var fit = 0
                            var acc: CGFloat = 0
                            while fit < rest.count {
                                let cw = typedWidth(of: chars[rest[fit]].text ?? "", tile: tile)
                                if acc + cw > width - x, fit > 0 { break }
                                acc += cw
                                fit += 1
                            }
                            fit = max(1, fit)
                            let chunk = Array(rest.prefix(fit))
                            place(.voiceGroup(chunk), width: chunk.reduce(0) { $0 + typedWidth(of: chars[$1].text ?? "", tile: tile) })
                            rest = Array(rest.dropFirst(chunk.count))
                        }
                    }
                }
                index = j
            } else {
                switch char.type {
                case .lineBreak:
                    rows.append([]); x = 0
                case .space:
                    place(.char(index), width: tile * 0.5)
                case .text:
                    // 时间小印章：一个位置，宽 2.5 字块
                    place(.char(index), width: tile * 2.5)
                case .hand, .image, .video, .board, .audio, .typed:
                    // 手写字、图片、视频、画板、录音、没带分组的语音字都只占一个字块
                    place(.char(index), width: tile)
                }
                index += 1
            }
        }
        if cursorIndex >= chars.count { place(.cursor, width: 2) }

        // v13：每行末尾的光标位置（行里最后一个字后面；空行取下一行第一个字
        // 的位置，最后一行空行取 chars.count），供点行尾空白用。
        let rowEndCursor: [Int] = {
            var ends = rows.map { row -> Int in
                for item in row.reversed() {
                    if case .char(let i) = item { return i + 1 }
                    if case .voiceGroup(let idx) = item, let last = idx.last { return last + 1 }
                }
                return -1
            }
            var nextStart = chars.count
            for i in (0..<ends.count).reversed() {
                if ends[i] == -1 {
                    ends[i] = nextStart
                } else {
                    for item in rows[i] {
                        if case .char(let j) = item { nextStart = j; break }
                        if case .voiceGroup(let idx) = item, let first = idx.first { nextStart = first; break }
                    }
                }
            }
            return ends
        }()

        return VStack(alignment: .leading, spacing: 4) {
            ForEach(rows.indices, id: \.self) { rowIndex in
                HStack(alignment: .top, spacing: 2) {
                    ForEach(rows[rowIndex], id: \.self) { item in
                        switch item {
                        case .cursor:
                            // v13：光标改小——宽 3→2pt、高 tile→tile×0.8、
                            // 上面留 tile×0.1 上下居中，颜色还是 accent 绿。
                            Rectangle()
                                .fill(Color.accentColor)
                                .frame(width: 2, height: tile * 0.8)
                                .padding(.top, tile * 0.1)
                        case .voiceGroup(let indices):
                            // 整句话一个框：浅灰圆角底 + 细边框，和时间戳一个风格；
                            // v8 字再小一号（tile×0.42，约 12.6pt）；v9、v10 字间距再收紧，
                            // v12 每字占宽按字形算（汉字 0.5、字母数字 0.34、窄标点 0.2），
                            // 框高 tile×0.65、下移 tile×0.175 上下居中，不留大空框。
                            // 点框里的字按落点定光标（点第几个字前就到第几个字前），
                            // 按累计宽度找最近的分界，不再除以固定宽度。
                            HStack(spacing: 0) {
                                ForEach(indices, id: \.self) { idx in
                                    Text(chars[idx].text ?? "")
                                        .font(.system(size: tile * 0.42))
                                        .foregroundStyle(Color(hex: chars[idx].textColorHex ?? "#111111"))
                                        .frame(width: typedWidth(of: chars[idx].text ?? "", tile: tile), height: tile * 0.65)
                                }
                            }
                            .background(Color.black.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: tile * 0.3))
                            .overlay(RoundedRectangle(cornerRadius: tile * 0.3).stroke(Color.black.opacity(0.18), style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)))
                            .offset(y: tile * 0.175)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onEnded { g in
                                        // v12：按累计宽度找最近的分界，不再除以固定宽度
                                        var boundaries: [CGFloat] = [0]
                                        for idx in indices {
                                            boundaries.append(boundaries.last! + typedWidth(of: chars[idx].text ?? "", tile: tile))
                                        }
                                        let nearest = boundaries.enumerated().min(by: { abs($0.element - g.location.x) < abs($1.element - g.location.x) })?.offset ?? 0
                                        cursorIndex = indices[0] + min(max(nearest, 0), indices.count)
                                    }
                            )
                        case .char(let index):
                            let char = chars[index]
                            HWCharTileView(char: char, tileSize: tile,
                                           isPlaying: playingAudioId == char.id,
                                           playingSeconds: playingSeconds)
                                // 字上不加框，只留闪烁的光标竖线
                                // v13：点字按落点定光标——点左半边落到字前面，
                                // 点右半边落到字后面；半点用这个字块自己的实际
                                // 宽度算（时间/地点戳 2.5 字块、空格 0.5 字块、
                                // 其他 1 字块，和 pageRows 排版用的宽度一致）。
                                // 用 DragGesture(minimumDistance: 0) 才能拿到落点
                                // （和语音框一个做法，点一下照样触发）。
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onEnded { g in
                                            let w: CGFloat
                                            switch char.type {
                                            case .text: w = tile * 2.5
                                            case .space: w = tile * 0.5
                                            default: w = tile
                                            }
                                            cursorIndex = g.location.x < w / 2 ? index : index + 1
                                            // 地点印章：点一下打开高德导航；图片 / 视频 / 画板：点一下放大看 / 播放；录音：点一下播放/暂停
                                            if char.type == .text, (char.text ?? "").hasPrefix("📍") {
                                                openLocationNav(char)
                                            } else if char.type == .audio {
                                                toggleAudioPlay(char)
                                            } else if char.type == .image || char.type == .video || char.type == .board {
                                                viewerChar = char
                                            }
                                        }
                                )
                        }
                    }
                    // v13：行尾空白——点一下光标落到这一行最后一个字后面，
                    // 不再跳到整篇末尾；用 onTapGesture，不挡便签页上下滑动。
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture { cursorIndex = rowEndCursor[rowIndex] }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // v17：横线开着时，每行字下面一条淡虚线横贯整页、跟行
                // 对齐；overlay 不影响排版，allowsHitTesting(false)
                // 不挡点按（点字定光标、点行尾空白、点地点戳照旧）。
                // 字下面空白的地方不画线；首页卡片不带横线，分享图跟
                // 开关走（开着带淡虚线、关着没有）。
                .overlay(alignment: .bottom) {
                    if showRuledLines {
                        DashedLine()
                            .stroke(Color.black.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                            .frame(height: 1)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onTapGesture { cursorIndex = chars.count }
    }

    // MARK: - Handwriting board

    // MARK: - Board area (v13: split)
    // v13：原来的 boardView 拆成三块——分界线那排、写字板画布、工具栏卡片。
    // 点“隐藏手写板”只藏中间的画布；分界线（带计算器图标）和工具栏卡片
    // 一直显示、照样能用；便签页吃掉空出来的地方往下放大。
    private var boardDividerRow: some View {
        // 上一字预览条已经整个去掉了：这里换成一条分界线，隔开便签页和手写板。
        // v10：角落的钮不要文字——v9 是深绿实底白字“计算器”小药丸，用户说
        // 不要写字，改成纯图标。v12：v10 的黑色 #1C1C1E 太显眼、跟整页不
        // 协调，改成 App 自己的绿色 StyleB.greenDark（跟光标、粗细滑杆一个
        // 色）；迷你键盘白色键，右列用更深的绿 #146C33 区分，不用橙色了。
        // 圆角 10pt，约 40pt 大，按钮上一个汉字都没有；打开时描边加深加粗，
        // 状态看得见。热区 44×44pt。
        // 按钮只占分界线那一排，不挡写字区、不挤下面工具栏那 11 个钮；
        // 分界线那条 6pt 的圆角条在同一排里只是占剩下的宽，不盖住按钮。
        // v13：分界线和计算器钮已挪出 boardVisible 的判断，板子隐藏时也留着、照样能用。
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3)
                .fill(StyleB.sliderTrack)
                .frame(height: 6)
            Button {
                calcVisible.toggle()
            } label: {
                // 迷你计算器图标：显示条 + 三排小键（右列橙色），像苹果计算器图标
                VStack(spacing: 2) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.white.opacity(0.85))
                        .frame(width: 24, height: 5)
                    ForEach(0..<3, id: \.self) { row in
                        HStack(spacing: 2) {
                            ForEach(0..<3, id: \.self) { col in
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(col == 2 ? Color(hex: "#146C33") : Color.white.opacity(row == 0 ? 0.55 : 0.85))
                                    .frame(width: 7, height: 6)
                            }
                        }
                    }
                }
                .frame(width: 40, height: 40)
                .background(StyleB.greenDark)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(calcVisible ? 0.9 : 0.25), style: StrokeStyle(lineWidth: calcVisible ? 2 : 1, lineCap: .round, lineJoin: .round)))
                .shadow(color: .black.opacity(0.15), radius: 3, x: 0, y: 1)
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel("悬浮计算器")
        }
        .padding(.horizontal, 12)
    }

    // v14 修编不过：这个属性里顶层就是 if/else（双板一个 HStack+padding、
    // 单板一个 boardCanvas），两个分支类型不一样；普通 some View 属性不是
    // ViewBuilder，编不过（就是照片里那个 Branches have mismatching types）。
    // v12 时这段 if/else 在 boardView 的 VStack 里面（ViewBuilder 环境），
    // 所以能编过；v13 拆出来成了单独属性，忘了加 @ViewBuilder。
    @ViewBuilder private var boardCanvasArea: some View {
        // One board, or two independent boards side by side (dual).
        // Each board has its own drawing and auto-complete timer, so
        // two hands / two pencils can write at the same time.
        if dualBoard {
            // 双板：两块板尽量往中间靠，中间只留 6pt 缝，左右各留 12pt。
            // 以前每块板自己左右各带 16pt 内边距，两块板之间空出
            // 16+8+16=40pt，分得太开，看着像两块不相干的板。
            HStack(spacing: 6) {
                boardCanvas(which: 0, hPadding: 0)
                boardCanvas(which: 1, showSplitButton: true, hPadding: 0)
            }
            .padding(.horizontal, 12)
        } else {
            boardCanvas(which: 0, showSplitButton: true)
        }
    }

    private var boardToolbarCard: some View {
        VStack(spacing: 6) {
            // 第一排：拉长的粗细滑动条 + 四个颜色点（黑、红、蓝 + 多彩取色点）。
            // 笔型选择已取消：写字都用默认签字笔一种（penStyle 保留，默认 .pen）。
            // 滑动条是 B 风格的定制条（米色轨道、绿色填充、白圆钮）；颜色点都带
            // 暖灰圆底光晕，四个点间距一样（12pt），和下面那排图标是一套。
            HStack(spacing: 12) {
                BThicknessSlider(value: Binding(get: { Double(store.settings.penLevel) }, set: { store.settings.penLevel = Int($0); store.save() }))
                ForEach([Color.black, Color.red, Color.blue], id: \.self) { color in
                    Button {
                        penColor = color; isEraser = false
                    } label: {
                        Circle().fill(color).frame(width: 18, height: 18)
                            .overlay(Circle().stroke(Color.primary.opacity(penColor == color ? 0.8 : 0), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)))
                    }
                    .frame(width: 28, height: 28)
                    .background(StyleB.chipFill)
                    .clipShape(Circle())
                }
                ColorPicker("", selection: $penColor)
                    .labelsHidden()
                    .frame(width: 28, height: 28)
                    .background(StyleB.chipFill)
                    .clipShape(Circle())
            }
            // 第二排：插入时间、地点、拍照、相片、画板、录音、语音输入，
            // 然后是删除 / 恢复 / 空格 / 换行四个小图标（靠右）。
            // v12 补充：11 个钮统一成同款圆角芯片底（StyleB.chipFill，
            // 圆角 9pt = tile×0.3），颜色按功能分——插入类用 App 的绿
            // StyleB.greenDark，编辑类（恢复/空格/换行）和平时状态的录音/
            // 语音用深色，删除保持红色，录音中/语音按住时变红；形统一、
            // 色分工，看着是一套。
            // 11 个钮一屏排下、不要横向滑动：间距只留 2pt，左右边距收一点，
            // 钮本身仍是 32pt 不缩小；中间的 Spacer 会被压到最小来腾地方。
            // 按钮改小（27pt、间距 5）：原来 36pt 一排要 468pt，屏幕只有
            // 408pt，插入时间被切在左边、换行被切在右边。
            HStack(spacing: 2) {
                Button { insertDateTime() } label: {
                    Label("插入时间", systemImage: "clock")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .frame(width: 32, height: 36)
                .background(StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(StyleB.greenDark)
                Button { insertLocation() } label: {
                    Label("插入地点", systemImage: "mappin")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .frame(width: 32, height: 36)
                .background(StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(StyleB.greenDark)
                Button { showCamera = true } label: {
                    Label("拍照或录像", systemImage: "camera")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .frame(width: 32, height: 36)
                .background(StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(StyleB.greenDark)
                Button { showPhotoPicker = true } label: {
                    Label("从相册选择照片或视频", systemImage: "photo")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .frame(width: 32, height: 36)
                .background(StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(StyleB.greenDark)
                Button { showBoardSheet = true } label: {
                    Label("插入画板", systemImage: "paintpalette")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .frame(width: 32, height: 36)
                .background(StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(StyleB.greenDark)
                Button { toggleAudioRecord() } label: {
                    Label("录音", systemImage: isRecording ? "stop.circle.fill" : "mic")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .frame(width: 32, height: 36)
                // v12 补充：圆角芯片底，平时暖灰、录音中变红底（红 0.15，
                // 和语音按钮按住时的红底一个做法）；图标平时深色、录音中变红，
                // 秒数小字保留在旁边。录音逻辑和时长显示不动。
                .background(isRecording ? Color.red.opacity(0.15) : StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(isRecording ? Color.red : Color.primary)
                if isRecording {
                    Text(formatAudioDuration(Double(recordingSeconds)))
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                // 语音输入：紧跟在录音按钮后面。不是 Button（点一下会触发
                // tap），而是按住说话、松手结束；录音正在录时不能同时开，
                // 按住时 startVoiceInput 里会直接拦住。
                // 图标用 waveform，和 🎙️ 录音区分开；手指一按上去就变红。
                // 上一版的根因之一：Image 上只有 onLongPressGesture，
                // 图标本身只有字形那几像素能点中，点到 32×36 框的空白处
                // 手势根本不触发，按钮不变红、权限框也不弹，看着像没反应。
                // 现在改成 DragGesture(minimumDistance: 0)：手指一落就触发，
                // 一松就停；再加 contentShape(Rectangle())，整块 32×36
                // 都是触摸区，不用非得点中波形那几笔。
                // v3 波纹反馈：按住 / 正在听期间，按钮外围出 2-3 个同心圆环，
                // 由内向外扩散、由浓变淡、循环重复，像 WiFi / 声波信号一样，
                // 一按上去就出，不要等识别开始。松手后波纹消失。
                // 只用 SwiftUI 的 Circle + scaleEffect + opacity 动画，不加图片；
                // 圆环 allowsHitTesting(false)，不挡按钮；手势挂在外层 ZStack 上。
                // v4 放大：v3 只扩到约 48pt，手指一按就全盖住了，看不见。
                // 现在圆环最终直径 144pt（半径约 72pt）、线宽 3.5pt、起始
                // 不透明度 0.9，比手指大一圈，扩到工具栏卡片外面也看得见。
                // 不被裁掉的关键：下面工具栏卡片的 .clipShape 已改成
                // .background(圆角矩形)，背景形状不裁内容；这里再加
                // zIndex，圆环画在邻近按钮上面。（不要加 .clipped(false)，
                // 那个写法在新版 Xcode 上要写 antialiased: 标签，会编不过。）
                ZStack {
                    if voicePressed || isVoiceInputting {
                        ForEach(0..<3, id: \.self) { i in
                            Circle()
                                .stroke(Color.red.opacity(0.9), style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                                .frame(width: 144, height: 144)
                                .scaleEffect(voiceRipple ? 1.0 : 0.22)
                                .opacity(voiceRipple ? 0 : 0.9)
                                .animation(.easeOut(duration: 1.2).repeatForever(autoreverses: false).delay(Double(i) * 0.4), value: voiceRipple)
                                .allowsHitTesting(false)
                        }
                        .onAppear { voiceRipple = true }
                        .onDisappear { voiceRipple = false }
                    }
                    Image(systemName: "waveform")
                        .font(.body)
                        .foregroundStyle((voicePressed || isVoiceInputting) ? Color.red : Color.primary)
                        .opacity(isRecording ? 0.35 : 1.0)
                        .frame(width: 32, height: 36)
                        // v12 补充：平时也是圆角芯片底（跟整排一个风格），按住变红底；
                        // 手势、波纹、浮动“正在听”指示一律不动。
                        .background((voicePressed || isVoiceInputting) ? Color.red.opacity(0.15) : StyleB.chipFill)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                }
                .frame(width: 32, height: 36)
                .contentShape(Rectangle())
                .accessibilityLabel("语音输入，按住说话")
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            if !voicePressHeld { voicePressChanged(true) }
                        }
                        .onEnded { _ in voicePressChanged(false) }
                )
                // v4 浮动“正在听”指示：圆环再大也会被手指盖住一部分，
                // 所以再加一个手指盖不住的反馈——按住期间，语音按钮正上方
                // 浮出一个小胶囊（4 根高低跳动的红声波竖条 +“正在听…”），
                // 位置在工具栏卡片上方、板子下方附近，不挡手写板、不挡便签页；
                // 松手立即淡出消失。allowsHitTesting(false)，不挡手势。
                .overlay(alignment: .top) {
                    if voicePressed || isVoiceInputting {
                        HStack(spacing: 4) {
                            ForEach(Array([8.0, 14.0, 10.0, 16.0].enumerated()), id: \.offset) { idx, h in
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(Color.red)
                                    .frame(width: 3, height: h)
                                    .scaleEffect(y: voiceBarsOn ? 1.0 : 0.45, anchor: .center)
                                    .animation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true).delay(Double(idx) * 0.12), value: voiceBarsOn)
                            }
                            Text("正在听…")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Color.red)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(StyleB.card)
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.15), radius: 4, x: 0, y: 2)
                        .offset(y: -60)
                        .allowsHitTesting(false)
                        .onAppear { voiceBarsOn = true }
                        .onDisappear { voiceBarsOn = false }
                        .transition(.opacity)
                    }
                }
                .zIndex(20)
                .animation(.easeInOut(duration: 0.2), value: voicePressed || isVoiceInputting)
                // 正在听 / 有状态提示时，中间的空档换成一行小红字，
                // 让用户看得到“按到了、正在听”；平时还是 Spacer。
                if let status = voiceStatusText {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else if voicePressed || isVoiceInputting {
                    Text("正在听…")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else {
                    Spacer()
                }
                Button { deleteCharBeforeCursor() } label: {
                    Label("删除光标前一字", systemImage: "delete.left")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .frame(width: 32, height: 36)
                .background(StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(Color.red)
                Button { restoreDeletedChar() } label: {
                    Label("恢复刚删除的字", systemImage: "arrow.uturn.left")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .frame(width: 32, height: 36)
                .background(StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(Color.primary)
                .disabled(deletedStack.isEmpty)
                Button { insertSpace() } label: {
                    Capsule().fill(Color.primary).frame(width: 22, height: 4)
                }
                .frame(width: 32, height: 36)
                .background(StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .accessibilityLabel("空格")
                Button { insertLineBreak() } label: {
                    Label("换行", systemImage: "return")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .frame(width: 32, height: 36)
                .background(StyleB.chipFill)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(Color.primary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        // v4：不用 .clipShape 裁卡片——背景形状不裁内容，语音波纹
        // （最终直径 144pt）和浮动“正在听”指示才能扩到卡片外面、
        // 不被卡片边缘切掉；卡片圆角和阴影效果不变。
        .background(RoundedRectangle(cornerRadius: 22).fill(StyleB.card))
        .shadow(color: .black.opacity(0.08), radius: 8, x: 0, y: 2)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    private func boardCanvas(which: Int, showSplitButton: Bool = false, hPadding: CGFloat = 16) -> some View {
        Group {
            if which == 0 {
                PencilKitCanvas(drawing: $boardDrawingA, penStyle: penStyle,
                                penColor: UIColor(penColor), penWidth: penWidth(forLevel: store.settings.penLevel),
                                isEraser: isEraser,
                                onToolUseChanged: { isDown in onPenDownChanged(which: 0, isDown: isDown) })
            } else {
                PencilKitCanvas(drawing: $boardDrawingB, penStyle: penStyle,
                                penColor: UIColor(penColor), penWidth: penWidth(forLevel: store.settings.penLevel),
                                isEraser: isEraser,
                                onToolUseChanged: { isDown in onPenDownChanged(which: 1, isDown: isDown) })
            }
        }
        .frame(height: 180)
        .background(StyleB.boardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        // 板边只剩一条浅灰细边：上一版等待时变蓝的边框已去掉，
        // 板内左侧那条竖线（用户说的绿线）也整条删了，不留、不换色。
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(
            Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
            .allowsHitTesting(false))
        .shadow(color: .black.opacity(0.08), radius: 8, x: 0, y: 2)
        .overlay(alignment: .bottomTrailing) {
            // 右下角小箭头：单板 / 双板切换（和下面那排图标一个风格）。
            if showSplitButton {
                Button { toggleDualBoard() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(StyleB.greenDark)
                        .frame(width: 28, height: 28)
                        .background(StyleB.chipFill)
                        .clipShape(Circle())
                        .shadow(color: .black.opacity(0.12), radius: 3, x: 0, y: 1)
                }
                .buttonStyle(.plain)
                .padding(8)
            }
        }
        .padding(.horizontal, hPadding)
    }

    private func toggleDualBoard() {
        if dualBoard {
            // 切回单板：右边板上的字先提交，免得丢了
            if !boardDrawingB.strokes.isEmpty { commitBoard(1) }
            boardDrawingB = PKDrawing()
            dualBoard = false
        } else {
            dualBoard = true
        }
    }

    // MARK: - Board logic

    /// 笔落下 / 抬起（PencilKitCanvas 的 onToolUseChanged 回调）：
    /// 每块板各管各的定时器——笔还按在本板上，取消本板的定时器，字不能上屏；
    /// 笔抬起来了，重新排本板的定时器。另一块板不管：左边写完了就先上，
    /// 不用等右边。单板双板都走这一套。
    private func onPenDownChanged(which: Int, isDown: Bool) {
        if which == 0 { penDownA = isDown } else { penDownB = isDown }
        if isDown {
            // 笔落下：取消本板的定时器，字不能上屏。
            if which == 0 { autoCompleteTaskA?.cancel() }
            else { autoCompleteTaskB?.cancel() }
        } else {
            scheduleAutoComplete(which: which)
        }
    }

    /// 自动完成：每块板各一个定时器，各自上屏、互不等待——
    /// 左板写完停笔满延时，左边就直接先上去，不用等右边写完。
    /// 以前两块板共用一个定时器，左边写完了也要等右边停笔才一起上，
    /// 分两块就没意义了。分开排之后，每块板都跟单板时一样。
    /// 统一停笔空闲延时：延时就是设置里的 autoCompleteSeconds（默认 0.8 秒，
    /// 可调 0.5–3 秒），不按笔画数自适应。以前是 0.7 秒 + 笔画数×0.2，
    /// “道”刚写 2 笔时只等 0.7 秒，停一下想第三笔就劈开；笔画多了才等久，
    /// 是事后补救。现在只看抬笔后多久没写新笔画：笔还按着、或刚抬笔又
    /// 落笔写下一笔，定时器就取消重排；真正停满 0.8 秒才整批上屏。
    /// 0.8 秒不是拍脑袋：商店版逐帧看，“法”6 秒写完、7 秒已上屏，
    /// “道”47 秒写完、48 秒已上屏，“藏”90 秒写完、91 秒已上屏，
    /// 停笔后约 0.7–1.0 秒就上屏；1.5 秒写完一字要等太久，连续写会觉得拖。
    /// 连续写还有另一条路（见 maybeCommitPreviousChars）：下一笔落在横向
    /// 新位置，上一字不用等 0.8 秒，立即提交。
    /// 笔还按在板上时不排定时器（onPenDownChanged 和 onChange 都会取消），
    /// 所以停笔想下一笔的那一会儿不会把字拆开。
    private func scheduleAutoComplete(which: Int) {
        if which == 0 { autoCompleteTaskA?.cancel() } else { autoCompleteTaskB?.cancel() }
        // 笔还按着：不排定时器。
        if (which == 0 && penDownA) || (which == 1 && penDownB) { return }
        let drawing = which == 0 ? boardDrawingA : boardDrawingB
        guard !drawing.strokes.isEmpty else { return }
        let delay = store.settings.autoCompleteSeconds
        guard delay > 0 else { return } // 关：不自动上屏，返回时再上屏
        let snap = drawing // 定时那一刻的画；之后新写的笔画不归这一批
        let task = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                commitBoard(which, snapshot: snap)
            }
        }
        if which == 0 { autoCompleteTaskA = task } else { autoCompleteTaskB = task }
    }

    /// 写下一字就立即提交上一字：抬笔后还没等满 0.8 秒，下一笔就落在了
    /// 横向新位置（新笔画包围盒 minX 比板上已有笔画的最右端还靠右 28pt
    /// 以上），说明上一字已经写完了，不用等 0.8 秒，立即把前面的笔画
    /// 按横向间距分字提交，新笔画留在板上。连续写“今天是”就是靠这个，
    /// 写完马上上去，不拖；只有真正停下来不写了，才等 0.8 秒。
    /// 新笔画还在同一字范围内（x 重叠/靠左，例如同一字的右边部件）时
    /// 绝不提交，定时器照常等抬笔；笔还按着时也不会走定时器那条路。
    /// 注意：提交发生在新笔画刚起笔、还在写的时候，画布上的新笔画
    /// 只按已回传的点留下来，正在写的这一笔有被截去一小截的风险，
    /// 真机要重点看连续写时新字第一笔有没有断开；如果断笔明显，
    /// 就把这里改成只在抬笔瞬间判断，宁可慢 0.8 秒也不要断笔。
    private func maybeCommitPreviousChars(which: Int) {
        let current = which == 0 ? boardDrawingA : boardDrawingB
        guard current.strokes.count >= 2 else { return }
        let last = current.strokes[current.strokes.count - 1]
        let lastMinX = last.path.map { $0.location.x }.min() ?? 0
        let prevMaxX = current.strokes.dropLast().flatMap { $0.path.map { $0.location.x } }.max() ?? 0
        guard lastMinX - prevMaxX > 28 else { return }
        // 只提交最后一笔之前的所有笔画，最后一笔（新字第一笔）留在板上。
        let snapshot = PKDrawing(strokes: Array(current.strokes.dropLast()))
        commitBoard(which, snapshot: snapshot)
    }

    /// 按横向间距把一幅画分字：笔画按包围盒 minX 从左到右排，相邻笔画
    /// 横向间隙 > 28pt 就另起一字。连续写“今天是”不停笔，板上是 3 个
    /// 字拼在一起，提交时要拆成 3 个 HWChar，不是 1 个黑疙瘩。
    /// 同一字内部的笔画在 x 上是重叠/相连的（间隙 <= 0 或很小），不会被拆开；
    /// 两个字之间留的空档一般都 > 28pt。注意：写字时两个字挨得特别近
    /// （空档 < 28pt）仍可能并成一个字，真机测试要按正常间距写。
    private func splitDrawingIntoChars(_ drawing: PKDrawing) -> [PKDrawing] {
        // 每笔的 x 范围：从笔画路径的点里现算，不依赖 PKStroke.bounds
        // （Xcode 14.5 / iOS 16 上 bounds 的可用性不确定，现算最稳）。
        struct StrokeSpan { let stroke: PKStroke; let minX: CGFloat; let maxX: CGFloat }
        let spans = drawing.strokes.map { stroke -> StrokeSpan in
            let xs = stroke.path.map { $0.location.x }
            return StrokeSpan(stroke: stroke, minX: xs.min() ?? 0, maxX: xs.max() ?? 0)
        }.sorted { $0.minX < $1.minX }
        var clusters: [[PKStroke]] = []
        var prevMaxX: CGFloat = 0
        for span in spans {
            if clusters.isEmpty {
                clusters.append([span.stroke])
            } else if span.minX - prevMaxX > 28 {
                clusters.append([span.stroke])
            } else {
                clusters[clusters.count - 1].append(span.stroke)
            }
            prevMaxX = span.maxX
        }
        return clusters.map { PKDrawing(strokes: $0) }
    }

    private func commitBoard(_ which: Int = 0, snapshot: PKDrawing? = nil) {
        if which == 0 { autoCompleteTaskA?.cancel() }
        else { autoCompleteTaskB?.cancel() }
        let current = which == 0 ? boardDrawingA : boardDrawingB
        guard !current.strokes.isEmpty else { return }
        // 续写：只提交快照里的笔画（定时那一刻的画）；快照之后新写的笔画留在板上，
        // 归下一批，不会被这一批提交吞掉。
        // 注意：不要用 == 逐笔比较快照和当前笔画——Xcode 14.5 上
        // `Array(strokes.prefix(n)) == snapshot.strokes` 这一行编译不过。
        // 这里也不需要比较：笔画只会往后追加、不会改动已有顺序；每个板同一时间
        // 最多一个定时任务（scheduleAutoComplete 会先取消上一个），都在主线程跑，
        // 所以只要当前笔画数 >= 快照笔画数，快照一定就是当前笔画的前缀。
        let committed: PKDrawing
        let remaining: PKDrawing
        if let snapshot, !snapshot.strokes.isEmpty,
           current.strokes.count >= snapshot.strokes.count {
            committed = snapshot
            remaining = PKDrawing(strokes: Array(current.strokes.dropFirst(snapshot.strokes.count)))
        } else {
            committed = current
            remaining = PKDrawing()
        }
        guard !committed.strokes.isEmpty else { return }
        // 连续板批量提交：按横向间距把已提交的笔画分簇，每簇一个字，
        // 从左到右依次插到光标处，光标每字前进一位，提示音只响一次。
        // 以前是整幅画当一个 HWChar，“今天是”连写就提交成 1 个黑疙瘩。
        let clusters = splitDrawingIntoChars(committed)
        for cluster in clusters where !cluster.strokes.isEmpty {
            let char = HWChar.hand(drawing: cluster)
            chars.insert(char, at: min(cursorIndex, chars.count))
            cursorIndex += 1
        }
        dirty = true
        if which == 0 { boardDrawingA = remaining } else { boardDrawingB = remaining }
        playCommitTone()
    }

    /// 上屏提示音：写完一字上屏时响一声（设置里开了“提示音”才响，和网页版一样）。
    private func playCommitTone() {
        guard store.settings.warningTone else { return }
        AudioServicesPlaySystemSound(1104) // 短促的系统提示音
    }

    private func insertDateTime() {
        // 在光标处插入当前日期时间：一个逻辑字存整串时间，画成 2.5 字块宽的小印章
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let char = HWChar.timeStamp(formatter.string(from: Date()), colorHex: UIColor(penColor).hexString)
        chars.insert(char, at: min(cursorIndex, chars.count))
        cursorIndex += 1; dirty = true
    }

    private func insertLocation() {
        // 在光标处插入当前位置：先拿经纬度，再用 CLGeocoder 反编码出地名，
        // 插一个 "📍 萧山第十一高级中学" 这样的小印章；反编码失败就退回经纬度。
        // 地名取最具体的：先是地点名（学校、商场、大厦……），没有就用路 + 门牌号，
        // 再没有才退回市/区 + 街道的老做法；完整地址也存进字里，导航仍用精确的经纬度。
        locationFetcher.fetch { [self] location in
            guard let location else {
                showLocationDeniedAlert = true
                return
            }
            CLGeocoder().reverseGeocodeLocation(location) { [self] placemarks, _ in
                var label: String?
                var fullAddress: String?
                if let pm = placemarks?.first {
                    let placeName = pm.name ?? ""
                    let road = pm.thoroughfare ?? ""
                    let house = pm.subThoroughfare ?? ""
                    if !placeName.isEmpty {
                        label = String(placeName.prefix(12))
                    } else if !road.isEmpty && !house.isEmpty {
                        label = String((road + " " + house).prefix(12))
                    } else {
                        let city = pm.locality ?? pm.subLocality ?? ""
                        let district = pm.subLocality ?? ""
                        var name = (city + district).trimmingCharacters(in: .whitespaces)
                        if !road.isEmpty && name.count + road.count <= 12 { name += road }
                        if name.isEmpty { name = String(road.prefix(12)) }
                        label = name.isEmpty ? nil : name
                    }
                    let parts = [pm.name, road.isEmpty ? nil : (road + (house.isEmpty ? "" : " " + house)), pm.subLocality, pm.locality, pm.administrativeArea, pm.country].compactMap { $0 }.filter { !$0.isEmpty }
                    fullAddress = parts.isEmpty ? nil : parts.joined(separator: ", ")
                }
                let placeText = label ?? String(format: "%.2f, %.2f", location.coordinate.latitude, location.coordinate.longitude)
                let text = "📍 " + placeText
                let char = HWChar.locationStamp(text, colorHex: UIColor(penColor).hexString,
                                                latitude: location.coordinate.latitude,
                                                longitude: location.coordinate.longitude,
                                                placeName: placeText,
                                                fullAddress: fullAddress)
                chars.insert(char, at: min(cursorIndex, chars.count))
                cursorIndex += 1; dirty = true
                // 定位误差太大时提醒一声，但坐标本身是真实的，照常插入，导航用的就是这个坐标
                if location.horizontalAccuracy > 100 {
                    locationInaccuracyText = "定位误差约 \(Int(location.horizontalAccuracy)) 米，换个开阔地方再试一次。"
                    showLocationInaccurateAlert = true
                }
            }
        }
    }

    private func openLocationNav(_ char: HWChar) {
        // 点地点印章打开高德导航：优先跳高德 App（iosamap://），没装高德就退回网页链接。
        // 之前用的是 navi（直接开始导航），高德会在开始前弹“小客车 / 货车”让选车型；
        // 查过高德官方文档（lbs.amap.com/api/amap-mobile/guide/ios/navi，2024-08-08），
        // navi 的参数里根本没有指定车型这一项（只有 sourceApplication / poiname / lat / lon / dev / style），
        // 所以那个选择在 navi 里去不掉。
        // 改成 path（路线规划页）：t=0 就是驾车，起点不填就是“我的位置”，
        // 打开就是已经算好的驾车线路，直接在里面点导航，不用再选小客车还是货车。
        // dev=1 表示传的是 GPS 坐标，需要国测加密；网页链接的 coordinate=gps 也是一样。
        // 注意高德的 to 参数是经度在前、纬度在后。
        // 注意：不要用 canOpenURL 判断——它依赖 Info.plist 里声明 iosamap，
        // 声明一旦没进包就会误判“没装高德”，直接走网页链接（就是这次的毛病）。
        // 改用 open 的回调：打得开就进 App，打不开（没装）再退回网页链接。
        guard let lat = char.latitude, let lng = char.longitude else {
            showLocationNoCoordsAlert = true
            return
        }
        let name = char.placeName ?? ""
        // 地名只留字母数字和 -._~，其余（包括中文、&、=）都做百分号编码，避免拼坏链接
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encodedName = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let webURL = URL(string: "https://uri.amap.com/navigation?to=\(lng),\(lat),\(encodedName)&mode=car&coordinate=gps")
        guard let appURL = URL(string: "iosamap://path?sourceApplication=stickies&dlat=\(lat)&dlon=\(lng)&dname=\(encodedName)&dev=1&t=0") else {
            if let webURL { UIApplication.shared.open(webURL) }
            return
        }
        UIApplication.shared.open(appURL, options: [:]) { success in
            if !success, let webURL {
                UIApplication.shared.open(webURL)
            }
        }
    }

    // MARK: - 插入照片 / 视频

    private func insertMediaItem(_ item: PhotosPickerItem?) {
        // 从相册选：照片和视频都能挑。视频按 supportedContentTypes 区分。
        guard let item else { return }
        photoItem = nil // 同一个下次还能再选
        let isVideo = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
        Task {
            guard let data = try? await item.loadTransferable(type: Data.self) else { return }
            if isVideo {
                insertVideoData(data, ext: "mp4", mime: "video/mp4")
            } else {
                insertPhotoData(data)
            }
        }
    }

    private func insertPhotoData(_ data: Data) {
        // 照片：压到最长边 800px、JPEG 0.85 再存成 IMAGE 字（只占一个字块）
        guard let uiImage = UIImage(data: data) else { return }
        let scale = min(1, 800 / max(uiImage.size.width, uiImage.size.height))
        let size = CGSize(width: max(1, uiImage.size.width * scale),
                          height: max(1, uiImage.size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: size)
        let resized = renderer.image { _ in
            UIColor.white.setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
            uiImage.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = resized.jpegData(compressionQuality: 0.85) else { return }
        let char = HWChar.image(jpegData: jpeg, width: Int(size.width), height: Int(size.height))
        chars.insert(char, at: min(cursorIndex, chars.count))
        cursorIndex += 1; dirty = true
    }

    private func insertVideoData(_ data: Data, ext: String, mime: String) {
        // 视频：文件存进沙盒 Media 目录，字里只存 mediaId + 第一帧小图；
        // 完整备份包会把 Media 里的视频文件一起打包（旧 .json 备份不含）。
        let mediaId = UUID().uuidString
        guard let url = store.saveVideoFile(data: data, mediaId: mediaId, ext: ext) else { return }
        let poster = videoPosterImage(for: url)?.jpegData(compressionQuality: 0.7)
        let char = HWChar.video(mediaId: mediaId, mime: mime, posterData: poster)
        chars.insert(char, at: min(cursorIndex, chars.count))
        cursorIndex += 1; dirty = true
    }

    private func insertCameraResult(_ result: CameraPickerView.CameraResult) {
        switch result {
        case .photo(let image):
            guard let data = image.jpegData(compressionQuality: 0.9) else { return }
            insertPhotoData(data)
        case .video(let url):
            // 相机录的视频先拷进 Media 目录（原文件在临时目录，随时会被清掉）
            guard let data = try? Data(contentsOf: url) else { return }
            insertVideoData(data, ext: url.pathExtension.isEmpty ? "mov" : url.pathExtension, mime: "video/quicktime")
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - 录音插入

    /// 录音按钮：点一下开始，再点一下停止（最长 2 分钟，到时自动停）。
    /// 录音文件存在沙盒 Media 目录，字里只存 mediaId + 时长；
    /// 完整备份包会把录音文件一起打包（旧 .json 备份不含）。
    /// 正在语音输入时不要同时录音：两个功能都用麦克风，不能同时开。
    private func toggleAudioRecord() {
        if isVoiceInputting { return }
        if isRecording { stopAudioRecord(); return }
        stopAudioPlayback()
        let session = AVAudioSession.sharedInstance()
        session.requestRecordPermission { granted in
            guard granted else {
                Task { @MainActor in showMicDeniedAlert = true }
                return
            }
            Task { @MainActor in
                do {
                    // 扬声器出声：.playAndRecord 不带选项默认走听筒，声音小；
                    // 加 .defaultToSpeaker 就走扬声器。录音输入不受这个选项影响。
                    try session.setCategory(.playAndRecord, mode: .default, options: .defaultToSpeaker)
                    try session.setActive(true)
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("rec-\(UUID().uuidString).m4a")
                    let settings: [String: Any] = [
                        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                        AVSampleRateKey: 44100,
                        AVNumberOfChannelsKey: 1,
                        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                    ]
                    let recorder = try AVAudioRecorder(url: url, settings: settings)
                    audioRecorder = recorder
                    recordingSeconds = 0
                    isRecording = true
                    recorder.record()
                    recordingTask = Task {
                        while !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                            if Task.isCancelled { break }
                            recordingSeconds += 1
                            if recordingSeconds >= 120 { stopAudioRecord(); break }
                        }
                    }
                } catch {
                    isRecording = false
                }
            }
        }
    }

    /// 停止录音并插进便签：文件拷进 Media 目录，字里只存 mediaId + 时长，占一个字块。
    private func stopAudioRecord() {
        guard isRecording else { return }
        recordingTask?.cancel(); recordingTask = nil
        isRecording = false
        guard let recorder = audioRecorder else { return }
        audioRecorder = nil
        let url = recorder.url
        recorder.stop()
        try? AVAudioSession.sharedInstance().setActive(false)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return }
        try? FileManager.default.removeItem(at: url)
        let mediaId = UUID().uuidString
        guard store.saveAudioFile(data: data, mediaId: mediaId, ext: "m4a") != nil else { return }
        let char = HWChar.audio(mediaId: mediaId, mime: "audio/mp4", durationSec: Double(max(1, recordingSeconds)))
        chars.insert(char, at: min(cursorIndex, chars.count))
        cursorIndex += 1; dirty = true
    }

    // MARK: - 语音输入（按住说话，松手结束；转文字，不存录音）

    /// 按住 / 松开语音输入按钮时调。pressing == true 是手指刚按上去，
    /// false 是手指刚松开。不是点一下开关，不用点第二下。
    /// 一按上去就把 voicePressed 置真：按钮立刻变红 + 显示“正在听…”，
    /// 哪怕识别还没开始，用户也看得到按到了——上一版要等识别开始才变红，
    /// 手势没触发 / 权限没回来时就全程没反馈，看着像没反应。
    private func voicePressChanged(_ pressing: Bool) {
        voicePressed = pressing
        voicePressHeld = pressing
        if pressing {
            voiceStatusText = nil
            startVoiceInput()
        } else {
            stopVoiceInput()
        }
    }

    /// 语音权限预申请（进编辑器 onAppear 时调一次）：先申请语音识别，
    /// 再申请麦克风，只走回调、不弹自己的框，系统权限框只会在
    /// 状态是未决定时弹一次。按住语音键时权限已经定了，直接读
    /// authorizationStatus / recordPermission 就行，不用再等回调。
    private func requestVoicePermissionsIfNeeded() {
        guard !Self.voicePermissionPreRequested else { return }
        Self.voicePermissionPreRequested = true
        SFSpeechRecognizer.requestAuthorization { _ in
            AVAudioSession.sharedInstance().requestRecordPermission { _ in }
        }
    }

    /// 按住说话：开始流式语音识别。录音正在录时直接拦住，不同时开。
    /// 根因排查（上一版真机“什么都没有”）：
    /// ①手势没触发——见按钮上的 DragGesture + contentShape；
    /// ②startVoiceInput 开头 guard 静默 return：SFSpeechRecognizer
    ///   为 nil 或 isAvailable 为 false 时直接 return，连权限框都不弹。
    ///   现在两种情况都弹“语音识别不可用”提示，不再静默。
    /// ③权限双重异步：上一版按住时才申请，手指先松开回调里
    ///   guard voicePressHeld 就 return，永远开始不了。现在权限在
    ///   onAppear 已预申请，按住时权限已定就立即开始；只有权限
    ///   还没定（预申请没回来）才走一次申请，拿到权限后手指还在
    ///   才开始，手指已松开就给一句“权限已给，再按住一次说话”，
    ///   绝不静默。
    private func startVoiceInput() {
        guard !isVoiceInputting, !voiceStarting else { return }
        if isRecording {
            voiceStatusText = "正在录音，不能同时语音输入"
            voicePressed = false; voicePressHeld = false
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) else {
            voiceUnavailableMessage = "这台设备不支持中文语音识别，请检查系统设置里语音识别是否可用，再按住试一次。"
            showVoiceUnavailableAlert = true
            voicePressed = false; voicePressHeld = false
            return
        }
        guard recognizer.isAvailable else {
            voiceUnavailableMessage = "语音识别现在不可用，可能是没网或识别服务暂时不可用，请检查网络后松开再按一次。"
            showVoiceUnavailableAlert = true
            voicePressed = false; voicePressHeld = false
            return
        }
        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        if speechStatus == .denied || speechStatus == .restricted {
            showSpeechDeniedAlert = true
            voicePressed = false; voicePressHeld = false
            return
        }
        if AVAudioSession.sharedInstance().recordPermission == .denied {
            showMicDeniedAlert = true
            voicePressed = false; voicePressHeld = false
            return
        }
        if speechStatus == .notDetermined
            || AVAudioSession.sharedInstance().recordPermission == .undetermined {
            voiceStarting = true
            SFSpeechRecognizer.requestAuthorization { [self] status in
                AVAudioSession.sharedInstance().requestRecordPermission { [self] micGranted in
                    Task { @MainActor in
                        voiceStarting = false
                        guard status == .authorized else {
                            showSpeechDeniedAlert = true
                            return
                        }
                        guard micGranted else {
                            showMicDeniedAlert = true
                            return
                        }
                        if voicePressHeld {
                            beginVoiceRecognition(with: recognizer)
                        } else {
                            voiceStatusText = "权限已给，再按住一次说话"
                            voicePressed = false
                        }
                    }
                }
            }
            return
        }
        beginVoiceRecognition(with: recognizer)
    }

    /// 两个权限都有了，真正开始听。只在按住期间调。
    private func beginVoiceRecognition(with recognizer: SFSpeechRecognizer) {
        guard !isRecording, voicePressHeld else { return }
        // 上一次的任务没清干净，先清掉，避免两路识别同时跑。
        stopVoiceEngineOnly()
        voiceBaseIndex = min(cursorIndex, chars.count)
        voiceInsertedCount = 0
        voiceGroupId = UUID() // 新一次按住：换一个分组 id，这次说完的整句话共用这一个框
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            // 音频会话起不来：不静默，给一句状态提示，松开再试。
            voiceStatusText = "麦克风启动失败，松开再试一次"
            voicePressed = false; voicePressHeld = false
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // 不开 requiresOnDeviceRecognition：zh-CN 在线识别效果更好；
        // 没网时识别会报错，错误在结果回调里直接忽略，只停在已出的文字上。
        voiceRequest = request
        let inputNode = voiceEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
            // 只抓本地的 request，不抓 self：NoteEditorView 是 struct，
            // [weak self] 在 struct 上编不过；request 和 voiceRequest 是同一个对象。
            request.append(buffer)
        }
        voiceEngine.prepare()
        do {
            try voiceEngine.start()
        } catch {
            stopVoiceEngineOnly()
            try? session.setActive(false)
            voiceStatusText = "语音引擎启动失败，松开再试一次"
            voicePressed = false; voicePressHeld = false
            return
        }
        isVoiceInputting = true
        voiceTask = recognizer.recognitionTask(with: request) { [self] result, error in
            // [self] 是 struct 的值捕获（工程里 location 回调也是这么写的）；
            // weak 只适用于 class，在 struct 的 View 上编不过。
            // 识别结果回调不保证在主线程：上屏（改 chars / cursorIndex）
            // 必须回主线程，不然 SwiftUI 会在后台改状态。
            if let result {
                let text = result.bestTranscription.formattedString
                Task { @MainActor in
                    self.applyVoiceResult(text)
                }
            }
            // 出错也不静默：手指还按着、一个字都没出来时，给一句不打断
            // 说话的状态提示（多半是没网 / 服务不可用）；松手停掉之后
            // 的取消错误不提示，免得松手后还冒一句。
            if let error {
                _ = error
                Task { @MainActor in
                    if self.voicePressHeld && self.voiceInsertedCount == 0 {
                        self.voiceStatusText = "没听到，检查网络后重试"
                    }
                }
            }
            // error != nil 或 isFinal 时不自动停：手指还按着就继续听，
            // 松手时 stopVoiceInput 统一停。
        }
    }

    /// 语音识别结果的标点后处理（只对语音输入的 typed 字生效）：
    /// 把口述的标点词转成标点。按最长词优先逐字扫描，只转下面列出的词，
    /// 别的正常词不动；“引号”第一次变“，第二次变”，交替配对。
    /// 注意：流式中间结果每次都会整句重算，转换是确定性的，不会越转越多；
    /// 句末补句号不在这里做，只在松手结束（stopVoiceInput）时做一次，
    /// 免得中间结果反复多出句号。
    private func punctuateVoiceText(_ text: String) -> String {
        let marks: [(word: String, mark: String)] = [
            ("省略号", "……"), ("感叹号", "！"), ("逗号", "，"), ("句号", "。"),
            ("问号", "？"), ("顿号", "、"), ("冒号", "："), ("分号", "；"),
        ]
        var out = ""
        var i = text.startIndex
        var quoteOpen = true // 下一个“引号”是开引号还是闭引号
        while i < text.endIndex {
            var matched = false
            if text[i...].hasPrefix("引号") {
                out += quoteOpen ? "“" : "”"
                quoteOpen.toggle()
                i = text.index(i, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
                matched = true
            } else {
                for (word, mark) in marks {
                    if text[i...].hasPrefix(word) {
                        out += mark
                        i = text.index(i, offsetBy: word.count, limitedBy: text.endIndex) ?? text.endIndex
                        matched = true
                        break
                    }
                }
            }
            if !matched {
                out.append(text[i])
                i = text.index(after: i)
            }
        }
        return out
    }

    /// 松手结束时给本次说话补句号（只做一次）：本次按住插进来的
    /// 一段话最后一个字是汉字、后面又没有任何标点，就在末尾补一个“。”；
    /// 最后已经是 ，。？！、：；…… “” 之一就不补；最后不是汉字也不补。
    private func finalizeVoiceSentence() {
        guard isVoiceInputting, voiceInsertedCount > 0 else { return }
        let base = min(voiceBaseIndex, chars.count)
        let end = base + voiceInsertedCount
        guard end > base, end <= chars.count else { return }
        guard let last = chars[end - 1].text, let lastChar = last.first, last.count == 1 else { return }
        let punctuation: Set<Character> = ["，", "。", "？", "！", "、", "：", "；", "…", "“", "”", "\"", "'", ",", ".", "?", "!"]
        if punctuation.contains(lastChar) { return }
        guard let scalar = lastChar.unicodeScalars.first,
              (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) else { return }
        let char = HWChar.typed("。", colorHex: UIColor(penColor).hexString, voiceGroupId: voiceGroupId)
        chars.insert(char, at: end)
        cursorIndex = end + 1
        voiceInsertedCount += 1
        dirty = true
    }

    /// 把一次识别结果（整句文字）落到便签上：先删掉本次按住说话期间
    /// 已经插进去的电子字，再把新整句按单个汉字插回同一位置。
    /// 识别是流式的，中间结果会不断修正（比如“今天”先出来“今”，
    /// 再改成“今天”），整句替换才能不留错字、不重复。
    /// 中文识别结果里常带空格分隔，去掉空格；标点符号留着；
    /// 口述的标点词（“逗号”“句号”……）在这里转成标点。
    private func applyVoiceResult(_ rawText: String) {
        guard isVoiceInputting else { return }
        let newText = punctuateVoiceText(rawText.replacingOccurrences(of: " ", with: ""))
        let base = min(voiceBaseIndex, chars.count)
        // 删掉上一次结果插的字（它们都在 base 开始的连续一段里）。
        // 如果这段字已经不在了（比如说话时另一只手删了字），就当没插过，
        // 从 base 重新开始记，免得光标越算越偏。
        if voiceInsertedCount > 0, base + voiceInsertedCount <= chars.count {
            chars.removeSubrange(base..<(base + voiceInsertedCount))
        } else {
            voiceInsertedCount = 0
        }
        // 从 base 开始，按单个汉字插回去，每个字一个 typed 字块，
        // 占 1 字宽，系统字体。墨色用当前笔色（默认 #111111 纯黑），和手写一个颜色。
        cursorIndex = base
        for glyph in newText {
            let char = HWChar.typed(String(glyph), colorHex: UIColor(penColor).hexString, voiceGroupId: voiceGroupId)
            chars.insert(char, at: min(cursorIndex, chars.count))
            cursorIndex += 1
        }
        voiceInsertedCount = newText.count
        dirty = true
    }

    /// 松手结束：先给本次说话补句号（finalizeVoiceSentence，只做一次），
    /// 再停引擎、停识别任务、清请求。插进去的电子字留着，
    /// 不删；下一次按住说话从当前光标处重新开始记。
    private func stopVoiceInput() {
        voicePressed = false
        voicePressHeld = false
        voiceRipple = false
        finalizeVoiceSentence()
        guard isVoiceInputting || voiceStarting else { return }
        voiceStarting = false
        stopVoiceEngineOnly()
        isVoiceInputting = false
        voiceInsertedCount = 0
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    /// 只停引擎和识别任务（不改 isVoiceInputting / 不清已插的字），
    /// 供 beginVoiceRecognition 开新任务前清场、和 stopVoiceInput 共用。
    private func stopVoiceEngineOnly() {
        if voiceEngine.isRunning { voiceEngine.stop() }
        voiceEngine.inputNode.removeTap(onBus: 0)
        voiceRequest?.endAudio()
        voiceRequest = nil
        voiceTask?.cancel()
        voiceTask = nil
    }

    /// 点录音字块：播着再点就停；播别的就先停掉再播这一段。
    /// 播放时字块上显示扬声器图标 + 走动的秒数；声音走扬声器（.defaultToSpeaker），
    /// 不然 .playAndRecord 默认走听筒，听着很小。
    private func toggleAudioPlay(_ char: HWChar) {
        if playingAudioId == char.id { stopAudioPlayback(); return }
        stopAudioPlayback()
        guard let mediaId = char.mediaId, let url = store.videoURL(for: mediaId) else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: .defaultToSpeaker)
            try session.setActive(true)
            let player = try AVAudioPlayer(contentsOf: url)
            audioPlayer = player
            playingAudioId = char.id
            playingSeconds = 0
            player.play()
            let dur = max(1, Int((char.durationSec ?? 0).rounded()))
            playingTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled { break }
                    playingSeconds += 1
                    if playingSeconds >= dur { stopAudioPlayback(); break }
                }
            }
        } catch { /* 播不出来就什么都不做 */ }
    }

    private func stopAudioPlayback() {
        playingTask?.cancel(); playingTask = nil
        audioPlayer?.stop(); audioPlayer = nil; playingAudioId = nil; playingSeconds = 0
    }

    /// 视频第一帧小图（封面），取不到就返回 nil（用灰底 + ▶ 代替）。
    private func videoPosterImage(for url: URL) -> UIImage? {
        let asset = AVAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 400, height: 400)
        guard let cg = try? gen.copyCGImage(at: CMTime(seconds: 0.1, preferredTimescale: 600), actualTime: nil) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func insertSpace() {
        chars.insert(.space(), at: min(cursorIndex, chars.count))
        cursorIndex += 1; dirty = true
    }

    private func insertLineBreak() {
        chars.insert(.lineBreak(), at: min(cursorIndex, chars.count))
        cursorIndex += 1; dirty = true
    }

    private func deleteCharBeforeCursor() {
        if !boardDrawingA.strokes.isEmpty || !boardDrawingB.strokes.isEmpty {
            // 板上有没上屏的笔画：先清空板，不删便签上的字。
            // 清板时也要取消两块板的定时器，不然定时器到时又去提交一次空画。
            autoCompleteTaskA?.cancel(); autoCompleteTaskB?.cancel()
            boardDrawingA = PKDrawing()
            boardDrawingB = PKDrawing()
            return
        }
        guard cursorIndex > 0 else { return }
        // 删字进撤销栈：记住被删的字和它原来的位置，点 ↩ 可以恢复回来
        deletedStack.append((char: chars[cursorIndex - 1], index: cursorIndex - 1))
        chars.remove(at: cursorIndex - 1)
        cursorIndex -= 1; dirty = true
    }

    private func restoreDeletedChar() {
        // 恢复：把刚删除的一个字插回原来的位置。连续删了多个字，可以连续恢复多次。
        // 只针对删字做撤销，不做全局撤销。
        guard let item = deletedStack.popLast() else { return }
        let at = min(item.index, chars.count)
        chars.insert(item.char, at: at)
        cursorIndex = at + 1; dirty = true
    }

    // MARK: - 悬浮计算器（v8）

    /// 计算器卡片：v10 改成宽 220pt、高约 300pt（按键跟着放大），约占便签页 1/3，
    /// 白底圆角带阴影。v12：整个面板按住可拖动（不只标题栏）；显示区一行小字
    /// 算式、一行结果；下面 4 列按键，够大好按；最下面是“填入便签”。
    private var calculatorPanel: some View {
        VStack(spacing: 5) {
            // 标题栏：只是一行标题 + ×，不挂手势——拖动改挂在整个面板根 VStack
            // 上（见面板最下面），按住面板身体任何地方都能拖。
            HStack(spacing: 4) {
                HStack(spacing: 4) {
                    Text("计算器")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.primary)
                    Spacer()
                }
                Button {
                    calcVisible = false
                    // v13：关面板也退出上屏模式，本组结束
                    calcUploadMode = false
                    calcUploadGroupId = nil
                    calcUploadText = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.black.opacity(0.06))
                        .clipShape(Circle())
                }
            }
            // v13：“上屏”模式开关——显示区上面（标题栏下面）的通栏小按钮，
            // 点一下点亮（绿底白字），再点一下熄灭；关面板（×）也退出。
            // 点亮后计算器不再算数，数字键/量词键点哪个就把哪个送上便签。
            Button {
                toggleCalcUploadMode()
            } label: {
                Text("上屏")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 30)
                    .background(calcUploadMode ? StyleB.green : StyleB.chipFill)
                    .foregroundStyle(calcUploadMode ? Color.white : Color.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            // 显示区：上面小字是正在算的算式（比如 12+），下面是当前输入 / 结果；
            // v10：结果字 20pt → 15pt，显示区做成浅灰圆角底 + 细边框，跟便签里的
            // 时间戳/语音框一个风格、大小差不多，不再是卡片里最大最粗的一行。
            // v13：点亮时显示区也变亮（绿 tint 底 + 绿边框），小字行显示
            // “上屏中”，大字行显示本组正在上的内容；熄灭恢复算式/结果。
            VStack(alignment: .trailing, spacing: 1) {
                Text(calcUploadMode ? "上屏中" : (calcExpression.isEmpty ? " " : calcExpression))
                    .font(.system(size: 11))
                    .foregroundStyle(calcUploadMode ? StyleB.greenDark : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                Text(calcUploadMode ? (calcUploadText.isEmpty ? "点数字或量词上屏" : calcUploadText) : calcDisplay)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(calcUploadMode ? StyleB.greenDark : (calcError ? Color.red : Color.primary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(calcUploadMode ? StyleB.green.opacity(0.12) : Color.black.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 9)) // v12：9pt = tile×0.3，和时间戳/语音框的圆角统一
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(calcUploadMode ? StyleB.green.opacity(0.6) : Color.black.opacity(0.18), style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)))
            // 按键：4 列；数字白底、运算符和等号用芯片底色区分
            HStack(spacing: 6) {
                calcKeyButton("C", isDisabled: calcUploadMode) { calcPressClear() }
                calcKeyButton("⌫", isDisabled: calcUploadMode) { calcPressBackspace() }
                calcKeyButton("÷", isOp: true) { calcPressOpOrUpload("÷") }
                calcKeyButton("×", isOp: true) { calcPressOpOrUpload("×") }
            }
            HStack(spacing: 6) {
                calcKeyButton("7") { calcPressDigitOrUpload("7") }
                calcKeyButton("8") { calcPressDigitOrUpload("8") }
                calcKeyButton("9") { calcPressDigitOrUpload("9") }
                calcKeyButton("−", isOp: true) { calcPressOpOrUpload("−") }
            }
            HStack(spacing: 6) {
                calcKeyButton("4") { calcPressDigitOrUpload("4") }
                calcKeyButton("5") { calcPressDigitOrUpload("5") }
                calcKeyButton("6") { calcPressDigitOrUpload("6") }
                calcKeyButton("+", isOp: true) { calcPressOpOrUpload("+") }
            }
            HStack(spacing: 6) {
                calcKeyButton("1") { calcPressDigitOrUpload("1") }
                calcKeyButton("2") { calcPressDigitOrUpload("2") }
                calcKeyButton("3") { calcPressDigitOrUpload("3") }
                calcKeyButton("=", isOp: true) { calcPressEqualsOrUpload() }
            }
            HStack(spacing: 6) {
                calcKeyButton("0") { calcPressDigitOrUpload("0") }
                calcKeyButton(".") { calcPressDotOrUpload() }
                // “填入便签”占两列宽（46.5×2+6=99pt），点一下才把结果填进便签，不自动填
                calcKeyButton("填入便签", isInsert: true, isDisabled: calcUploadMode) { calcInsertResult() }
                    .frame(width: 99)
            }
            // v13：量词格——只在点亮“上屏”模式后出现，平时不占地方。
            // 点哪个量词、就把那个词插进同一个框（和数字同组、同个
            // voiceGroupId）；没点过数字就直接点量词也行，词自己成框上屏。
            // 熄灭后收起来，面板恢复原来大小（面板是内容自适应高）。
            if calcUploadMode {
                HStack(spacing: 6) {
                    calcUnitButton("高")
                    calcUnitButton("宽")
                    calcUnitButton("长")
                    calcUnitButton("深")
                }
                HStack(spacing: 6) {
                    calcUnitButton("平方")
                    calcUnitButton("元")
                    calcUnitButton("米")
                }
                HStack(spacing: 6) {
                    calcUnitButton("元每平方米")
                    calcUnitButton("元每米")
                }
            }
        }
        .padding(8)
        .frame(width: 220)
        .background(StyleB.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        // v15：影子固定不变（拖动中、松手都不变），不再跟着拖动状态跳。
        .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 4)
        // v15：拖动闪烁根因——普通 .gesture 的 translation 是在面板自己
        // 的局部坐标系里算的，面板一动、坐标系跟着动，translation 来回跳；
        // 而且普通 gesture 优先级低于底下便签页 ScrollView，拖面板时便签
        // 页也会跟着滚。改回 highPriorityGesture（赢过 ScrollView），
        // translation 用全局坐标（coordinateSpace: .global），面板的移动
        // 不再反馈进 translation；minimumDistance 10 还在，点按（移动
        // 不到 10pt）归按键。改 offset 和松手限位都包 withAnimation(nil)。
        .highPriorityGesture(
            DragGesture(minimumDistance: 10, coordinateSpace: .global)
                .onChanged { g in
                    withAnimation(nil) {
                        calcOffset = CGSize(
                            width: calcDragBase.width + g.translation.width,
                            height: calcDragBase.height + g.translation.height)
                    }
                }
                .onEnded { _ in
                    // 别让卡片整个拖出屏幕找不回来：左右、上下各留一点余量
                    withAnimation(nil) {
                        calcOffset.width = min(max(calcOffset.width, -220), 20)
                        calcOffset.height = min(max(calcOffset.height, -8), 560)
                        calcDragBase = calcOffset
                    }
                }
        )
    }

    /// 计算器里一个按键：v10 跟着面板放大，字 17pt、高 36pt，整列等宽；
    /// 运算符用芯片底色，“填入便签”用绿底白字，一眼就能找到。
    private func calcKeyButton(_ title: String, isOp: Bool = false, isInsert: Bool = false, isDisabled: Bool = false, fontSize: CGFloat = 17, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: isInsert ? 14 : fontSize, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(isDisabled ? Color.black.opacity(0.03) : (isInsert ? StyleB.green : (isOp ? StyleB.chipFill : Color.black.opacity(0.05))))
                .foregroundStyle(isDisabled ? Color.secondary.opacity(0.6) : (isInsert ? Color.white : (isOp ? StyleB.greenDark : Color.primary)))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .disabled(isDisabled)
    }

    /// v13：量词键——字 13pt，长词自动缩小；点一下把这个词插进上屏那组。
    private func calcUnitButton(_ title: String) -> some View {
        calcKeyButton(title, fontSize: 13) { calcUploadGlyph(title) }
    }

    /// 数字显示：整数去掉 .0（20 不写成 20.0），最多 12 位有效数字。
    private func calcFormat(_ value: Double) -> String {
        if value.isNaN || value.isInfinite { return "错误" }
        if value == value.rounded(), abs(value) < 1e12 {
            return String(format: "%.0f", value)
        }
        return String(format: "%.10g", value)
    }

    /// 出错（比如除以 0）后按数字就先恢复成 0 再输，别让错误提示粘在显示区。
    private func calcResetErrorIfNeeded() {
        guard calcError else { return }
        calcDisplay = "0"; calcExpression = ""; calcAccumulator = nil
        calcPendingOp = nil; calcTypingNew = true; calcError = false
    }

    /// v13：上屏模式的开关。点亮时新生成一个 voiceGroupId（本组数字/量词
    /// 共用一个框）；熄灭时清掉，本组结束，下次点亮是新的一组。
    private func toggleCalcUploadMode() {
        if calcUploadMode {
            calcUploadMode = false
            calcUploadGroupId = nil
            calcUploadText = ""
        } else {
            calcUploadMode = true
            calcUploadGroupId = UUID()
            calcUploadText = ""
        }
    }

    /// v13：上屏模式下点数字/小数点/量词——逐字以 typed 字插到光标处，
    /// 带本组的 voiceGroupId（和“填入便签”、语音输入一样共用一个框，
    /// 小字 tile×0.42、按字算宽）；不经过计算逻辑，不改 calcDisplay 等。
    private func calcUploadGlyph(_ text: String) {
        guard calcUploadMode else { return }
        if calcUploadGroupId == nil { calcUploadGroupId = UUID() }
        let gid = calcUploadGroupId!
        let at = min(cursorIndex, chars.count)
        cursorIndex = at
        for ch in text {
            let char = HWChar.typed(String(ch), colorHex: UIColor(penColor).hexString, voiceGroupId: gid)
            chars.insert(char, at: min(cursorIndex, chars.count))
            cursorIndex += 1
        }
        calcUploadText += text
        dirty = true
        saveChars()
    }

    /// v15：上屏模式点亮时，运算符和等号也上屏（点一下把符号插进同一个框，
    /// 宽度直接复用 v12 的 typedGlyphWidthFactor，符号都是 0.34）；计算器
    /// 模式走原来的 calcPressOp / calcPressEquals。
    private func calcPressOpOrUpload(_ op: String) {
        if calcUploadMode { calcUploadGlyph(op) } else { calcPressOp(op) }
    }

    /// v16：上屏模式点等号——本组已上屏内容末尾是纯算式时，直接把
    /// “=结果”追加进同一个框（比如框里“25+36”点等号变“25+36=61”，
    /// 算式不重复上屏也不消失）；带量词也一样算（量词点的时候已经进框
    /// 了，量词留在框里不重复、不消失，比如“长3.5×2”点等号变
    /// “长3.5×2=7”、“25元+36元”变“25元+36元=61”）；算不了（没
    /// 运算符、算式以运算符结尾、除以 0、框空、只有量词）就跟 v15
    /// 一样只把“=”上上去。结果上屏后这一组不结束，后面还能继续点
    /// 数字/量词进同一个框。
    /// v17：结果的量词也推出来接在结果数字后面（“25元+36元”变
    /// “25元+36元=61元”、“长3.5×高2”变“=7平方”、“8米×5元每米”
    /// 变“=40元”），推导规则见 calcUploadExpressionResult。
    private func calcPressEqualsOrUpload() {
        if calcUploadMode {
            if let result = calcUploadExpressionResult() {
                calcUploadGlyph("=" + result)
            } else {
                calcUploadGlyph("=")
            }
        } else {
            calcPressEquals()
        }
    }

    /// v16：先把本组内容里的量词字符串去掉（量词点的时候已经进框了，
    /// 算的时候不带它，量词本身留在框里），再取末尾的纯算式（只含
    /// 数字、小数点、+ − × ÷ 的后缀，要求以数字开头、以数字结尾、
    /// 至少含一个运算符）从左往右算出结果（和计算器连按一个算法，
    /// 不是先乘除后加减），格式复用 calcFormat，负号用按键那个长
    /// 减号“−”保证占宽正确。算不了返回 nil。
    /// 例：“长3.5×2”去掉量词剩“3.5×2”→“7”；“25元+36元”→“61”；
    /// “25+36=61+9”末尾算式“61+9”（等号不是算式字符，自然截断）→“70”。
    /// v17：不再简单把量词删掉——把末尾算式段切成“数（可带前后量词/
    /// 标签）+ 运算符”交替的序列，按量纲把结果的量词也推出来，接在
    /// 结果数字后面。每个数带一个量纲（长度指数 l、钱指数 m）：高/宽/
    /// 长/深和米是 L¹，平方 L²，元 M¹，元每米 M¹L⁻¹，元每平方米
    /// M¹L⁻²，纯数字 (0,0)；一个数前后带的词量纲一致才算那个量纲
    /// （“长3.5米”标签和量词都是 L¹，还是 L¹），冲突（“长3.5元”）
    /// 算量纲不明。从左往右算的同时跟踪量纲：加减两边量纲一样才
    /// 保持，不一样就量纲不明（数字照算、结果不带量词）；乘法指数
    /// 相加、除法指数相减。最后量纲对上名字的才带量词：(1,0)→米，
    /// (2,0)→平方，(0,1)→元，(-1,1)→元每米，(-2,1)→元每平方米；
    /// (0,0) 和其他量纲不带量词。
    /// 例：“25元+36元”→“61元”；“长3.5×高2”→“7平方”；
    /// “8米×5元每米”→“40元”；“12平方×25元每平方米”→“300元”；
    /// “25元+36”加减量词不一样→“61”；“2元×3元”→“6”。
    private func calcUploadExpressionResult() -> String? {
        // 1. 分词：数字 / 运算符 / 量词标签（带量纲）/ 其他（等号等，
        //    截断算式）。量词名单就是量词格实际插入的字符串（标题本身），
        //    长词优先匹配，避免“元每平方米”被先拆成“元”“每”残渣。
        let unitWords: [(String, Int, Int)] = [
            ("元每平方米", -2, 1), ("元每米", -1, 1), ("平方", 2, 0),
            ("高", 1, 0), ("宽", 1, 0), ("长", 1, 0), ("深", 1, 0),
            ("元", 0, 1), ("米", 1, 0),
        ]
        var tokens: [CalcUploadToken] = []
        var rest = Substring(calcUploadText)
        while let ch = rest.first {
            if ch.isNumber || ch == "." {
                var numStr = ""
                while let c = rest.first, c.isNumber || c == "." {
                    numStr.append(c)
                    rest = rest.dropFirst()
                }
                if let value = Double(numStr) {
                    tokens.append(.number(value))
                } else {
                    tokens.append(.other) // 比如 "3.5.2"，算式到此截断
                }
            } else if ch == "+" || ch == "−" || ch == "×" || ch == "÷" {
                tokens.append(.op(ch))
                rest = rest.dropFirst()
            } else if let match = unitWords.first(where: { rest.hasPrefix($0.0) }) {
                tokens.append(.word(l: match.1, m: match.2))
                rest = rest.dropFirst(match.0.count)
            } else {
                tokens.append(.other)
                rest = rest.dropFirst()
            }
        }
        // 2. 取末尾的算式段：等号和其他字符截断（和 v16 一样，
        //    “25+36=61+9”末尾算式是“61+9”）。
        var tail: [CalcUploadToken] = []
        for token in tokens.reversed() {
            if case .other = token { break }
            tail.append(token)
        }
        tail.reverse()
        // 3. 切成“数（可带前后量词/标签）+ 运算符”交替的序列，
        //    逐个解析每个数的量纲。
        func parseOperand(from start: Int) -> (value: Double, dim: (l: Int, m: Int)?, next: Int)? {
            var j = start
            var dims: [(Int, Int)] = []
            while j < tail.count, case .word(let l, let m) = tail[j] {
                dims.append((l, m))
                j += 1
            }
            guard j < tail.count, case .number(let value) = tail[j] else { return nil }
            j += 1
            while j < tail.count, case .word(let l, let m) = tail[j] {
                dims.append((l, m))
                j += 1
            }
            // 量纲：没带词 = (0,0)；带的词量纲全一样 = 那个量纲；
            // 冲突 = 不明（nil），数字照算、结果不带量词。
            let dim: (l: Int, m: Int)?
            if dims.isEmpty {
                dim = (0, 0)
            } else if dims.allSatisfy({ $0.0 == dims[0].0 && $0.1 == dims[0].1 }) {
                dim = (dims[0].0, dims[0].1)
            } else {
                dim = nil
            }
            return (value, dim, j)
        }
        guard let first = parseOperand(from: 0) else { return nil }
        var operands: [(value: Double, dim: (l: Int, m: Int)?)] = [(first.value, first.dim)]
        var operators: [Character] = []
        var i = first.next
        while i < tail.count {
            guard case .op(let op) = tail[i] else { return nil }
            operators.append(op)
            i += 1
            guard let operand = parseOperand(from: i) else { return nil }
            operands.append((operand.value, operand.dim))
            i = operand.next
        }
        guard !operators.isEmpty else { return nil }
        // 4. 从左往右算（和计算器连按一个算法），同时跟踪量纲。
        var result = operands[0].value
        var resultDim = operands[0].dim
        for (idx, op) in operators.enumerated() {
            let rhs = operands[idx + 1]
            switch op {
            case "+":
                result += rhs.value
                if let a = resultDim, let b = rhs.dim, a.l == b.l, a.m == b.m {
                    // 两边量纲一样，保持
                } else {
                    resultDim = nil
                }
            case "−":
                result -= rhs.value
                if let a = resultDim, let b = rhs.dim, a.l == b.l, a.m == b.m {
                    // 两边量纲一样，保持
                } else {
                    resultDim = nil
                }
            case "×":
                result *= rhs.value
                if let a = resultDim, let b = rhs.dim {
                    resultDim = (a.l + b.l, a.m + b.m)
                } else {
                    resultDim = nil
                }
            case "÷":
                if rhs.value == 0 { return nil }
                result /= rhs.value
                if let a = resultDim, let b = rhs.dim {
                    resultDim = (a.l - b.l, a.m - b.m)
                } else {
                    resultDim = nil
                }
            default:
                return nil
            }
        }
        guard result.isFinite else { return nil }
        let formatted = calcFormat(result)
        let numberText = formatted.hasPrefix("-") ? "−" + formatted.dropFirst() : formatted
        // 5. 量纲对上名字才带量词，推不出来只上“=结果”。
        var unitText = ""
        if let d = resultDim {
            switch (d.l, d.m) {
            case (1, 0): unitText = "米"
            case (2, 0): unitText = "平方"
            case (0, 1): unitText = "元"
            case (-1, 1): unitText = "元每米"
            case (-2, 1): unitText = "元每平方米"
            default: unitText = ""
            }
        }
        return numberText + unitText
    }

    /// v13：上屏模式点亮时，数字键/小数点键不再往计算器里输数字，
    /// 而是把这个数字送上便签；计算器模式走原来的 calcPressDigit/Dot。
    private func calcPressDigitOrUpload(_ d: String) {
        if calcUploadMode { calcUploadGlyph(d) } else { calcPressDigit(d) }
    }
    private func calcPressDotOrUpload() {
        if calcUploadMode { calcUploadGlyph(".") } else { calcPressDot() }
    }

    private func calcPressDigit(_ d: String) {
        calcResetErrorIfNeeded()
        if calcTypingNew {
            calcDisplay = d; calcTypingNew = false
        } else if calcDisplay == "0" {
            calcDisplay = d
        } else if calcDisplay.count < 12 {
            calcDisplay += d
        }
    }

    private func calcPressDot() {
        calcResetErrorIfNeeded()
        if calcTypingNew {
            calcDisplay = "0."; calcTypingNew = false
        } else if !calcDisplay.contains(".") {
            calcDisplay += "."
        }
    }

    /// 四则运算：除以 0 返回 nil，调用方改显示“不能除以 0”，不闪退。
    private func calcApply(_ op: String, _ lhs: Double, _ rhs: Double) -> Double? {
        switch op {
        case "+": return lhs + rhs
        case "−": return lhs - rhs
        case "×": return lhs * rhs
        case "÷": return rhs == 0 ? nil : lhs / rhs
        default: return nil
        }
    }

    /// 按运算符：前面已有待算的式子且刚输完右操作数，就先算出来再挂新运算符，
    /// 这样 12+8=20 后再按 ×2 能接着算；只按运算符换运算符（+ 按成 −）不算。
    private func calcPressOp(_ op: String) {
        calcResetErrorIfNeeded()
        guard let current = Double(calcDisplay) else { return }
        if let pending = calcPendingOp, let acc = calcAccumulator, !calcTypingNew {
            guard let result = calcApply(pending, acc, current) else {
                calcShowError(); return
            }
            calcAccumulator = result
            calcDisplay = calcFormat(result)
        } else if calcAccumulator == nil {
            calcAccumulator = current
        }
        calcPendingOp = op
        calcExpression = "\(calcFormat(calcAccumulator ?? current))\(op)"
        calcTypingNew = true
    }

    private func calcPressEquals() {
        calcResetErrorIfNeeded()
        guard let pending = calcPendingOp, let acc = calcAccumulator,
              let current = Double(calcDisplay) else { return }
        guard let result = calcApply(pending, acc, current) else {
            calcShowError(); return
        }
        calcExpression = "\(calcFormat(acc))\(pending)\(calcFormat(current))="
        calcDisplay = calcFormat(result)
        calcAccumulator = nil
        calcPendingOp = nil
        calcTypingNew = true
    }

    private func calcShowError() {
        calcDisplay = "不能除以 0"
        calcExpression = ""
        calcAccumulator = nil
        calcPendingOp = nil
        calcTypingNew = true
        calcError = true
    }

    private func calcPressClear() {
        calcDisplay = "0"; calcExpression = ""; calcAccumulator = nil
        calcPendingOp = nil; calcTypingNew = true; calcError = false
    }

    private func calcPressBackspace() {
        if calcError { calcPressClear(); return }
        if calcTypingNew { return }
        if calcDisplay.count <= 1 {
            calcDisplay = "0"; calcTypingNew = true
        } else {
            calcDisplay.removeLast()
        }
    }

    /// “填入便签”：只填“=”+结果（比如结果 36 就填“=36”），不填整个算式；
    /// 整段共用一个新 UUID，走 voiceGroupId 的分组渲染，和语音整句话一样
    /// 共用一个浅灰圆角框（小字 tile×0.42、紧间距 tile×0.5，跟时间戳一个
    /// 风格）。填完光标移到这段后面，走现有 saveChars() 保存。出错提示
    /// 不是数字，不填；必须用户点了才填。
    private func calcInsertResult() {
        guard !calcUploadMode, !calcError, Double(calcDisplay) != nil else { return }
        let result = "=" + calcDisplay
        let gid = UUID()
        let at = min(cursorIndex, chars.count)
        cursorIndex = at
        for ch in result {
            let char = HWChar.typed(String(ch), colorHex: UIColor(penColor).hexString, voiceGroupId: gid)
            chars.insert(char, at: min(cursorIndex, chars.count))
            cursorIndex += 1
        }
        dirty = true
        saveChars()
    }

    // MARK: - Save / back / share

    private func saveChars() {
        store.updateNoteChars(note, to: chars)
    }

    private func onBack() {
        // 返回直接保存，不再弹“是否保存”：两块板上未上屏的笔画先提交上去
        if isVoiceInputting || voiceStarting { stopVoiceInput() }
        if isRecording { stopAudioRecord() }
        stopAudioPlayback()
        if !boardDrawingA.strokes.isEmpty { commitBoard(0) }
        if !boardDrawingB.strokes.isEmpty { commitBoard(1) }
        autoCompleteTaskA?.cancel(); autoCompleteTaskB?.cancel()
        saveChars(); dirty = false
        store.autoBackup() // 退出写字页就静默备份一次（不用弹框、不用点），防丢数据
        dismiss()
    }

    private func shareNote() {
        // 点“分享”直接弹出系统分享界面：生成便签图片后，用 UIKit 直接弹出
        // UIActivityViewController，不再先出一个预览页（SharePreviewView）
        // 让用户再点一次“分享这张便签”。
        var copy = note
        copy.chars = chars
        // v17：分享图跟横线开关走——开着带淡虚线，关着没有。
        guard let data = NotePageImageRenderer.pngData(note: copy, ruledLines: showRuledLines) else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("便签-\(note.id.uuidString.prefix(8)).png")
        try? data.write(to: url)
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
              let window = scene.windows.first(where: { $0.isKeyWindow }),
              var top = window.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        top.present(activity, animated: true)
    }
}

// MARK: - 相机（拍照或录像）

/// 系统相机：拍照和录像都能用。PhotosPicker 只能从相册选，拍照片/视频得走它。
struct CameraPickerView: UIViewControllerRepresentable {
    enum CameraResult {
        case photo(UIImage)
        case video(URL)
    }

    var onDone: (CameraResult?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.videoQuality = .typeMedium
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var onDone: (CameraResult?) -> Void
        init(onDone: @escaping (CameraResult?) -> Void) { self.onDone = onDone }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                onDone(.photo(image))
            } else if let url = info[.mediaURL] as? URL {
                onDone(.video(url))
            } else {
                onDone(nil)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onDone(nil)
        }
    }
}

// MARK: - 插入画板

/// 画板浮层：底色、画笔颜色、粗细都能选，画完点完成就插进便签，占一个字块。
struct BoardInsertView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: NoteStore
    var onDone: (PKDrawing, String) -> Void

    @State private var drawing = PKDrawing()
    @State private var bgHex = "#ffffff"
    @State private var penHex = "#111111"
    // 粗细和写字板共用设置里的档位（store.settings.penLevel），调一次两边都粗。

    private let bgColors = ["#ffffff", "#ffffd0", "#c7e6ff", "#ffd9de", "#ccf7e0"]
    private let penHexes = ["#111111", "#e03131", "#1971c2"]

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    Text("底色").font(.subheadline).foregroundStyle(.secondary)
                    ForEach(bgColors, id: \.self) { hex in
                        Button {
                            bgHex = hex
                        } label: {
                            Circle().fill(Color(hex: hex)).frame(width: 22, height: 22)
                                .overlay(Circle().stroke(Color.primary.opacity(bgHex == hex ? 0.8 : 0.2), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)))
                        }
                    }
                    ColorPicker("", selection: Binding(
                        get: { Color(hex: bgHex) },
                        set: { bgHex = UIColor($0).hexString }
                    ))
                    .labelsHidden()
                    .frame(width: 22, height: 22)
                    Spacer()
                    Button("清空") { drawing = PKDrawing() }
                        .font(.subheadline)
                }
                HStack(spacing: 12) {
                    Text("画笔").font(.subheadline).foregroundStyle(.secondary)
                    ForEach(penHexes, id: \.self) { hex in
                        Button {
                            penHex = hex
                        } label: {
                            Circle().fill(Color(hex: hex)).frame(width: 22, height: 22)
                                .overlay(Circle().stroke(Color.primary.opacity(penHex == hex ? 0.8 : 0), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)))
                        }
                    }
                    ColorPicker("", selection: Binding(
                        get: { Color(hex: penHex) },
                        set: { penHex = UIColor($0).hexString }
                    ))
                    .labelsHidden()
                    .frame(width: 22, height: 22)
                    Slider(value: Binding(get: { Double(store.settings.penLevel) }, set: { store.settings.penLevel = Int($0); store.save() }), in: 1...10, step: 1)
                }
                PencilKitCanvas(drawing: $drawing, penStyle: .pen,
                                penColor: UIColor(Color(hex: penHex)),
                                penWidth: penWidth(forLevel: store.settings.penLevel),
                                isEraser: false)
                    // 画布撑满剩下的地方、直接到底：以前只有 280pt 高，
                    // 画的东西一多就画不下。下面不再留空白 Spacer。
                    .frame(maxHeight: .infinity)
                    .background(Color(hex: bgHex))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)))
            }
            .padding()
            .navigationTitle("插入画板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        guard !drawing.strokes.isEmpty else { return }
                        onDone(drawing, bgHex)
                    }
                    .disabled(drawing.strokes.isEmpty)
                }
            }
            .onAppear { bgHex = "#ffffff"; drawing = PKDrawing() } // 每次打开都默认白底
        }
    }
}

// MARK: - 大图 / 大视频 / 放大画板查看器

/// 点图片 / 视频 / 画板字块后打开：图片看大图，视频用系统播放器播，画板放大看。
struct MediaViewerView: View {
    @EnvironmentObject private var store: NoteStore
    @Environment(\.dismiss) private var dismiss
    let char: HWChar

    var body: some View {
        NavigationStack {
            Group {
                switch char.type {
                case .image:
                    if let uiImage = char.uiImage {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Text("这张图片打不开了")
                    }
                case .video:
                    if let mediaId = char.mediaId, let url = store.videoURL(for: mediaId) {
                        VideoPlayer(player: AVPlayer(url: url))
                    } else {
                        Text("这个视频找不到了，可能已经被删掉")
                    }
                case .board:
                    ZStack {
                        Color(hex: char.boardBgHex ?? "#ffffff")
                        if let drawing = char.drawing, !drawing.strokes.isEmpty {
                            let thick = thickenedDrawing(drawing)
                            let bounds = thick.bounds.insetBy(dx: -6, dy: -6)
                            Image(uiImage: thick.image(from: bounds, scale: 3))
                                .resizable()
                                .scaledToFit()
                        }
                    }
                default:
                    Text("打不开这个内容")
                }
            }
            .padding()
            .navigationTitle(char.type == .video ? "视频" : char.type == .board ? "画板" : "图片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Reminder screen (separate screen, like the original)

struct ReminderView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var enabled: Bool
    @Binding var date: Date
    var onApply: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Toggle("在指定日期提醒我", isOn: $enabled)
                if enabled {
                    DatePicker("提醒时间", selection: $date, in: Date()...)
                        .datePickerStyle(.graphical)
                }
            }
            .navigationTitle("提醒")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { onApply(); dismiss() }
                }
            }
        }
    }
}
