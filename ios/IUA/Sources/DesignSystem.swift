import AVFoundation
import AVKit
import CoreMedia
import SwiftUI
import UIKit

enum AppearancePreference: String, CaseIterable, Identifiable {
  case system
  case light
  case dark

  var id: String { rawValue }

  var title: String {
    switch self {
    case .system: "跟随系统"
    case .light: "浅色"
    case .dark: "深色"
    }
  }

  var colorScheme: ColorScheme? {
    switch self {
    case .system: nil
    case .light: .light
    case .dark: .dark
    }
  }
}

/// Switchable TapSeek app icon (Standard blue whale + hidden anime whale-maid easter egg).
enum AppIconPreference: String, CaseIterable, Identifiable {
  static let storageKey = "tapseek.appIcon"

  case standard
  case maid

  var id: String { rawValue }

  var alternateIconName: String? {
    switch self {
    case .standard: nil
    case .maid: "AppIconMaid"
    }
  }

  var previewAssetName: String {
    switch self {
    case .standard: "BrandWhale"
    case .maid: "BrandMaid"
    }
  }

  var title: String {
    switch self {
    case .standard: "蓝鲸 · 标准版"
    case .maid: "鲸鱼娘 · 二次元版"
    }
  }

  var shortTitle: String {
    switch self {
    case .standard: "蓝鲸"
    case .maid: "鲸鱼娘"
    }
  }

  var subtitle: String {
    switch self {
    case .standard: "TapSeek 默认图标"
    case .maid: "二次元小彩蛋图标"
    }
  }

  @MainActor
  static var current: AppIconPreference {
    UIApplication.shared.alternateIconName == "AppIconMaid" ? .maid : .standard
  }

  @MainActor
  static func apply(_ preference: AppIconPreference) async throws {
    guard UIApplication.shared.supportsAlternateIcons else { return }
    guard UIApplication.shared.alternateIconName != preference.alternateIconName else {
      UserDefaults.standard.set(preference.rawValue, forKey: storageKey)
      return
    }
    try await UIApplication.shared.setAlternateIconName(preference.alternateIconName)
    UserDefaults.standard.set(preference.rawValue, forKey: storageKey)
  }
}

/// Restrained Apple-native palette with WCAG AA (>= 4.5:1) adaptive contrast in Light and Dark modes.
enum HarnessTheme {
  static let accent = Color.accentColor
  static let success = Color(
    uiColor: UIColor { traits in
      traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1)
        : UIColor(red: 0.055, green: 0.48, blue: 0.24, alpha: 1)
    }
  )
  static let warning = Color(
    uiColor: UIColor { traits in
      traits.userInterfaceStyle == .dark
        ? UIColor(red: 1.0, green: 0.62, blue: 0.04, alpha: 1)
        : UIColor(red: 0.62, green: 0.325, blue: 0.0, alpha: 1)
    }
  )
  static let danger = Color(
    uiColor: UIColor { traits in
      traits.userInterfaceStyle == .dark
        ? UIColor(red: 1.0, green: 0.27, blue: 0.23, alpha: 1)
        : UIColor(red: 0.77, green: 0.12, blue: 0.16, alpha: 1)
    }
  )

  static func canvasBackground(_ scheme: ColorScheme) -> Color {
    scheme == .dark ? Color(red: 0.055, green: 0.058, blue: 0.064) : Color(uiColor: .systemBackground)
  }

  static func elevatedSurface(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.105, green: 0.110, blue: 0.122)
      : Color(uiColor: .secondarySystemBackground)
  }

  static func hairline(_ scheme: ColorScheme) -> Color {
    scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
  }

  static func userBubble(_ scheme: ColorScheme) -> Color {
    scheme == .dark
      ? Color(red: 0.145, green: 0.152, blue: 0.168)
      : Color(red: 0.945, green: 0.949, blue: 0.960)
  }
}

@MainActor
enum Haptics {
  static func tap() {
    guard UserDefaults.standard.object(forKey: "hapticsEnabled") as? Bool ?? true else { return }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
  }

  static func success() {
    guard UserDefaults.standard.object(forKey: "hapticsEnabled") as? Bool ?? true else { return }
    UINotificationFeedbackGenerator().notificationOccurred(.success)
  }

  static func warning() {
    guard UserDefaults.standard.object(forKey: "hapticsEnabled") as? Bool ?? true else { return }
    UINotificationFeedbackGenerator().notificationOccurred(.warning)
  }
}

/// Native iOS 26+ Liquid Glass reserved strictly for floating chrome and controls.
private struct NativeLiquidGlassModifier<S: InsettableShape>: ViewModifier {
  @Environment(\.colorScheme) private var scheme
  let shape: S
  let tint: Color?
  let interactive: Bool

