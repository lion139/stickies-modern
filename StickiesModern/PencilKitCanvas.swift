import SwiftUI
import PencilKit

/// v12：typed 小字按字形算占宽（单位：tile 的倍数），编辑器（NoteEditorView）
/// 和分享渲染（NotePageImageRenderer）共用同一张表。
/// 汉字/全角字 0.5；英文字母/数字 0.34；小数点和窄标点 0.2；= + − × ÷ 0.34；空格 0.25。
/// 之前每字统一占 0.5，“=3.5”里的小数点只有约 3pt 宽，格子里左右各空一大截，
/// 看着跟语音（汉字满宽）完全不一样；按字算宽后整段只占约 1.22 字块。
func typedGlyphWidthFactor(_ ch: Character) -> CGFloat {
    switch ch {
    case " ", "　": return 0.25
    case ".", ",", "?", "!", ";", ":", "、", "，", "。", "：", "；", "？", "！": return 0.2
    case "=", "+", "-", "−", "×", "÷": return 0.34
    default:
        if ch.isASCII, ch.isLetter || ch.isNumber { return 0.34 }
        return 0.5
    }
}

// MARK: - Pen styles (the original's three board pens)
enum PenStyle: String, CaseIterable, Identifiable {
    case pen      // 签字笔 (default)
    case flat     // 扁尖钢笔
    case brush    // 硬毫毛笔

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pen: return "签字笔"
        case .flat: return "扁尖钢笔"
        case .brush: return "硬毫毛笔"
        }
    }

    var systemImage: String {
        switch self {
        case .pen: return "pencil"
        case .flat: return "pencil.tip"
        case .brush: return "paintbrush"
        }
    }

    /// PencilKit has no exact "flat nib" / "hard brush" tools; these are
    /// the closest native equivalents. The board is a continuous strip
    /// now: several characters can be written in one go and are committed
    /// as a batch, split by horizontal gap — not one character per board
    /// clear any more. The ink itself is unchanged: PKInkingTool(.pen)
    /// keeps the force/speed width variation and the tapered ends.
    /// NOTE: do NOT use `.fountainPen` here — it is iOS 17+ only and is
    /// not even declared in the iOS 16.4 SDK that Xcode 14.5 ships, so
    /// the project would not compile at all. `.marker` is the closest
    /// flat-nib feel available on iOS 16.
    func inkingTool(color: UIColor, width: CGFloat) -> PKInkingTool {
        switch self {
        case .pen: return PKInkingTool(.pen, color: color, width: width)
        case .flat: return PKInkingTool(.marker, color: color, width: width * 1.4)
        case .brush: return PKInkingTool(.marker, color: color, width: width * 1.3)
        }
    }
}

