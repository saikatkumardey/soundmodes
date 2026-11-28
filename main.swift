// SoundModes — menu-bar system audio modes (Voice, Cinema, Night, Music).
// Captures all system audio with a Core Audio process tap (macOS 14.2+),
// runs it through AVAudioEngine (EQ -> compressor -> reverb -> limiter),
// and plays it to the current output device.
import SwiftUI
import AVFoundation
import CoreAudio
import AudioToolbox
import ServiceManagement
import CryptoKit

// MARK: - Presets

enum Mode: String, CaseIterable, Identifiable {
    case off = "Off", voice = "Voice / Dialogue", cinema = "Cinema", night = "Night",
         music = "Music", ambient = "Ambient Music", gaming = "Gaming", bass = "Bass Boost", clarity = "Clarity",
         tinnitus = "Tinnitus / Sensitive"
    var id: String { rawValue }

    // EQ: hpf Hz | low shelf 100Hz | mud 250Hz | presence (default 3kHz, covers ~1.5–5.5k) | air (default 9kHz) (dB);
    // presenceHz/airHz can be overridden per preset
    // mid/side gains (side only above ~150Hz, bass stays centered) | compressor (dB, seconds) | reverb wet %
    // makeup is level-matched to Off on -20 dBFS pink noise; re-tune with `--measure` after changing a preset.
    var preset: Preset {
        switch self {
        // Off: used only when Boost is on with no mode, so no coloration.
        case .off:
            return Preset(hpf: 10, low: 0, mud: 0, presence: 0, air: 0, mid: 1, side: 1,
                          threshold: 0, headroom: 40, makeup: 0, attack: 0.01, release: 0.2, reverb: 0)
        // Voice: speech intelligibility lives in 1–4 kHz (consonants); cut low-mid mud and rumble,
        // lift the center channel where dialogue is mixed, moderate compression lifts quiet lines.
        case .voice:
            return Preset(hpf: 120, low: -2, mud: -3, presence: 5, air: 1, mid: 1.3, side: 0.6,
                          threshold: -30, headroom: 8, makeup: 6.7, attack: 0.01, release: 0.2, reverb: 0)
        // Cinema: keep full range and impact, a bit of bass and width, light compression,
        // and a small center lift so dialogue isn't buried.
        case .cinema:
            return Preset(hpf: 25, low: 3, mud: -1, presence: 2, air: 2, mid: 1.15, side: 1.3,
                          threshold: -24, headroom: 12, makeup: 0.6, attack: 0.02, release: 0.3, reverb: 0)
        // Night: heavy compression (whispers up, explosions down), less bass to spare neighbours,
        // dialogue presence up (Boom's Night mode is reported to muffle dialogue; this one doesn't).
        case .night:
            return Preset(hpf: 80, low: -4, mud: -2, presence: 4, air: 0, mid: 1.25, side: 0.8,
                          threshold: -38, headroom: 3, makeup: 18.3, attack: 0.005, release: 0.3, reverb: 0)
        // Music: balanced "smile" for everyday listening; no reverb, slight width, almost no compression.
        case .music:
            return Preset(hpf: 20, low: 3, mud: -1, presence: 0, air: 2, mid: 1.0, side: 1.15,
                          threshold: -18, headroom: 15, makeup: 0, attack: 0.03, release: 0.4, reverb: 0)
        // Ambient music (Boom's "Ambience"): smile EQ, wider image, a touch of hall.
        case .ambient:
            return Preset(hpf: 20, low: 4, mud: 0, presence: 0, air: 2, mid: 1.0, side: 1.4,
                          threshold: -20, headroom: 15, makeup: -0.7, attack: 0.03, release: 0.4, reverb: 10)
        // Gaming: footsteps/reloads live in 2–5 kHz; trim rumble that masks them, widen for
        // positional cues, compress to lift quiet sounds.
        case .gaming:
            return Preset(hpf: 30, low: -1, mud: -2, presence: 4, air: 2, mid: 1.0, side: 1.4,
                          threshold: -26, headroom: 8, makeup: 3.4, attack: 0.005, release: 0.15, reverb: 0)
        // Bass boost: big low shelf, high-pass at 25 Hz so the boost doesn't waste power on
        // inaudible sub-bass (the limiter still guards peaks).
        case .bass:
            return Preset(hpf: 25, low: 6, mud: -1, presence: 0, air: 1, mid: 1.0, side: 1.0,
                          threshold: -20, headroom: 12, makeup: -0.4, attack: 0.02, release: 0.3, reverb: 0)
        // Clarity (Boom's "Fidelity"): lift detail without changing the character: less mud,
        // a little presence and air, light compression to bring up weak details.
        case .clarity:
            return Preset(hpf: 30, low: 0, mud: -2, presence: 2, air: 3, mid: 1.05, side: 1.1,
                          threshold: -18, headroom: 15, makeup: 0, attack: 0.02, release: 0.3, reverb: 0)
        // Tinnitus / Sensitive: cut the 2–8 kHz ear-canal resonance and sharp range that hurts sensitive or
        // tinnitus ears, warm the bass, and a fast compressor tames sharp transients.
        case .tinnitus:
            return Preset(hpf: 25, low: 4, mud: 0, presence: -5, air: -8, mid: 1, side: 1,
                          threshold: -24, headroom: 10, makeup: 3.0, attack: 0.002, release: 0.15, reverb: 0,
                          presenceHz: 4000, airHz: 5000)
        }
    }
}

struct Preset {
    /// Blend between flat (k = 0) and this preset (k = 1); k > 1 exaggerates it.
    /// Makeup is blended linearly, which is off by up to ~9 dB mid-way (compression isn't linear);
    /// Model measures and trims the difference per mode/strength.
    func scaled(_ k: Float) -> Preset {
        let f = Mode.off.preset
        func mix(_ a: Float, _ b: Float) -> Float { a + (b - a) * k }
        return Preset(hpf: max(10, mix(f.hpf, hpf)), low: mix(f.low, low), mud: mix(f.mud, mud),
                      presence: mix(f.presence, presence), air: mix(f.air, air),
                      mid: max(0, mix(f.mid, mid)), side: max(0, mix(f.side, side)),
                      threshold: min(0, mix(f.threshold, threshold)), headroom: max(0.1, mix(f.headroom, headroom)),
                      makeup: mix(f.makeup, makeup), attack: attack, release: release,
                      reverb: min(100, max(0, mix(f.reverb, reverb))),
                      presenceHz: presenceHz, airHz: airHz)
    }