  func body(content: Content) -> some View {
    if #available(iOS 26.0, *) {
      let base = interactive ? Glass.regular.interactive() : Glass.regular
      let styled = tint.map { base.tint($0) } ?? base
      content.glassEffect(styled, in: shape)
    } else {
      content
        .background(shape.fill(.ultraThinMaterial))
        .overlay {
          if let tint {
            shape.fill(tint.opacity(scheme == .dark ? 0.14 : 0.08))
          }
        }
        .overlay {
          shape.strokeBorder(HarnessTheme.hairline(scheme), lineWidth: 0.75)
        }
    }
  }
}

struct LiquidGlassGroup<Content: View>: View {
  let spacing: CGFloat
  @ViewBuilder let content: Content

  init(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) {
    self.spacing = spacing
    self.content = content()
  }

  var body: some View {
    if #available(iOS 26.0, *) {
      GlassEffectContainer(spacing: spacing) {
        content
      }
    } else {
      content
    }
  }
}

extension View {
  func nativeGlass<S: InsettableShape>(
    in shape: S,
    tint: Color? = nil,
    interactive: Bool = false
  ) -> some View {
    modifier(NativeLiquidGlassModifier(shape: shape, tint: tint, interactive: interactive))
  }

  @ViewBuilder
  func liquidProminentButton() -> some View {
    if #available(iOS 26.0, *) {
      self.buttonStyle(.glassProminent)
    } else {
      self.buttonStyle(.borderedProminent)
    }
  }

  @ViewBuilder
  func liquidSubtleButton() -> some View {
    if #available(iOS 26.0, *) {
      self.buttonStyle(.glass)
    } else {
      self.buttonStyle(.bordered)
    }
  }

  @ViewBuilder
  func softScrollEdges() -> some View {
    if #available(iOS 26.0, *) {
      self.scrollEdgeEffectStyle(.soft, for: .all)
    } else {
      self
    }
  }
}

/// Clean editorial markdown renderer supporting paragraphs, lists, headings, and fenced code blocks.
struct MarkdownContentView: View {
  @Environment(\.colorScheme) private var scheme
  let text: String

  private enum Block: Identifiable {
    case prose(id: Int, text: String)
    case code(id: Int, language: String, code: String)
    case table(id: Int, headers: [String], rows: [[String]])

    var id: Int {
      switch self {
      case .prose(let id, _): id
      case .code(let id, _, _): id
      case .table(let id, _, _): id
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      ForEach(parseBlocks(text)) { block in
        switch block {
        case .prose(_, let content):
          proseBlock(content)
        case .code(_, let lang, let code):
          codeBlock(language: lang, code: code)
        case .table(_, let headers, let rows):
          tableBlock(headers: headers, rows: rows)
        }
      }
    }
  }

  private func proseBlock(_ raw: String) -> some View {
    let lines = raw.components(separatedBy: "\n")
    return VStack(alignment: .leading, spacing: 6) {
      ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
          Color.clear.frame(height: 2)
        } else if trimmed.hasPrefix("### ") {
          inlineMarkdown(String(trimmed.dropFirst(4)))
            .font(.subheadline.weight(.semibold))
            .padding(.top, 4)
        } else if trimmed.hasPrefix("## ") {
          inlineMarkdown(String(trimmed.dropFirst(3)))
            .font(.headline.weight(.semibold))
            .padding(.top, 6)
        } else if trimmed.hasPrefix("# ") {
          inlineMarkdown(String(trimmed.dropFirst(2)))
            .font(.title3.weight(.semibold))
            .padding(.top, 6)
        } else if trimmed.hasPrefix("> ") {
          HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
              .fill(HarnessTheme.accent.opacity(0.55))
              .frame(width: 3)
            inlineMarkdown(String(trimmed.dropFirst(2)))
              .font(.callout)
              .foregroundStyle(.secondary)
              .lineSpacing(3)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .padding(.vertical, 2)
        } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.secondary)
            inlineMarkdown(String(trimmed.dropFirst(2)))
              .font(.body)
              .lineSpacing(4)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        } else {
          inlineMarkdown(line)
            .font(.body)
            .lineSpacing(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
    .textSelection(.enabled)
  }

  private func inlineMarkdown(_ line: String) -> Text {
    if let attributed = try? AttributedString(
      markdown: line,
      options: AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace)
    ) {
      return Text(attributed)
    }
    return Text(line)
  }

  private func codeBlock(language: String, code: String) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text(language.isEmpty ? "code" : language)
          .font(.caption2.monospaced())
          .foregroundStyle(.secondary)
        Spacer()
        Button("复制") {
          UIPasteboard.general.string = code
          Haptics.success()
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
      .background(HarnessTheme.hairline(scheme).opacity(0.6))

      ScrollView(.horizontal, showsIndicators: false) {
        Text(code)
          .font(.footnote.monospaced())
          .foregroundStyle(.primary)
          .textSelection(.enabled)
          .padding(12)
      }
    }
    .background(HarnessTheme.elevatedSurface(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(HarnessTheme.hairline(scheme), lineWidth: 0.75)
    )
  }