/// The bottom handwriting board (HWBoardView in the original).
/// One character at a time: the user writes here, the editor commits
/// the board's drawing into a single HWChar when writing stops or
/// the user taps 完成. Finger + Apple Pencil both work.
/// `drawing` is the board's current (uncommitted) drawing only —
/// committed characters live in the note's `chars`, never here.
struct PencilKitCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    var penStyle: PenStyle
    var penColor: UIColor
    var penWidth: CGFloat
    var isEraser: Bool
    /// 笔落下 / 抬起时回调（true = 笔落下正在写，false = 笔抬起）。
    /// 编辑页用它在笔还按着的时候取消自动完成定时器——字没写完、
    /// 笔还按在板上时，绝对不能上屏。
    var onToolUseChanged: ((Bool) -> Void)? = nil

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.drawing = drawing
        canvas.delegate = context.coordinator
        canvas.alwaysBounceVertical = true
        canvas.drawingPolicy = .anyInput
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        // 只在“外面”改了画的时候才把画布重设：提交（commitBoard）把字拿走、
        // 清板、切单双板，这些是外面改的，要同步到画布上。
        // 正在写字的时候千万别重设：画布上的笔画一直在长，传回界面的
        // drawing（经 DispatchQueue.main.async）总比画布上慢半拍；
        // 以前这里一律 `canvas.drawing = drawing`，每次刷新都把画布上的
        // 笔画截回半拍前的旧样子——正在写的笔画被一截一截往回砍，
        // 墨迹跟不上手、发涩、还会把字拆开。原版手写那么顺，就是因为
        // 画布上的墨只往前长，从来不被往回截。
        // Coordinator 记着画布最后一次上报的画（lastReportedDrawing）：
        // 只有 drawing 和它不一样（即这画不是画布自己上报的，是外面改的），
        // 才重设画布。
        if canvas.drawing != drawing && drawing != context.coordinator.lastReportedDrawing {
            canvas.drawing = drawing
        }
        // 笔只在颜色 / 粗细 / 笔型真的变了的时候才重设：每次刷新都重设会打断
        // 正在写的笔画，墨迹就跟不上手。Coordinator 记着上次设过的笔。
        let toolKey = "\(penStyle.rawValue)-\(penColor.hexString)-\(penWidth)-\(isEraser)"
        if context.coordinator.lastToolKey != toolKey {
            context.coordinator.lastToolKey = toolKey
            if isEraser {
                canvas.tool = PKEraserTool(.vector)
            } else {
                canvas.tool = penStyle.inkingTool(color: penColor, width: penWidth)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        var parent: PencilKitCanvas
        /// 上次设到画布上的笔（颜色 / 粗细 / 笔型 / 橡皮），没变就不重设。
        var lastToolKey: String?
        /// 画布最后一次上报的画（canvasViewDrawingDidChange 里记的）。
        /// updateUIView 靠它判断：drawing 变了是画布自己写的（别碰画布），
        /// 还是外面改的（提交 / 清板，要同步到画布上）。
        var lastReportedDrawing: PKDrawing?
        init(_ parent: PencilKitCanvas) { self.parent = parent }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            // 注意：不要在这里直接写 parent.drawing——updateUIView 里给画布
            // 设 drawing 时也会同步触发这个回调，直接写会在 SwiftUI 正画界面
            // 的时候改状态，Xcode 就报 "Modifying state during view update"。
            // 丢到下一轮主线程再写，效果一样，警告就没了。
            // 还要注意：不要在外面先把 drawing 抓出来再丢进去——提交（commitBoard）
            // 可能正好发生在抓取和写入之间，抓到的就是提交前的旧笔画，
            // 写回去会把已经上屏的字又放回板上、重复提交一次。
            // 在下一轮里现读现写，读到的永远是当前最新的。
            DispatchQueue.main.async {
                let current = canvasView.drawing
                self.lastReportedDrawing = current
                self.parent.drawing = current
            }
        }

        /// 笔落下：正在写，告诉编辑页取消自动完成定时器（笔还按着，字不能上屏）。
        func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
            parent.onToolUseChanged?(true)
        }

        /// 笔抬起：这画写完了，告诉编辑页重新排自动完成定时器。
        func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
            parent.onToolUseChanged?(false)
        }
    }
}

// MARK: - One character tile on the note page (HWPageView)

/// Renders a single HWChar as a tile. Handwritten chars are drawn
/// 展示加粗系数：存下来的笔画按原宽度存，展示（字块 / 分享图 / 放大查看）时
/// 把每一点的粗细统一 ×1.5，显示出来就粗一圈；新字旧字一样粗，
/// 不用改已存数据；板上实时画的墨迹不走这里，粗细不动。
/// 保持 1.5，不要改成 1.0：商店版就是粗、浓的，板上大字笔画约占字高 7-8%，
/// 上面小字笔画约占 11%，上下字重要一致且都偏粗；改成 1.0 上面会比板上
/// 明显细、发飘。默认档位也已从 4 调到 7（笔宽约 5.8pt → 9.4pt）。
let DISPLAY_WIDTH_BOOST: CGFloat = 1.5

/// 粗细档位 1...10 -> 笔宽（pt）。档位 7（默认）约 9.4pt，档位 4 约 5.8pt，档位 10 约 13pt。
/// 以前是 0.5 + 档位*0.5，最大才 5.5pt，用户调到最粗也觉得细。
/// 写字板和插入画板都用这一套，档位存在设置里（AppSettings.penLevel）。
func penWidth(forLevel level: Int) -> CGFloat {
    1.0 + CGFloat(max(1, min(10, level))) * 1.2
}

