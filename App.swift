import SwiftUI
import AVFoundation
import AVFAudio

// MARK: - Note helpers

let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

func noteName(_ midi: Int) -> String {
    let name = noteNames[((midi % 12) + 12) % 12]
    let octave = midi / 12 - 1
    return "\(name)\(octave)"
}

func frequency(_ midi: Int) -> Double {
    440.0 * pow(2.0, Double(midi - 69) / 12.0)
}

func isBlackKey(_ midi: Int) -> Bool {
    [1, 3, 6, 8, 10].contains(((midi % 12) + 12) % 12)
}

// MARK: - Tone engine

final class ToneEngine: ObservableObject {
    private let engine = AVAudioEngine()
    private var players: [AVAudioPlayerNode] = []
    private var nextPlayer = 0
    private let sampleRate = 44100.0
    private var started = false

    init() {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        for _ in 0..<10 {
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            players.append(player)
        }
        engine.mainMixerNode.outputVolume = 0.9
    }

    private func ensureRunning() {
        if started && engine.isRunning { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            try engine.start()
            started = true
        } catch {
            started = false
        }
    }

    private func makeBuffer(freq: Double, duration: Double, harmonics: [Double], decay: Double) -> AVAudioPCMBuffer? {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let frames = AVAudioFrameCount(sampleRate * duration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = frames
        let total = Double(frames)
        for i in 0..<Int(frames) {
            let t = Double(i) / sampleRate
            let attack = min(1.0, t / 0.005)
            let release = min(1.0, (total - Double(i)) / (sampleRate * 0.03))
            let envelope = attack * release * exp(-decay * t)
            var sample = 0.0
            var norm = 0.0
            for (index, amp) in harmonics.enumerated() {
                let harmonic = Double(index + 1)
                if freq * harmonic > sampleRate / 2 { break }
                sample += amp * sin(2.0 * Double.pi * freq * harmonic * t)
                norm += amp
            }
            channel[i] = Float(0.85 * envelope * sample / max(norm, 0.001))
        }
        return buffer
    }

    func play(midi: Int, duration: Double = 2.0) {
        ensureRunning()
        guard let buffer = makeBuffer(freq: frequency(midi), duration: duration,
                                      harmonics: [1.0, 0.55, 0.28, 0.14, 0.07], decay: 1.6) else { return }
        let player = players[nextPlayer % players.count]
        nextPlayer += 1
        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        player.play()
    }

    func playSustained(midi: Int) {
        ensureRunning()
        guard let buffer = makeBuffer(freq: frequency(midi), duration: 30.0,
                                      harmonics: [1.0, 0.35, 0.12], decay: 0.0) else { return }
        let player = players[0]
        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
        player.play()
    }

    func stopAll() {
        for player in players { player.stop() }
    }

    func click(accent: Bool) {
        ensureRunning()
        guard let buffer = makeBuffer(freq: accent ? 1960.0 : 1310.0, duration: 0.07,
                                      harmonics: [1.0], decay: 55.0) else { return }
        let player = players[nextPlayer % players.count]
        nextPlayer += 1
        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        player.play()
    }
}

// MARK: - Metronome

final class Metronome: ObservableObject {
    @Published var bpm: Double = 80
    @Published var beatsPerBar: Int = 4
    @Published var currentBeat: Int = -1
    @Published var isRunning = false

    private let tone = ToneEngine()
    private var timer: Timer?

    func toggle() {
        isRunning ? stop() : start()
    }

    func start() {
        stopTimer()
        isRunning = true
        currentBeat = 0
        tone.click(accent: true)
        scheduleTimer()
    }

    func stop() {
        stopTimer()
        isRunning = false
        currentBeat = -1
    }

    func bpmChanged() {
        if isRunning {
            stopTimer()
            scheduleTimer()
        }
    }

    private func scheduleTimer() {
        let interval = 60.0 / bpm
        let newTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.currentBeat = (self.currentBeat + 1) % max(self.beatsPerBar, 1)
            self.tone.click(accent: self.currentBeat == 0)
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

// MARK: - Pitch detector

final class PitchDetector: ObservableObject {
    @Published var freq: Double = 0
    @Published var noteText: String = "--"
    @Published var cents: Double = 0
    @Published var isRunning = false
    @Published var denied = false

    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "pitch.process", qos: .userInitiated)
    private let lock = NSLock()
    private var busy = false
    private var smoothed: Double = 0

    func toggle() {
        isRunning ? stop() : start()
    }

    func start() {
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                if granted {
                    self.denied = false
                    self.startEngine()
                } else {
                    self.denied = true
                }
            }
        }
    }