    var hpf, low, mud, presence, air: Float
    var mid, side: Float
    var threshold, headroom, makeup: Float
    var attack, release: Float
    var reverb: Float
    var presenceHz: Float = 3000, airHz: Float = 9000
}

// MARK: - Core Audio helpers

func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T,
             scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> T {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let err = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value)
    if err != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(err)) }
    return value
}

func check(_ err: OSStatus, _ what: String) throws {
    if err != noErr { throw NSError(domain: "SoundModes", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "\(what) failed (\(err))"]) }
}

/// Number of input buffers a device contributes (they come before the tap's in the aggregate).
func inputBufferCount(_ dev: AudioObjectID) -> Int {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                          mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, raw) == noErr else { return 0 }
    return Int(raw.assumingMemoryBound(to: AudioBufferList.self).pointee.mNumberBuffers)
}

func ownProcessObject() -> AudioObjectID {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var pid = getpid(), obj = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                               UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
    return obj
}

func processObjects() -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    let sys = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return Array(ids.prefix(Int(size) / 4))
}

/// An app as the user sees it: all of its audio processes (e.g. Chrome's helpers) grouped by name.
struct AudioApp: Identifiable {
    var name: String, objs: [AudioObjectID] = [], playing = false
    var id: String { name }
}

func audioApps() -> [AudioApp] {
    let me = ownProcessObject()
    var byName: [String: AudioApp] = [:]
    for o in processObjects() where o != me {
        let pid: pid_t = (try? prop(o, kAudioProcessPropertyPID, pid_t(0))) ?? 0
        let bundle = ((try? prop(o, kAudioProcessPropertyBundleID, "" as CFString)) ?? "" as CFString) as String
        let playing: UInt32 = (try? prop(o, kAudioProcessPropertyIsRunningOutput, UInt32(0))) ?? 0
        // ponytail: name-based grouping ("Google Chrome Helper" -> "Google Chrome"); responsible-PID lookup if it misgroups.
        guard bundle != Bundle.main.bundleIdentifier else { continue }
        let parent = bundle.range(of: ".helper", options: .caseInsensitive).map { String(bundle[..<$0.lowerBound]) }
        var name = NSRunningApplication(processIdentifier: pid)?.localizedName
            ?? parent.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first?.localizedName }
            ?? bundle
        if let r = name.range(of: " Helper") { name = String(name[..<r.lowerBound]) }
        if bundle.hasPrefix("com.apple.WebKit") { name = "Safari" }
        guard !name.isEmpty else { continue }
        byName[name, default: AudioApp(name: name)].objs.append(o)
        if playing != 0 { byName[name]!.playing = true }
    }
    return byName.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

// MARK: - Audio pipeline

/// Shared between the HAL IO thread and the engine's source node.
/// ponytail: plain vars across threads; fine for a prototype (worst case a glitchy buffer on mode change).
/// Real-time voice isolation with DeepFilterNet 3: keeps speech, removes noise and background music.
/// Mono, 48 kHz, 480-sample hops through a FIFO; adds ~10 ms plus the model's own lookahead.
/// Not freed while a pipeline runs (the IO thread holds it), only toggled with `enabled`.
/// The optional, experimental voice pack: DeepFilterNet's C library + model (12 MB zipped), downloaded on request
/// so the app itself stays small. Build and publish it with voicepack.sh, which also updates `sha256`.
enum VoicePack {
    static let sha256 = "e0a667a0bfe0a6f46e2f150fe638a965e9fab1d924e5e6f887925fc812e795da"
    /// Pinned to this app's own release, since each release's pack has its own checksum.
    static var defaultURL: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return "https://github.com/saikatkumardey/soundmodes/releases/download/v\(v)/VoicePack.zip"
    }
    static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SoundModes/VoicePack")
    static var lib: String { dir.appendingPathComponent("libdf.dylib").path }
    static var model: String { dir.appendingPathComponent("DeepFilterNet3_onnx.tar.gz").path }
    static var installed: Bool { FileManager.default.fileExists(atPath: lib) && FileManager.default.fileExists(atPath: model) }

    /// Downloads, checks the pinned SHA-256 (it is native code we will load), unpacks. Callbacks on main.
    static func install(progress: @escaping (Double) -> Void, done: @escaping (Error?) -> Void) {
        let url = URL(string: UserDefaults.standard.string(forKey: "voicePackURL") ?? defaultURL)!
        func fail(_ why: String) -> Error { NSError(domain: "SoundModes", code: 1, userInfo: [NSLocalizedDescriptionKey: why]) }
        var obs: NSKeyValueObservation?
        let task = URLSession.shared.downloadTask(with: url) { tmp, resp, err in
            obs?.invalidate()
            let result: Error? = {
                do {
                    if let err { throw err }
                    guard let tmp, (resp as? HTTPURLResponse)?.statusCode ?? 200 == 200 else { throw fail("Download failed") }
                    let hash = SHA256.hash(data: try Data(contentsOf: tmp)).map { String(format: "%02x", $0) }.joined()
                    guard hash == sha256 else { throw fail("Download corrupted (checksum mismatch)") }
                    try? FileManager.default.removeItem(at: dir)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let unzip = try Process.run(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-x", "-k", tmp.path, dir.path])
                    unzip.waitUntilExit()
                    guard unzip.terminationStatus == 0, installed else { throw fail("Unpacking failed") }
                    return nil
                } catch { return error }
            }()
            DispatchQueue.main.async { done(result) }
        }
        obs = task.progress.observe(\.fractionCompleted) { p, _ in DispatchQueue.main.async { progress(p.fractionCompleted) } }
        task.resume()
    }
}

/// DeepFilterNet's C API, loaded from the voice pack at runtime instead of linked.
struct DF {
    let create: @convention(c) (UnsafePointer<CChar>, Float, UnsafePointer<CChar>?) -> OpaquePointer?
    let frameLength: @convention(c) (OpaquePointer) -> UInt
    let process: @convention(c) (OpaquePointer, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) -> Float
    let setAttenLim: @convention(c) (OpaquePointer, Float) -> Void