/// 把一幅画的每一点粗细放大 factor 倍再重建（只改展示，不动原数据）。
func thickenedDrawing(_ drawing: PKDrawing, factor: CGFloat = DISPLAY_WIDTH_BOOST) -> PKDrawing {
    let strokes = drawing.strokes.map { stroke in
        let points = stroke.path.map { pt in
            PKStrokePoint(location: pt.location, timeOffset: pt.timeOffset,
                          size: CGSize(width: pt.size.width * factor, height: pt.size.height * factor),
                          opacity: pt.opacity, force: pt.force, azimuth: pt.azimuth, altitude: pt.altitude)
        }
        return PKStroke(ink: stroke.ink, path: PKStrokePath(controlPoints: points, creationDate: stroke.path.creationDate))
    }
    return PKDrawing(strokes: strokes)
}

/// from their PKDrawing, cropped to the strokes' bounding box;
/// space / line break render as empty space of the right width.
/// Time stamps render as a 2.5-tile-wide stamp; images, videos,
/// boards and audio recordings each take exactly one tile
/// (tap to view large / play / zoom / play the recording).
struct HWCharTileView: View {
    let char: HWChar
    let tileSize: CGFloat
    /// 录音字正在播放时：显示播放图标 + 走动的秒数（编辑器里传进来；卡片和分享图不用）。
    var isPlaying: Bool = false
    var playingSeconds: Int = 0

    var body: some View {
        Group {
            switch char.type {
            case .hand:
                if let image = charImage() {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: tileSize, height: tileSize)
                } else {
                    Color.clear.frame(width: tileSize, height: tileSize)
                }
            case .space:
                Color.clear.frame(width: tileSize * 0.5, height: tileSize)
            case .lineBreak:
                Color.clear.frame(width: 0, height: 4)
            case .text:
                // 插入的时间：一个逻辑字存整串时间，画成宽 2.5 字块的小印章，
                // 字按宽度自适应缩小、不换行（minimumScaleFactor）
                Text(char.text ?? "")
                    .font(.system(size: tileSize * 0.42, weight: .semibold))
                    .foregroundStyle(Color(hex: char.textColorHex ?? "#111111"))
                    .lineLimit(1)
                    .minimumScaleFactor(0.35)
                    .frame(width: tileSize * 2.5, height: tileSize)
                    .background(Color.black.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: tileSize * 0.3))
                    .overlay(RoundedRectangle(cornerRadius: tileSize * 0.3).stroke(Color.black.opacity(0.18), style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)))
            case .typed:
                // 语音输入的电子字：v8 再小一号（tile×0.42，约 12.6pt）。
                // 带分组的整句话不在这里画框——pageRows 已把同一分组归并成一个框；
                // 这里只画单个字本身，供没带分组的旧数据（voiceGroupId 为空）兜底用，不加框。
                // 只改字号，别动它占的格宽，这个 case 和手写/图片共用一格。
                Text(char.text ?? "")
                    .font(.system(size: tileSize * 0.42))
                    .foregroundStyle(Color(hex: char.textColorHex ?? "#111111"))
                    .frame(width: tileSize, height: tileSize)
            case .image:
                // 插入的图片：只占一个字块，按比例缩着放，点开看大图
                // v10：和时间戳/语音框统一——圆角边框（黑 0.18、1pt）+ 柔和阴影
                if let uiImage = char.uiImage {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: tileSize, height: tileSize)
                        .clipShape(RoundedRectangle(cornerRadius: tileSize * 0.3))
                        .overlay(RoundedRectangle(cornerRadius: tileSize * 0.3).stroke(Color.black.opacity(0.18), style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)))
                        .shadow(color: .black.opacity(0.10), radius: 6, x: 0, y: 2)
                } else {
                    Color.clear.frame(width: tileSize, height: tileSize)
                }
            case .video:
                // 插入的视频：只占一个字块，第一帧小图 + 一个 ▶ 标记，点开播放
                // v10：和图片一样加圆角边框 + 柔和阴影，整体统一
                ZStack {
                    if let poster = char.posterImage {
                        Image(uiImage: poster)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color(white: 0.2)
                    }
                    Image(systemName: "play.fill")
                        .font(.system(size: tileSize * 0.32))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .frame(width: tileSize, height: tileSize)
                .clipShape(RoundedRectangle(cornerRadius: tileSize * 0.3))
                .overlay(RoundedRectangle(cornerRadius: tileSize * 0.3).stroke(Color.black.opacity(0.18), style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)))
                .shadow(color: .black.opacity(0.10), radius: 6, x: 0, y: 2)
            case .board:
                // 插入的画板：只占一个字块，先铺底色再画笔画，点开放大看
                // v10：和图片/视频一样加圆角边框 + 柔和阴影，整体统一
                ZStack {
                    Color(hex: char.boardBgHex ?? "#ffffff")
                    if let image = charImage() {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: tileSize, height: tileSize)
                    }
                }
                .frame(width: tileSize, height: tileSize)
                .clipShape(RoundedRectangle(cornerRadius: tileSize * 0.3))
                .overlay(RoundedRectangle(cornerRadius: tileSize * 0.3).stroke(Color.black.opacity(0.18), style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round)))
                .shadow(color: .black.opacity(0.10), radius: 6, x: 0, y: 2)
            case .audio:
                // 插入的录音：只占一个字块，麦克风图标 + 时长小字，点一下播放/暂停。
                // 正在播放时：换成扬声器波纹图标 + 走动的秒数，让人一眼看到它在播。
                VStack(spacing: 1) {
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "mic.fill")
                        .font(.system(size: tileSize * 0.34))
                    Text(isPlaying ? formatAudioDuration(Double(playingSeconds)) : formatAudioDuration(char.durationSec ?? 0))
                        .font(.system(size: tileSize * 0.2, weight: .semibold))
                }
                .foregroundStyle(isPlaying ? StyleB.greenDark : Color.primary)
                .frame(width: tileSize, height: tileSize)
            }
        }
    }

    private func charImage() -> UIImage? {
        guard let drawing = char.drawing, !drawing.strokes.isEmpty else { return nil }
        let thick = thickenedDrawing(drawing)
        let bounds = thick.bounds.insetBy(dx: -6, dy: -6)
        return thick.image(from: bounds, scale: UIScreen.main.scale)
    }
}