    private func startEngine() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
            try session.setActive(true)
        } catch {
            return
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, let channel = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            let samples = Array(UnsafeBufferPointer(start: channel, count: count))
            let sampleRate = format.sampleRate
            self.lock.lock()
            if self.busy {
                self.lock.unlock()
                return
            }
            self.busy = true
            self.lock.unlock()
            self.queue.async {
                let result = Self.estimate(samples: samples, sampleRate: sampleRate)
                self.lock.lock()
                self.busy = false
                self.lock.unlock()
                DispatchQueue.main.async {
                    self.apply(result)
                }
            }
        }
        engine.prepare()
        do {
            try engine.start()
            isRunning = true
        } catch {
            isRunning = false
        }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
        freq = 0
        noteText = "--"
        cents = 0
        smoothed = 0
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
    }

    private func apply(_ result: Double?) {
        guard isRunning else { return }
        guard let result, result > 50, result < 1200 else {
            freq = 0
            noteText = "--"
            cents = 0
            smoothed = 0
            return
        }
        if smoothed > 0, abs(log2(result / smoothed)) < 0.06 {
            smoothed = smoothed * 0.65 + result * 0.35
        } else {
            smoothed = result
        }
        freq = smoothed
        let midiFloat = 69.0 + 12.0 * log2(smoothed / 440.0)
        let nearest = Int(midiFloat.rounded())
        noteText = noteName(nearest)
        cents = (midiFloat - Double(nearest)) * 100.0
    }

    private static func estimate(samples: [Float], sampleRate: Double) -> Double? {
        let count = samples.count
        guard count > 1024 else { return nil }
        var sumSquares = 0.0
        for sample in samples { sumSquares += Double(sample) * Double(sample) }
        let rms = sqrt(sumSquares / Double(count))
        guard rms > 0.012 else { return nil }

        let minLag = max(2, Int(sampleRate / 1000.0))
        let maxLag = min(count / 2, Int(sampleRate / 65.0))
        guard maxLag > minLag else { return nil }

        var bestLag = -1
        var bestCorrelation = 0.0
        for lag in minLag...maxLag {
            var correlation = 0.0
            var energyA = 0.0
            var energyB = 0.0
            let limit = count - lag
            var i = 0
            while i < limit {
                let a = Double(samples[i])
                let b = Double(samples[i + lag])
                correlation += a * b
                energyA += a * a
                energyB += b * b
                i += 1
            }
            let normalized = correlation / max(sqrt(energyA * energyB), 0.000001)
            if normalized > bestCorrelation {
                bestCorrelation = normalized
                bestLag = lag
            }
        }
        guard bestLag > 0, bestCorrelation > 0.82 else { return nil }
        return sampleRate / Double(bestLag)
    }
}

// MARK: - App

@main
struct LianShengApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    @StateObject private var tone = ToneEngine()

    var body: some View {
        TabView {
            PianoView(tone: tone)
                .tabItem { Label("钢琴", systemImage: "pianokeys") }
            ScaleView(tone: tone)
                .tabItem { Label("音阶", systemImage: "music.note.list") }
            MetronomeView()
                .tabItem { Label("节拍器", systemImage: "metronome") }
            PitchView()
                .tabItem { Label("音高", systemImage: "waveform") }
        }
        .tint(.blue)
    }
}

// MARK: - Piano tab

struct PianoView: View {
    @ObservedObject var tone: ToneEngine
    @State private var baseMidi = 60
    @State private var lastMidi: Int? = nil
    @State private var a440On = false