    private static var loaded: DF?
    static func load() -> DF? {
        if loaded == nil, VoicePack.installed, let h = dlopen(VoicePack.lib, RTLD_NOW) {
            func sym<T>(_ name: String) -> T? { dlsym(h, name).map { unsafeBitCast($0, to: T.self) } }
            if let c: @convention(c) (UnsafePointer<CChar>, Float, UnsafePointer<CChar>?) -> OpaquePointer? = sym("df_create"),
               let f: @convention(c) (OpaquePointer) -> UInt = sym("df_get_frame_length"),
               let p: @convention(c) (OpaquePointer, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) -> Float = sym("df_process_frame"),
               let a: @convention(c) (OpaquePointer, Float) -> Void = sym("df_set_atten_lim") {
                loaded = DF(create: c, frameLength: f, process: p, setAttenLim: a)
            }
        }
        return loaded
    }
}

final class VoiceIsolator {
    private let lib: DF, df: OpaquePointer, hop: Int, cap = 8192
    private let frameIn, frameOut, ring: UnsafeMutablePointer<Float>
    private var n = 0, r = 0, w = 0
    var enabled = false
    /// How far background is pushed down, dB (>= 60 means remove fully). Lower = smoother on music:
    /// at full removal the model gates instruments and sung notes on and off, which sounds choppy.
    var reduction: Float = 24
    private var appliedReduction: Float = -1

    private init?(model: String, attenuation: Float = 100) {
        guard let lib = DF.load(), let st = lib.create(model, attenuation, nil) else { return nil }
        self.lib = lib; df = st; hop = Int(lib.frameLength(st))
        frameIn = .allocate(capacity: hop); frameOut = .allocate(capacity: hop)
        ring = .allocate(capacity: cap); ring.initialize(repeating: 0, count: cap)
        w = hop   // one hop of silence so output never runs dry
    }

    static func installed() -> VoiceIsolator? { VoiceIsolator(model: VoicePack.model) }

    /// In place: L and R become the isolated (mono, centered) voice.
    func process(_ L: UnsafeMutablePointer<Float>, _ R: UnsafeMutablePointer<Float>, _ frames: Int) {
        for i in 0..<frames {
            frameIn[n] = (L[i] + R[i]) * 0.5
            n += 1
            if n == hop {
                if reduction != appliedReduction {   // applied on the audio thread, between frames
                    appliedReduction = reduction
                    lib.setAttenLim(df, reduction >= 60 ? 100 : reduction)
                }
                _ = lib.process(df, frameIn, frameOut)
                for k in 0..<hop { ring[(w + k) % cap] = frameOut[k] }
                w = (w + hop) % cap; n = 0
            }
            let v = ring[r]; r = (r + 1) % cap
            L[i] = v; R[i] = v
        }
    }
}

final class IOState {
    var inL: UnsafeMutablePointer<Float>?, inR: UnsafeMutablePointer<Float>?, inStride = 1
    var mid: Float = 1, side: Float = 1
    var lpCoef: Float = 0.02   // set from sample rate in start()
    /// Per-tap gain: [0] = everything else, [1...] = Pipeline.apps in order.
    let gains: UnsafeMutablePointer<Float> = { let p = UnsafeMutablePointer<Float>.allocate(capacity: 64); p.initialize(repeating: 1, count: 64); return p }()
    let mixL = UnsafeMutablePointer<Float>.allocate(capacity: 4096), mixR = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    var voice: VoiceIsolator?   // only assigned in start(), before the IO proc exists
}