/// Render a whole note page (characters in reading flow) to a
/// shareable PNG. Used for thumbnails and for 分享.
/// Renders ALL characters (no truncation); height grows with content.
/// Tile size scales with the requested width (72 pt at the 800 pt share
/// width, ~27 pt at the 300 pt thumbnail width), and the image is drawn
/// at the device scale, so thumbnails stay sharp on 3x screens.
/// Time stamps take 2.5 tiles; images, videos and boards take one tile each.
/// `minHeight` is 800 for the share image, but thumbnails pass a small
/// value so a short note does not get a mostly-empty tall image.
/// `maxHeight` is only for home-page thumbnails: the card is a fixed
/// size (220×168 in the web version), so the renderer stops placing
/// characters once the next row would not fit — a short note shows
/// fully, a long note shows only the first part that fits, and the
/// card never grows taller.
// MARK: - B 风格滑动条（粗细条）
// 系统 Slider 的轨道是浅灰的，和 B 风格不搭。这里按效果图画：米色轨道、
// 绿色填充、白圆钮带阴影。只给粗细条用，范围固定 1...10（和原来的 Slider 一样）。
// 注意：不走 SliderStyle 协议——Xcode 14.5 上它报 "Cannot find type 'SliderStyle' in scope"。
// 直接做成一个普通 View：拖动 / 点按时改绑定的值，轨道和圆钮画出来是一样的效果。
struct BThicknessSlider: View {
    @Binding var value: Double // 1...10

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = min(1, max(0, (value - 1) / 9))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(StyleB.sliderTrack)
                    .frame(height: 6)
                RoundedRectangle(cornerRadius: 3)
                    .fill(StyleB.green)
                    .frame(width: max(0, width * fraction), height: 6)
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.25), radius: 3, x: 0, y: 1)
                    .frame(width: 22, height: 22)
                    .offset(x: max(0, min(width - 22, width * fraction - 11)))
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let f = min(1, max(0, g.location.x / max(1, width)))
                        value = (1 + f * 9).rounded()
                    }
            )
        }
        .frame(height: 22)
    }
}

