import UIKit

final class Keyboard: UIInputViewController {
    private var pending: (sample: Sample, doc: UUID, armed: Date)?
    private var consumed: UUID?
    #if targetEnvironment(simulator)
    private var localSubmission: (sample: Sample, doc: UUID, armed: Date)?
    #endif
    private let state = UILabel()
    override func viewDidLoad() {
        super.viewDidLoad()
        state.textAlignment = .center
        state.text = hasFullAccess ? "Lab full access" : "Lab restricted"
        let stack = UIStackView()
        stack.axis = .vertical
        stack.distribution = .fillEqually
        stack.addArrangedSubview(state)
        for (name, action) in [("Arm sample", #selector(arm)), ("Insert sample", #selector(insert)), ("Next keyboard", #selector(nextMode))] {
            let b = UIButton(type: .system)
            b.setTitle(name, for: .normal)
            b.accessibilityIdentifier = name
            b.addTarget(self, action: action, for: .touchUpInside)
            stack.addArrangedSubview(b)
        }
        #if targetEnvironment(simulator)
        let submit = UIButton(type: .system)
        submit.setTitle("Return to local fixture", for: .normal)
        submit.addTarget(self, action: #selector(submitLocal), for: .touchUpInside)
        stack.addArrangedSubview(submit)
        #endif
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: view.topAnchor), stack.leadingAnchor.constraint(equalTo: view.leadingAnchor), stack.trailingAnchor.constraint(equalTo: view.trailingAnchor), stack.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
    }
    @objc private func arm() {
        pending = nil
        #if targetEnvironment(simulator)
        localSubmission = nil
        #endif
        guard let sample = Sample.current(), sample.id != consumed else { state.text = "Unavailable"; return }
        pending = (sample, textDocumentProxy.documentIdentifier, Date())
        state.text = hasFullAccess ? "Armed full" : "Armed restricted"
    }
    @objc private func insert() {
        defer { pending = nil }
        guard let p = pending, p.doc == textDocumentProxy.documentIdentifier,
              (0..<15).contains(-p.armed.timeIntervalSinceNow),
              p.sample == Sample.current(), p.sample.id != consumed else {
            state.text = "Blocked"
            return
        }
        consumed = p.sample.id
        textDocumentProxy.insertText(p.sample.text)
        #if targetEnvironment(simulator)
        if p.sample.text.hasPrefix("http://127.0.0.1:") { localSubmission = p }
        #endif
        state.text = "Dispatched"
    }
    #if targetEnvironment(simulator)
    @objc private func submitLocal() {
        let target = localSubmission
        localSubmission = nil
        guard let target, target.doc == textDocumentProxy.documentIdentifier,
              (0..<15).contains(-target.armed.timeIntervalSinceNow),
              target.sample == Sample.current() else { state.text = "Blocked"; return }
        textDocumentProxy.insertText("\n")
    }
    #endif
    override func viewWillDisappear(_ animated: Bool) {
        pending = nil
        #if targetEnvironment(simulator)
        localSubmission = nil
        #endif
        super.viewWillDisappear(animated)
    }
    @objc private func nextMode() { advanceToNextInputMode() }
}