    private var whiteMidis: [Int] {
        (baseMidi...(baseMidi + 23)).filter { !isBlackKey($0) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                VStack(spacing: 4) {
                    Text(lastMidi.map(noteName) ?? "点琴键发声")
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                    Text(lastMidi.map { String(format: "%.1f Hz", frequency($0)) } ?? "标准音 A4 = 440 Hz")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(height: 84)

                Button {
                    a440On.toggle()
                    if a440On {
                        tone.playSustained(midi: 69)
                        lastMidi = 69
                    } else {
                        tone.stopAll()
                    }
                } label: {
                    Label(a440On ? "停止标准音" : "标准音 A440", systemImage: a440On ? "stop.fill" : "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(a440On ? Color.red : Color.blue)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                HStack {
                    Button {
                        baseMidi = max(36, baseMidi - 12)
                    } label: {
                        Label("低八度", systemImage: "chevron.left")
                    }
                    Spacer()
                    Text("\(noteName(baseMidi)) – \(noteName(baseMidi + 23))")
                        .font(.headline.monospaced())
                    Spacer()
                    Button {
                        baseMidi = min(72, baseMidi + 12)
                    } label: {
                        Label("高八度", systemImage: "chevron.right")
                    }
                }

                pianoKeyboard
                    .frame(height: 300)

                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("练声助手")
        }
    }

    private var pianoKeyboard: some View {
        GeometryReader { geo in
            let whites = whiteMidis
            let whiteWidth = geo.size.width / CGFloat(max(whites.count, 1))
            let blackWidth = whiteWidth * 0.62
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(whites, id: \.self) { midi in
                        Button {
                            press(midi)
                        } label: {
                            VStack {
                                Spacer()
                                if midi % 12 == 0 {
                                    Text(noteName(midi))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.bottom, 8)
                                }
                            }
                            .frame(width: whiteWidth, height: geo.size.height)
                            .background(lastMidi == midi ? Color.blue.opacity(0.25) : Color.white)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.gray.opacity(0.45), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                ForEach(Array(whites.enumerated()), id: \.element) { index, midi in
                    if isBlackKey(midi + 1), midi + 1 <= baseMidi + 23 {
                        Button {
                            press(midi + 1)
                        } label: {
                            RoundedRectangle(cornerRadius: 5)
                                .fill(lastMidi == midi + 1 ? Color.blue : Color.black)
                                .frame(width: blackWidth, height: geo.size.height * 0.62)
                        }
                        .buttonStyle(.plain)
                        .offset(x: CGFloat(index + 1) * whiteWidth - blackWidth / 2, y: 0)
                    }
                }
            }
        }
    }

    private func press(_ midi: Int) {
        if a440On {
            a440On = false
            tone.stopAll()
        }
        lastMidi = midi
        tone.play(midi: midi)
    }
}

// MARK: - Scale tab

struct ScalePattern: Identifiable {
    let id = UUID()
    let name: String
    let offsets: [Int]
    let labels: [String]
}

struct ScaleView: View {
    @ObservedObject var tone: ToneEngine
    @State private var rootMidi = 60
    @State private var patternIndex = 0
    @State private var bpm: Double = 72
    @State private var currentIndex: Int? = nil
    @State private var isPlaying = false
    @State private var generation = 0

    private let patterns: [ScalePattern] = [
        ScalePattern(name: "练声五度 1-5-1",
                     offsets: [0, 2, 4, 5, 7, 5, 4, 2, 0],
                     labels: ["1", "2", "3", "4", "5", "4", "3", "2", "1"]),
        ScalePattern(name: "大调音阶",
                     offsets: [0, 2, 4, 5, 7, 9, 11, 12, 11, 9, 7, 5, 4, 2, 0],
                     labels: ["1", "2", "3", "4", "5", "6", "7", "1′", "7", "6", "5", "4", "3", "2", "1"]),
        ScalePattern(name: "琶音 1-3-5-8",
                     offsets: [0, 4, 7, 12, 7, 4, 0],
                     labels: ["1", "3", "5", "1′", "5", "3", "1"]),
        ScalePattern(name: "八度哼鸣",
                     offsets: [0, 7, 12, 7, 0],
                     labels: ["1", "5", "1′", "5", "1"])
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                Picker("练习", selection: $patternIndex) {
                    ForEach(Array(patterns.enumerated()), id: \.offset) { index, pattern in
                        Text(pattern.name).tag(index)
                    }
                }
                .pickerStyle(.segmented)

                HStack {
                    Text("起始音")
                    Spacer()
                    Picker("起始音", selection: $rootMidi) {
                        ForEach(48...71, id: \.self) { midi in
                            Text(noteName(midi)).tag(midi)
                        }
                    }
                    .pickerStyle(.menu)
                }

                let pattern = patterns[patternIndex]
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 8)], spacing: 8) {
                    ForEach(Array(pattern.labels.enumerated()), id: \.offset) { index, label in
                        Text(label)
                            .font(.headline.monospaced())
                            .frame(width: 44, height: 44)
                            .background(currentIndex == index ? Color.blue : Color.gray.opacity(0.14))
                            .foregroundStyle(currentIndex == index ? Color.white : Color.primary)
                            .clipShape(Circle())
                    }
                }
                .frame(minHeight: 110)

                VStack(spacing: 6) {
                    HStack {
                        Text("速度")
                        Spacer()
                        Text("\(Int(bpm)) BPM")
                            .font(.headline.monospaced())
                    }
                    Slider(value: $bpm, in: 40...160, step: 1)
                }

                Button {
                    isPlaying ? stop() : play()
                } label: {
                    Label(isPlaying ? "停止" : "开始跟练", systemImage: isPlaying ? "stop.fill" : "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(isPlaying ? Color.red : Color.blue)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                Text("跟着钢琴音唱，唱完一遍可换起始音继续移调。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("音阶练习")
            .onDisappear { stop() }
        }
    }