  private func tableBlock(headers: [String], rows: [[String]]) -> some View {
    ScrollView(.horizontal, showsIndicators: false) {
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 0) {
          ForEach(Array(headers.enumerated()), id: \.offset) { idx, h in
            inlineMarkdown(h)
              .font(.caption.weight(.semibold))
              .foregroundStyle(.primary)
              .padding(.horizontal, 10)
              .padding(.vertical, 7)
              .frame(minWidth: 88, alignment: .leading)
            if idx < headers.count - 1 {
              Divider()
            }
          }
        }
        .background(HarnessTheme.hairline(scheme).opacity(0.45))

        ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
          Divider()
          HStack(spacing: 0) {
            ForEach(0..<headers.count, id: \.self) { cIdx in
              let cell = cIdx < row.count ? row[cIdx] : ""
              inlineMarkdown(cell)
                .font(.caption)
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(minWidth: 88, alignment: .leading)
              if cIdx < headers.count - 1 {
                Divider()
              }
            }
          }
          .background(rIdx.isMultiple(of: 2) ? Color.clear : HarnessTheme.hairline(scheme).opacity(0.18))
        }
      }
    }
    .textSelection(.enabled)
    .background(HarnessTheme.elevatedSurface(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .strokeBorder(HarnessTheme.hairline(scheme), lineWidth: 0.75)
    )
  }

  private func splitTableRow(_ line: String) -> [String] {
    var trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.hasPrefix("|") { trimmed.removeFirst() }
    if trimmed.hasSuffix("|") { trimmed.removeLast() }
    return trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
  }

  private func isTableSeparator(_ line: String) -> Bool {
    let cells = splitTableRow(line)
    guard !cells.isEmpty else { return false }
    return cells.allSatisfy { cell in
      let clean = cell.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
      return clean.isEmpty && cell.contains("-")
    }
  }

  private func parseBlocks(_ input: String) -> [Block] {
    var result: [Block] = []
    var proseLines: [String] = []
    var inCode = false
    var codeLang = ""
    var codeLines: [String] = []
    var nextId = 0

    func flushProse() {
      let joined = proseLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
      if !joined.isEmpty {
        result.append(.prose(id: nextId, text: joined))
        nextId += 1
      }
      proseLines.removeAll()
    }

    let allLines = input.components(separatedBy: "\n")
    var i = 0
    while i < allLines.count {
      let line = allLines[i]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("```") {
        if inCode {
          result.append(.code(id: nextId, language: codeLang, code: codeLines.joined(separator: "\n")))
          nextId += 1
          codeLines.removeAll()
          codeLang = ""
          inCode = false
        } else {
          flushProse()
          inCode = true
          codeLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        }
        i += 1
        continue
      }
      if inCode {
        codeLines.append(line)
        i += 1
        continue
      }
      if trimmed.contains("|"), i + 1 < allLines.count, isTableSeparator(allLines[i + 1]) {
        flushProse()
        let headers = splitTableRow(trimmed)
        i += 2
        var rows: [[String]] = []
        while i < allLines.count {
          let rowTrim = allLines[i].trimmingCharacters(in: .whitespaces)
          guard rowTrim.contains("|"), !rowTrim.isEmpty else { break }
          rows.append(splitTableRow(rowTrim))
          i += 1
        }
        result.append(.table(id: nextId, headers: headers, rows: rows))
        nextId += 1
        continue
      }
      proseLines.append(line)
      i += 1
    }
    if inCode {
      result.append(.code(id: nextId, language: codeLang, code: codeLines.joined(separator: "\n")))
    } else {
      flushProse()
    }
    return result
  }
}

/// Restrained Apple-style virtual cursor & tap ripple overlay for in-app IUA visual feedback.
struct TouchTrailEvent: Identifiable, Equatable {
  let id = UUID()
  let from: CGPoint  // normalized 0...1
  let to: CGPoint?   // normalized 0...1 for drag
}

struct TouchTrailOverlay: View {
  let event: TouchTrailEvent?
  @State private var progress: CGFloat = 0
  @State private var opacity: Double = 0

  var body: some View {
    GeometryReader { proxy in
      if let event {
        trailView(for: event, size: proxy.size)
          .onAppear { runAnimation() }
          .onChange(of: event.id) { _, _ in runAnimation() }
      }
    }
    .allowsHitTesting(false)
  }

