// SPDX-License-Identifier: Apache-2.0
import Foundation
import BudsProtocol

/// Drives one Buds Core update. The earbuds pull the image with the OTA messages from the
/// official plugin: version, negotiation, descriptor, then data requests.
@MainActor
final class CoreFirmwareTransfer: ObservableObject {
    @Published private(set) var phase: FirmwareTransfer.Phase = .idle
    @Published private(set) var percent = 0
    @Published private(set) var bytesSent = 0
    let totalBytes: Int
    let targetBuild: String

    private let image: CoreFirmwareImage
    private let send: (SPPMessage) -> Void
    private let log: (String) -> Void
    /// Stops at the first data request, before any image bytes are sent.
    var dryRun = false
    var onDryRunComplete: (() -> Void)?
    private var unitSize = CoreOta.defaultUnitSize
    private var fileOffset = 0
    private var watchdog: Task<Void, Never>?

    var isActive: Bool {
        switch phase {
        case .idle, .done, .failed: return false
        default: return true
        }
    }

    init(image: CoreFirmwareImage, send: @escaping (SPPMessage) -> Void, log: @escaping (String) -> Void) {
        self.image = image
        self.send = send
        self.log = log
        totalBytes = image.payload.count
        targetBuild = image.build.name
    }

    func start() {
        phase = .opening
        log("Firmware: offering \(image.build.name), \(totalBytes) bytes")
        send(CoreOta.versionPushMessage(buildField: image.table.buildField))
        arm("waiting for the version reply")
    }

    func cancel(_ reason: String = "Cancelled") {
        watchdog?.cancel()
        if isActive { phase = .failed(reason) }
    }

    func connectionDropped() {
        guard isActive else { return }
        watchdog?.cancel()
        if phase == .flashing {
            log("Firmware: connection closed while the earbuds install \(targetBuild)")
        } else if dryRun {
            phase = .failed("Dry run complete, nothing was sent")
        } else {
            phase = .failed(FirmwareError.disconnected.localizedDescription)
        }
    }

    func confirmInstalledVersion(_ version: String?) {
        guard phase == .flashing else { return }
        if version == targetBuild {
            watchdog?.cancel()
            phase = .done
            log("Firmware: earbuds now report \(targetBuild)")
        } else if let version {
            phase = .failed("The earbuds reconnected on \(version), not \(targetBuild).")
            log("Firmware: version after update is \(version)")
        }
    }

    func handle(_ message: SPPMessage) {
        if message.id == CoreOta.updateRequest {
            send(CoreOta.updateRequestReply(accepted: isActive))
            return
        }
        guard isActive else { return }
        switch message.id {
        case CoreOta.versionPush:
            guard let status = message.payload.first else { return fail("The earbuds sent an empty version reply.") }
            let code = Int(status) - Int(CoreOta.successStatus)
            guard code == 0 else { return fail(FirmwareError.sessionRejected(code)) }
            phase = .negotiating
            log("Firmware: version accepted")
            send(CoreOta.negotiationMessage())
            arm("negotiating")
        case CoreOta.negotiation:
            guard let negotiation = CoreOta.Negotiation(message.payload) else {
                return fail("The earbuds sent a short negotiation reply.")
            }
            guard negotiation.unitSize > 14, negotiation.unitSize <= 1014 else {
                return fail("The earbuds asked for an unsupported chunk size \(negotiation.unitSize).")
            }
            unitSize = negotiation.unitSize
            fileOffset = 0
            log("Firmware: chunk size \(unitSize)")
            send(CoreOta.dataStartMessage(image))
            arm("sending the image descriptor")
        case CoreOta.dataStart:
            guard let code = CoreOta.statusCode(message.payload) else {
                return fail("The earbuds sent a short descriptor reply.")
            }
            guard code == 0 else { return fail(FirmwareError.sessionRejected(code)) }
            log("Firmware: descriptor accepted")
            arm("waiting for the first data request")
        case CoreOta.dataTrans:
            guard let request = CoreOta.DataRequest(message.payload) else {
                return fail("The earbuds sent a short data request.")
            }
            if dryRun {
                watchdog?.cancel()
                log(
                    "Firmware dry run: earbuds asked for \(request.size) byte(s) at offset \(request.offset), chunk \(unitSize). Stopping before any image data."
                )
                phase = .failed("Dry run complete, nothing was sent")
                onDryRunComplete?()
                return
            }
            if request.offset != 0 { fileOffset = request.offset + unitSize }
            if fileOffset == 0 { fileOffset = image.table.binOffset }
            guard fileOffset >= image.table.binOffset, fileOffset < image.bytes.count else {
                return fail("The earbuds asked for firmware offset \(request.offset), which is outside the image.")
            }
            log(
                "Firmware: request offset \(request.offset), \(request.size) bytes, file offset \(fileOffset), sequence \(request.sequence)"
            )
            guard
                let built = CoreOta.packets(
                    file: image.bytes, request: request, unitSize: unitSize, fileOffset: fileOffset, blockInfo: true)
            else { return fail("Could not build the requested firmware packets.") }
            phase = .sending
            for packet in built.messages {
                send(packet)
                Thread.sleep(forTimeInterval: 0.002)
            }
            fileOffset = built.nextOffset
            bytesSent = max(0, fileOffset - image.table.binOffset)
            if totalBytes > 0 { percent = min(99, bytesSent * 100 / totalBytes) }
            arm("sending the image")
        case CoreOta.dataProgress:
            guard let value = message.payload.first else { return }
            percent = Int(value)
            arm("sending the image")
        case CoreOta.dataFinish:
            guard let code = CoreOta.statusCode(message.payload) else {
                return fail("The earbuds sent a short finish reply.")
            }
            send(CoreOta.statusReply(id: CoreOta.dataFinish, code: code))
            fileOffset = 0
            if code == 0 {
                percent = 100
                phase = .flashing
                log("Firmware: transfer complete, earbuds are installing \(targetBuild)")
                arm("waiting for the earbuds to restart", seconds: 180)
            } else {
                fail(FirmwareError.copyFailed(code))
            }
        case CoreOta.errorReport:
            let code = CoreOta.statusCode(message.payload) ?? -1
            send(CoreOta.statusReply(id: CoreOta.errorReport, code: max(code, 0)))
            fail(FirmwareError.copyFailed(code))
        default:
            break
        }
    }

    private func fail(_ error: FirmwareError) { fail(error.localizedDescription) }

    private func fail(_ reason: String) {
        watchdog?.cancel()
        log("Firmware: \(reason)")
        phase = .failed(reason)
    }

    private func arm(_ stage: String, seconds: Double = 30) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.isActive else { return }
            if self.phase == .flashing {
                self.fail("The earbuds did not come back on \(self.targetBuild).")
            } else {
                self.fail(FirmwareError.timeout(stage))
            }
        }
    }
}
