// Recording a practice run, and turning the recording into words.
//
// Recording uses the default microphone and writes a small AAC file. Transcription is a
// separate, optional step, done on the Mac, so nothing leaves the machine. It uses Cohere
// Transcribe 2 Nano through transcribe.cpp's `transcribe-cli` when get-cohere.sh has set
// that up, and otherwise whisper.cpp (`whisper-cli`, from Homebrew). When NVIDIA's `nemo-speech` is installed as well, the
// voices are told apart in the same step (Speakers.swift), also on the Mac.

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

/// Run a program and wait for it, with nothing on its input. What it prints is thrown away,
/// or kept in the file `output`.
private func launch(_ path: String, _ args: [String], output: URL? = nil) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardInput = FileHandle.nullDevice
    var sink = FileHandle.nullDevice
    if let output = output {
        FileManager.default.createFile(atPath: output.path, contents: nil)
        sink = (try? FileHandle(forWritingTo: output)) ?? .nullDevice
    }
    defer { if output != nil { try? sink.close() } }
    p.standardOutput = sink
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    while p.isRunning { usleep(100_000) }
    return p.terminationStatus
}

/// 16 kHz mono WAV, which both whisper.cpp and nemo-speech want.
private func wave(from audio: URL, to wav: URL) -> Bool {
    launch("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", audio.path, wav.path]) == 0
}

/// Telling the voices in a recording apart, with NVIDIA's Nemotron 3 Diarization. The
/// `nemo-speech` program fetches the model (about 100 MB) the first time it is used; an
/// hour of audio takes about 15 seconds.
enum Diarizer {
    static let install = "curl -fsSL https://github.com/NVIDIA/NeMo-Speech.cpp/raw/main/scripts/install.sh | sh"

