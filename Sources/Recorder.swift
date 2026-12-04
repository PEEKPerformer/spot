// Recording a practice run, and turning the recording into words.
//
// Recording uses the default microphone and writes a small AAC file. Transcription is a
// separate, optional step: it runs whisper.cpp (`whisper-cli`, from Homebrew) on the Mac,
// so nothing leaves the machine.

import AVFoundation
import Combine

final class Recorder: NSObject, ObservableObject {
    @Published private(set) var recording = false
    private var recorder: AVAudioRecorder?
    private var meter: Timer?
    private(set) var startedAt: Date?
    private(set) var lastHeard = Date.distantPast

    static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    /// Seconds since the microphone last picked up anything louder than room hiss.
    var silentFor: TimeInterval { recording ? Date().timeIntervalSince(max(lastHeard, startedAt ?? Date())) : 0 }

    /// Start recording, asking for the microphone first if that has never been decided.
    /// `began` is called once audio is really being written.
    func start(to url: URL, began: @escaping (Date) -> Void, denied: @escaping () -> Void) {
        switch Self.permission {
        case .authorized:
            if let at = begin(url) { began(at) } else { denied() }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async {
                    if ok, let at = self.begin(url) { began(at) } else { denied() }
                }
            }
        default:
            denied()
        }
    }

    private func begin(_ url: URL) -> Date? {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        guard let r = try? AVAudioRecorder(url: url, settings: settings) else { return nil }
        r.isMeteringEnabled = true
        guard r.record() else { return nil }
        recorder = r
        recording = true
        startedAt = Date()
        lastHeard = .distantPast
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, let r = self.recorder else { return }
            r.updateMeters()
            if r.peakPower(forChannel: 0) > -45 { self.lastHeard = Date() }
        }
        RunLoop.main.add(t, forMode: .common)
        meter = t
        return startedAt
    }

    func stop() {
        meter?.invalidate()
        meter = nil
        recorder?.stop()
        recorder = nil
        if recording { recording = false }
    }
}

final class Transcriber: ObservableObject {
    enum Outcome {
        case words(Int)
        case failed(String)
    }

    /// The folder being transcribed now, if any.
    @Published private(set) var busy: String?
    @Published private(set) var problem = ""
    /// Bumped whenever a transcript lands, so views look at the files again.
    @Published private(set) var finished = 0

    static var tool: String? {
        ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The model to use: the one named in Settings, else the largest one found in the
    /// usual places.
    static func model(_ chosen: String) -> URL? {
        let fm = FileManager.default
        if !chosen.isEmpty {
            let url = URL(fileURLWithPath: (chosen as NSString).expandingTildeInPath)
            return fm.fileExists(atPath: url.path) ? url : nil
        }
        // (An old build fetched a voice-activity model into the same folder; it is not a Whisper model.)
        let found = candidates().filter { !$0.lastPathComponent.contains("silero") }
        return found.max { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    private static func candidates() -> [URL] {
        let places = [supportDir.appendingPathComponent("Models"), homeDir.appendingPathComponent(".whisper-models"),
                      homeDir.appendingPathComponent(".cache/whispercpp"), homeDir.appendingPathComponent(".cache/whisper.cpp")]
        return places.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.fileSizeKey])) ?? [] }
            .filter { $0.lastPathComponent.hasPrefix("ggml-") && $0.pathExtension == "bin" }
    }

    static func ready(_ chosen: String) -> String? {
        if tool == nil { return "whisper-cli is not installed. Run: brew install whisper-cpp" }
        if model(chosen) == nil { return "No Whisper model found. Run ./get-whisper-model.sh in the Spot folder." }
        return nil
    }

    private static func exec(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        while p.isRunning { usleep(100_000) }
        return p.terminationStatus
    }

    /// Transcribe the audio in a run folder and rewrite its files. Blocks until done, so
    /// call it off the main thread (or from the command line). Returns the word count.
    static func transcribe(_ folder: URL, model chosen: String, language: String) -> Outcome {
        if let missing = ready(chosen) { return .failed(missing) }
        guard let tool = tool, let model = model(chosen) else { return .failed("Whisper is not set up.") }
        let audio = RunFolder.audio(folder)
        guard FileManager.default.fileExists(atPath: audio.path) else { return .failed("This run has no audio.") }
        guard let run = RunFolder.load(folder) else { return .failed("This folder has no run.json.") }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("spot-whisper-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        // whisper.cpp wants 16 kHz mono WAV.
        let wav = tmp.appendingPathComponent("audio.wav")
        guard exec("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", audio.path, wav.path]) == 0 else {
            return .failed("Could not read the audio file.")
        }
        // Cut the long silences out first, keeping a map back to the true times. Whisper
        // makes things up in a silence, and its own silence skipping loses track of time.
        let tight = tmp.appendingPathComponent("tight.wav")
        let map = Squeeze.wav(from: wav, to: tight)
        let out = tmp.appendingPathComponent("out")
        // The prompt nudges Whisper towards normal sentence case and punctuation.
        let prompt = "This is a rehearsal of a talk\(run.talkName.isEmpty ? "" : " called \(run.talkName)"). The speaker goes through the slides one at a time."
        let status = exec(tool, ["-m", model.path, "-f", (map == nil ? wav : tight).path, "-l", language.isEmpty ? "en" : language,
                                 "-ojf", "-of", out.path, "-np", "-sns", "--prompt", prompt,
                                 // Each stretch is transcribed without the text before it as
                                 // context. With context, one repeated phrase can feed itself:
                                 // 25 minutes of a practice run came out as a single sentence
                                 // said over and over.
                                 "-mc", "0"])
        guard status == 0, let data = try? Data(contentsOf: out.appendingPathExtension("json")) else {
            return .failed("whisper-cli failed (status \(status)).")
        }
        var words = Whisper.withoutLoops(Whisper.words(from: data))
        if let map = map {
            words = words.map { SpokenWord(t: map.original($0.t), end: map.original($0.end), text: $0.text) }
        }
        let name = model.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "ggml-", with: "")
        RunFolder.save(run, words: words, model: name)
        return .words(words.count)
    }

    /// The same, in the background, for the app.
    func start(_ folder: URL, settings: Settings) {
        guard busy == nil else { return }
        busy = folder.path
        problem = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let began = Date()
            let result = Self.transcribe(folder, model: settings.whisperModel, language: settings.whisperLanguage)
            DispatchQueue.main.async {
                self.busy = nil
                switch result {
                case .words(let n):
                    log(String(format: "transcribed %@: %d words in %.0f s", folder.lastPathComponent, n, Date().timeIntervalSince(began)))
                case .failed(let why):
                    self.problem = why
                    log("transcription failed: \(why)")
                }
                self.finished += 1
            }
        }
    }
}