  @ViewBuilder
  private func trailView(for event: TouchTrailEvent, size: CGSize) -> some View {
    let start = CGPoint(x: event.from.x * size.width, y: event.from.y * size.height)
    let end: CGPoint = {
      if let target = event.to {
        return CGPoint(x: target.x * size.width, y: target.y * size.height)
      }
      return start
    }()
    let current = CGPoint(
      x: start.x + (end.x - start.x) * progress,
      y: start.y + (end.y - start.y) * progress
    )
    let ringDiameter: CGFloat = 24 + progress * 22
    let ringOpacity: Double = 0.55 * (1.0 - Double(progress) * 0.7) * opacity
    let pathOpacity: Double = 0.45 * opacity
    let fillOpacity: Double = 0.28 * opacity
    let borderOpacity: Double = 0.8 * opacity

    ZStack {
      if event.to != nil {
        Path { path in
          path.move(to: start)
          path.addLine(to: current)
        }
        .stroke(
          HarnessTheme.accent.opacity(pathOpacity),
          style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 4])
        )
      }

      Circle()
        .stroke(HarnessTheme.accent.opacity(ringOpacity), lineWidth: 1.5)
        .frame(width: ringDiameter, height: ringDiameter)
        .position(current)

      Circle()
        .fill(HarnessTheme.accent.opacity(fillOpacity))
        .overlay(Circle().strokeBorder(Color.white.opacity(borderOpacity), lineWidth: 1.2))
        .frame(width: 16, height: 16)
        .position(current)
    }
  }

  private func runAnimation() {
    progress = 0
    opacity = 1
    withAnimation(.easeOut(duration: 0.45)) {
      progress = 1
    }
    withAnimation(.easeOut(duration: 0.25).delay(0.35)) {
      opacity = 0
    }
  }
}