final class Pipeline {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var appTaps: [AudioObjectID] = []
    /// Apps that get their own tap (and volume). Set before start(); at most 63.
    var apps: [AudioApp] = []
    func setGain(_ name: String, _ g: Float) {
        if let i = apps.firstIndex(where: { $0.name == name }), i < 63 { state.gains[i + 1] = g }
    }
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var engine: AVAudioEngine?
    private var scratch: AVAudioPCMBuffer?
    private let eq = AVAudioUnitEQ(numberOfBands: 5)
    private let comp = AVAudioUnitEffect(audioComponentDescription: .init(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private let reverb = AVAudioUnitReverb()
    private let limiter = AVAudioUnitEffect(audioComponentDescription: .init(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private let state = IOState()
    var running: Bool { procID != nil }
    /// Built-in speakers are tiny: boost is capped there. macOS also has its own speaker
    /// protection after this point, and the limiter keeps output at or below full scale.
    static let builtInBoostCap: Float = 6
    private(set) var onBuiltInSpeakers = false
    private var boost: Float = 0
    /// Rebuilds the graph: set before start()/measure().
    var surround = false
    /// Set before start(). DeepFilterNet only runs at 48 kHz.
    var voiceIsolation = false
    var voiceReduction: Float = 24 { didSet { state.voice?.reduction = voiceReduction } }
    private(set) var voiceUnavailable: String?
    /// Level match for the HRTF stage on the flat chain (from `--measure`).
    /// ponytail: one trim for all modes; per-mode presets were matched without HRTF, so expect ~±1 dB drift.
    static let surroundTrim: Float = -2.7

    init() {
        let types: [AVAudioUnitEQFilterType] = [.highPass, .lowShelf, .parametric, .parametric, .highShelf]
        let freqs: [Float] = [100, 100, 250, 3000, 9000]
        for (i, b) in eq.bands.enumerated() {
            b.filterType = types[i]; b.frequency = freqs[i]; b.bandwidth = i == 3 ? 1.5 : 1.0; b.bypass = false
        }
        reverb.loadFactoryPreset(.mediumHall)
    }

    func apply(_ p: Preset) {
        eq.bands[0].frequency = p.hpf
        eq.bands[1].gain = p.low
        eq.bands[2].gain = p.mud
        eq.bands[3].gain = p.presence
        eq.bands[4].gain = p.air
        eq.bands[3].frequency = p.presenceHz
        eq.bands[4].frequency = p.airHz
        state.mid = p.mid; state.side = p.side
        let au = comp.audioUnit
        AudioUnitSetParameter(au, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, p.threshold, 0)
        AudioUnitSetParameter(au, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, p.headroom, 0)
        AudioUnitSetParameter(au, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, p.attack, 0)
        AudioUnitSetParameter(au, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, p.release, 0)
        AudioUnitSetParameter(au, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, p.makeup, 0)
        reverb.wetDryMix = p.reverb
    }

    /// Volume boost in dB, applied before the peak limiter so peaks never clip.
    func setBoost(_ db: Float) {
        boost = db
        let effective = onBuiltInSpeakers ? min(db, Pipeline.builtInBoostCap) : db
        AudioUnitSetParameter(limiter.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, effective, 0)
    }

    /// src (mid/side) -> EQ -> compressor -> reverb -> limiter. Source reads from `state.inL/inR`.
    private func makeEngine(_ fmt: AVAudioFormat, _ mode: AVAudioEngineManualRenderingMode) throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(mode, format: fmt, maximumFrameCount: 4096)
        let st = state
        st.lpCoef = Float(1 - exp(-2 * Double.pi * 150 / fmt.sampleRate))   // 150 Hz one-pole
        // Mid/side: center = dialogue, side = width. Side gain applies only above ~150 Hz
        // (one-pole split) so widening never smears the bass.
        // sign nil: stereo out; +1 / -1: mono left / right only (each feeds one virtual speaker).
        func source(_ f: AVAudioFormat, _ sign: Float?) -> AVAudioSourceNode {
            var lp: Float = 0
            return AVAudioSourceNode(format: f) { _, _, frames, abl in
                let out = UnsafeMutableAudioBufferListPointer(abl)
                let A = out[0].mData!.assumingMemoryBound(to: Float.self)
                let B = out.count > 1 ? out[1].mData!.assumingMemoryBound(to: Float.self) : A
                guard let inL = st.inL, let inR = st.inR else {
                    for i in 0..<Int(frames) { A[i] = 0; B[i] = 0 }
                    return noErr
                }
                let s = st.inStride, mg = st.mid * 0.5, sg = st.side
                for i in 0..<Int(frames) {
                    let l = inL[i * s], r = inR[i * s]
                    let side = (l - r) * 0.5
                    lp += st.lpCoef * (side - lp)
                    let m = (l + r) * mg, d = lp + (side - lp) * sg
                    if let sign { A[i] = m + sign * d } else { A[i] = m + d; B[i] = m - d }
                }
                return noErr
            }
        }
        for n in [eq, comp, reverb, limiter] as [AVAudioNode] { engine.attach(n) }
        if surround {
            // 3D for headphones: L and R play from virtual speakers at ±30° in a small room (Apple HRTF).
            let mono = AVAudioFormat(standardFormatWithSampleRate: fmt.sampleRate, channels: 1)!
            let env = AVAudioEnvironmentNode()
            env.reverbParameters.enable = true
            env.reverbParameters.loadFactoryReverbPreset(.smallRoom)
            engine.attach(env)
            for sign: Float in [1, -1] {
                let src = source(mono, sign)
                engine.attach(src)
                engine.connect(src, to: env, format: mono)
                src.renderingAlgorithm = .HRTFHQ
                src.position = AVAudio3DPoint(x: -sign * 0.5, y: 0, z: -0.866)   // 1 m away, ±30°
                src.reverbBlend = 0.15
            }
            engine.connect(env, to: eq, format: fmt)
            eq.globalGain = Pipeline.surroundTrim
        } else {
            let src = source(fmt, nil)
            engine.attach(src)
            engine.connect(src, to: eq, format: fmt)
            eq.globalGain = 0
        }
        engine.connect(eq, to: comp, format: fmt)
        engine.connect(comp, to: reverb, format: fmt)
        engine.connect(reverb, to: limiter, format: fmt)
        engine.connect(limiter, to: engine.mainMixerNode, format: fmt)
        try engine.start()
        return engine
    }

    /// Output level change (dB) of a preset on 20 s of pink-ish noise at -20 dBFS RMS
    /// (typical film/TV average level). Run: `SoundModes.app/Contents/MacOS/SoundModes --measure`
    func measure(_ p: Preset) throws -> Float {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let n = 48000 * 20
        var L = [Float](repeating: 0, count: n), R = L
        var rng = SystemRandomNumberGenerator()
        var b = [Float](repeating: 0, count: 9)   // Paul Kellet economy pink filters: common, left, right
        func pink(_ o: Int) -> Float {
            let w = Float.random(in: -1...1, using: &rng)
            b[o] = 0.99765 * b[o] + w * 0.0990460
            b[o+1] = 0.96300 * b[o+1] + w * 0.2965164
            b[o+2] = 0.57000 * b[o+2] + w * 1.0526913
            return b[o] + b[o+1] + b[o+2] + w * 0.1848
        }
        for i in 0..<n { let c = pink(0); L[i] = c + 0.4 * pink(3); R[i] = c + 0.4 * pink(6) }   // mostly-centered stereo
        func rms(_ x: ArraySlice<Float>) -> Float { sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count)) }
        let g = 0.1 / ((rms(L[...]) + rms(R[...])) / 2)   // -20 dBFS
        for i in 0..<n { L[i] *= g; R[i] *= g }

        apply(p)
        let engine = try makeEngine(fmt, .offline)
        defer { engine.stop(); state.inL = nil; state.inR = nil }
        let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        var sum: Double = 0, count = 0, pos = 0
        try L.withUnsafeMutableBufferPointer { lp in try R.withUnsafeMutableBufferPointer { rp in
            while pos < n {
                let k = min(4096, n - pos)
                state.inL = lp.baseAddress! + pos; state.inR = rp.baseAddress! + pos; state.inStride = 1
                _ = try engine.renderOffline(AVAudioFrameCount(k), to: out)
                if pos >= 48000 * 2 {   // skip 2 s settle (compressor, reverb tail)
                    for c in 0..<2 { let d = out.floatChannelData![c]; for i in 0..<k { sum += Double(d[i] * d[i]) } }
                    count += 2 * k
                }
                pos += k
            }
        }}
        return 20 * log10(Float(sqrt(sum / Double(count))) / 0.1)
    }

    func start() throws {
        stop()
        let system = AudioObjectID(kAudioObjectSystemObject)
        let outDev: AudioObjectID = try prop(system, kAudioHardwarePropertyDefaultOutputDevice, 0)
        let outUID: CFString = try prop(outDev, kAudioDevicePropertyDeviceUID, "" as CFString)

        // 1. Tap every process except us (and per-app ones), muting the originals so we don't hear them twice.
        let me = ownProcessObject()
        apps = Array(apps.prefix(63))
        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: (me == kAudioObjectUnknown ? [] : [me]) + apps.flatMap(\.objs))
        tap.uuid = UUID()
        tap.muteBehavior = .muted
        tap.isPrivate = true
        try check(AudioHardwareCreateProcessTap(tap, &tapID), "Create tap (allow audio recording in System Settings › Privacy)")
        var tapUUIDs = [tap.uuid]
        for app in apps {   // one tap per adjusted app, mixed back in with its own gain
            let t = CATapDescription(stereoMixdownOfProcesses: app.objs)
            t.uuid = UUID(); t.muteBehavior = .muted; t.isPrivate = true
            var id = AudioObjectID(kAudioObjectUnknown)
            try check(AudioHardwareCreateProcessTap(t, &id), "Create tap for \(app.name)")
            appTaps.append(id); tapUUIDs.append(t.uuid)
        }

        // 2. Private aggregate device: output device + tap as input.
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SoundModes",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID as String,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID as String]],
            kAudioAggregateDeviceTapListKey: tapUUIDs.map { [kAudioSubTapDriftCompensationKey: true,
                                                             kAudioSubTapUIDKey: $0.uuidString] },
        ]
        try check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggID), "Create aggregate device")
        let rate: Float64 = try prop(aggID, kAudioDevicePropertyNominalSampleRate, 48000)
        let skip = inputBufferCount(outDev)
        let transport: UInt32 = (try? prop(outDev, kAudioDevicePropertyTransportType, 0)) ?? 0
        onBuiltInSpeakers = transport == kAudioDeviceTransportTypeBuiltIn
        setBoost(boost)   // re-apply with the cap for this device
        // ponytail: 48 kHz only (most Macs, AirPods); resample around the model if 44.1 kHz devices matter.
        if voiceIsolation && state.voice == nil { state.voice = VoiceIsolator.installed() }
        state.voice?.reduction = voiceReduction
        state.voice?.enabled = voiceIsolation && rate == 48000 && state.voice != nil
        voiceUnavailable = !voiceIsolation ? nil
            : state.voice == nil ? "Voice pack not installed"
            : rate != 48000 ? "Voice Isolation needs 48 kHz output (Audio MIDI Setup)" : nil

        // 3. Engine in realtime manual-rendering mode; we pull it from the IO proc.
        let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let engine = try makeEngine(fmt, .realtime)
        let st = state
        self.engine = engine

        let render = engine.manualRenderingBlock
        let scratch = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        self.scratch = scratch   // must outlive start(): the IO proc only holds raw pointers into it
        let sL = scratch.floatChannelData![0], sR = scratch.floatChannelData![1]
        let sABL = scratch.mutableAudioBufferList

        // 4. IO proc: tap input -> engine -> output device.
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { _, inData, _, outData, _ in
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            let outs = UnsafeMutableAudioBufferListPointer(outData)
            guard outs.count > 0, let o0 = outs[0].mData else { return }
            let outCh = Int(outs[0].mNumberChannels)
            let frames = min(Int(outs[0].mDataByteSize) / (4 * max(outCh, 1)), 4096)

            // Mix the taps (in tap-list order, after the output device's own inputs) with per-tap gain.
            let mL = st.mixL, mR = st.mixR
            for i in 0..<frames { mL[i] = 0; mR[i] = 0 }
            var j = skip, t = 0
            while j < ins.count {
                let b = ins[j], ch = Int(b.mNumberChannels), g = st.gains[min(t, 63)]
                let p = b.mData?.assumingMemoryBound(to: Float.self)
                if ch >= 2 {               // interleaved stereo
                    if let p, g != 0 { for i in 0..<min(frames, Int(b.mDataByteSize) / (4 * ch)) { mL[i] += p[i * ch] * g; mR[i] += p[i * ch + 1] * g } }
                    j += 1
                } else {                   // one buffer per channel
                    let q = j + 1 < ins.count ? ins[j + 1].mData?.assumingMemoryBound(to: Float.self) ?? p : p
                    if let p, let q, g != 0 { for i in 0..<min(frames, Int(b.mDataByteSize) / 4) { mL[i] += p[i] * g; mR[i] += q[i] * g } }
                    j += 2
                }
                t += 1
            }
            if let v = st.voice, v.enabled { v.process(mL, mR, frames) }
            st.inL = mL; st.inR = mR; st.inStride = 1

            for b in 0..<sABL.pointee.mNumberBuffers {
                UnsafeMutableAudioBufferListPointer(sABL)[Int(b)].mDataByteSize = UInt32(frames * 4)
            }
            var err: OSStatus = noErr
            _ = render(AVAudioFrameCount(frames), sABL, &err)
            st.inL = nil; st.inR = nil

            if outCh >= 2 {               // interleaved output
                let p = o0.assumingMemoryBound(to: Float.self)
                for i in 0..<frames {
                    p[i * outCh] = sL[i]; p[i * outCh + 1] = sR[i]
                    for c in 2..<outCh { p[i * outCh + c] = 0 }
                }
            } else {                       // one buffer per channel
                for (c, buf) in outs.enumerated() {
                    guard let d = buf.mData else { continue }
                    let p = d.assumingMemoryBound(to: Float.self), s = c == 0 ? sL : (c == 1 ? sR : nil)
                    for i in 0..<frames { p[i] = s?[i] ?? 0 }
                }
            }
        }, "Create IO proc")
        try check(AudioDeviceStart(aggID, procID), "Start audio")
    }

    func stop() {
        if let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p); procID = nil }
        engine?.stop(); engine = nil
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID); aggID = AudioObjectID(kAudioObjectUnknown) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
        for t in appTaps { AudioHardwareDestroyProcessTap(t) }
        appTaps = []
    }
}