    static var tool: String? {
        [homeDir.appendingPathComponent(".local/bin/nemo-speech").path,
         homeDir.appendingPathComponent("Library/Application Support/NeMoSpeech/bin/nemo-speech").path,
         "/opt/homebrew/bin/nemo-speech", "/usr/local/bin/nemo-speech"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Who is talking when, in a 16 kHz WAV. Nil when the program is missing or fails.
    static func turns(wav: URL, scratch: URL) -> [VoiceTurn]? {
        guard let tool = tool else { return nil }
        let out = scratch.appendingPathComponent("voices.json")
        // "v3-offline" listens with half a minute of context at a time, which is the
        // setting for a finished recording as opposed to a live one.
        guard launch(tool, ["diarize", wav.path, "--preset", "v3-offline", "--format", "json", "-o", out.path, "--force", "--quiet"]) == 0,
              let data = try? Data(contentsOf: out) else { return nil }
        let turns = Speakers.turns(from: data)
        return turns.isEmpty ? nil : turns
    }

    /// The stretch of the audio in which the talk's clock was running.
    static func talk(_ run: RunRecord) -> ClosedRange<Double>? {
        guard run.clockStart >= 0 else { return nil }
        let from = max(0, run.clockStart - run.audioOffset)
        let to = (run.talkEnd > 0 ? run.talkEnd : run.wallDuration) - run.audioOffset
        return to > from ? from...to : nil
    }
}

final class Transcriber: ObservableObject {
    enum Outcome {
        /// How many words, and how many voices they were given to (0 when not told apart).
        case words(Int, voices: Int)
        case failed(String)
    }

    /// The folder being transcribed now, if any.
    @Published private(set) var busy: String?
    /// Whether the work in hand is only telling the voices apart.
    private(set) var labelling = false
    @Published private(set) var problem = ""
    /// Bumped whenever a transcript lands, so views look at the files again.
    @Published private(set) var finished = 0

    static var tool: String? {
        ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Cohere Transcribe through transcribe.cpp, when both the program and a model are there.
    /// The Nano model is preferred: on a 16 GB Mac it is four times as fast as the large
    /// one and wrote nearly the same words, and the large one once got stuck in a loop.
    static var cohere: (tool: String, model: URL, name: String)? {
        let tools = [supportDir.appendingPathComponent("Tools/transcribe-cli").path, homeDir.appendingPathComponent(".local/bin/transcribe-cli").path,
                     "/opt/homebrew/bin/transcribe-cli", "/usr/local/bin/transcribe-cli"]
        guard let tool = tools.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let found = ((try? FileManager.default.contentsOfDirectory(at: supportDir.appendingPathComponent("Models"), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("cohere-transcribe-2") && $0.pathExtension == "gguf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard let model = found.first(where: { $0.lastPathComponent.contains("nano") }) ?? found.first else { return nil }
        return (tool, model, model.lastPathComponent.contains("nano") ? "Cohere Transcribe 2 Nano" : "Cohere Transcribe 2")
    }

    /// Whether a transcription with these settings would use Cohere Transcribe.
    static func usesCohere(_ engine: Engine) -> Bool { engine != .whisper && cohere != nil }

    /// The Whisper model to use: the one named in Settings, else the largest one found in
    /// the usual places.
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

    /// Nil when transcription can run with these settings, else what is missing.
    static func ready(_ chosen: String, engine: Engine = .auto) -> String? {
        if usesCohere(engine) { return nil }
        if engine == .cohere { return "Cohere Transcribe is not set up. Run ./get-cohere.sh in the Spot folder." }
        if tool == nil { return "whisper-cli is not installed. Run: brew install whisper-cpp" }
        if model(chosen) == nil { return "No Whisper model found. Run ./get-whisper-model.sh in the Spot folder." }
        return nil
    }

    /// Transcribe the audio in a run folder and rewrite its files. Blocks until done, so
    /// call it off the main thread (or from the command line). Returns the word count.
    static func transcribe(_ folder: URL, model chosen: String, language: String, voices: Bool = true, engine: Engine = .auto) -> Outcome {
        if let missing = ready(chosen, engine: engine) { return .failed(missing) }
        let audio = RunFolder.audio(folder)
        guard FileManager.default.fileExists(atPath: audio.path) else { return .failed("This run has no audio.") }
        guard let run = RunFolder.load(folder) else { return .failed("This folder has no run.json.") }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("spot-whisper-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        // whisper.cpp wants 16 kHz mono WAV.
        let wav = tmp.appendingPathComponent("audio.wav")
        guard wave(from: audio, to: wav) else { return .failed("Could not read the audio file.") }
        var words: [SpokenWord]
        let name: String
        if usesCohere(engine), let cohere = cohere {
            // Cohere Transcribe takes the recording whole: it cuts long audio at quiet
            // moments itself, and it does not make words up in a silence.
            let out = tmp.appendingPathComponent("out.txt")
            let status = launch(cohere.tool, ["-m", cohere.model.path, "-l", language.isEmpty ? "en" : language, "--timestamps", "word",
                                              "--style", "verbatim", "-q", wav.path], output: out)
            guard status == 0, let text = try? String(contentsOf: out, encoding: .utf8) else {
                return .failed("transcribe-cli failed (status \(status)).")
            }
            words = Whisper.withoutLoops(Cohere.words(from: text))
            guard !words.isEmpty || text.contains("words: 0") || text.contains("run: ok") else { return .failed("transcribe-cli gave no words.") }
            name = cohere.name
        } else {
            guard let tool = tool, let model = model(chosen) else { return .failed("Whisper is not set up.") }
            // Cut the long silences out first, keeping a map back to the true times. Whisper
            // makes things up in a silence, and its own silence skipping loses track of time.
            let tight = tmp.appendingPathComponent("tight.wav")
            let map = Squeeze.wav(from: wav, to: tight)
            let out = tmp.appendingPathComponent("out")
            // The prompt nudges Whisper towards normal sentence case and punctuation.
            let prompt = "This is a rehearsal of a talk\(run.talkName.isEmpty ? "" : " called \(run.talkName)"). The speaker goes through the slides one at a time."
            let status = launch(tool, ["-m", model.path, "-f", (map == nil ? wav : tight).path, "-l", language.isEmpty ? "en" : language,
                                       "-ojf", "-of", out.path, "-np", "-sns", "--prompt", prompt,
                                       // Each stretch is transcribed without the text before it as
                                       // context. With context, one repeated phrase can feed itself:
                                       // 25 minutes of a practice run came out as a single sentence
                                       // said over and over.
                                       "-mc", "0"])
            guard status == 0, let data = try? Data(contentsOf: out.appendingPathExtension("json")) else {
                return .failed("whisper-cli failed (status \(status)).")
            }
            words = Whisper.withoutLoops(Whisper.words(from: data))
            if let map = map {
                words = words.map { SpokenWord(t: map.original($0.t), end: map.original($0.end), text: $0.text) }
            }
            name = model.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "ggml-", with: "")
        }
        // The voices are heard in the whole recording, not the tightened one: its times
        // are the true ones already.
        if voices, let turns = Diarizer.turns(wav: wav, scratch: tmp) {
            words = Speakers.label(words, turns: turns, talk: Diarizer.talk(run))
        }
        RunFolder.save(run, words: words, model: name)
        return .words(words.count, voices: Speakers.counts(words).count)
    }

    /// Tell the voices apart in a run that is already transcribed, without running Whisper
    /// again. Blocks until done.
    static func label(_ folder: URL) -> Outcome {
        guard Diarizer.tool != nil else { return .failed("nemo-speech is not installed. Run: \(Diarizer.install)") }
        guard let run = RunFolder.load(folder) else { return .failed("This folder has no run.json.") }
        guard let known = RunFolder.words(folder) else { return .failed("Transcribe this run first.") }
        let audio = RunFolder.audio(folder)
        guard FileManager.default.fileExists(atPath: audio.path) else { return .failed("This run has no audio.") }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("spot-voices-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let wav = tmp.appendingPathComponent("audio.wav")
        guard wave(from: audio, to: wav) else { return .failed("Could not read the audio file.") }
        guard let turns = Diarizer.turns(wav: wav, scratch: tmp) else { return .failed("nemo-speech could not tell the voices apart.") }
        let words = Speakers.label(known.words, turns: turns, talk: Diarizer.talk(run))
        RunFolder.save(run, words: words, model: known.model)
        return .words(words.count, voices: Speakers.counts(words).count)
    }

    /// The same, in the background, for the app. With `voicesOnly`, the words are kept as
    /// they are and only the voices are told apart.
    func start(_ folder: URL, settings: Settings, voicesOnly: Bool = false) {
        guard busy == nil else { return }
        busy = folder.path
        labelling = voicesOnly
        problem = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let began = Date()
            let result = voicesOnly ? Self.label(folder)
                : Self.transcribe(folder, model: settings.whisperModel, language: settings.whisperLanguage, voices: settings.labelVoices, engine: settings.engine)
            DispatchQueue.main.async {
                self.busy = nil
                switch result {
                case .words(let n, let voices):
                    log(String(format: "%@ %@: %d words, %d voices, in %.0f s", voicesOnly ? "labelled" : "transcribed",
                               folder.lastPathComponent, n, voices, Date().timeIntervalSince(began)))
                case .failed(let why):
                    self.problem = why
                    log("transcription failed: \(why)")
                }
                self.finished += 1
            }
        }
    }
}