enum NotePageImageRenderer {
    // v17：ruledLines 跟编辑器横线开关走——开着时分享图每一行底下
    // 一条淡虚线，关着时一条没有；首页卡片不传，默认关、不带横线。
    static func pngData(note: StickyNote, width: CGFloat = 800, minHeight: CGFloat = 800, maxHeight: CGFloat? = nil, ruledLines: Bool = false) -> Data? {
        let tile = width * 0.09 * CGFloat(note.fontSize / 0.75)
        let pad = width / 20
        // One layout pass: every char gets a rect. A time stamp is
        // 2.5 tiles wide; images, videos and boards each take one tile.
        struct Placement { let char: HWChar; let rect: CGRect }
        var placements: [Placement] = []
        var cx = pad, cy = pad, bottom = pad
        charLoop: for char in note.chars {
            // 卡片画满了：下一行装不下就停，后面的字省略（和网页版卡片一样）
            if let maxH = maxHeight, cy + tile > maxH { break charLoop }
            switch char.type {
            case .lineBreak:
                cx = pad; cy += tile + 6
            case .space:
                cx += tile * 0.5
            case .text:
                let w = tile * 2.5
                if cx + w > width - pad { cx = pad; cy += tile + 6 }
                if let maxH = maxHeight, cy + tile > maxH { break charLoop }
                placements.append(Placement(char: char, rect: CGRect(x: cx, y: cy, width: w, height: tile)))
                bottom = max(bottom, cy + tile)
                cx += w + 4
            case .typed:
                // v12：每字占宽按字形算（typedGlyphWidthFactor，和编辑器共用一张表），
                // 字按 rect 中心画、字号不变（高×0.42），居中不会歪；
                // 框宽由 rect 的 maxX-minX 得出，跟着收窄。
                let tw = (char.text ?? "").reduce(0) { $0 + typedGlyphWidthFactor($1) * tile }
                if cx + tw > width - pad { cx = pad; cy += tile + 6 }
                if let maxH = maxHeight, cy + tile > maxH { break charLoop }
                placements.append(Placement(char: char, rect: CGRect(x: cx, y: cy, width: tw, height: tile)))
                bottom = max(bottom, cy + tile)
                cx += tw + 4
            case .image, .video, .board, .hand, .audio:
                if cx + tile > width - pad { cx = pad; cy += tile + 6 }
                if let maxH = maxHeight, cy + tile > maxH { break charLoop }
                placements.append(Placement(char: char, rect: CGRect(x: cx, y: cy, width: tile, height: tile)))
                bottom = max(bottom, cy + tile)
                cx += tile + 4
            }
        }
        let height = min(maxHeight ?? .infinity, max(minHeight, bottom + pad))
        // v17：横线开着时，算出每一行底下的线在哪（行顶从 pad 起、
        // 步距 tile+6，和上面排版一个步距，跟分享图里实际的行对齐；
        // 超出图高的行不画）。关着时是空的，一条线没有。
        var ruledLineYs: [CGFloat] = []
        if ruledLines {
            var rowTop = pad
            while rowTop <= cy {
                let lineY = rowTop + tile
                if lineY < height { ruledLineYs.append(lineY) }
                rowTop += tile + 6
            }
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext // UIGraphicsImageRendererContext 本身没有 saveGState/setShadow，要用它的 cgContext
            UIColor(note.color.color).setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: width, height: height))
            // v17：横线先画（在字下面），淡虚线、横贯文字区宽，跟编辑器
            // 一个风格；线宽和虚线段长按字块比例缩放——分享图字块比
            // 编辑器大，照搬 1pt/[4,4] 会细得看不见。
            if !ruledLineYs.isEmpty {
                let linePath = UIBezierPath()
                for lineY in ruledLineYs {
                    linePath.move(to: CGPoint(x: pad, y: lineY))
                    linePath.addLine(to: CGPoint(x: width - pad, y: lineY))
                }
                UIColor.black.withAlphaComponent(0.12).setStroke()
                linePath.lineWidth = max(1, tile / 30)
                linePath.setLineDash([tile * 4 / 30, tile * 4 / 30], count: 2, phase: 0)
                linePath.stroke()
            }
            // v3：语音整句话一个框：同一 voiceGroupId、同一行、连续的 typed 字，
            // 先画一个共用的浅灰圆角框（字在下面的循环里画），和编辑器一致；
            // 一句话跨行时按行分段，每行一个框接着排。
            // v8：框跟着字收紧，高是字块的 0.65 倍、上下居中（y 偏移 0.175），不留大空框。
            var typedBoxes: [CGRect] = []
            var k = 0
            while k < placements.count {
                let p = placements[k]
                guard p.char.type == .typed, let gid = p.char.voiceGroupId else { k += 1; continue }
                var maxX = p.rect.maxX
                var j = k + 1
                while j < placements.count, placements[j].char.type == .typed, placements[j].char.voiceGroupId == gid, placements[j].rect.minY == p.rect.minY {
                    maxX = placements[j].rect.maxX; j += 1
                }
                typedBoxes.append(CGRect(x: p.rect.minX, y: p.rect.minY + p.rect.height * 0.175, width: maxX - p.rect.minX, height: p.rect.height * 0.65))
                k = j
            }
            for box in typedBoxes {
                let bg = UIBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), cornerRadius: box.height * 0.3)
                UIColor.black.withAlphaComponent(0.06).setFill(); bg.fill()
                UIColor.black.withAlphaComponent(0.18).setStroke(); bg.lineWidth = 1; bg.stroke()
            }
            for it in placements {
                switch it.char.type {
                case .hand:
                    if let drawing = it.char.drawing, !drawing.strokes.isEmpty {
                        let thick = thickenedDrawing(drawing)
                        let bounds = thick.bounds.insetBy(dx: -6, dy: -6)
                        let img = thick.image(from: bounds, scale: format.scale)
                        img.draw(in: it.rect)
                    }
                case .board:
                    // v10：画板字块也加统一的框和阴影（和时间戳/语音框一个风格）：
                    // 先画带阴影的圆角底，再把笔画裁进圆角里画，最后描边。
                    let boardPath = UIBezierPath(roundedRect: it.rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: it.rect.height * 0.3)
                    cg.saveGState()
                    cg.setShadow(offset: CGSize(width: 0, height: 2), blur: 6, color: UIColor.black.withAlphaComponent(0.10).cgColor)
                    UIColor(Color(hex: it.char.boardBgHex ?? "#ffffff")).setFill()
                    boardPath.fill()
                    cg.restoreGState()
                    if let drawing = it.char.drawing, !drawing.strokes.isEmpty {
                        let thick = thickenedDrawing(drawing)
                        let bounds = thick.bounds.insetBy(dx: -6, dy: -6)
                        let img = thick.image(from: bounds, scale: format.scale)
                        cg.saveGState()
                        boardPath.addClip()
                        img.draw(in: it.rect)
                        cg.restoreGState()
                    }
                    UIColor.black.withAlphaComponent(0.18).setStroke()
                    boardPath.lineWidth = 1
                    boardPath.stroke()
                case .text:
                    // 时间小印章：圆角底 + 整串时间，字按宽度自适应缩小
                    let str = it.char.text ?? ""
                    var fontSize = it.rect.height * 0.42 // v12：和语音框、计算器填入框统一，都是 0.42
                    var font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
                    var size = (str as NSString).size(withAttributes: [.font: font])
                    if size.width > it.rect.width - 10 {
                        fontSize = max(6, fontSize * (it.rect.width - 10) / size.width)
                        font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
                        size = (str as NSString).size(withAttributes: [.font: font])
                    }
                    let bg = UIBezierPath(roundedRect: it.rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: it.rect.height * 0.3)
                    UIColor.black.withAlphaComponent(0.06).setFill(); bg.fill()
                    UIColor.black.withAlphaComponent(0.18).setStroke(); bg.lineWidth = 1; bg.stroke()
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: UIColor(Color(hex: it.char.textColorHex ?? "#111111")),
                    ]
                    (str as NSString).draw(
                        at: CGPoint(x: it.rect.midX - size.width / 2, y: it.rect.midY - size.height / 2),
                        withAttributes: attrs)
                case .typed:
                    // v8：语音输入的电子字再小一号（高×0.42，约 12.6pt）。
                    // 框不在这里画——同一分组的整句话框已在上面按分组预先画好，
                    // v8 框高是字块的 0.65 倍、上下居中，跟着字收紧；这里只画字本身，
                    // 没带分组的旧数据就只有字、没有框。用设备 scale 画，纯黑 #111111。
                    let typedStr = it.char.text ?? ""
                    let typedFont = UIFont.systemFont(ofSize: it.rect.height * 0.42)
                    let typedSize = (typedStr as NSString).size(withAttributes: [.font: typedFont])
                    let typedAttrs: [NSAttributedString.Key: Any] = [
                        .font: typedFont,
                        .foregroundColor: UIColor(Color(hex: it.char.textColorHex ?? "#111111")),
                    ]
                    (typedStr as NSString).draw(
                        at: CGPoint(x: it.rect.midX - typedSize.width / 2, y: it.rect.midY - typedSize.height / 2),
                        withAttributes: typedAttrs)
                case .image:
                    // v10：图片也加统一的框和阴影（圆角底 + 细边框 + 柔和阴影，
                    // 和时间戳/语音框一个风格）；圆角按字块高度取 0.2，和编辑器一致。
                    if let uiImage = it.char.uiImage {
                        let imgPath = UIBezierPath(roundedRect: it.rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: it.rect.height * 0.3)
                        cg.saveGState()
                        cg.setShadow(offset: CGSize(width: 0, height: 2), blur: 6, color: UIColor.black.withAlphaComponent(0.10).cgColor)
                        UIColor.white.setFill()
                        imgPath.fill()
                        cg.restoreGState()
                        cg.saveGState()
                        imgPath.addClip()
                        uiImage.draw(in: it.rect)
                        cg.restoreGState()
                        UIColor.black.withAlphaComponent(0.18).setStroke()
                        imgPath.lineWidth = 1
                        imgPath.stroke()
                    }
                case .video:
                    // v10：视频也加统一的框和阴影；▶ 标记画在框上面。
                    let vidPath = UIBezierPath(roundedRect: it.rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: it.rect.height * 0.3)
                    cg.saveGState()
                    cg.setShadow(offset: CGSize(width: 0, height: 2), blur: 6, color: UIColor.black.withAlphaComponent(0.10).cgColor)
                    UIColor.darkGray.setFill()
                    vidPath.fill()
                    cg.restoreGState()
                    cg.saveGState()
                    vidPath.addClip()
                    if let poster = it.char.posterImage {
                        poster.draw(in: it.rect)
                    } else {
                        UIColor.darkGray.setFill(); UIRectFill(it.rect)
                    }
                    cg.restoreGState()
                    UIColor.black.withAlphaComponent(0.18).setStroke()
                    vidPath.lineWidth = 1
                    vidPath.stroke()
                    let cx = it.rect.midX, cy = it.rect.midY, r = it.rect.width * 0.2
                    let tri = UIBezierPath()
                    tri.move(to: CGPoint(x: cx - r * 0.6, y: cy - r))
                    tri.addLine(to: CGPoint(x: cx + r * 0.9, y: cy))
                    tri.addLine(to: CGPoint(x: cx - r * 0.6, y: cy + r))
                    tri.close()
                    UIColor.white.withAlphaComponent(0.92).setFill(); tri.fill()
                case .audio:
                    // 录音字块：麦克风 + 时长小字（和编辑器里的录音字块一样）
                    if let mic = UIImage(systemName: "mic.fill") {
                        let s = it.rect.width * 0.44
                        mic.withTintColor(.label).draw(in: CGRect(
                            x: it.rect.midX - s / 2,
                            y: it.rect.minY + it.rect.height * 0.10,
                            width: s, height: s))
                    }
                    let dur = formatAudioDuration(it.char.durationSec ?? 0)
                    let durFont = UIFont.systemFont(ofSize: max(8, it.rect.height * 0.2), weight: .semibold)
                    let durSize = (dur as NSString).size(withAttributes: [.font: durFont])
                    (dur as NSString).draw(
                        at: CGPoint(x: it.rect.midX - durSize.width / 2,
                                    y: it.rect.maxY - durSize.height - 2),
                        withAttributes: [.font: durFont, .foregroundColor: UIColor.label])
                case .space, .lineBreak:
                    break // 排版时已处理过，这里不用画
                }
            }
        }
        return image.pngData()
    }
}
