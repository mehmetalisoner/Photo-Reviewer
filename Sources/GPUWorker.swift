import AppKit
import os
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

enum GPUModel: String, CaseIterable {
    case siglip, qwen
    var title: String { self == .siglip ? "Google SigLIP 2 Base 384" : "Qwen3-VL-Reranker-2B" }
}

struct GPURequest: Encodable {
    let op: String
    var model: String?
    var payload: Data?
    var phrase: String?
    var images: [Data]?
}

struct GPUReply: Decodable {
    var version: Int?
    var device: String?
    var bytes: Int?
    var model: String?
    var vectors: [[Float]]?
    var score: Float?
    var error: String?
}

// SSH owns authentication, host verification and transport encryption. The remote
// command is fixed. Only JSON and bounded JPEG data cross the established pipe.
final class GPUChannel: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe(), diagnostic = Pipe()
    private let queue = DispatchQueue(label: "PhotoReview.worker.requests", qos: .userInitiated)
    private let lock = NSLock()
    private var lastDiagnostic = Data()

    static func arguments(host: String, windows: Bool) throws -> [String] {
        guard host.count <= 255,
              host.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*(@[A-Za-z0-9][A-Za-z0-9._-]*)?$"#,
                         options: .regularExpression) != nil, !host.contains(where: { $0.isWhitespace }) else {
            throw ReviewError("Enter an SSH alias or user@hostname. Ports and identity files can be set in your SSH config.")
        }
        let command = windows
            ? #".\PhotoReviewWorker\.venv\Scripts\python.exe -u .\PhotoReviewWorker\worker.py"#
            : "./PhotoReviewWorker/.venv/bin/python -u ./PhotoReviewWorker/worker.py"
        return ["-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oForwardAgent=no",
                "-oClearAllForwardings=yes", "-oCompression=no", "-oConnectTimeout=10",
                "-oServerAliveInterval=15", "-oServerAliveCountMax=2", "--", host, command]
    }

    init(executable: URL, arguments: [String]) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostic
        diagnostic.fileHandleForReading.readabilityHandler = { [weak self] file in
            let data = file.availableData
            guard let self, !data.isEmpty else { file.readabilityHandler = nil; return }
            self.lock.lock()
            self.lastDiagnostic = (self.lastDiagnostic + data).suffix(2048)
            self.lock.unlock()
        }
        try process.run()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    var alive: Bool { process.isRunning }
    func stop() { if process.isRunning { process.terminate() } }
    deinit { stop(); diagnostic.fileHandleForReading.readabilityHandler = nil }

    private func transportError() -> ReviewError {
        lock.lock(); let detail = String(decoding: lastDiagnostic, as: UTF8.self).trimmed; lock.unlock()
        return ReviewError("PC worker disconnected. Check SSH key access and the worker setup. " + String(detail.suffix(600)))
    }

    func request(_ body: GPURequest, timeout: TimeInterval = 90) async throws -> GPUReply {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                        guard self.alive else { throw self.transportError() }
                        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
                        watchdog.schedule(deadline: .now() + timeout)
                        watchdog.setEventHandler { [weak self] in self?.stop() }
                        watchdog.resume()
                        defer { watchdog.cancel() }
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.withoutEscapingSlashes]
                        var packet = try encoder.encode(body)
                        packet.append(10)
                        try self.input.fileHandleForWriting.write(contentsOf: packet)
                        var data = Data()
                        // A pipe stays open across requests. Read available bytes instead
                        // of waiting for a full Foundation read buffer or end-of-file.
                        var chunk = [UInt8](repeating: 0, count: 16384)
                        let fd = self.output.fileHandleForReading.fileDescriptor
                        while data.count < 256 * 1024 {
                            let count = Darwin.read(fd, &chunk, chunk.count)
                            if count < 0 && errno == EINTR { continue }
                            guard count > 0 else { throw self.transportError() }
                            data.append(contentsOf: chunk.prefix(count))
                            if data.last == 10 { break }
                        }
                        guard data.last == 10, data.count < 256 * 1024 else {
                            self.stop()
                            throw ReviewError("Invalid PC worker response.")
                        }
                        let result = try JSONDecoder().decode(GPUReply.self, from: data)
                        if cancelled.withLock({ $0 }) { throw CancellationError() }
                        if let error = result.error { throw ReviewError(error) }
                        continuation.resume(returning: result)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { cancelled.withLock { $0 = true } }
    }
}