// MARK: - App

// TCCAccessPreflight is private: 0 granted, 1 denied, 2 not asked yet (macOS prompts on first tap).
// ponytail: if Apple removes it we return false and the banner just never shows.
func audioCaptureDenied() -> Bool {
    typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    guard let h = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
          let s = dlsym(h, "TCCAccessPreflight") else { return false }
    return unsafeBitCast(s, to: Preflight.self)("kTCCServiceAudioCapture" as CFString, nil) == 1
}

let audioPrivacyURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!

final class Model: ObservableObject {
    @Published var mode: Mode = .off
    @Published var boost: Int = UserDefaults.standard.integer(forKey: "boost")   // dB
    @Published var surround = UserDefaults.standard.bool(forKey: "surround")
    @Published var voiceIsolation = UserDefaults.standard.bool(forKey: "voiceIsolation")
    @Published var voiceReduction = UserDefaults.standard.object(forKey: "voiceReduction") as? Double ?? 24   // dB, 60 = max
    @Published var apps: [AudioApp] = []
    @Published var appVolumes = UserDefaults.standard.dictionary(forKey: "appVolumes") as? [String: Double] ?? [:]
    @Published var strength: Double = UserDefaults.standard.object(forKey: "strength") as? Double ?? 1   // 0...1.5
    @Published var error: String?
    @Published var audioDenied = false
    private let pipeline = Pipeline()