/// Cross-App "桌面歌词式" Retina Picture-in-Picture Live Subtitle HUD (`960 × 220` px).
/// Renders a sleek horizontal floating subtitle bar showing live step progress, elapsed time,
/// and real-time streaming Agent thinking/output text across all iOS apps using event-driven
/// rendering (throttled ~150ms) plus a lightweight 1 Hz timer for the elapsed clock.
@MainActor
final class AgentPiPHUD: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate,
  AVPictureInPictureControllerDelegate
{
  static let shared = AgentPiPHUD()
  static let autoEnableDefaultsKey = "iua.pipSubtitleEnabledV2"

  private static let canvasWidth = 960
  private static let canvasHeight = 220
  private static let renderThrottleInterval: TimeInterval = 0.15

  private let hostLayer = AVSampleBufferDisplayLayer()
  private let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 48, height: 11))
  private var pipController: AVPictureInPictureController?
  private var clockTimer: Timer?
  private var pendingRenderTask: Task<Void, Never>?
  private var lastRenderAt: Date = .distantPast
  private var startRequestID = 0
  private var isStartPending = false
  private var lastPTS: CMTime = .invalid
  private var pulsePhase = false

  private var currentGoal = "TapSeek"
  private var currentStepNumber = 0
  private var currentTotalSteps = 0
  private var currentActionTitle = "等待指令"
  private var currentThought = ""
  private var currentDetail = "切后台控屏时实时显示步骤与思考字幕"
  private var currentStatus = "idle"  // "idle" | "running" | "awaiting_approval" | "completed" | "failed"
  private var runStartedAt: Date?

  private(set) var isActive = false
  var onActiveStateChanged: (@MainActor (Bool) -> Void)?

  override init() {
    super.init()
    hostLayer.frame = hostView.bounds
    hostLayer.videoGravity = .resizeAspect
    hostLayer.backgroundColor = UIColor(
      red: 16.0 / 255.0, green: 18.0 / 255.0, blue: 24.0 / 255.0, alpha: 1.0
    ).cgColor
    hostLayer.isOpaque = true
    var timebase: CMTimebase?
    if CMTimebaseCreateWithSourceClock(
      allocator: kCFAllocatorDefault,
      sourceClock: CMClockGetHostTimeClock(),
      timebaseOut: &timebase
    ) == noErr, let timebase {
      CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
      CMTimebaseSetRate(timebase, rate: 1.0)
      hostLayer.controlTimebase = timebase
    }
    hostView.layer.addSublayer(hostLayer)
    hostView.alpha = 1.0
    hostView.isHidden = false
    hostView.isUserInteractionEnabled = false
  }

  var isSupported: Bool {
    AVPictureInPictureController.isPictureInPictureSupported()
  }

  func startForRun(goal: String, step: Int = 0, total: Int = 0, detail: String = "") {
    currentGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "TapSeek" : goal
    currentStepNumber = max(0, step)
    currentTotalSteps = max(0, total)
    currentActionTitle = detail.isEmpty ? currentGoal : detail
    currentDetail = detail.isEmpty ? "正在规划执行步骤…" : detail
    currentThought = ""
    currentStatus = "running"
    runStartedAt = Date()
    start()
  }

  func updateProgress(
    goal: String? = nil,
    stepNumber: Int? = nil,
    totalSteps: Int? = nil,
    actionTitle: String? = nil,
    thought: String? = nil,
    detail: String? = nil,
    status: String? = nil
  ) {
    if let goal {
      let clean = goal.trimmingCharacters(in: .whitespacesAndNewlines)
      if !clean.isEmpty { currentGoal = clean }
    }
    if let stepNumber { currentStepNumber = max(0, stepNumber) }
    if let totalSteps { currentTotalSteps = max(0, totalSteps) }
    if let actionTitle {
      let clean = actionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
      if !clean.isEmpty { currentActionTitle = clean }
    }
    if let thought {
      currentThought = thought.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if let detail {
      let clean = detail.trimmingCharacters(in: .whitespacesAndNewlines)
      if !clean.isEmpty { currentDetail = clean }
    }
    if let status {
      currentStatus = status
      if status == "running" && runStartedAt == nil {
        runStartedAt = Date()
      }
    }
    if clockTimer != nil || isActive {
      requestRender(immediate: false)
    }
  }

  func recordAction(title: String, detail: String, from: CGPoint? = nil, to: CGPoint? = nil) {
    updateProgress(actionTitle: title, detail: detail)
  }

  func start() {
    guard isSupported else { return }
    // Configure playback with mixWithOthers so PiP works without interrupting music or BackgroundKeepAlive.
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
    try? AVAudioSession.sharedInstance().setActive(true)

    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
    if let window = windows.first(where: \.isKeyWindow) ?? windows.first {
      hostView.frame = CGRect(x: 0, y: 0, width: 48, height: 11)
      hostLayer.frame = hostView.bounds
      if hostView.superview !== window {
        hostView.removeFromSuperview()
        window.insertSubview(hostView, at: 0)
      }
    }

    if pipController == nil {
      let source = AVPictureInPictureController.ContentSource(
        sampleBufferDisplayLayer: hostLayer,
        playbackDelegate: self
      )
      let ctrl = AVPictureInPictureController(contentSource: source)
      ctrl.delegate = self
      ctrl.canStartPictureInPictureAutomaticallyFromInline = true
      ctrl.requiresLinearPlayback = true
      pipController = ctrl
    }

    requestRender(immediate: true)
    pipController?.invalidatePlaybackState()

    if clockTimer == nil {
      clockTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.pulsePhase.toggle()
          self.enqueueFrame()
        }
      }
    }

    startRequestID += 1
    let reqID = startRequestID
    if pipController?.isPictureInPictureActive == true {
      isStartPending = false
      isActive = true
      onActiveStateChanged?(true)
      return
    }
    isStartPending = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
      guard let self, self.startRequestID == reqID else { return }
      self.isStartPending = false
      if self.pipController?.isPictureInPictureActive != true {
        self.pipController?.startPictureInPicture()
      }
    }
  }

  /// Stops PiP cleanly without ever deactivating AVAudioSession (preserves BackgroundKeepAlive).
  func stop() {
    startRequestID += 1
    isStartPending = false
    pendingRenderTask?.cancel()
    pendingRenderTask = nil
    clockTimer?.invalidate()
    clockTimer = nil
    if pipController?.isPictureInPictureActive == true {
      pipController?.stopPictureInPicture()
    }
    isActive = false
    onActiveStateChanged?(false)
  }

  private func requestRender(immediate: Bool) {
    let elapsed = Date().timeIntervalSince(lastRenderAt)
    if immediate || elapsed >= Self.renderThrottleInterval {
      pendingRenderTask?.cancel()
      pendingRenderTask = nil
      enqueueFrame()
      return
    }
    guard pendingRenderTask == nil else { return }
    let remainingMs = max(16, Int(((Self.renderThrottleInterval - elapsed) * 1000.0).rounded()))
    pendingRenderTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(remainingMs))
      guard !Task.isCancelled, let self else { return }
      self.pendingRenderTask = nil
      self.enqueueFrame()
    }
  }

  private func enqueueFrame() {
    let renderer = hostLayer.sampleBufferRenderer
    if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
      renderer.flush()
    }
    guard let sample = renderSampleBuffer() else { return }
    renderer.enqueue(sample)
    lastRenderAt = Date()
  }

  private func statusUIColor() -> UIColor {
    switch currentStatus {
    case "completed": return UIColor(red: 0.22, green: 0.80, blue: 0.48, alpha: 1.0)
    case "awaiting_approval": return UIColor(red: 1.0, green: 0.62, blue: 0.16, alpha: 1.0)
    case "failed": return UIColor(red: 0.95, green: 0.30, blue: 0.34, alpha: 1.0)
    case "running": return UIColor(red: 0.30, green: 0.68, blue: 1.0, alpha: 1.0)
    default: return UIColor(white: 0.60, alpha: 1.0)
    }
  }

  private func formattedElapsed() -> String {
    guard let start = runStartedAt, currentStatus != "idle" else { return "00:00" }
    let secs = max(0, Int(Date().timeIntervalSince(start)))
    return String(format: "%02d:%02d", secs / 60, secs % 60)
  }

  private func progressFraction() -> CGFloat {
    switch currentStatus {
    case "completed": return 1.0
    case "failed":
      guard currentTotalSteps > 0 else { return 1.0 }
      return min(1.0, max(0.08, CGFloat(currentStepNumber) / CGFloat(currentTotalSteps)))
    case "running", "awaiting_approval":
      if currentTotalSteps > 0 {
        let base = CGFloat(max(currentStepNumber - 1, 0)) + 0.45
        return min(0.96, max(0.10, base / CGFloat(currentTotalSteps)))
      }
      return pulsePhase ? 0.24 : 0.16
    default:
      return 0.0
    }
  }

  private func displaySubtitle() -> (text: String, isLiveThought: Bool) {
    let raw = currentThought.isEmpty ? currentDetail : currentThought
    var singleLineCleaned = raw
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
    while singleLineCleaned.contains("  ") {
      singleLineCleaned = singleLineCleaned.replacingOccurrences(of: "  ", with: " ")
    }
    singleLineCleaned = singleLineCleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    if singleLineCleaned.isEmpty {
      return ("准备执行任务…", false)
    }
    // Keep the live tail of streaming text visible on the 2-line lyric bar.
    let maxChars = 64
    if singleLineCleaned.count > maxChars {
      return ("…" + String(singleLineCleaned.suffix(maxChars - 1)), !currentThought.isEmpty)
    }
    return (singleLineCleaned, !currentThought.isEmpty)
  }

  private func renderSampleBuffer() -> CMSampleBuffer? {
    let width = Self.canvasWidth
    let height = Self.canvasHeight
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [
      kCVPixelBufferCGImageCompatibilityKey: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey: true,
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    guard
      CVPixelBufferCreate(
        kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        == kCVReturnSuccess,
      let pb
    else { return nil }

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    CVPixelBufferLockBaseAddress(pb, [])
    guard let base = CVPixelBufferGetBaseAddress(pb),
      let ctx = CGContext(
        data: base,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
        space: colorSpace,
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
          | CGImageAlphaInfo.noneSkipFirst.rawValue
      )
    else {
      CVPixelBufferUnlockBaseAddress(pb, [])
      return nil
    }

    // Flip to top-left UIKit coordinates for crisp Retina typography and shapes.
    ctx.translateBy(x: 0, y: CGFloat(height))
    ctx.scaleBy(x: 1, y: -1)

    let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
    let accent = statusUIColor()

    // 1. Dark frosted card background (#101218) with subtle vertical glass depth
    ctx.setFillColor(UIColor(red: 16.0 / 255.0, green: 18.0 / 255.0, blue: 24.0 / 255.0, alpha: 1.0).cgColor)
    ctx.fill(fullRect)

    if let grad = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(),
      colors: [
        UIColor(white: 1.0, alpha: 0.045).cgColor,
        UIColor(white: 1.0, alpha: 0.0).cgColor,
      ] as CFArray,
      locations: [0.0, 0.55]
    ) {
      ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: 0, y: 0),
        end: CGPoint(x: 0, y: CGFloat(height) * 0.6),
        options: []
      )
    }

    // 2. Top Row: pulsing status dot + compact pill badge + step/action title + elapsed timer
    let padX: CGFloat = 46
    let topCenterY: CGFloat = 50

    // Pulsing status dot
    let dotCenter = CGPoint(x: padX + 9, y: topCenterY)
    if currentStatus == "running" {
      let haloR: CGFloat = pulsePhase ? 14.0 : 11.0
      let haloAlpha: CGFloat = pulsePhase ? 0.28 : 0.14
      ctx.setFillColor(accent.withAlphaComponent(haloAlpha).cgColor)
      ctx.fillEllipse(
        in: CGRect(x: dotCenter.x - haloR, y: dotCenter.y - haloR, width: haloR * 2, height: haloR * 2)
      )
    }
    ctx.setFillColor(accent.cgColor)
    ctx.fillEllipse(in: CGRect(x: dotCenter.x - 6.5, y: dotCenter.y - 6.5, width: 13, height: 13))

    UIGraphicsPushContext(ctx)

    // Compact pill badge ("3/5" or "TapSeek")
    let badgeText = currentTotalSteps > 0 ? "\(max(1, currentStepNumber))/\(currentTotalSteps)" : "TapSeek"
    let badgeFont = UIFont.monospacedSystemFont(ofSize: 21, weight: .bold)
    let badgeAttrs: [NSAttributedString.Key: Any] = [
      .font: badgeFont,
      .foregroundColor: accent,
    ]
    let badgeSize = NSString(string: badgeText).size(withAttributes: badgeAttrs)
    let badgeRect = CGRect(
      x: padX + 30,
      y: topCenterY - 19,
      width: max(62, ceil(badgeSize.width) + 26),
      height: 38
    )
    let badgePath = UIBezierPath(roundedRect: badgeRect, cornerRadius: 19)
    accent.withAlphaComponent(0.16).setFill()
    badgePath.fill()
    accent.withAlphaComponent(0.30).setStroke()
    badgePath.lineWidth = 1.2
    badgePath.stroke()

    let badgeTextRect = CGRect(
      x: badgeRect.minX + (badgeRect.width - badgeSize.width) / 2.0,
      y: badgeRect.minY + (badgeRect.height - badgeSize.height) / 2.0,
      width: badgeSize.width,
      height: badgeSize.height
    )
    NSString(string: badgeText).draw(in: badgeTextRect, withAttributes: badgeAttrs)

    // Right-aligned elapsed timer
    let timerText = formattedElapsed()
    let timerFont = UIFont.monospacedDigitSystemFont(ofSize: 23, weight: .medium)
    let timerAttrs: [NSAttributedString.Key: Any] = [
      .font: timerFont,
      .foregroundColor: UIColor(white: 1.0, alpha: 0.50),
    ]
    let timerSize = NSString(string: timerText).size(withAttributes: timerAttrs)
    let timerRect = CGRect(
      x: CGFloat(width) - padX - ceil(timerSize.width),
      y: topCenterY - timerSize.height / 2.0,
      width: ceil(timerSize.width),
      height: ceil(timerSize.height)
    )
    NSString(string: timerText).draw(in: timerRect, withAttributes: timerAttrs)

    // Current step / action title (bold, single line truncated cleanly)
    let titleLeft = badgeRect.maxX + 18
    let titleWidth = max(120, timerRect.minX - 18 - titleLeft)
    let titleParagraph = NSMutableParagraphStyle()
    titleParagraph.lineBreakMode = .byTruncatingTail
    let titleFont = UIFont.systemFont(ofSize: 28, weight: .semibold)
    let titleAttrs: [NSAttributedString.Key: Any] = [
      .font: titleFont,
      .foregroundColor: UIColor(white: 1.0, alpha: 0.96),
      .paragraphStyle: titleParagraph,
    ]
    let headline = currentActionTitle.isEmpty ? currentGoal : currentActionTitle
    let titleHeight = ceil(titleFont.lineHeight)
    let titleRect = CGRect(
      x: titleLeft,
      y: topCenterY - titleHeight / 2.0,
      width: titleWidth,
      height: titleHeight
    )
    NSString(string: headline).draw(
      with: titleRect,
      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
      attributes: titleAttrs,
      context: nil
    )

    // Hairline divider between header and lyric subtitle area
    ctx.setFillColor(UIColor(white: 1.0, alpha: 0.08).cgColor)
    ctx.fill(CGRect(x: padX, y: 84, width: CGFloat(width) - padX * 2, height: 1))

    // 3. Bottom Area (2 lines max): Real-time Agent thought / output subtitle
    let (subtitleText, isLiveThought) = displaySubtitle()
    let subFont =
      UIFont(name: "PingFangSC-Medium", size: 28)
      ?? UIFont.systemFont(ofSize: 28, weight: .medium)
    let subParagraph = NSMutableParagraphStyle()
    subParagraph.lineBreakMode = .byTruncatingTail
    subParagraph.lineSpacing = 6
    let subAttrs: [NSAttributedString.Key: Any] = [
      .font: subFont,
      .foregroundColor: UIColor(white: 1.0, alpha: isLiveThought ? 0.88 : 0.66),
      .paragraphStyle: subParagraph,
    ]
    let subRect = CGRect(
      x: padX,
      y: 98,
      width: CGFloat(width) - padX * 2,
      height: 84
    )
    NSString(string: subtitleText).draw(
      with: subRect,
      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
      attributes: subAttrs,
      context: nil
    )

    UIGraphicsPopContext()

    // 4. Subtle bottom linear progress bar (inset safely inside iOS 26/27 rounded PiP corners)
    let barRect = CGRect(
      x: padX, y: CGFloat(height) - 26, width: CGFloat(width) - padX * 2, height: 6)
    let trackPath = UIBezierPath(roundedRect: barRect, cornerRadius: 3).cgPath
    ctx.setFillColor(UIColor(white: 1.0, alpha: 0.10).cgColor)
    ctx.addPath(trackPath)
    ctx.fillPath()

    let frac = progressFraction()
    if frac > 0 {
      let fillWidth = max(14, barRect.width * frac)
      let fillRect = CGRect(x: barRect.minX, y: barRect.minY, width: fillWidth, height: barRect.height)
      let fillPath = UIBezierPath(roundedRect: fillRect, cornerRadius: 3).cgPath
      ctx.setFillColor(accent.cgColor)
      ctx.addPath(fillPath)
      ctx.fillPath()
    }

    ctx.flush()
    CVPixelBufferUnlockBaseAddress(pb, [])

    CVBufferSetAttachment(
      pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
      .shouldPropagate)
    CVBufferSetAttachment(
      pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2,
      .shouldPropagate)

    var formatDesc: CMVideoFormatDescription?
    guard
      CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &formatDesc)
        == noErr,
      let formatDesc
    else { return nil }

    let now = CMClockGetTime(CMClockGetHostTimeClock())
    let minNext = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1000))
    let pts = (lastPTS.isValid && CMTimeCompare(now, minNext) <= 0) ? minNext : now
    lastPTS = pts
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 30),
      presentationTimeStamp: pts,
      decodeTimeStamp: .invalid
    )
    var sb: CMSampleBuffer?
    guard
      CMSampleBufferCreateReadyWithImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: pb,
        formatDescription: formatDesc,
        sampleTiming: &timing,
        sampleBufferOut: &sb
      ) == noErr,
      let sampleBuffer = sb
    else { return nil }

    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dict,
        Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
      )
    }

    return sampleBuffer
  }

  // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

  nonisolated func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {}

  nonisolated func pictureInPictureControllerTimeRangeForPlayback(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> CMTimeRange {
    CMTimeRange(start: .zero, duration: .positiveInfinity)
  }

  nonisolated func pictureInPictureControllerIsPlaybackPaused(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> Bool {
    false
  }

  nonisolated func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {
    Task { @MainActor in
      self.hostLayer.sampleBufferRenderer.flush()
      self.enqueueFrame()
      #if DEBUG
        print("IUA_PIP_RENDER_SIZE w=\(newRenderSize.width) h=\(newRenderSize.height)")
      #endif
    }
  }

  nonisolated func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }

  // MARK: - AVPictureInPictureControllerDelegate

  nonisolated func pictureInPictureControllerWillStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    Task { @MainActor in
      self.enqueueFrame()
      #if DEBUG
        print("IUA_PIP_WILL_START")
      #endif
    }
  }

  nonisolated func pictureInPictureControllerDidStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    Task { @MainActor in
      self.isActive = true
      self.onActiveStateChanged?(true)
      self.hostLayer.sampleBufferRenderer.flush()
      self.enqueueFrame()
      #if DEBUG
        print("IUA_PIP_DID_START active=true")
      #endif
    }
  }

  nonisolated func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    Task { @MainActor in
      self.isStartPending = false
      self.isActive = false
      self.onActiveStateChanged?(false)
      #if DEBUG
        print("IUA_PIP_FAILED_START err=\(error.localizedDescription)")
      #endif
    }
  }

  nonisolated func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    Task { @MainActor in
      guard !self.isStartPending else { return }
      self.clockTimer?.invalidate()
      self.clockTimer = nil
      self.pendingRenderTask?.cancel()
      self.pendingRenderTask = nil
      self.isActive = false
      self.onActiveStateChanged?(false)
      #if DEBUG
        print("IUA_PIP_DID_STOP")
      #endif
    }
  }
}

