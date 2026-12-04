import SwiftUI
import AppKit

/// Closing the window quits the app; quitting stops transfers and closes the serial port cleanly.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: LinkModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard
            let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
            let icon = NSImage(contentsOf: iconURL)
        else { return }

        NSApplication.shared.applicationIconImage = icon
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if model.busy {
            let alert = NSAlert()
            alert.messageText = "A transfer is in progress"
            alert.informativeText = "If you quit now the transfer is cancelled and the last file may be incomplete."
            alert.addButton(withTitle: "Cancel Transfer and Quit")
            alert.addButton(withTitle: "Keep Running")
            if alert.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        model.shutdown()
        return .terminateNow
    }
}

@main
struct AmigalinkApp: App {
    @StateObject private var model = LinkModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Amigalink") {
            Group {
                if model.connected { BrowserView() } else { ConnectView() }
            }
            .environmentObject(model)
            .onAppear { appDelegate.model = model }
            .alert("Error", isPresented: Binding(get: { model.errorMessage != nil },
                                                  set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(model.errorMessage ?? "") }
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Amigalink") {
                    guard let icon = NSApplication.shared.applicationIconImage else {
                        NSApplication.shared.orderFrontStandardAboutPanel()
                        return
                    }
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [.applicationIcon: icon])
                }
            }
        }
    }
}

struct ConnectView: View {
    @EnvironmentObject var model: LinkModel
    @AppStorage("serial.port") private var port = ""
    @AppStorage("serial.baud") private var baud = 9600
    @AppStorage("serial.parity") private var parityRaw = 0
    @AppStorage("serial.stop") private var stopBits = 1
    @AppStorage("serial.flow") private var flow = false
    @AppStorage("serial.maxFrame") private var maxFrame = 0
    @State private var ports: [String] = []

    static let bauds = [2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400]

    private var options: [String] { (port.isEmpty || ports.contains(port)) ? ports : [port] + ports }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect to Amiga").font(.title2.bold())
            Form {
                HStack {
                    Picker("Serial port", selection: $port) {
                        Text("Select…").tag("")
                        ForEach(options, id: \.self) { Text($0.replacingOccurrences(of: "/dev/", with: "")).tag($0) }
                    }
                    Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Rescan serial ports")
                }
                TextField("Device path", text: $port, prompt: Text("/dev/cu.usbserial-XXXX or /dev/ttys005 or /tmp/amiga"))
                    .font(.system(.body, design: .monospaced))
                Picker("Baud rate", selection: $baud) {
                    ForEach(Self.bauds, id: \.self) { Text(verbatim: String($0)).tag($0) }
                }
                Picker("Parity", selection: $parityRaw) {
                    ForEach(Parity.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Picker("Stop bits", selection: $stopBits) { Text("1").tag(1); Text("2").tag(2) }
                Toggle("Hardware flow control (RTS/CTS)", isOn: $flow)
                Picker("Max frame size", selection: $maxFrame) {
                    Text("Auto").tag(0)
                    ForEach([256, 512, 1024, 2048], id: \.self) { Text(verbatim: "\($0) bytes").tag($0) }
                }
                .help("Largest frame exchanged with the Amiga. Lower it if transfers time out at high baud rates.")
            }
            .formStyle(.grouped)
            HStack {
                Text(model.status).foregroundStyle(.secondary)
                Spacer()
                if model.connecting { ProgressView().controlSize(.small) }
                Button("Connect") {
                    model.connect(SerialSettings(path: port, baud: baud, parity: Parity(rawValue: parityRaw) ?? .none,
                                                 stopBits: stopBits, hardwareFlow: flow, maxFrame: maxFrame))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(port.isEmpty || model.connecting)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear(perform: reload)
    }

    private func reload() {
        ports = SerialPort.availablePorts()
        if port.isEmpty { port = ports.first(where: { $0.contains("usb") }) ?? ports.first ?? "" }
    }
}