    init() {
        // Rebuild the pipeline on output change (AirPods connect, HDMI, etc.).
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
            guard let self, self.pipeline.running else { return }
            self.set(self.mode, restart: true)
        }
        // App list changes (an app starts or quits audio): refresh, re-tap adjusted apps if their processes changed.
        var procs = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &procs, .main) { [weak self] _, _ in
            self?.refreshApps()
        }
        apps = audioApps()
        // Start mode: `open SoundModes.app --args voice`, else the last one used.
        let arg = CommandLine.arguments.dropFirst().first?.lowercased()
        let saved = UserDefaults.standard.string(forKey: "mode")
        let start = Mode.allCases.first { arg != nil && $0.rawValue.lowercased().hasPrefix(arg!) }
            ?? Mode(rawValue: saved ?? "") ?? .off
        if start != .off || boost > 0 || surround || voiceIsolation || !appVolumes.isEmpty { DispatchQueue.main.async { self.set(start) } }
    }

    func set(_ m: Mode, restart: Bool = false) {
        mode = m
        error = nil
        UserDefaults.standard.set(m.rawValue, forKey: "mode")
        guard m != .off || boost > 0 || surround || voiceIsolation || !appVolumes.isEmpty else { pipeline.stop(); return }
        // Denied: don't tap at all. A tap without permission is silent and mutes everything.
        audioDenied = audioCaptureDenied()
        if audioDenied { pipeline.stop(); return }
        applyCurrent()
        pipeline.setBoost(Float(boost))                       // live parameter change, no dropout
        guard restart || !pipeline.running else { return }
        pipeline.surround = surround
        pipeline.voiceIsolation = voiceIsolation
        pipeline.voiceReduction = Float(voiceReduction)
        apps = audioApps()
        pipeline.apps = adjustedApps
        for a in pipeline.apps { pipeline.setGain(a.name, Float(appVolumes[a.name] ?? 1)) }
        do { try pipeline.start() } catch {
            pipeline.stop(); mode = .off; self.error = error.localizedDescription
        }
    }

    /// Called whenever the panel opens, so granting access in Settings takes effect without a relaunch.
    func recheckAudioAccess() {
        if audioDenied && !audioCaptureDenied() { set(mode, restart: true) }
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do { try newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
            catch { self.error = "Launch at login: \(error.localizedDescription)" }
        }
    }

    var boostCapped: Bool { pipeline.running && pipeline.onBuiltInSpeakers && Float(boost) > Pipeline.builtInBoostCap }

    private var adjustedApps: [AudioApp] { apps.filter { appVolumes[$0.name] != nil } }

    // ponytail: any process change in an adjusted app restarts the pipeline (brief dropout);
    // fine unless an app churns helper processes constantly.
    func refreshApps() {
        apps = audioApps()
        let key = { (a: [AudioApp]) in a.map { "\($0.name)\($0.objs)" } }
        if (pipeline.running || !appVolumes.isEmpty) && key(adjustedApps) != key(pipeline.apps) { set(mode, restart: true) }
    }

    func setAppVolume(_ name: String, _ v: Double) {
        appVolumes[name] = v
        UserDefaults.standard.set(appVolumes, forKey: "appVolumes")
        if pipeline.running && pipeline.apps.contains(where: { $0.name == name }) { pipeline.setGain(name, Float(v)) }
        else { set(mode, restart: true) }   // first touch: give the app its own tap
    }

    func resetAppVolume(_ name: String) {
        appVolumes[name] = nil
        UserDefaults.standard.set(appVolumes, forKey: "appVolumes")
        set(mode, restart: true)
    }

    var voiceUnavailable: String? { pipeline.running ? pipeline.voiceUnavailable : nil }

    func setVoiceReduction(_ db: Double) {
        voiceReduction = db
        UserDefaults.standard.set(db, forKey: "voiceReduction")
        pipeline.voiceReduction = Float(db)
    }

    enum PackState: Equatable { case missing, downloading(Double), ready, failed(String) }
    @Published var voicePack: PackState = VoicePack.installed ? .ready : .missing

    func downloadVoicePack() {
        voicePack = .downloading(0)
        VoicePack.install(progress: { [weak self] f in
            if case .downloading = self?.voicePack { self?.voicePack = .downloading(f) }
        }, done: { [weak self] err in
            self?.voicePack = err.map { .failed($0.localizedDescription) } ?? .ready
        })
    }

    func setVoiceIsolation(_ on: Bool) {
        voiceIsolation = on
        UserDefaults.standard.set(on, forKey: "voiceIsolation")
        set(mode, restart: pipeline.running)
    }

    func setSurround(_ on: Bool) {
        surround = on
        UserDefaults.standard.set(on, forKey: "surround")
        set(mode, restart: pipeline.running)
    }

    func setBoost(_ db: Int) {
        boost = db
        UserDefaults.standard.set(db, forKey: "boost")
        set(mode)   // starts/stops the pipeline if needed, otherwise just updates the gain
    }

    func setStrength(_ k: Double) {
        strength = k
        UserDefaults.standard.set(k, forKey: "strength")
        if pipeline.running { applyCurrent() }
    }

    // Loudness trim for in-between strengths: render pink noise offline (~0.2 s) on a spare pipeline, cache by mode@%.
    private var trims: [String: Float] = [:], measuring = Set<String>()
    private let measurer = Pipeline()
    private let measureQueue = DispatchQueue(label: "soundmodes.measure")

    private func applyCurrent() {
        let k = Float(strength), raw = mode.preset.scaled(k)
        let key = "\(mode.rawValue)@\(Int((k * 100).rounded()))\(surround ? "3d" : "")"
        let sur = surround
        var p = raw
        if k != 0 && k != 1 {   // 0 is flat, 1 is the hand-matched preset
            if let t = trims[key] { p.makeup += t }
            else if measuring.insert(key).inserted {
                measureQueue.async { [weak self] in
                    guard let self else { return }
                    self.measurer.surround = sur
                    guard let db = try? self.measurer.measure(raw) else { return }
                    DispatchQueue.main.async {
                        self.trims[key] = -db
                        if self.pipeline.running { self.applyCurrent() }
                    }
                }
            }
        }
        pipeline.apply(p)
    }

    func quit() { pipeline.stop(); NSApp.terminate(nil) }
}

