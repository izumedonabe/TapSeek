import SwiftUI

@main struct Host: App {
    var body: some Scene { WindowGroup { Fixture() } }
}
struct Fixture: View {
    @State private var a = ""
    @State private var b = ""
    @State private var showLogin = false
    @State private var password = ""
    @State private var status = "Ready"
    @State private var expected = ""
    var body: some View {
        VStack(spacing: 12) {
            Text("IUA Input Lab").font(.title)
            Button("Publish sample") {
                do {
                    guard let url = Sample.url else { throw CocoaError(.fileNoSuchFile) }
                    let sample = Sample()
                    try JSONEncoder().encode(sample).write(to: url, options: .atomic)
                    expected = sample.text
                    status = "Published"
                } catch { status = "No group" }
            }.accessibilityIdentifier("publish")
            Text(status)
            Text(expected).accessibilityIdentifier("sampleText")
            TextField("Field A", text: $a).accessibilityIdentifier("fieldA")
            TextField("Field B", text: $b).accessibilityIdentifier("fieldB")
            if showLogin {
                SecureField("Secure test only", text: $password).accessibilityIdentifier("secure")
            } else {
                Button("Show secure field") { showLogin = true }
            }
            Text(!expected.isEmpty && a == expected ? "A matched" : "A unmatched")
            Text(!expected.isEmpty && b == expected ? "B matched" : "B unmatched")
            Spacer()
        }.padding().textFieldStyle(.roundedBorder).autocorrectionDisabled()
    }
}