enum GPUPreview {
    static func jpeg(_ image: NSImage, model: GPUModel) throws -> Data {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            throw ReviewError("Could not read the photo preview.")
        }
        let scale = min(1, 1024 / CGFloat(max(cg.width, cg.height)))
        let w = model == .siglip ? 384 : max(1, Int(CGFloat(cg.width) * scale))
        let h = model == .siglip ? 384 : max(1, Int(CGFloat(cg.height) * scale))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ReviewError("Could not resize the preview.")
        }
        context.interpolationQuality = .high
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let data = NSMutableData()
        guard let pixels = context.makeImage(),
              let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ReviewError("Could not create a JPEG preview.")
        }
        CGImageDestinationAddImage(dest, pixels, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ReviewError("Could not encode the preview.") }
        return data as Data
    }
}

// Collect concurrently loaded previews into a single SSH request and CUDA forward pass.
private actor GPUIndexBatch {
    let channel: GPUChannel
    private var pending: [(Data, CheckedContinuation<[Float], Error>)] = []
    private var running = false

    init(_ channel: GPUChannel) { self.channel = channel }

    func encode(_ jpeg: Data) async throws -> [Float] {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            pending.append((jpeg, continuation))
            guard !running else { return }
            running = true
            Task {
                try? await Task.sleep(for: .milliseconds(5))
                while !pending.isEmpty {
                    let group = Array(pending.prefix(8))
                    pending.removeFirst(group.count)
                    do {
                        let response = try await channel.request(.init(op: "embed", model: GPUModel.siglip.rawValue,
                                                                       images: group.map { $0.0 }))
                        guard let vectors = response.vectors, vectors.count == group.count,
                              vectors.allSatisfy({ $0.count == PhotoVector.dimensions &&
                                  abs($0.reduce(Float.zero) { $0 + $1 * $1 } - 1) < 0.01 }) else {
                            throw ReviewError("The PC returned invalid SigLIP embeddings.")
                        }
                        for (item, vector) in zip(group, vectors) { item.1.resume(returning: vector) }
                    } catch {
                        for item in group + pending { item.1.resume(throwing: error) }
                        pending.removeAll()
                    }
                }
                running = false
            }
        }
    }
}

struct GPUBackend {
    let model: GPUModel
    let channel: GPUChannel
    private let batch: GPUIndexBatch

    init(model: GPUModel, channel: GPUChannel) {
        self.model = model; self.channel = channel; batch = GPUIndexBatch(channel)
    }

    func infer(_ image: NSImage, phrase: String? = nil) async throws -> GPUReply {
        try Task.checkCancellation()
        let bytes = try autoreleasepool { try GPUPreview.jpeg(image, model: model) }
        return try await channel.request(GPURequest(op: "infer", model: model.rawValue, payload: bytes, phrase: phrase))
    }
    func vector(_ image: NSImage, stamp: Double) async throws -> PhotoVector {
        try Task.checkCancellation()
        let bytes = try autoreleasepool { try GPUPreview.jpeg(image, model: .siglip) }
        let values = try await batch.encode(bytes)
        try Task.checkCancellation()
        return PhotoVector(stamp: stamp, values: values, sourceModel: PhotoVector.gpuModel)
    }
}

@MainActor
final class GPUConnection: ObservableObject {
    @Published private(set) var ready: GPUBackend?
    @Published private(set) var busy = false
    @Published private(set) var status = "Using this Mac"
    @Published private(set) var transfer = ""
    private var channel: GPUChannel?
    private var attempt: Task<Void, Never>?

    func disconnect() {
        attempt?.cancel(); attempt = nil
        channel?.stop(); channel = nil; ready = nil; busy = false
        status = "Using this Mac"; transfer = ""
    }

    func connect(host: String, windows: Bool, model: GPUModel) {
        disconnect()
        do {
            let args = try GPUChannel.arguments(host: host.trimmed, windows: windows)
            let link = try GPUChannel(executable: URL(fileURLWithPath: "/usr/bin/ssh"), arguments: args)
            prepare(link, model: model)
        } catch { status = error.localizedDescription }
    }

