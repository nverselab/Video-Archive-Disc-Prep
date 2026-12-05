import AppKit
import Foundation

final class ProgressWindowController: NSObject, NSApplicationDelegate {
    private let statusURL: URL
    private var window: NSWindow!
    private var fileLabel: NSTextField!
    private var fileETA: NSTextField!
    private var jobETA: NSTextField!
    private var fileBar: NSProgressIndicator!
    private var jobBar: NSProgressIndicator!
    private var timer: Timer?
    private var lastFileNumber: Int?
    private var logOffset: UInt64 = 0
    private var jsonBuffer = ""
    private var jsonDepth = 0
    private var jsonInsideString = false
    private var jsonEscapedCharacter = false
    private var currentProgress = 0.0
    private var fileStartedAt = Date()

    init(statusPath: String) {
        statusURL = URL(fileURLWithPath: statusPath)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let width: CGFloat = 500
        let height: CGFloat = 260
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Video Archive Progress"
        window.isReleasedWhenClosed = false

        let content = window.contentView!
        let title = label("Encoding videos", size: 17, bold: true)
        title.frame = NSRect(x: 20, y: 220, width: 460, height: 24)
        content.addSubview(title)

        fileLabel = label("Waiting for encoder...", size: 12)
        fileLabel.frame = NSRect(x: 20, y: 184, width: 460, height: 20)
        content.addSubview(fileLabel)

        fileBar = progressBar()
        fileBar.frame = NSRect(x: 20, y: 156, width: 460, height: 18)
        content.addSubview(fileBar)

        fileETA = label("Current file ETA: calculating", size: 11)
        fileETA.frame = NSRect(x: 20, y: 130, width: 460, height: 18)
        content.addSubview(fileETA)

        let jobLabel = label("Entire job", size: 12, bold: true)
        jobLabel.frame = NSRect(x: 20, y: 96, width: 460, height: 20)
        content.addSubview(jobLabel)

        jobBar = progressBar()
        jobBar.frame = NSRect(x: 20, y: 68, width: 460, height: 18)
        content.addSubview(jobBar)

        jobETA = label("Overall ETA: calculating", size: 11)
        jobETA.frame = NSRect(x: 20, y: 42, width: 460, height: 18)
        content.addSubview(jobETA)

        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        refresh()
        timer = Timer.scheduledTimer(timeInterval: 0.4, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    @objc private func refresh() {
        guard let contents = try? String(contentsOf: statusURL, encoding: .utf8) else { return }
        let fields = contents.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
        guard fields.count >= 8,
              let fileNumber = Int(fields[0]),
              let totalFiles = Int(fields[1]),
              let fileDuration = Double(fields[3]),
              let completedDuration = Double(fields[4]),
              let totalDuration = Double(fields[5]),
              let fallbackSpeed = Double(fields[6]) else { return }

        if lastFileNumber != fileNumber {
            lastFileNumber = fileNumber
            currentProgress = 0
            fileStartedAt = Date()
            logOffset = 0
            resetJSONParser()
        }
        readEncoderProgress()

        let elapsed = Date().timeIntervalSince(fileStartedAt)
        let observedSpeed = currentProgress > 0
            ? elapsed / max(0.1, fileDuration * currentProgress)
            : fallbackSpeed
        let remainingFileSource = fileDuration * (1 - currentProgress)
        let remainingJobSource = remainingFileSource + max(0, totalDuration - completedDuration - fileDuration)
        let filePercent = currentProgress * 100
        let jobPercent = totalDuration > 0
            ? min(100, (completedDuration + fileDuration * currentProgress) / totalDuration * 100)
            : 0
        let currentETA = formattedDuration(remainingFileSource * observedSpeed)
        let overallETA = formattedDuration(remainingJobSource * observedSpeed)

        fileLabel.stringValue = "File \(fileNumber) of \(totalFiles): \(fields[2])"
        fileBar.doubleValue = min(100, max(0, filePercent))
        fileETA.stringValue = "Current file: \(Int(filePercent.rounded()))%  |  ETA: \(currentETA)"
        jobBar.doubleValue = min(100, max(0, jobPercent))
        jobETA.stringValue = "Overall job: \(Int(jobPercent.rounded()))%  |  ETA: \(overallETA)"
        window.title = fields[7] == "DONE" ? "Video Archive Complete" : "Video Archive Progress"

        if fields[7] == "DONE" {
            fileLabel.stringValue = "Encoding and size check complete"
            fileBar.doubleValue = 100
            jobBar.doubleValue = 100
            fileETA.stringValue = "Current file ETA: complete"
            jobETA.stringValue = "Overall ETA: complete"
            timer?.invalidate()
            timer = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func readEncoderProgress() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: statusURL.deletingLastPathComponent().appendingPathComponent("handbrake.jsonl").path),
              let fileSize = attributes[.size] as? UInt64 else { return }
        let logURL = statusURL.deletingLastPathComponent().appendingPathComponent("handbrake.jsonl")
        if fileSize < logOffset {
            logOffset = 0
            resetJSONParser()
        }
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: logOffset)
            let data = handle.readDataToEndOfFile()
            logOffset += UInt64(data.count)
            guard let chunk = String(data: data, encoding: .utf8) else { return }
            consumeJSON(from: chunk)
        } catch {
            return
        }
    }

