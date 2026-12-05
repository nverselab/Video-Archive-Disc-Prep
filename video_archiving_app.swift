import AppKit
import Foundation
import UniformTypeIdentifiers

private let mediaNames = ["CD-R", "DVD-R", "DVD-DL"]
private let mediaCapacities: [Int64] = [700_000_000, 4_700_000_000, 8_500_000_000]
private let outputFileTypes = ["MKV", "MP4"]
private let supportedExtensions: Set<String> = [
    "mp4", "m4v", "mov", "mkv", "avi", "wmv", "mpg", "mpeg",
    "mts", "m2ts", "webm", "flv"
]

private struct ArchivePreset: Codable {
    var sourcePath: String
    var destinationPath: String
    var overheadPercent: Int
    var mediaIndex: Int
    var logDirectoryPath: String?
    var outputFileType: String?
    var includeSubtitles: Bool?
}

private struct MediaEstimate {
    var eta: String
    var minimumBytes: Int64
    var maximumBytes: Int64
    var videoBitrateKbps: Int
}

private struct SourceMeasurement {
    var bytes: Int64
    var count: Int
    var extensionCounts: [String: Int]
}

private struct ETATrend {
    private(set) var isCalculating = false
    private var previousValue: Double?
    private var decreasingSince: Date?

    mutating func update(value: Double, at now: Date = Date()) -> Bool {
        if let previousValue {
            if value > previousValue {
                isCalculating = true
                decreasingSince = nil
            } else if value < previousValue {
                if isCalculating {
                    if let decreasingSince {
                        if now.timeIntervalSince(decreasingSince) >= 10 {
                            isCalculating = false
                            self.decreasingSince = nil
                        }
                    } else {
                        decreasingSince = now
                    }
                }
            } else {
                decreasingSince = nil
            }
        }
        previousValue = value
        return isCalculating
    }
}

private final class JSONProgressReader {
    private var offset: UInt64 = 0
    private var buffer = ""
    private var depth = 0
    private var insideString = false
    private var escapedCharacter = false
    private(set) var progress = 0.0

    func reset() {
        offset = 0
        buffer = ""
        depth = 0
        insideString = false
        escapedCharacter = false
        progress = 0
    }

    func read(from url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? UInt64 else { return }
        if size < offset {
            reset()
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            let data = handle.readDataToEndOfFile()
            offset += UInt64(data.count)
            consume(String(decoding: data, as: UTF8.self))
        } catch {
            return
        }
    }

    private func consume(_ chunk: String) {
        for character in chunk {
            if buffer.isEmpty {
                guard character == "{" else { continue }
                buffer = "{"
                depth = 1
                insideString = false
                escapedCharacter = false
                continue
            }

            buffer.append(character)
            if insideString {
                if escapedCharacter {
                    escapedCharacter = false
                } else if character == "\\" {
                    escapedCharacter = true
                } else if character == "\"" {
                    insideString = false
                }
            } else if character == "\"" {
                insideString = true
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    updateProgress(from: buffer)
                    buffer = ""
                }
            }
        }
    }

    private func updateProgress(from json: String) {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let fields = object as? [String: Any] else { return }
        let root = fields["Progress"] as? [String: Any] ?? fields
        let working = root["Working"] as? [String: Any]
            ?? fields["Working"] as? [String: Any]
            ?? root
        guard let value = working["Progress"] as? NSNumber else { return }
        var fraction = value.doubleValue
        if fraction > 1 { fraction /= 100 }
        guard fraction.isFinite else { return }

        let pass = working["Pass"] as? Int ?? 1
        let passCount = max(1, working["PassCount"] as? Int ?? 1)
        let normalized = passCount > 1
            ? (Double(max(0, pass - 1)) + fraction) / Double(passCount)
            : fraction
        progress = max(progress, min(1, max(0, normalized)))
    }
}