#if DEBUG
  struct PiPVerifyView: View {
    static var isRequested: Bool {
      ProcessInfo.processInfo.arguments.contains("--verify-pip")
    }

    @State private var statusLine = "Starting PiP HUD..."

    var body: some View {
      ZStack {
        Color(.systemBackground).ignoresSafeArea()
        VStack(spacing: 12) {
          Text("TapSeek PiP Visual Verify")
            .font(.headline)
          Text(statusLine)
            .font(.footnote.monospaced())
            .foregroundStyle(.secondary)
        }
        .padding()
      }
      .task {
        try? await Task.sleep(for: .milliseconds(350))
        let hud = AgentPiPHUD.shared
        hud.onActiveStateChanged = { active in
          statusLine = active ? "PiP active=true" : "PiP active=false"
        }
        hud.startForRun(
          goal: "测试任务",
          step: 3,
          total: 5,
          detail: "正在打开系统设置"
        )
        hud.updateProgress(
          thought: "已定位到设置图标，准备点击进入通用页面查看系统版本…"
        )
        print("IUA_PIP_VERIFY_TRIGGERED supported=\(hud.isSupported)")
        for _ in 0..<20 {
          try? await Task.sleep(for: .milliseconds(250))
          if hud.isActive {
            print("IUA_PIP_VERIFY_READY active=true")
            break
          }
        }
        if !hud.isActive {
          print("IUA_PIP_VERIFY_READY active=false")
        }
      }
    }
  }
#endif
