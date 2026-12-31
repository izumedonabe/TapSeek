import UIKit

final class Keyboard: UIInputViewController {
  private let status = UILabel()
  private var polling: Task<Void, Never>?
  private var document: UUID?
  private var visibleSince = Date.distantFuture
  private var armed: UUID?
  private var consumed: UUID?
  private var lastHeartbeatAt = Date.distantPast

  override func viewDidLoad() {
    super.viewDidLoad()
    status.textAlignment = .center
    status.font = .preferredFont(forTextStyle: .headline)
    status.numberOfLines = 2
    status.isAccessibilityElement = true
    let next = UIButton(type: .system)
    next.setTitle("切换键盘", for: .normal)
    next.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
    let stack = UIStackView(arrangedSubviews: [status, next])
    stack.axis = .vertical
    stack.distribution = .fillEqually
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.topAnchor),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stack.bottomAnchor.constraint(equalTo: view.bottomAnchor)
    ])
    show("等待 TapSeek 输入", id: "iua.keyboard.idle")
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
    document = nil
    armed = nil
    visibleSince = .distantFuture
    KeyboardAck.clear()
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
    show("已发送，请核对", id: message.sent)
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