@main
struct SoundModesApp: App {
    @StateObject private var model = Model()

    init() {
        if CommandLine.arguments.contains("--install-voice-pack") {   // same path as the menu's Download button
            VoicePack.install(progress: { _ in }, done: { err in print(err.map { "failed: \($0.localizedDescription)" } ?? "installed to \(VoicePack.dir.path)"); exit(err == nil ? 0 : 1) })
            RunLoop.main.run()
        }
        if let i = CommandLine.arguments.firstIndex(of: "--voice-test") {   // --voice-test speech.wav outdir
            SoundModesApp.voiceTest(CommandLine.arguments[i + 1], CommandLine.arguments[i + 2]); exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--screenshot") {   // --screenshot out.png: README image
            SoundModesApp.screenshot(CommandLine.arguments[i + 1]); exit(0)
        }
        if CommandLine.arguments.contains("--apps") {   // debug: what the App Volume list sees
            for a in audioApps() { print(a.playing ? "▶︎" : " ", a.name, a.objs) }
            exit(0)
        }
        guard CommandLine.arguments.contains("--measure") else { return }
        let p = Pipeline()
        for m in Mode.allCases where m != .off {
            let db = (try? p.measure(m.preset)) ?? .nan
            print(m.rawValue.padding(toLength: 22, withPad: " ", startingAt: 0) + String(format: "%+.1f dB  (to match Off: makeup %+.1f)", db, m.preset.makeup - db))
        }
        for m in [Mode.voice, .night, .gaming] {   // half strength: how far off is linear makeup?
            var q = m.preset.scaled(0.5)
            let raw = (try? p.measure(q)) ?? .nan
            q.makeup -= raw
            let fixed = (try? p.measure(q)) ?? .nan
            print("\(m.rawValue) @50%: raw \(String(format: "%+.1f", raw)) dB, trimmed \(String(format: "%+.1f", fixed)) dB")
        }
        p.surround = true
        print("3D Surround (flat) " + String(format: "%+.1f dB", (try? p.measure(Mode.off.preset)) ?? .nan))
        p.surround = false
        for b in [6, 12] {   // boost on the flat (Off) chain: should be ~+b dB until the limiter caps peaks
            p.setBoost(Float(b))
            print("Boost +\(b) dB".padding(toLength: 22, withPad: " ", startingAt: 0) + String(format: "%+.1f dB", (try? p.measure(Mode.off.preset)) ?? .nan))
        }
        exit(0)
    }