    func prepare(_ link: GPUChannel, model: GPUModel) {
        disconnect()
        channel = link; busy = true; status = "Connecting over SSH…"
        attempt = Task {
            do {
                let hello = try await link.request(.init(op: "hello"), timeout: 60)
                guard hello.version == 2, let device = hello.device else { throw ReviewError("Update the PC worker using Save PC worker installer, then reconnect.") }
                try Task.checkCancellation()
                status = "Measuring Mac → PC transfer…"
                let payload = Data(repeating: 0xA5, count: 1024 * 1024)
                let start = ProcessInfo.processInfo.systemUptime
                let probe = try await link.request(.init(op: "probe", payload: payload))
                guard probe.bytes == payload.count else { throw ReviewError("Incomplete transfer test.") }
                try Task.checkCancellation()
                let elapsed = max(0.001, ProcessInfo.processInfo.systemUptime - start)
                transfer = String(format: "%.1f Mbps effective upload · 1 MiB test", Double(payload.count * 8) / elapsed / 1e6)
                status = "Preparing \(model.title) on \(device)… First use downloads its weights."
                let result = try await link.request(.init(op: "prepare", model: model.rawValue), timeout: 1800)
                guard result.model == model.rawValue else { throw ReviewError("The PC prepared a different model.") }
                try Task.checkCancellation()
                ready = GPUBackend(model: model, channel: link); busy = false
                status = "\(device) · \(model.title)"
                while !Task.isCancelled && link.alive { try await Task.sleep(for: .seconds(2)) }
                if !Task.isCancelled { throw ReviewError("SSH connection closed. Reconnect to use the PC.") }
            } catch {
                guard channel === link, !Task.isCancelled else { return }
                link.stop(); channel = nil; ready = nil; busy = false; status = error.localizedDescription
            }
        }
    }
}

struct GPUSettings: View {
    @ObservedObject var gpu: GPUConnection
    @AppStorage("gpuSSHHost") private var host = ""
    @AppStorage("gpuWindows") private var windows = true
    @AppStorage("gpuModel") private var model = GPUModel.siglip
    @Environment(\.dismiss) private var dismiss
    @State private var exportError: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect to GPU PC").font(.title2.bold())
            Text("Install PhotoReviewWorker on the PC and set up SSH key access from this Mac.")
            Button("Save PC worker installer…") {
                guard let source = Bundle.main.url(forResource: "PhotoReviewWorker", withExtension: "zip") else {
                    exportError = "The worker installer is missing from this app bundle."
                    return
                }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "PhotoReviewWorker.zip"
                panel.allowedContentTypes = [.zip]
                if panel.runModal() == .OK, let destination = panel.url {
                    do { try Data(contentsOf: source).write(to: destination, options: .atomic); exportError = nil }
                    catch { exportError = error.localizedDescription }
                }
            }
            if let exportError { Text(exportError).foregroundStyle(.red) }
            VStack(alignment: .leading, spacing: 10) {
                TextField("SSH alias or user@LAN-address", text: $host).textFieldStyle(.roundedBorder)
                Picker("PC system", selection: $windows) { Text("Windows").tag(true); Text("Linux").tag(false) }
                Picker("Model on PC", selection: $model) {
                    ForEach(GPUModel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }.disabled(gpu.busy || gpu.ready != nil)
            Text(model == .siglip ? "Visual analysis sends small previews to build reusable image embeddings." :
                    "Rerank sends your search phrase and up to 50 candidate previews when you request it. The Mac can build the initial index.")
                .font(.callout)
            Text(gpu.status).textSelection(.enabled)
            if !gpu.transfer.isEmpty { Text(gpu.transfer).font(.callout).monospacedDigit() }
            HStack {
                if gpu.ready != nil || gpu.busy {
                    Button(gpu.busy ? "Cancel connection" : "Disconnect") { gpu.disconnect() }
                } else {
                    Button("Connect & prepare model") { gpu.connect(host: host, windows: windows, model: model) }
                        .disabled(host.trimmed.isEmpty)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 470)
    }
}

struct GPUConnectButton: View {
    @ObservedObject var gpu: GPUConnection
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            Label(gpu.ready != nil ? "GPU PC connected" : (gpu.busy ? "Connecting to PC…" : "Connect to GPU PC…"),
                  systemImage: "desktopcomputer")
        }.help(gpu.status)
    }
}

struct GPUAnalysisLabel: View {
    @ObservedObject var gpu: GPUConnection
    var body: some View {
        Text(gpu.ready?.model == .siglip ? "Visual indexing on the PC · 384-pixel previews" : "Visual indexing on this Mac")
            .font(.callout)
    }
}

struct GPURerankButton: View {
    @ObservedObject var model: ReviewModel
    @ObservedObject var gpu: GPUConnection
    var body: some View {
        if let progress = model.rerankProgress {
            HStack { Text(progress).monospacedDigit(); Button("Cancel reranking") { model.cancelRerank() } }
        } else if let backend = gpu.ready, backend.model == .qwen {
            Button("Rerank top \(min(50, model.rankedCount)) with Qwen") { model.rerank(on: backend) }
                .disabled(model.rankedCount == 0 || model.indexing || model.ranking || model.loading)
        }
    }
}
