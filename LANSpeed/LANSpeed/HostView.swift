import SwiftUI

struct HostView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let ip = model.network.info.localIP
        let url = ip.map { "http://\($0):\(model.hostPort)" }
        let bonjour = SystemNetwork.localHostName().map { "http://\($0):\(model.hostPort)" }

        VStack(spacing: 14) {
            Toggle("Host speed tests on this Mac", isOn: Binding(
                get: { model.isHosting }, set: { model.setHosting($0) }))
                .toggleStyle(.switch)
                .font(.headline)
            HStack {
                Text("Port")
                TextField("Port", value: $model.hostPort, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    .disabled(model.isHosting)
                Spacer()
                if model.isHosting {
                    Text("Open connections: \(model.clientCount)").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = model.hostError {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            if model.isHosting, let url {
                if let qr = QRCodeHelper.image(for: url) {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 240, height: 240)
                        .padding(12)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("QR code for \(url)")
                }
                Text("Scan with a phone camera on the same network.")
                    .font(.callout).foregroundStyle(.secondary)
                linkRow(url)
                if let bonjour { linkRow(bonjour) }
                Text("Another Mac running LAN Speed will list this one as a target.\nAnyone on this network can connect while hosting is on.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else {
                ContentUnavailableView(
                    ip == nil ? "No network" : "Hosting is off",
                    systemImage: "qrcode",
                    description: Text("Turn it on to get a QR code and local link."))
            }
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func linkRow(_ text: String) -> some View {
        HStack {
            if let url = URL(string: text) {
                Link(text, destination: url).lineLimit(1).truncationMode(.middle)
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } label: { Image(systemName: "doc.on.doc") }
            .buttonStyle(.borderless)
            .accessibilityLabel("Copy link")
        }
    }
}
