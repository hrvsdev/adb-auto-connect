import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import AppKit
import Combine

enum PairingMode: String, CaseIterable, Identifiable {
    case qr = "QR Code"
    case code = "Pairing Code"
    var id: String { rawValue }
}

enum QRPhase: Equatable {
    case waiting
    case pairing
    case paired(connectedDeviceName: String?)
    case failed(summary: String, details: String)
}

enum ManualPhase: Equatable {
    case idle
    case pairing
    case paired(connectedDeviceName: String?)
    case failed(summary: String, details: String)
}

@MainActor
final class QRPairingViewModel: ObservableObject {
    @Published var mode: PairingMode = .qr {
        didSet {
            if mode != oldValue {
                handleModeChanged()
            }
        }
    }

    // QR state
    @Published var qrImage: NSImage?
    @Published var qrPhase: QRPhase = .waiting
    @Published var showQRDetails: Bool = false

    // Manual pairing state
    @Published var manualAddress: String = ""
    @Published var manualCode: String = ""
    @Published var manualPhase: ManualPhase = .idle
    @Published var showManualDetails: Bool = false
    @Published var addressFocusToken: Int = 0

    private let adb: ADBManager
    private var sessionID = UUID()
    private var pollTask: Task<Void, Never>?
    private var activePairTask: Task<Void, Never>?
    private var reconnectFallbackTask: Task<Void, Never>?
    private var devicesCancellable: AnyCancellable?

    // Correlation state for the phone currently being paired
    private var baselineReadyWirelessSerials: Set<String> = []
    private var pairedHost: String?
    private var matchedPairedSerial: String?