    private func consumeJSON(from chunk: String) {
        for character in chunk {
            if jsonBuffer.isEmpty {
                guard character == "{" else { continue }
                jsonBuffer = "{"
                jsonDepth = 1
                jsonInsideString = false
                jsonEscapedCharacter = false
                continue
            }

            jsonBuffer.append(character)
            if jsonInsideString {
                if jsonEscapedCharacter {
                    jsonEscapedCharacter = false
                } else if character == "\\" {
                    jsonEscapedCharacter = true
                } else if character == "\"" {
                    jsonInsideString = false
                }
            } else if character == "\"" {
                jsonInsideString = true
            } else if character == "{" {
                jsonDepth += 1
            } else if character == "}" {
                jsonDepth -= 1
                if jsonDepth == 0 {
                    updateProgress(from: jsonBuffer)
                    resetJSONParser()
                }
            }
        }
    }

    private func resetJSONParser() {
        jsonBuffer = ""
        jsonDepth = 0
        jsonInsideString = false
        jsonEscapedCharacter = false
    }

    private func updateProgress(from line: String) {
        guard let json = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: json),
              let fields = object as? [String: Any] else { return }
        let root = fields["Progress"] as? [String: Any] ?? fields
        let progressFields = root["Working"] as? [String: Any]
            ?? fields["Working"] as? [String: Any]
            ?? root
        guard let value = progressFields["Progress"] as? NSNumber else { return }
        var progress = value.doubleValue
        if progress > 1 { progress /= 100 }
        if progress.isFinite {
            let pass = progressFields["Pass"] as? Int ?? 1
            let passCount = max(1, progressFields["PassCount"] as? Int ?? 1)
            let normalizedProgress = passCount > 1
                ? (Double(max(0, pass - 1)) + progress) / Double(passCount)
                : progress
            currentProgress = max(currentProgress, min(1, max(0, normalizedProgress)))
        }
    }

    private func formattedDuration(_ value: Double) -> String {
        guard value.isFinite, value >= 0 else { return "calculating" }
        let seconds = Int(value.rounded())
        return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
    }

    private func label(_ text: String, size: CGFloat, bold: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
        field.lineBreakMode = .byTruncatingMiddle
        return field
    }

    private func progressBar() -> NSProgressIndicator {
        let bar = NSProgressIndicator()
        bar.minValue = 0
        bar.maxValue = 100
        bar.doubleValue = 0
        bar.isIndeterminate = false
        bar.style = .bar
        return bar
    }
}

guard CommandLine.arguments.count == 2 else {
    exit(2)
}

let app = NSApplication.shared
let controller = ProgressWindowController(statusPath: CommandLine.arguments[1])
app.delegate = controller
app.run()