    var body: some Scene {
        MenuBarExtra("SoundModes", systemImage: model.mode == .off ? "waveform" : "waveform.badge.plus") {
            Panel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct Panel: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("SoundModes").font(.headline)
                Spacer()
                Button("Quit") { model.quit() }.keyboardShortcut("q").help("Quit SoundModes (⌘Q)")
            }

            if model.audioDenied {
                VStack(alignment: .leading, spacing: 6) {
                    Text("SoundModes needs permission to process your Mac's audio. Turn on SoundModes under System Audio Recording.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    Button("Open System Settings") { NSWorkspace.shared.open(audioPrivacyURL) }
                        .buttonStyle(.borderedProminent)
                }
                .padding(10)
                .background(.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
            }

            Picker("Mode", selection: Binding(get: { model.mode }, set: { model.set($0) })) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            Divider()

            LabeledContent("Strength") {
                HStack {
                    Slider(value: Binding(get: { model.strength }, set: { model.setStrength($0) }), in: 0...1.5, step: 0.05)
                    Text("\(Int(model.strength * 100))%").monospacedDigit().frame(width: 40, alignment: .trailing)
                }
            }
            .disabled(model.mode == .off)

            switch model.voicePack {
            case .ready:
                Toggle("Voice Isolation (Experimental)", isOn: Binding(get: { model.voiceIsolation }, set: { model.setVoiceIsolation($0) }))
                    .toggleStyle(.switch)
                    .help("Keeps voices, removes music and noise. Uses an AI model, about 15% CPU.")
            case .missing, .failed:
                HStack {
                    Text("Voice Isolation (Experimental)")
                    Spacer()
                    Button("Download 12 MB") { model.downloadVoicePack() }
                }
                .help("Keeps voices, removes music and noise. Needs a one-time download of an AI model.")
                if case .failed(let why) = model.voicePack { Text(why).font(.caption).foregroundStyle(.orange) }
            case .downloading(let f):
                ProgressView(value: f) { Text("Downloading voice pack…").font(.caption) }
            }
            if model.voiceIsolation && model.voicePack == .ready {
                LabeledContent("Background") {
                    HStack {
                        Slider(value: Binding(get: { model.voiceReduction }, set: { model.setVoiceReduction($0) }), in: 6...60, step: 3)
                        Text(model.voiceReduction >= 60 ? "Off" : "−\(Int(model.voiceReduction)) dB")
                            .monospacedDigit().frame(width: 48, alignment: .trailing)
                    }
                }
                .help("How much background to remove. Less sounds smoother on music; Off removes it completely.")
            }
            if let why = model.voiceUnavailable { Text(why).font(.caption).foregroundStyle(.orange) }

            Toggle("3D Surround (headphones)", isOn: Binding(get: { model.surround }, set: { model.setSurround($0) }))
                .toggleStyle(.switch)

            LabeledContent("Boost") {
                Picker("Boost", selection: Binding(get: { model.boost }, set: { model.setBoost($0) })) {
                    Text("Off").tag(0)
                    ForEach([3, 6, 9, 12], id: \.self) { Text("+\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            if model.boostCapped {
                Text("Limited to +\(Int(Pipeline.builtInBoostCap)) dB on built-in speakers")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let e = model.error {
                Text(e).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Text("App Volume").font(.subheadline).foregroundStyle(.secondary)
            let shown = model.apps.filter { $0.playing || model.appVolumes[$0.name] != nil }
            if shown.isEmpty { Text("No apps playing audio").font(.caption).foregroundStyle(.secondary) }
            ForEach(shown) { app in
                let v = model.appVolumes[app.name]
                HStack {
                    Text(app.name).lineLimit(1).truncationMode(.tail).frame(width: 90, alignment: .leading)
                    Slider(value: Binding(get: { v ?? 1 }, set: { model.setAppVolume(app.name, $0) }), in: 0...1, step: 0.05)
                    Text("\(Int((v ?? 1) * 100))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                    Button { model.resetAppVolume(app.name) } label: { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.borderless).help("Reset").opacity(v == nil ? 0 : 1).disabled(v == nil)
                }
            }

            Divider()

            HStack {
                Toggle("Launch at Login", isOn: Binding(get: { model.launchAtLogin }, set: { model.launchAtLogin = $0 }))
                    .toggleStyle(.checkbox)
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { model.refreshApps(); model.recheckAudioAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.refreshApps(); model.recheckAudioAccess()
        }
    }
}

// MARK: - Voice isolation check (offline, no audio hardware)

extension SoundModesApp {
    /// Runs speech alone, synthetic music alone, and both mixed at equal loudness through the isolator.
    /// Good result: speech level barely changes, music drops a lot. Writes mix.wav / mix_voice.wav to `outDir`.
    /// Renders the real panel offscreen in a demo state (no audio is tapped) on a gradient, for the README.
    @MainActor static func screenshot(_ path: String) {
        let m = Model()
        m.mode = .cinema; m.surround = true; m.boost = 3; m.appVolumes = [:]
        let view = NSHostingView(rootView: Panel(model: m).background(Color(nsColor: .windowBackgroundColor)))
        view.appearance = NSAppearance(named: .darkAqua)
        // ponytail: controls render grey (inactive window); the accent needs an active app, which a CLI can't become.
        // Never spin the run loop here: Model.init's queued auto-start would tap real audio.
        let win = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        win.contentView = view
        view.layoutSubtreeIfNeeded()   // fires the panel's onAppear (which reloads real apps) before we set demo ones
        m.apps = ["Music", "Safari", "zoom.us"].map { AudioApp(name: $0, playing: true) }
        view.layoutSubtreeIfNeeded()
        win.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let panel = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: panel)

        let pad: CGFloat = 90, size = NSSize(width: view.bounds.width + 2 * pad, height: view.bounds.height + 2 * pad)
        let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        out.size = size
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        NSGradient(colors: [NSColor(red: 0.98, green: 0.42, blue: 0.36, alpha: 1),
                            NSColor(red: 0.62, green: 0.25, blue: 0.86, alpha: 1),
                            NSColor(red: 0.17, green: 0.20, blue: 0.62, alpha: 1)])!
            .draw(in: NSRect(origin: .zero, size: size), angle: -60)
        let rect = NSRect(x: pad, y: pad, width: view.bounds.width, height: view.bounds.height)
        let card = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.45); shadow.shadowBlurRadius = 40; shadow.shadowOffset = NSSize(width: 0, height: -16)
        shadow.set(); NSColor.black.setFill(); card.fill()
        NSGraphicsContext.restoreGraphicsState()
        card.addClip()
        panel.draw(in: rect)
        NSGraphicsContext.current = nil
        try! out.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
        print("Wrote \(path)")
    }

    static func voiceTest(_ speechPath: String, _ outDir: String) {
        let sr = 48000.0
        let file = try! AVAudioFile(forReading: URL(fileURLWithPath: speechPath))
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try! file.read(into: buf)
        precondition(file.processingFormat.sampleRate == sr, "speech must be 48 kHz")
        let speech = Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
        let n = speech.count

        // Music: saw-ish chords + bass + hi-hat noise, 120 bpm.
        var music = [Float](repeating: 0, count: n)
        let chords: [[Double]] = [[220, 261.6, 329.6], [174.6, 220, 261.6], [196, 246.9, 293.7], [164.8, 207.7, 246.9]]
        for i in 0..<n {
            let t = Double(i) / sr, beat = t * 2, chord = chords[Int(beat / 4) % 4]
            var x = 0.0
            for f in chord { for h in 1...6 { x += sin(2 * .pi * f * Double(h) * t) / Double(h) } }
            x += 1.5 * sin(2 * .pi * chord[0] / 2 * t)
            let ph = beat.truncatingRemainder(dividingBy: 0.5)
            if ph < 0.05 { x += Double.random(in: -1...1) * 3 * (1 - ph / 0.05) }
            music[i] = Float(x)
        }
        func rms(_ x: [Float]) -> Float { sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count)) + 1e-12 }
        let g = rms(speech) / rms(music)
        music = music.map { $0 * g }
        let mix = zip(speech, music).map { $0 + $1 }

        func run(_ x: [Float], _ reduction: Float = 60) -> ([Float], Double) {
            guard let v = VoiceIsolator.installed() else { fatalError("voice pack not installed (download it from the menu, or run voicepack.sh --install)") }
            v.reduction = reduction
            var L = x, R = x
            let t0 = Date()
            L.withUnsafeMutableBufferPointer { l in R.withUnsafeMutableBufferPointer { r in
                var p = 0
                while p < n { let k = min(512, n - p); v.process(l.baseAddress! + p, r.baseAddress! + p, k); p += k }
            }}
            return (L, Date().timeIntervalSince(t0) / (Double(n) / sr))
        }
        func db(_ a: [Float], _ b: [Float]) -> String { String(format: "%+.1f dB", 20 * log10(rms(a) / rms(b))) }
        let (s, rtf) = run(speech), (m, _) = run(music), (x, _) = run(mix)
        print("speech alone:  \(db(s, speech))   (want ~0)")
        print("music alone:   \(db(m, music))   (want very negative)")
        print("mix:           \(db(x, mix))   (speech is -3 dB of mix)")
        let (s24, _) = run(speech, 24), (m24, _) = run(music, 24)
        print("at -24 dB setting: speech \(db(s24, speech)), music \(db(m24, music))")
        print(String(format: "real-time factor: %.3f (CPU time / audio time, needs << 1)", rtf))

        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
        for (name, data) in [("mix", mix), ("mix_voice", x)] {
            let out = try! AVAudioFile(forWriting: URL(fileURLWithPath: outDir).appendingPathComponent(name + ".wav"), settings: fmt.settings)
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
            b.frameLength = AVAudioFrameCount(n)
            let peak = max(data.map(abs).max() ?? 1, 1)
            for i in 0..<n { b.floatChannelData![0][i] = data[i] / peak * 0.9 }
            try! out.write(from: b)
        }
    }
}