    init(adb: ADBManager) {
        self.adb = adb
        self.devicesCancellable = adb.$devices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshConnectedDeviceIfPaired()
            }
    }

    var isManualInputValid: Bool {
        let addr = manualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = manualCode.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.isValidEndpoint(addr) && Self.isValidSixDigitCode(code)
    }

    var isManualBusy: Bool {
        if case .pairing = manualPhase { return true }
        return false
    }

    func onWindowAppear() {
        mode = .qr
        startNewQRSession()
    }

    func invalidateSession() {
        sessionID = UUID()
        pollTask?.cancel()
        pollTask = nil
        activePairTask?.cancel()
        activePairTask = nil
        reconnectFallbackTask?.cancel()
        reconnectFallbackTask = nil
        pairedHost = nil
        matchedPairedSerial = nil
    }

    private func handleModeChanged() {
        invalidateSession()
        showQRDetails = false
        showManualDetails = false

        switch mode {
        case .qr:
            startNewQRSession()
        case .code:
            manualPhase = .idle
            addressFocusToken += 1
        }
    }

    func startNewQRSession() {
        invalidateSession()
        let activeSession = sessionID
        showQRDetails = false
        qrImage = nil
        baselineReadyWirelessSerials = Set(adb.readyDevices.filter(\.isWireless).map(\.serial))

        guard let svcHex = randomHex(bytes: 5), let pass = randomHex(bytes: 6) else {
            qrPhase = .failed(
                summary: "Could not generate secure pairing credentials. Try again.",
                details: "SecRandomCopyBytes failed to provide cryptographically secure random bytes."
            )
            return
        }

        let svc = "studio-" + svcHex
        let payload = "WIFI:T:ADB;S:\(svc);P:\(pass);;"
        guard let image = Self.makeCrispQRCode(from: payload, targetPoints: 200, quietZoneModules: 4) else {
            qrPhase = .failed(
                summary: "Could not render the QR code. Try again or use Pairing Code.",
                details: "CoreImage QR code generation returned nil."
            )
            return
        }

        qrImage = image
        qrPhase = .waiting

        pollTask = Task { [weak self] in
            var consecutiveFailures = 0
            let backoffMs: [Int] = [800, 1600, 3200]

            while !Task.isCancelled {
                guard let self, self.sessionID == activeSession else { return }
                let result = await self.adb.fetchMDNSServices()
                guard !Task.isCancelled, self.sessionID == activeSession else { return }

                switch result {
                case .success(let services):
                    consecutiveFailures = 0
                    if let match = services.first(where: {
                        $0.instance == svc && $0.serviceType.contains("_adb-tls-pairing._tcp")
                    }) {
                        self.qrPhase = .pairing
                        self.pairedHost = ADBDevice.extractHost(from: match.address)

                        let (ok, details) = await self.adb.pair(address: match.address, code: pass)
                        guard !Task.isCancelled, self.sessionID == activeSession else { return }

                        if ok {
                            self.qrPhase = .paired(connectedDeviceName: self.detectPairedWirelessDeviceName())
                            self.scheduleReconnectFallback(for: activeSession)
                        } else {
                            self.qrPhase = .failed(
                                summary: Self.shortFailureSummary(details),
                                details: details
                            )
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(800))

                case .failure(let err):
                    consecutiveFailures += 1
                    if consecutiveFailures >= 3 {
                        self.qrPhase = .failed(
                            summary: "Could not listen for QR scans via ADB mDNS. Try Pairing Code or restart ADB.",
                            details: err.message
                        )
                        return
                    }
                    let delay = backoffMs[min(consecutiveFailures - 1, backoffMs.count - 1)]
                    try? await Task.sleep(for: .milliseconds(delay))
                }
            }
        }
    }

    func submitManualPair() {
        guard !isManualBusy, isManualInputValid else { return }

        let addr = manualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = manualCode.trimmingCharacters(in: .whitespacesAndNewlines)

        invalidateSession()
        let activeSession = sessionID
        showManualDetails = false
        manualPhase = .pairing
        baselineReadyWirelessSerials = Set(adb.readyDevices.filter(\.isWireless).map(\.serial))
        pairedHost = ADBDevice.extractHost(from: addr)

        activePairTask = Task { [weak self] in
            guard let self else { return }
            let (ok, details) = await self.adb.pair(address: addr, code: code)
            guard !Task.isCancelled, self.sessionID == activeSession else { return }

            if ok {
                self.manualPhase = .paired(connectedDeviceName: self.detectPairedWirelessDeviceName())
                self.scheduleReconnectFallback(for: activeSession)
            } else {
                self.manualPhase = .failed(
                    summary: Self.shortFailureSummary(details),
                    details: details
                )
            }
        }
    }

    private func scheduleReconnectFallback(for activeSession: UUID) {
        reconnectFallbackTask?.cancel()
        reconnectFallbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled, self.sessionID == activeSession else { return }
            if self.detectPairedWirelessDeviceName() == nil {
                self.adb.reconnectDevices()
            }
        }
    }

    private func refreshConnectedDeviceIfPaired() {
        switch qrPhase {
        case .paired:
            qrPhase = .paired(connectedDeviceName: detectPairedWirelessDeviceName())
        default:
            break
        }

        switch manualPhase {
        case .paired:
            manualPhase = .paired(connectedDeviceName: detectPairedWirelessDeviceName())
        default:
            break
        }
    }

    /// Correlates only ready *wireless* transports to the phone that was paired in this session.
    /// Never matches USB devices or an unrelated already-connected Wi-Fi phone, and clears if disconnected.
    private func detectPairedWirelessDeviceName() -> String? {
        let readyWireless = adb.readyDevices.filter(\.isWireless)

        // 1. If we already correlated a specific serial for this session, track it strictly.
        if let serial = matchedPairedSerial {
            if let existing = readyWireless.first(where: { $0.serial == serial }) {
                return existing.displayName
            }
            matchedPairedSerial = nil
        }

        // 2. Prefer a ready wireless device whose resolved endpoint host matches the paired IP.
        if let host = pairedHost {
            let hostMatches = readyWireless.filter { $0.endpointHost == host }
            if hostMatches.count == 1, let match = hostMatches.first {
                matchedPairedSerial = match.serial
                return match.displayName
            }
        }

        // 3. Otherwise, accept a newly connected wireless transport only when unambiguous.
        let newlyConnected = readyWireless.filter { !baselineReadyWirelessSerials.contains($0.serial) }
        if newlyConnected.count == 1, let match = newlyConnected.first {
            matchedPairedSerial = match.serial
            return match.displayName
        }

        return nil
    }

    private func randomHex(bytes: Int) -> String? {
        var data = [UInt8](repeating: 0, count: bytes)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes, &data)
        guard status == errSecSuccess else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    private static func isValidEndpoint(_ value: String) -> Bool {
        guard !value.isEmpty, !value.contains(where: \.isWhitespace) else { return false }
        guard let lastColon = value.lastIndex(of: ":") else { return false }
        let host = String(value[..<lastColon])
        let portStr = String(value[value.index(after: lastColon)...])
        guard !host.isEmpty,
              let port = Int(portStr),
              (1...65535).contains(port) else {
            return false
        }
        if host.contains(":") {
            return host.hasPrefix("[") && host.hasSuffix("]") && host.count > 2
        }
        return true
    }

    private static func isValidSixDigitCode(_ value: String) -> Bool {
        guard value.count == 6 else { return false }
        return value.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    private static func shortFailureSummary(_ details: String) -> String {
        let lower = details.lowercased()
        if lower.contains("timed out") {
            return "Pairing timed out. Check that the phone pairing screen is still open and try again."
        }
        if lower.contains("failed to connect") || lower.contains("connection refused") {
            return "Could not reach the phone. Check that both devices are on the same Wi-Fi network and the pairing dialog is still open."
        }
        if lower.contains("wrong password") || lower.contains("pairing failed") || lower.contains("protocol fault") {
            return "Pairing was rejected. Make sure the code matches and try again."
        }
        return "Pairing did not complete. Check the phone and try again."
    }

    private static func makeCrispQRCode(from string: String, targetPoints: CGFloat, quietZoneModules: Int) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let rawImage = filter.outputImage else { return nil }

        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let rawCG = context.createCGImage(rawImage, from: rawImage.extent) else { return nil }

        let qrModules = max(rawCG.width, rawCG.height)
        guard qrModules > 0 else { return nil }

        let totalModules = qrModules + quietZoneModules * 2
        let backingScale = Int(ceil(NSScreen.main?.backingScaleFactor ?? 2.0))
        let targetPixels = Int(targetPoints) * backingScale
        let pixelsPerModule = max(1, targetPixels / totalModules)
        let finalPixels = totalModules * pixelsPerModule

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: finalPixels,
                height: finalPixels,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .none
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: finalPixels, height: finalPixels))

        let offset = quietZoneModules * pixelsPerModule
        let qrSize = qrModules * pixelsPerModule
        ctx.draw(rawCG, in: CGRect(x: offset, y: offset, width: qrSize, height: qrSize))

        guard let finalCG = ctx.makeImage() else { return nil }
        return NSImage(cgImage: finalCG, size: NSSize(width: targetPoints, height: targetPoints))
    }
}

