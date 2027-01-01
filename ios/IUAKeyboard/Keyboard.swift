import UIKit

final class Keyboard: UIInputViewController {
  private let status = UILabel()
  private let nextButton = UIButton(type: .system)
  private let returnButton = UIButton(type: .system)
  private var lastReturnKeyType: UIReturnKeyType?
  private var polling: Task<Void, Never>?
  private var document: UUID?
  private var visibleSince = Date.distantFuture
  private var armed: UUID?
  private var consumed: UUID?
  private var lastHeartbeatAt = Date.distantPast

  override func viewDidLoad() {
    super.viewDidLoad()
    status.textAlignment = .center
    status.font = .preferredFont(forTextStyle: .subheadline)
    status.textColor = .secondaryLabel
    status.numberOfLines = 2
    status.isAccessibilityElement = true

    var nextConfig = UIButton.Configuration.gray()
    nextConfig.title = "切换键盘"
    nextConfig.image = UIImage(systemName: "globe")
    nextConfig.imagePadding = 6
    nextConfig.cornerStyle = .medium
    nextButton.configuration = nextConfig
    nextButton.accessibilityIdentifier = "iua.keyboard.next"
    nextButton.accessibilityLabel = "切换键盘"
    nextButton.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)

    returnButton.accessibilityIdentifier = "iua.keyboard.return"
    returnButton.addTarget(self, action: #selector(tapReturn), for: .touchUpInside)
    updateReturnButton(force: true)

    let buttonRow = UIStackView(arrangedSubviews: [nextButton, returnButton])
    buttonRow.axis = .horizontal
    buttonRow.distribution = .fillEqually
    buttonRow.spacing = 10

    let stack = UIStackView(arrangedSubviews: [status, buttonRow])
    stack.axis = .vertical
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
      stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
      buttonRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
    ])
    show("等待 TapSeek 输入", id: "iua.keyboard.idle")
  }

  @objc private func tapReturn() {
    textDocumentProxy.insertText("\n")
  }

  private static func returnKeySpec(for keyType: UIReturnKeyType) -> (title: String, prominent: Bool) {
    switch keyType {
    case .send: return ("发送", true)
    case .search, .google, .yahoo: return ("搜索", true)
    case .go: return ("前往", true)
    case .done: return ("完成", true)
    case .next: return ("下一项", false)
    case .join: return ("加入", true)
    case .route: return ("路线", true)
    case .continue: return ("继续", true)
    case .emergencyCall: return ("紧急呼叫", true)
    case .default: return ("回车", false)
    @unknown default: return ("回车", false)
    }
  }

  private func updateReturnButton(force: Bool = false) {
    let keyType = textDocumentProxy.returnKeyType ?? .default
    guard force || lastReturnKeyType != keyType else { return }
    lastReturnKeyType = keyType
    let spec = Self.returnKeySpec(for: keyType)
    var config = spec.prominent ? UIButton.Configuration.filled() : UIButton.Configuration.gray()
    config.title = spec.title
    config.image = UIImage(systemName: "return")
    config.imagePadding = 6
    config.cornerStyle = .medium
    returnButton.configuration = config
    returnButton.accessibilityLabel = spec.title
  }

  override func textDidChange(_ textInput: UITextInput?) {
    super.textDidChange(textInput)
    updateReturnButton()
  }

  private func show(_ text: String, id: String) {
    guard status.accessibilityIdentifier != id || status.text != text else { return }
    status.text = text
    status.accessibilityIdentifier = id
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    resetDocument()
    publishAliveIfNeeded(force: true)
    polling?.cancel()
    polling = Task { [weak self] in
      while !Task.isCancelled {
        self?.receive()
        do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
      }
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    polling?.cancel()
    polling = nil
    let sentID = consumed
    let docID = currentDocumentID
    let hadFullAccess = hasFullAccess
    document = nil
    armed = nil
    consumed = nil
    visibleSince = .distantFuture
    // Preserve `.sent` ack if the Return/text commit itself caused the host app to dismiss the
    // keyboard (e.g. Safari/Search submit), marking `keyboardVisible: false` so `isFreshAlive` is false.
    if let sentID, KeyboardTransfer.read()?.id == sentID {
      KeyboardAck.write(
        KeyboardAck(
          phase: .sent,
          requestID: sentID,
          documentID: docID,
          timestamp: Date(),
          hasFullAccess: hadFullAccess,
          keyboardVisible: false
        ))
    } else {
      KeyboardAck.clear()
    }
    super.viewWillDisappear(animated)
  }

  private var currentDocumentID: String {
    (document ?? textDocumentProxy.documentIdentifier).uuidString
  }

  private func resetDocument() {
    armed = nil
    visibleSince = Date()
    document = textDocumentProxy.documentIdentifier
    lastHeartbeatAt = .distantPast
    updateReturnButton(force: true)
    if !hasFullAccess {
      show("请在系统设置开启「允许完全访问」", id: "iua.keyboard.no_access")
    } else if KeyboardTransfer.resolvedContainerURL == nil {
      show("共享容器不可用，请检查 App Group 签名", id: "iua.keyboard.no_group")
    } else {
      show("等待 TapSeek 输入", id: "iua.keyboard.idle")
    }
  }

  private func publishAliveIfNeeded(force: Bool = false) {
    let now = Date()
    guard force || now.timeIntervalSince(lastHeartbeatAt) >= 0.45 else { return }
    lastHeartbeatAt = now
    if hasFullAccess, force {
      KeyboardCapabilityStatus.write(
        KeyboardCapabilityStatus(
          hasFullAccess: true,
          verifiedAt: now,
          extensionBundleID: Bundle.main.bundleIdentifier ?? "",
          appGroupID: KeyboardTransfer.resolvedGroupIdentifier ?? ""
        ))
    }
    KeyboardAck.write(
      KeyboardAck(
        phase: .alive,
        requestID: nil,
        documentID: currentDocumentID,
        timestamp: now,
        hasFullAccess: hasFullAccess
      ))
  }

  private func receive() {
    updateReturnButton()
    guard document == textDocumentProxy.documentIdentifier else {
      resetDocument()
      publishAliveIfNeeded(force: true)
      return
    }
    guard hasFullAccess else {
      armed = nil
      show("请在系统设置开启「允许完全访问」", id: "iua.keyboard.no_access")
      publishAliveIfNeeded()
      return
    }
    guard let message = KeyboardTransfer.read(), message.issued >= visibleSince else {
      let wasConsumedOrArmed = (armed != nil || consumed != nil)
      armed = nil
      consumed = nil
      show("等待 TapSeek 输入", id: "iua.keyboard.idle")
      publishAliveIfNeeded(force: wasConsumedOrArmed)
      return
    }
    let now = Date()
    guard message.id != consumed else {
      if now.timeIntervalSince(lastHeartbeatAt) >= 0.45 {
        lastHeartbeatAt = now
        KeyboardAck.write(
          KeyboardAck(
            phase: .sent,
            requestID: message.id,
            documentID: currentDocumentID,
            timestamp: now,
            hasFullAccess: true
          ))
      }
      return
    }
    guard let text = message.text else {
      if armed != message.id {
        armed = message.id
        show("已准备输入", id: message.ready)
        lastHeartbeatAt = now
        KeyboardAck.write(
          KeyboardAck(
            phase: .ready,
            requestID: message.id,
            documentID: currentDocumentID,
            timestamp: now,
            hasFullAccess: true
          ))
      } else if now.timeIntervalSince(lastHeartbeatAt) >= 0.20 {
        lastHeartbeatAt = now
        KeyboardAck.write(
          KeyboardAck(
            phase: .ready,
            requestID: message.id,
            documentID: currentDocumentID,
            timestamp: now,
            hasFullAccess: true
          ))
      }
      return
    }
    guard armed == message.id, !text.isEmpty, document == textDocumentProxy.documentIdentifier,
      KeyboardTransfer.read() == message else { return }
    armed = nil
    consumed = message.id
    textDocumentProxy.insertText(text)
    show(text == "\n" ? "已发送回车，请核对" : "已发送，请核对", id: message.sent)
    lastHeartbeatAt = now
    KeyboardAck.write(
      KeyboardAck(
        phase: .sent,
        requestID: message.id,
        documentID: currentDocumentID,
        timestamp: now,
        hasFullAccess: true
      ))
  }
}
