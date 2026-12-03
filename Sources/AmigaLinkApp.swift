import SwiftUI
import AppKit

@main
struct AmigaLinkApp: App {
    @StateObject private var model = LinkModel()

    var body: some Scene {
        WindowGroup("AmigaLink") {
            Group {
                if model.connected { BrowserView() } else { ConnectView() }
            }
            .environmentObject(model)
            .alert("Error", isPresented: Binding(get: { model.errorMessage != nil },
                                                  set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(model.errorMessage ?? "") }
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
                    ForEach(Self.bauds, id: \.self) { Text("\($0)").tag($0) }
                }
                Picker("Parity", selection: $parityRaw) {
                    ForEach(Parity.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Picker("Stop bits", selection: $stopBits) { Text("1").tag(1); Text("2").tag(2) }
                Toggle("Hardware flow control (RTS/CTS)", isOn: $flow)
            }
            .formStyle(.grouped)
            HStack {
                Text(model.status).foregroundStyle(.secondary)
                Spacer()
                if model.connecting { ProgressView().controlSize(.small) }
                Button("Connect") {
                    model.connect(SerialSettings(path: port, baud: baud, parity: Parity(rawValue: parityRaw) ?? .none,
                                                 stopBits: stopBits, hardwareFlow: flow))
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