struct QRPairingView: View {
    @ObservedObject var vm: QRPairingViewModel
    var onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Spacer()
                Picker("", selection: $vm.mode) {
                    ForEach(PairingMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
                Spacer()
            }

            if vm.mode == .qr {
                qrContent
            } else {
                manualContent
            }
        }
        .padding(20)
        .frame(width: 420, alignment: .topLeading)
        .onAppear {
            vm.onWindowAppear()
        }
        .onDisappear {
            vm.invalidateSession()
        }
    }

    // MARK: - QR Mode

    private var qrContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("On your phone, open Developer options → Wireless debugging.")
                Text("Tap Pair device with QR code, then scan below.")
            }
            .font(.system(size: 13))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)

            switch vm.qrPhase {
            case .waiting:
                VStack(spacing: 12) {
                    qrSquareView
                    Text("Waiting for scan…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)

            case .pairing:
                VStack(spacing: 12) {
                    qrSquareView
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Pairing device…")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)

            case .paired(let connectedName):
                pairedConfirmationView(connectedName: connectedName)

            case .failed(let summary, let details):
                failureView(
                    summary: summary,
                    details: details,
                    showDetails: $vm.showQRDetails
                )
            }

            HStack {
                if case .failed = vm.qrPhase {
                    Button("Generate New Code") {
                        vm.startNewQRSession()
                    }
                }

                Spacer()

                if case .paired = vm.qrPhase {
                    Button("Done") {
                        onClose()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Cancel") {
                        onClose()
                    }
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
    }

    @ViewBuilder
    private var qrSquareView: some View {
        if let image = vm.qrImage {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: 200, height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            Rectangle()
                .fill(Color.white)
                .frame(width: 200, height: 200)
        }
    }

    // MARK: - Pairing Code Mode

    private var manualContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("On your phone, open Developer options → Wireless debugging and tap Pair device with pairing code.")
                    .font(.system(size: 13))
                Text("Enter both values shown in that phone dialog.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)

            if case .paired(let connectedName) = vm.manualPhase {
                pairedConfirmationView(connectedName: connectedName)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("IP address and pairing port")
                            .font(.system(size: 13))
                        NativeTextField(
                            placeholder: "192.168.1.28:37123",
                            text: $vm.manualAddress,
                            focusToken: vm.addressFocusToken,
                            isDisabled: vm.isManualBusy
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("6-digit pairing code")
                            .font(.system(size: 13))
                        NativeTextField(
                            placeholder: "012345",
                            text: $vm.manualCode,
                            focusToken: 0,
                            isDisabled: vm.isManualBusy
                        )
                    }
                }

                switch vm.manualPhase {
                case .idle, .paired:
                    EmptyView()
                case .pairing:
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Pairing device…")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                case .failed(let summary, let details):
                    failureView(
                        summary: summary,
                        details: details,
                        showDetails: $vm.showManualDetails
                    )
                }
            }

            HStack {
                Spacer()

                if case .paired = vm.manualPhase {
                    Button("Done") {
                        onClose()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Cancel") {
                        onClose()
                    }
                    .keyboardShortcut(.cancelAction)

                    Button("Pair") {
                        vm.submitManualPair()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.isManualBusy || !vm.isManualInputValid)
                }
            }
        }
    }

    // MARK: - Shared States

    private func pairedConfirmationView(connectedName: String?) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 40))
                .foregroundStyle(.green)

            Text("Device paired")
                .font(.system(size: 15, weight: .semibold))

            if let connectedName {
                Text("Connected to \(connectedName)")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            } else {
                Text("Waiting for wireless connection…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    private func failureView(summary: String, details: String, showDetails: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(summary)
                .font(.system(size: 13))
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup("Show Details", isExpanded: showDetails) {
                ScrollView {
                    Text(details)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 88)
                .padding(.top, 4)
            }
            .font(.system(size: 11))
        }
    }
}

private struct NativeTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let focusToken: Int
    let isDisabled: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.placeholderString = placeholder
        field.bezelStyle = .roundedBezel
        field.font = .systemFont(ofSize: 13)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        nsView.isEnabled = !isDisabled

        if focusToken > 0 && context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        @Binding var text: String
        var lastFocusToken: Int = 0

        init(text: Binding<String>) {
            self._text = text
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            text = field.stringValue
        }
    }
}