    private func play() {
        generation += 1
        let gen = generation
        let pattern = patterns[patternIndex]
        let root = rootMidi
        let interval = 60.0 / bpm
        isPlaying = true
        Task { @MainActor in
            for (index, offset) in pattern.offsets.enumerated() {
                if gen != generation { return }
                currentIndex = index
                tone.play(midi: root + offset, duration: max(1.2, interval * 1.8))
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
            if gen == generation {
                currentIndex = nil
                isPlaying = false
            }
        }
    }

    private func stop() {
        generation += 1
        isPlaying = false
        currentIndex = nil
    }
}

// MARK: - Metronome tab

struct MetronomeView: View {
    @StateObject private var metronome = Metronome()
    @State private var tapTimes: [Date] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 26) {
                HStack(spacing: 14) {
                    ForEach(0..<metronome.beatsPerBar, id: \.self) { beat in
                        Circle()
                            .fill(metronome.currentBeat == beat
                                  ? (beat == 0 ? Color.red : Color.blue)
                                  : Color.gray.opacity(0.22))
                            .frame(width: 26, height: 26)
                    }
                }
                .frame(height: 40)

                VStack(spacing: 2) {
                    Text("\(Int(metronome.bpm))")
                        .font(.system(size: 76, weight: .bold, design: .rounded).monospacedDigit())
                    Text("BPM")
                        .foregroundStyle(.secondary)
                }

                Slider(value: $metronome.bpm, in: 40...208, step: 1)
                    .onChange(of: metronome.bpm) { _, _ in
                        metronome.bpmChanged()
                    }

                HStack(spacing: 16) {
                    Button("-5") { setBpm(metronome.bpm - 5) }
                    Button("-1") { setBpm(metronome.bpm - 1) }
                    Button("敲击测速") { tapTempo() }
                    Button("+1") { setBpm(metronome.bpm + 1) }
                    Button("+5") { setBpm(metronome.bpm + 5) }
                }
                .buttonStyle(.bordered)

                Picker("拍号", selection: $metronome.beatsPerBar) {
                    Text("2/4").tag(2)
                    Text("3/4").tag(3)
                    Text("4/4").tag(4)
                    Text("6/8").tag(6)
                }
                .pickerStyle(.segmented)

                Button {
                    metronome.toggle()
                } label: {
                    Label(metronome.isRunning ? "停止" : "开始", systemImage: metronome.isRunning ? "stop.fill" : "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(metronome.isRunning ? Color.red : Color.blue)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("节拍器")
            .onDisappear { metronome.stop() }
        }
    }

    private func setBpm(_ value: Double) {
        metronome.bpm = min(208, max(40, value))
        metronome.bpmChanged()
    }

    private func tapTempo() {
        let now = Date()
        tapTimes = tapTimes.filter { now.timeIntervalSince($0) < 2.5 }
        tapTimes.append(now)
        if tapTimes.count >= 2 {
            let intervals = zip(tapTimes.dropFirst(), tapTimes).map { $0.timeIntervalSince($1) }
            let average = intervals.reduce(0, +) / Double(intervals.count)
            if average > 0 {
                setBpm((60.0 / average).rounded())
            }
        }
    }
}

// MARK: - Pitch tab

struct PitchView: View {
    @StateObject private var detector = PitchDetector()

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Text(detector.noteText)
                    .font(.system(size: 84, weight: .bold, design: .rounded))
                    .frame(height: 110)

                Text(detector.freq > 0 ? String(format: "%.1f Hz", detector.freq) : "对着手机唱一个长音")
                    .font(.title3.monospacedDigit())
                    .foregroundStyle(.secondary)

                VStack(spacing: 8) {
                    GeometryReader { geo in
                        let width = geo.size.width
                        let clamped = min(50, max(-50, detector.cents))
                        let x = width / 2 + CGFloat(clamped / 50.0) * (width / 2 - 14)
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.gray.opacity(0.18))
                                .frame(height: 10)
                            Rectangle()
                                .fill(Color.green)
                                .frame(width: 3, height: 22)
                                .offset(x: width / 2 - 1.5, y: -6)
                            if detector.freq > 0 {
                                Circle()
                                    .fill(abs(detector.cents) <= 8 ? Color.green : Color.orange)
                                    .frame(width: 26, height: 26)
                                    .offset(x: x - 13, y: -8)
                            }
                        }
                    }
                    .frame(height: 30)

                    HStack {
                        Text("偏低")
                        Spacer()
                        Text(detector.freq > 0 ? String(format: "%+.0f 音分", detector.cents) : "音准")
                            .font(.headline.monospacedDigit())
                        Spacer()
                        Text("偏高")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }

                if detector.denied {
                    Text("麦克风权限被拒绝，请到系统设置里允许练声助手使用麦克风。")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Button {
                    detector.toggle()
                } label: {
                    Label(detector.isRunning ? "停止检测" : "开始检测", systemImage: detector.isRunning ? "stop.fill" : "mic.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(detector.isRunning ? Color.red : Color.blue)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("音高检测")
            .onDisappear { detector.stop() }
        }
    }
}