@MainActor
private final class VideoArchiveApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var sourceField: NSTextField!
    private var destinationField: NSTextField!
    private var logDirectoryField: NSTextField!
    private var sourceSummary: NSTextField!
    private var overheadSlider: NSSlider!
    private var overheadValue: NSTextField!
    private var recommendationLabel: NSTextField!
    private var outputFileTypePicker: NSPopUpButton!
    private var includeSubtitlesCheckbox: NSButton!
    private var subtitleEstimateLabel: NSTextField!
    private var mediaButtons: [NSButton] = []
    private var benchmarkLabels: [NSTextField] = []
    private var mediaRows: [NSStackView] = []
    private var benchmarkStatusLabel: NSTextField!
    private var sourceButton: NSButton!
    private var destinationButton: NSButton!
    private var logDirectoryButton: NSButton!
    private var importPresetButton: NSButton!
    private var savePresetButton: NSButton!
    private var startButton: NSButton!
    private var cancelButton: NSButton!
    private var statusLabel: NSTextField!
    private var currentFileLabel: NSTextField!
    private var currentETA: NSTextField!
    private var overallETA: NSTextField!
    private var fileProgress: NSProgressIndicator!
    private var jobProgress: NSProgressIndicator!
    private var outputView: NSTextView!

    private var sourcePath = ""
    private var destinationPath = NSHomeDirectory()
    private var logDirectoryPath = NSHomeDirectory()
    private var sourceBytes: Int64 = 0
    private var sourceFileCount = 0
    private var destinationWasChosen = false
    private var logDirectoryWasChosen = false
    private var process: Process?
    private var analysisProcess: Process?
    private var progressDirectory: URL?
    private var analysisDirectory: URL?
    private var progressTimer: Timer?
    private var analysisDebounceTimer: Timer?
    private var progressReader = JSONProgressReader()
    private var fileETATrend = ETATrend()
    private var jobETATrend = ETATrend()
    private var lastFileNumber: Int?
    private var fileStartedAt = Date()
    private var logText = ""
    private var isCancelling = false
    private var isResolvingPartialOutputs = false
    private var analysisGeneration = 0
    private var pendingMediaSelection: Int?
    private var pendingOutputFileType: String?
    private var mediaEstimates: [Int: MediaEstimate] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildWindow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isResolvingPartialOutputs {
            return .terminateCancel
        }
        if let analysisProcess, analysisProcess.isRunning {
            analysisProcess.terminate()
            return .terminateCancel
        }
        guard process?.isRunning == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Encoding Is Running"
        alert.informativeText = "Cancel the encode and wait for cleanup before quitting."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel Encoding")
        alert.addButton(withTitle: "Keep Running")
        if alert.runModal() == .alertFirstButtonReturn {
            cancelEncoding()
        }
        return .terminateCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isResolvingPartialOutputs {
            return false
        }
        if analysisProcess?.isRunning == true {
            showAlert(title: "Source Analysis Is Running", message: "Wait for the sample benchmarks to finish before closing the app.")
            return false
        }
        guard process?.isRunning == true else { return true }
        showAlert(title: "Encoding Is Running", message: "Cancel the encode and wait for cleanup before closing the app.")
        return false
    }

    private func buildWindow() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Video Archive Disc Prep"
        window.minSize = NSSize(width: 660, height: 680)
        window.delegate = self

        let title = label("Video Archive Disc Prep", size: 22, bold: true)
        let subtitle = label("Prepare video files for CD-R, DVD-R, or DVD-DL.", size: 13)

        sourceField = pathField("Choose a video file or folder")
        sourceSummary = label("Select a source to see its size and recommended media.", size: 11)
        sourceButton = button("Choose File or Folder…", action: #selector(chooseSource))
        let sourceRow = row([sourceField, sourceButton])

        destinationField = pathField(destinationPath)
        destinationButton = button("Choose Destination…", action: #selector(chooseDestination))
        let destinationRow = row([destinationField, destinationButton])

        outputFileTypePicker = NSPopUpButton(frame: .zero, pullsDown: false)
        outputFileTypePicker.addItems(withTitles: outputFileTypes)
        outputFileTypePicker.selectItem(withTitle: "MKV")
        outputFileTypePicker.target = self
        outputFileTypePicker.action = #selector(outputFileTypeChanged)
        let outputFileTypeRow = row([
            label("Output file type:", size: 12),
            outputFileTypePicker,
            spacer()
        ])
        includeSubtitlesCheckbox = NSButton(
            checkboxWithTitle: "Include subtitle tracks (default)",
            target: self,
            action: #selector(subtitleInclusionChanged)
        )
        includeSubtitlesCheckbox.state = .on
        subtitleEstimateLabel = label("Subtitle data estimate: waiting for source analysis.", size: 11)
        subtitleEstimateLabel.lineBreakMode = .byWordWrapping

        destinationPath = NSHomeDirectory()
        logDirectoryPath = destinationPath
        logDirectoryField = pathField(logDirectoryPath)
        logDirectoryButton = button("Choose Log Folder…", action: #selector(chooseLogDirectory))
        let logDirectoryRow = row([logDirectoryField, logDirectoryButton])

        recommendationLabel = label("Media recommendation: select a source", size: 12, bold: true)
        mediaButtons = mediaNames.enumerated().map { index, name in
            let button = NSButton(radioButtonWithTitle: name, target: self, action: #selector(mediaChanged))
            button.tag = index
            button.state = index == 1 ? .on : .off
            return button
        }
        benchmarkLabels = mediaNames.map { name in
            label("ETA waiting for source  |  Estimated size: —", size: 11)
        }
        mediaRows = mediaButtons.indices.map { index in
            row([mediaButtons[index], benchmarkLabels[index]])
        }
        benchmarkStatusLabel = label("Select a source to benchmark feasible media options.", size: 11)

        overheadSlider = NSSlider(
            value: 15,
            minValue: 0,
            maxValue: 30,
            target: self,
            action: #selector(overheadChanged)
        )
        overheadSlider.numberOfTickMarks = 31
        overheadSlider.allowsTickMarkValuesOnly = true
        overheadValue = label("15% reserve (85% target)", size: 12)
        let overheadRow = row([
            label("Overhead reserve:", size: 12),
            overheadSlider,
            overheadValue
        ])

        importPresetButton = button("Import Preset…", action: #selector(importPreset))
        savePresetButton = button("Save Preset…", action: #selector(savePreset))
        let presetRow = row([
            importPresetButton,
            savePresetButton,
            spacer()
        ])

        startButton = button("Start Encoding", action: #selector(startEncoding))
        startButton.keyEquivalent = "\r"
        startButton.isEnabled = false
        cancelButton = button("Cancel Encoding", action: #selector(cancelEncoding))
        cancelButton.isEnabled = false
        let actionRow = row([startButton, cancelButton, spacer()])

        statusLabel = label("Ready.", size: 12, bold: true)
        currentFileLabel = label("Current file: —", size: 11)
        fileProgress = progressBar()
        currentETA = label("File progress: 0%  |  ETA: —", size: 11)
        jobProgress = progressBar()
        overallETA = label("Overall job: 0%  |  ETA: —", size: 11)

        outputView = NSTextView()
        outputView.isEditable = false
        outputView.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        outputView.textContainerInset = NSSize(width: 8, height: 8)
        let outputScroll = NSScrollView()
        outputScroll.hasVerticalScroller = true
        outputScroll.borderType = .bezelBorder
        outputScroll.documentView = outputView
        outputScroll.translatesAutoresizingMaskIntoConstraints = false
        outputScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        outputScroll.setContentHuggingPriority(.defaultLow, for: .vertical)

        let stack = NSStackView(views: [
            title,
            subtitle,
            sectionLabel("Source"),
            sourceRow,
            sourceSummary,
            sectionLabel("Destination"),
            destinationRow,
            outputFileTypeRow,
            includeSubtitlesCheckbox,
            subtitleEstimateLabel,
            sectionLabel("Run log folder"),
            logDirectoryRow,
            sectionLabel("Media"),
            recommendationLabel,
            benchmarkStatusLabel,
            mediaRows[0],
            mediaRows[1],
            mediaRows[2],
            overheadRow,
            sectionLabel("Presets"),
            presetRow,
            actionRow,
            statusLabel,
            currentFileLabel,
            fileProgress,
            currentETA,
            jobProgress,
            overallETA,
            sectionLabel("Run details"),
            outputScroll
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            sourceRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            destinationRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            outputFileTypeRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitleEstimateLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            logDirectoryRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            mediaRows[0].widthAnchor.constraint(equalTo: stack.widthAnchor),
            mediaRows[1].widthAnchor.constraint(equalTo: stack.widthAnchor),
            mediaRows[2].widthAnchor.constraint(equalTo: stack.widthAnchor),
            overheadRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            presetRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            actionRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            outputScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            fileProgress.widthAnchor.constraint(equalTo: stack.widthAnchor),
            jobProgress.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        window.contentView = content
    }

    @objc private func chooseSource() {
        guard process == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a Video File or Folder"
        panel.message = "Choose one supported video or a folder containing videos."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.setSource(url.path)
        }
    }

    @objc private func chooseDestination() {
        guard process == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Destination Parent Folder"
        panel.message = "The app creates a named output folder inside this directory."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.destinationPath = url.path
            self?.destinationField.stringValue = url.path
            self?.destinationWasChosen = true
            if self?.logDirectoryWasChosen == false {
                self?.logDirectoryPath = url.path
                self?.logDirectoryField.stringValue = url.path
            }
        }
    }

    @objc private func chooseLogDirectory() {
        guard process == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Run Log Folder"
        panel.message = "Choose an existing folder for timestamped run logs."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.logDirectoryPath = url.path
            self?.logDirectoryField.stringValue = url.path
            self?.logDirectoryWasChosen = true
        }
    }

    private func setSource(_ path: String) {
        invalidateBenchmarkAnalysis()
        sourcePath = URL(fileURLWithPath: path).standardizedFileURL.path
        sourceField.stringValue = sourcePath
        if !destinationWasChosen {
            let isDirectory = (try? URL(fileURLWithPath: sourcePath).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            destinationPath = URL(fileURLWithPath: sourcePath).deletingLastPathComponent().path
            if isDirectory {
                destinationPath = URL(fileURLWithPath: sourcePath).deletingLastPathComponent().path
            }
            destinationField.stringValue = destinationPath
            if !logDirectoryWasChosen {
                logDirectoryPath = destinationPath
                logDirectoryField.stringValue = logDirectoryPath
            }
        }
        sourceBytes = 0
        sourceFileCount = 0
        mediaEstimates.removeAll()
        startButton.isEnabled = false
        sourceSummary.stringValue = "Scanning source…"
        recommendationLabel.stringValue = "Calculating nearest media…"
        benchmarkStatusLabel.stringValue = "Scanning source before benchmarking…"
        benchmarkLabels.enumerated().forEach { index, label in
            label.stringValue = "\(mediaNames[index]): ETA pending"
        }
        subtitleEstimateLabel.stringValue = "Subtitle data estimate: scanning source streams…"
        updateOverheadLabel()
        let selectedPath = sourcePath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.measureSource(at: URL(fileURLWithPath: selectedPath))
            DispatchQueue.main.async {
                guard let self, self.sourcePath == selectedPath else { return }
                self.sourceBytes = result.bytes
                self.sourceFileCount = result.count
                if result.count == 0 {
                    self.pendingMediaSelection = nil
                    self.pendingOutputFileType = nil
                    self.sourceSummary.stringValue = "No supported video files found."
                    self.recommendationLabel.stringValue = "Media recommendation: no supported videos"
                    self.benchmarkStatusLabel.stringValue = "No supported videos to benchmark."
                } else {
                    let defaultType = self.pendingOutputFileType
                        ?? Self.defaultOutputFileType(for: result.extensionCounts)
                    self.pendingOutputFileType = nil
                    self.outputFileTypePicker.selectItem(withTitle: defaultType)
                    self.sourceSummary.stringValue = "\(result.count) video(s), \(Self.formatBytes(result.bytes)) total"
                    self.updateRecommendedMedia()
                    self.scheduleBenchmarkAnalysis()
                }
            }
        }
    }

    @objc private func mediaChanged(_ sender: NSButton) {
        for button in mediaButtons {
            button.state = button === sender ? .on : .off
        }
    }

    @objc private func overheadChanged() {
        updateOverheadLabel()
        guard sourceFileCount > 0 else { return }
        scheduleBenchmarkAnalysis()
    }

    @objc private func outputFileTypeChanged() {
        guard sourceFileCount > 0 else { return }
        scheduleBenchmarkAnalysis()
    }

    @objc private func subtitleInclusionChanged() {
        guard sourceFileCount > 0 else { return }
        subtitleEstimateLabel.stringValue = includeSubtitlesCheckbox.state == .on
            ? "Recalculating the subtitle budget with subtitle tracks included…"
            : "Recalculating the video budget without subtitle tracks…"
        scheduleBenchmarkAnalysis()
    }

    private func updateOverheadLabel() {
        let overhead = Int(overheadSlider?.doubleValue ?? 15)
        overheadValue?.stringValue = "\(overhead)% reserve (\(100 - overhead)% target)"
    }

    private func updateRecommendedMedia() {
        guard sourceFileCount > 0 else {
            recommendationLabel.stringValue = "Media recommendation: select a supported video source"
            return
        }
        let recommended = mediaCapacities.indices.min {
            abs(sourceBytes - mediaCapacities[$0]) < abs(sourceBytes - mediaCapacities[$1])
        } ?? 1
        recommendationLabel.stringValue = "Recommended: \(mediaNames[recommended]) (nearest nominal capacity)"
        let selected = pendingMediaSelection ?? recommended
        pendingMediaSelection = nil
        for (index, button) in mediaButtons.enumerated() {
            button.state = index == selected ? .on : .off
        }
    }

    private func invalidateBenchmarkAnalysis() {
        analysisGeneration += 1
        analysisDebounceTimer?.invalidate()
        analysisDebounceTimer = nil
        let analysisIsRunning = analysisProcess?.isRunning == true
        if let analysisProcess, analysisIsRunning {
            analysisProcess.terminate()
        }
        analysisProcess = nil
        if let analysisDirectory {
            if !analysisIsRunning {
                try? FileManager.default.removeItem(at: analysisDirectory)
            }
            self.analysisDirectory = nil
        }
        startButton?.isEnabled = false
    }

    private func scheduleBenchmarkAnalysis() {
        invalidateBenchmarkAnalysis()
        analysisDebounceTimer?.invalidate()
        mediaEstimates.removeAll()
        startButton.isEnabled = false
        benchmarkStatusLabel.stringValue = "Benchmark settings changed; preparing new estimates…"
        analysisDebounceTimer = Timer.scheduledTimer(
            timeInterval: 0.6,
            target: self,
            selector: #selector(beginScheduledBenchmark),
            userInfo: nil,
            repeats: false
        )
    }

    @objc private func beginScheduledBenchmark() {
        analysisDebounceTimer = nil
        runBenchmarkAnalysis()
    }

    private func runBenchmarkAnalysis() {
        guard process == nil, sourceFileCount > 0 else { return }
        invalidateBenchmarkAnalysis()
        analysisGeneration += 1
        let generation = analysisGeneration
        guard let scriptURL = Bundle.main.url(forResource: "video_archiving", withExtension: "sh") else {
            benchmarkStatusLabel.stringValue = "Could not find the bundled archiving script."
            return
        }
        guard executable(named: "ffprobe") != nil else {
            benchmarkStatusLabel.stringValue = "ffprobe is required to inspect and benchmark this source."
            return
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-archive-bench-ui-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            benchmarkStatusLabel.stringValue = "Could not prepare benchmark storage: \(error.localizedDescription)"
            return
        }
        analysisDirectory = directory
        benchmarkLabels.enumerated().forEach { index, label in
            label.stringValue = "\(mediaNames[index]): benchmarking…"
        }
        benchmarkStatusLabel.stringValue = "Estimating subtitle data and running sample benchmarks…"
        statusLabel.stringValue = "Analyzing source…"

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [scriptURL.path]
        var environment = ProcessInfo.processInfo.environment
        let standardPath = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "\(standardPath):\(environment["PATH"] ?? "")"
        environment["VIDEO_ARCHIVE_GUI"] = "1"
        environment["VIDEO_ARCHIVE_ANALYZE_ONLY"] = "1"
        environment["VIDEO_ARCHIVE_SOURCE_PATH"] = sourcePath
        environment["VIDEO_ARCHIVE_DESTINATION_DIR"] = destinationPath
        environment["VIDEO_ARCHIVE_LOG_DIRECTORY"] = logDirectoryPath
        environment["VIDEO_ARCHIVE_OUTPUT_FILE_TYPE"] = selectedOutputFileType
        environment["VIDEO_ARCHIVE_INCLUDE_SUBTITLES"] = includeSubtitlesCheckbox.state == .on ? "1" : "0"
        environment["VIDEO_ARCHIVE_OVERHEAD_PERCENT"] = String(Int(overheadSlider.doubleValue))
        environment["VIDEO_ARCHIVE_BENCHMARK_FILE"] = directory.appendingPathComponent("benchmarks.tsv").path
        task.environment = environment

        let outputPipe = Pipe()
        task.standardOutput = outputPipe
        task.standardError = outputPipe
        do {
            try task.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            analysisDirectory = nil
            benchmarkStatusLabel.stringValue = "Could not start source analysis: \(error.localizedDescription)"
            return
        }

        analysisProcess = task
        let readHandle = outputPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self, task] in
            while true {
                let data = readHandle.availableData
                if data.isEmpty { break }
                let text = String(decoding: data, as: UTF8.self)
                DispatchQueue.main.async {
                    guard let self, self.analysisGeneration == generation else { return }
                    self.appendOutput(text)
                    self.updateBenchmarkStatus(from: text)
                }
            }
            task.waitUntilExit()
            DispatchQueue.main.async {
                self?.finishBenchmarkAnalysis(
                    generation: generation,
                    directory: directory,
                    exitCode: task.terminationStatus
                )
            }
        }
    }

    private func updateBenchmarkStatus(from output: String) {
        if output.contains("Estimating subtitle packet data") {
            benchmarkStatusLabel.stringValue = "Estimating subtitle packet data and planning the available video bitrate…"
        }
        for line in output.components(separatedBy: .newlines) where line.hasPrefix("Benchmarking ") {
            benchmarkStatusLabel.stringValue = line
        }
        if output.contains("HandBrakeCLI is not installed") {
            benchmarkStatusLabel.stringValue = "HandBrakeCLI unavailable; ETAs require HandBrake."
        }
    }

    private func finishBenchmarkAnalysis(generation: Int, directory: URL, exitCode: Int32) {
        guard generation == analysisGeneration else {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        analysisProcess = nil
        let cacheURL = directory.appendingPathComponent("benchmarks.tsv")
        guard exitCode == 0,
              let contents = try? String(contentsOf: cacheURL, encoding: .utf8) else {
            benchmarkStatusLabel.stringValue = "Source analysis failed; review run details before retrying."
            startButton.isEnabled = false
            try? FileManager.default.removeItem(at: directory)
            analysisDirectory = nil
            return
        }

        var estimates: [Int: MediaEstimate] = [:]
        var subtitleEstimate: (tracks: Int, sourceBytes: Int64, budgetBytes: Int64)?
        for line in contents.components(separatedBy: .newlines) {
            let fields = line.components(separatedBy: "\t")
            if fields.count >= 6,
               fields[0] == "MEDIA",
               let index = Int(fields[1]),
               mediaNames.indices.contains(index),
               let minimumBytes = Int64(fields[3]),
               let maximumBytes = Int64(fields[4]),
               let videoBitrateKbps = Int(fields[5]),
               minimumBytes <= maximumBytes {
                estimates[index] = MediaEstimate(
                    eta: fields[2],
                    minimumBytes: minimumBytes,
                    maximumBytes: maximumBytes,
                    videoBitrateKbps: videoBitrateKbps
                )
            } else if fields.count >= 4,
                      fields[0] == "SUBTITLE",
                      let tracks = Int(fields[1]),
                      let sourceBytes = Int64(fields[2]),
                      let budgetBytes = Int64(fields[3]) {
                subtitleEstimate = (tracks, sourceBytes, budgetBytes)
            }
        }
        guard estimates.count == mediaNames.count, let subtitleEstimate else {
            benchmarkStatusLabel.stringValue = "Benchmark results were incomplete; review run details."
            startButton.isEnabled = false
            try? FileManager.default.removeItem(at: directory)
            analysisDirectory = nil
            return
        }
        mediaEstimates = estimates
        for index in mediaNames.indices {
            guard let estimate = estimates[index] else { continue }
            let sizeRange = estimate.minimumBytes == estimate.maximumBytes
                ? Self.formatBytes(estimate.minimumBytes)
                : "\(Self.formatBytes(estimate.minimumBytes))–\(Self.formatBytes(estimate.maximumBytes))"
            let sizeLabel = estimate.eta.hasPrefix("N/A (fits")
                ? "Fits without reduction: \(sizeRange)"
                : "Approx. output: \(sizeRange)"
            benchmarkLabels[index].stringValue = "\(mediaNames[index]): ETA \(estimate.eta)  |  \(sizeLabel)"
        }
        let subtitleData = Self.formatBytes(subtitleEstimate.sourceBytes)
        if subtitleEstimate.tracks == 0 {
            subtitleEstimateLabel.stringValue = "Subtitle data estimate: no subtitle tracks found."
        } else if includeSubtitlesCheckbox.state == .on {
            subtitleEstimateLabel.stringValue = "Subtitle data: \(subtitleData) across \(subtitleEstimate.tracks) tracks; budgeted at \(Self.formatBytes(subtitleEstimate.budgetBytes)) with a 25% margin."
        } else {
            subtitleEstimateLabel.stringValue = "Subtitles excluded. Source has \(subtitleEstimate.tracks) tracks (\(subtitleData) packet data)."
        }
        benchmarkStatusLabel.stringValue = "Benchmarks complete. Size ranges are approximate."
        statusLabel.stringValue = "Ready."
        startButton.isEnabled = sourceFileCount > 0
    }

    @objc private func savePreset() {
        let panel = NSSavePanel()
        panel.title = "Save Video Archive Preset"
        panel.nameFieldStringValue = "Video Archive Preset.xml"
        panel.allowedContentTypes = [.xml]
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            let preset = ArchivePreset(
                sourcePath: self.sourcePath,
                destinationPath: self.destinationPath,
                overheadPercent: Int(self.overheadSlider.doubleValue),
                mediaIndex: self.selectedMediaIndex,
                logDirectoryPath: self.logDirectoryPath,
                outputFileType: self.selectedOutputFileType,
                includeSubtitles: self.includeSubtitlesCheckbox.state == .on
            )
            do {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .xml
                try encoder.encode(preset).write(to: url, options: .atomic)
                self.appendOutput("Saved preset: \(url.path)\n")
            } catch {
                self.showAlert(title: "Could Not Save Preset", message: error.localizedDescription)
            }
        }
    }

    @objc private func importPreset() {
        let panel = NSOpenPanel()
        panel.title = "Import Video Archive XML Preset"
        panel.allowedContentTypes = [.xml]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do {
                let preset = try PropertyListDecoder().decode(ArchivePreset.self, from: Data(contentsOf: url))
                guard (0...30).contains(preset.overheadPercent),
                      mediaNames.indices.contains(preset.mediaIndex) else {
                    throw PresetError.invalidValues
                }
                self.destinationPath = preset.destinationPath
                self.destinationWasChosen = true
                self.destinationField.stringValue = preset.destinationPath
                if let presetLogDirectory = preset.logDirectoryPath, !presetLogDirectory.isEmpty {
                    self.logDirectoryPath = presetLogDirectory
                    self.logDirectoryWasChosen = true
                } else {
                    self.logDirectoryPath = preset.destinationPath
                    self.logDirectoryWasChosen = false
                }
                self.logDirectoryField.stringValue = self.logDirectoryPath
                self.overheadSlider.integerValue = preset.overheadPercent
                self.updateOverheadLabel()
                let presetOutputType = preset.outputFileType?.uppercased()
                if let presetOutputType, outputFileTypes.contains(presetOutputType) {
                    self.outputFileTypePicker.selectItem(withTitle: presetOutputType)
                }
                self.includeSubtitlesCheckbox.state = (preset.includeSubtitles ?? true) ? .on : .off
                for (index, button) in self.mediaButtons.enumerated() {
                    button.state = index == preset.mediaIndex ? .on : .off
                }
                if !preset.sourcePath.isEmpty {
                    self.destinationWasChosen = true
                    self.pendingMediaSelection = preset.mediaIndex
                    self.pendingOutputFileType = presetOutputType
                    self.setSource(preset.sourcePath)
                    self.destinationPath = preset.destinationPath
                    self.destinationField.stringValue = preset.destinationPath
                    self.destinationWasChosen = true
                    for (index, button) in self.mediaButtons.enumerated() {
                        button.state = index == preset.mediaIndex ? .on : .off
                    }
                } else if self.sourceFileCount > 0 {
                    if let presetOutputType, outputFileTypes.contains(presetOutputType) {
                        self.outputFileTypePicker.selectItem(withTitle: presetOutputType)
                    }
                    self.scheduleBenchmarkAnalysis()
                }
                self.appendOutput("Imported preset: \(url.path)\n")
            } catch {
                self.showAlert(title: "Could Not Import Preset", message: error.localizedDescription)
            }
        }
    }

    @objc private func startEncoding() {
        guard process == nil, analysisProcess == nil, analysisDebounceTimer == nil else { return }
        guard !sourcePath.isEmpty,
              FileManager.default.fileExists(atPath: sourcePath) else {
            showAlert(title: "Choose a Source", message: "Select a video file or a folder containing videos.")
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destinationPath, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            showAlert(title: "Choose a Destination", message: "Select an existing destination parent folder.")
            return
        }
        guard sourceFileCount > 0 else {
            showAlert(title: "No Supported Videos", message: "Choose a supported video file or a folder containing supported videos.")
            return
        }
        guard let analysisDirectory,
              FileManager.default.fileExists(atPath: analysisDirectory.appendingPathComponent("benchmarks.tsv").path) else {
            benchmarkStatusLabel.stringValue = "Benchmark estimates are not ready; choose the source again to retry."
            startButton.isEnabled = false
            return
        }
        let selectedMedia = selectedMediaIndex
        if mediaEstimates[selectedMedia]?.videoBitrateKbps == 0 {
            let allowanceDescription = includeSubtitlesCheckbox.state == .on
                ? "audio, subtitle, and container allowances"
                : "audio and container allowances"
            let subtitleOption = includeSubtitlesCheckbox.state == .on
                ? " Disable subtitle tracks and wait for the updated estimates, or select a larger disc."
                : " Select a larger disc or reduce the audio/video requirements."
            showAlert(
                title: "Selected Disc Is Not Feasible",
                message: "The selected disc leaves no usable video bitrate after \(allowanceDescription).\(subtitleOption)"
            )
            return
        }
        guard executable(named: "ffprobe") != nil else {
            showAlert(title: "ffprobe Is Required", message: "Install FFmpeg with Homebrew (`brew install ffmpeg`) and reopen the app.")
            return
        }

        let overhead = Int(overheadSlider.doubleValue)
        let targetBytes = mediaCapacities[selectedMedia] * Int64(100 - overhead) / 100
        var forceEncode = false
        if sourceBytes <= targetBytes {
            let alert = NSAlert()
            alert.messageText = "Encoding Is Not Needed for Size"
            alert.informativeText = "The source (\(Self.formatBytes(sourceBytes))) fits within the selected \(mediaNames[selectedMedia]) target (\(Self.formatBytes(targetBytes)) with \(overhead)% reserved for overhead). Encode anyway?"
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Encode Anyway")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            forceEncode = true
        }

        var installHandBrake = false
        if executable(named: "HandBrakeCLI") == nil {
            let alert = NSAlert()
            alert.messageText = "HandBrakeCLI Is Required"
            alert.informativeText = "Install HandBrakeCLI with Homebrew now? The app will run `brew install handbrake`."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Install and Continue")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            installHandBrake = true
        }

        launchScript(
            mediaIndex: selectedMedia,
            overheadPercent: overhead,
            forceEncode: forceEncode,
            installHandBrake: installHandBrake,
            benchmarkCacheURL: analysisDirectory.appendingPathComponent("benchmarks.tsv")
        )
    }

    private func launchScript(
        mediaIndex: Int,
        overheadPercent: Int,
        forceEncode: Bool,
        installHandBrake: Bool,
        benchmarkCacheURL: URL
    ) {
        guard let scriptURL = Bundle.main.url(forResource: "video_archiving", withExtension: "sh") else {
            showAlert(title: "App Resource Missing", message: "The bundled video_archiving.sh script could not be found. Rebuild the app bundle.")
            return
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-archive-ui-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: directory.appendingPathComponent("partial-outputs.txt"))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            showAlert(title: "Could Not Start", message: error.localizedDescription)
            return
        }
        progressDirectory = directory
        progressReader.reset()
        fileETATrend = ETATrend()
        jobETATrend = ETATrend()
        lastFileNumber = nil
        isCancelling = false
        logText = ""
        outputView.string = ""
        statusLabel.stringValue = "Preparing…"
        currentFileLabel.stringValue = "Current file: waiting for encoder"
        currentETA.stringValue = "File progress: 0%  |  ETA: calculating"
        overallETA.stringValue = "Overall job: 0%  |  ETA: calculating"
        fileProgress.doubleValue = 0
        jobProgress.doubleValue = 0

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [scriptURL.path]
        var environment = ProcessInfo.processInfo.environment
        let standardPath = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "\(standardPath):\(environment["PATH"] ?? "")"
        environment["VIDEO_ARCHIVE_GUI"] = "1"
        environment["VIDEO_ARCHIVE_SOURCE_PATH"] = sourcePath
        environment["VIDEO_ARCHIVE_DESTINATION_DIR"] = destinationPath
        environment["VIDEO_ARCHIVE_LOG_DIRECTORY"] = logDirectoryPath
        environment["VIDEO_ARCHIVE_OUTPUT_FILE_TYPE"] = selectedOutputFileType
        environment["VIDEO_ARCHIVE_INCLUDE_SUBTITLES"] = includeSubtitlesCheckbox.state == .on ? "1" : "0"
        environment["VIDEO_ARCHIVE_OVERHEAD_PERCENT"] = String(overheadPercent)
        environment["VIDEO_ARCHIVE_DISC_CHOICE"] = String(mediaIndex + 1)
        environment["VIDEO_ARCHIVE_FORCE_ENCODE"] = forceEncode ? "1" : "0"
        environment["VIDEO_ARCHIVE_INSTALL_HANDBRAKE"] = installHandBrake ? "1" : "0"
        environment["VIDEO_ARCHIVE_PROGRESS_DIR"] = directory.path
        environment["VIDEO_ARCHIVE_BENCHMARK_FILE"] = benchmarkCacheURL.path
        environment["VIDEO_ARCHIVE_PARTIAL_OUTPUTS_FILE"] = directory.appendingPathComponent("partial-outputs.txt").path
        task.environment = environment

        let outputPipe = Pipe()
        task.standardOutput = outputPipe
        task.standardError = outputPipe
        do {
            try task.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            progressDirectory = nil
            showAlert(title: "Could Not Start Encoding", message: error.localizedDescription)
            return
        }

        process = task
        setControlsEnabled(false)
        startButton.title = "Encoding…"
        cancelButton.isEnabled = true
        statusLabel.stringValue = "Running…"
        progressTimer = Timer.scheduledTimer(timeInterval: 0.4, target: self, selector: #selector(refreshProgress), userInfo: nil, repeats: true)

        let readHandle = outputPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self, weak task] in
            while true {
                let data = readHandle.availableData
                if data.isEmpty { break }
                let text = String(decoding: data, as: UTF8.self)
                DispatchQueue.main.async {
                    self?.appendOutput(text)
                }
            }
            let exitCode = task?.terminationStatus ?? -1
            DispatchQueue.main.async {
                self?.finishRun(exitCode: exitCode)
            }
        }
    }

    @objc private func cancelEncoding() {
        guard let process, process.isRunning else { return }
        isCancelling = true
        statusLabel.stringValue = "Cancelling… waiting for HandBrake to stop"
        cancelButton.isEnabled = false
        process.terminate()
    }

    @objc private func refreshProgress() {
        guard let directory = progressDirectory else { return }
        let statusURL = directory.appendingPathComponent("status.tsv")
        guard let contents = try? String(contentsOf: statusURL, encoding: .utf8) else { return }
        let fields = contents.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
        guard fields.count >= 8,
              let fileNumber = Int(fields[0]),
              let totalFiles = Int(fields[1]),
              let fileDuration = Double(fields[3]),
              let completedDuration = Double(fields[4]),
              let totalDuration = Double(fields[5]),
              let fallbackSpeed = Double(fields[6]) else { return }
        let completedWallSeconds = fields.count >= 9
            ? Double(fields[8]) ?? 0
            : 0

        if lastFileNumber != fileNumber {
            lastFileNumber = fileNumber
            progressReader.reset()
            fileStartedAt = Date()
        }
        progressReader.read(from: directory.appendingPathComponent("handbrake.jsonl"))
        let fraction = progressReader.progress
        let elapsed = Date().timeIntervalSince(fileStartedAt)
        let speed: Double
        if completedDuration > 0, completedWallSeconds > 0 {
            speed = completedWallSeconds / completedDuration
        } else if fraction > 0 {
            speed = elapsed / max(0.1, fileDuration * fraction)
        } else {
            speed = fallbackSpeed
        }
        let fileRemaining = fileDuration * (1 - fraction)
        let jobRemaining = fileRemaining + max(0, totalDuration - completedDuration - fileDuration)
        let jobFraction = totalDuration > 0
            ? min(1, (completedDuration + fileDuration * fraction) / totalDuration)
            : 0

        currentFileLabel.stringValue = "File \(fileNumber) of \(totalFiles): \(fields[2])"
        fileProgress.doubleValue = fraction * 100
        jobProgress.doubleValue = jobFraction * 100
        let fileETASeconds = fileRemaining * speed
        let jobETASeconds = jobRemaining * speed
        let fileCalculating = fileETATrend.update(value: fileETASeconds)
        let jobCalculating = jobETATrend.update(value: jobETASeconds)
        let fileCalculatingSuffix = fileCalculating ? " (Calculating...)" : ""
        let jobCalculatingSuffix = jobCalculating ? " (Calculating...)" : ""
        currentETA.stringValue = "File progress: \(Int((fraction * 100).rounded()))%  |  ETA: \(Self.formatDuration(fileETASeconds))\(fileCalculatingSuffix)"
        overallETA.stringValue = "Overall job: \(Int((jobFraction * 100).rounded()))%  |  ETA: \(Self.formatDuration(jobETASeconds))\(jobCalculatingSuffix)"
        statusLabel.stringValue = fields[7] == "DONE" ? "Complete." : "Encoding…"
    }

    private func finishRun(exitCode: Int32) {
        isResolvingPartialOutputs = true
        progressTimer?.invalidate()
        progressTimer = nil
        process = nil
        setControlsEnabled(true)
        startButton.title = "Start Encoding"
        cancelButton.isEnabled = false

        let wasCancelled = isCancelling
        isCancelling = false
        let partialOutputs: [String]
        if let partialOutputFile = progressDirectory?.appendingPathComponent("partial-outputs.txt"),
           let contents = try? String(contentsOf: partialOutputFile, encoding: .utf8) {
            partialOutputs = contents.components(separatedBy: .newlines).filter { !$0.isEmpty }
        } else {
            partialOutputs = logText.components(separatedBy: .newlines)
                .filter { $0.hasPrefix("Partial output: ") }
                .map { String($0.dropFirst("Partial output: ".count)) }
        }
        if exitCode == 0 {
            statusLabel.stringValue = "Complete."
            fileProgress.doubleValue = 100
            jobProgress.doubleValue = 100
            currentETA.stringValue = "File progress: complete"
            overallETA.stringValue = "Overall job: complete"
        } else if wasCancelled {
            statusLabel.stringValue = "Cancelled."
        } else {
            statusLabel.stringValue = "Failed (exit \(exitCode))."
        }

        if !partialOutputs.isEmpty {
            let alert = NSAlert()
            alert.messageText = wasCancelled ? "Encoding Cancelled" : "Partial Output Remains"
            alert.informativeText = "Remove the partial encoded output?\n\n" + partialOutputs.joined(separator: "\n")
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Remove Partial Output")
            alert.addButton(withTitle: "Keep Output")
            if alert.runModal() == .alertFirstButtonReturn {
                for path in partialOutputs {
                    do {
                        try FileManager.default.removeItem(atPath: path)
                        appendOutput("Removed partial output: \(path)\n")
                    } catch {
                        appendOutput("Could not remove partial output at \(path): \(error.localizedDescription)\n")
                    }
                }
            }
        } else if exitCode != 0 && !wasCancelled {
            showAlert(title: "Encoding Failed", message: "Review the run details for the error and troubleshooting information.")
        }

        if let directory = progressDirectory {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                appendOutput("Could not remove temporary progress data: \(error.localizedDescription)\n")
            }
            progressDirectory = nil
        }
        isResolvingPartialOutputs = false
    }

    private func setControlsEnabled(_ enabled: Bool) {
        startButton.isEnabled = enabled && sourceFileCount > 0
        sourceField.isEnabled = enabled
        destinationField.isEnabled = enabled
        sourceButton.isEnabled = enabled
        destinationButton.isEnabled = enabled
        logDirectoryField.isEnabled = enabled
        logDirectoryButton.isEnabled = enabled
        importPresetButton.isEnabled = enabled
        savePresetButton.isEnabled = enabled
        overheadSlider.isEnabled = enabled
        outputFileTypePicker.isEnabled = enabled
        includeSubtitlesCheckbox.isEnabled = enabled
        mediaButtons.forEach { $0.isEnabled = enabled }
    }

    private var selectedMediaIndex: Int {
        mediaButtons.first(where: { $0.state == .on })?.tag ?? 1
    }

    private var selectedOutputFileType: String {
        outputFileTypePicker.titleOfSelectedItem?.uppercased() ?? "MKV"
    }

    private func appendOutput(_ text: String) {
        logText += text
        outputView.textStorage?.append(NSAttributedString(string: text))
        outputView.scrollToEndOfDocument(nil)
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func executable(named name: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in path.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        let commonPaths = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin"]
        return commonPaths
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name).path }
            .first(where: FileManager.default.isExecutableFile(atPath:))
    }

    nonisolated private static func measureSource(at url: URL) -> SourceMeasurement {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return SourceMeasurement(bytes: 0, count: 0, extensionCounts: [:])
        }
        if !isDirectory.boolValue {
            guard supportedExtensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey]) else {
                return SourceMeasurement(bytes: 0, count: 0, extensionCounts: [:])
            }
            return SourceMeasurement(
                bytes: Int64(values.fileSize ?? 0),
                count: 1,
                extensionCounts: [url.pathExtension.lowercased(): 1]
            )
        }

        var bytes: Int64 = 0
        var count = 0
        var extensionCounts: [String: Int] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else { return SourceMeasurement(bytes: 0, count: 0, extensionCounts: [:]) }
        for case let fileURL as URL in enumerator {
            guard supportedExtensions.contains(fileURL.pathExtension.lowercased()),
                  let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            bytes += Int64(values.fileSize ?? 0)
            count += 1
            let fileExtension = fileURL.pathExtension.lowercased()
            extensionCounts[fileExtension, default: 0] += 1
        }
        return SourceMeasurement(bytes: bytes, count: count, extensionCounts: extensionCounts)
    }

    nonisolated private static func defaultOutputFileType(for extensionCounts: [String: Int]) -> String {
        let mp4Count = ["mp4", "m4v", "mov"]
            .reduce(0) { $0 + extensionCounts[$1, default: 0] }
        let mkvCount = extensionCounts.values.reduce(0, +) - mp4Count
        return mp4Count > mkvCount ? "MP4" : "MKV"
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }

    private static func formatDuration(_ value: Double) -> String {
        guard value.isFinite, value >= 0 else { return "calculating" }
        let seconds = Int(value.rounded())
        return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
    }

    private func label(_ text: String, size: CGFloat, bold: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        field.lineBreakMode = .byTruncatingMiddle
        return field
    }

    private func sectionLabel(_ text: String) -> NSTextField {
        label(text, size: 13, bold: true)
    }

    private func pathField(_ value: String) -> NSTextField {
        let field = NSTextField(string: value)
        field.isEditable = false
        field.isSelectable = true
        field.lineBreakMode = .byTruncatingMiddle
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        return stack
    }

    private func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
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

private enum PresetError: LocalizedError {
    case invalidValues

    var errorDescription: String? {
        "The preset contains an unsupported overhead percentage or media selection."
    }
}

@MainActor
private func runApplication() {
    let application = NSApplication.shared
    let delegate = VideoArchiveApp()
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    application.run()
}

MainActor.assumeIsolated {
    runApplication()
}
