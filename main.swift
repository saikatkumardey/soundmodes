// SoundModes: menu-bar app that brings voices forward in whatever the Mac plays.
// A Core Audio process tap (macOS 14.2+) captures system audio, AVAudioEngine shapes it
// (EQ -> compressor -> reverb -> limiter), and it plays on the current output device.
import SwiftUI
import AVFoundation
import Accelerate
import CoreAudio
import AudioToolbox
import ServiceManagement
import Carbon.HIToolbox   // the global shortcut

// MARK: - Presets

/// The defaults are flat: what Off plays when only Boost or Background is on.
struct Preset {
    var hpf: Float = 10                                                          // Hz
    var low: Float = 0, mud: Float = 0, presence: Float = 0, air: Float = 0      // dB at 100 Hz, 250 Hz, presenceHz, airHz
    var mid: Float = 1, side: Float = 1                                          // gains; side only above ~150 Hz, so bass stays centred
    var threshold: Float = 0, headroom: Float = 40                               // compressor, dB
    var makeup: Float = 0   // dB, matched to Off on -20 dBFS pink noise; re-tune with `--measure` after changing a preset
    var attack: Float = 0.01, release: Float = 0.2                               // seconds
    var reverb: Float = 0                                                        // wet %
    var presenceHz: Float = 3000, airHz: Float = 9000

    /// Blend between flat (k = 0) and this preset (k = 1); k > 1 exaggerates it.
    /// Makeup is off by up to ~9 dB mid-way (compression isn't linear); Model measures and trims that.
    func scaled(_ k: Float) -> Preset {
        let flat = Preset()
        func mix(_ v: KeyPath<Preset, Float>) -> Float { flat[keyPath: v] + (self[keyPath: v] - flat[keyPath: v]) * k }
        return Preset(hpf: max(10, mix(\.hpf)), low: mix(\.low), mud: mix(\.mud), presence: mix(\.presence), air: mix(\.air),
                      mid: max(0, mix(\.mid)), side: max(0, mix(\.side)),
                      threshold: min(0, mix(\.threshold)), headroom: max(0.1, mix(\.headroom)), makeup: mix(\.makeup),
                      attack: attack, release: release, reverb: min(100, max(0, mix(\.reverb))),
                      presenceHz: presenceHz, airHz: airHz)
    }
}

enum Mode: String, CaseIterable, Identifiable {
    case off = "Off", voice = "Voice / Dialogue", cinema = "Cinema", night = "Night",
         music = "Music", ambient = "Ambient Music", gaming = "Gaming", bass = "Bass Boost", clarity = "Clarity",
         tinnitus = "Tinnitus / Sensitive"
    var id: String { rawValue }

    var preset: Preset {
        switch self {
        case .off: return Preset()
        // Consonants live in 1-4 kHz: lift them and the centre channel, cut mud and rumble, compress to lift quiet lines.
        case .voice: return Preset(hpf: 120, low: -2, mud: -3, presence: 5, air: 1, mid: 1.3, side: 0.6,
                                   threshold: -30, headroom: 8, makeup: 6.7)
        // Full range and impact, some width, and a small centre lift so dialogue isn't buried.
        case .cinema: return Preset(hpf: 25, low: 3, mud: -1, presence: 2, air: 2, mid: 1.15, side: 1.3,
                                    threshold: -24, headroom: 12, makeup: 0.6, attack: 0.02, release: 0.3)
        // Heavy compression (whispers up, explosions down), less bass for the neighbours, dialogue kept clear.
        case .night: return Preset(hpf: 80, low: -4, mud: -2, presence: 4, mid: 1.25, side: 0.8,
                                   threshold: -38, headroom: 3, makeup: 18.3, attack: 0.005, release: 0.3)
        // Gentle smile EQ, slight width, almost no compression.
        case .music: return Preset(hpf: 20, low: 3, mud: -1, air: 2, side: 1.15,
                                   threshold: -18, headroom: 15, attack: 0.03, release: 0.4)
        // Smile EQ, wider image, a touch of hall.
        case .ambient: return Preset(hpf: 20, low: 4, air: 2, side: 1.4,
                                     threshold: -20, headroom: 15, makeup: -0.7, attack: 0.03, release: 0.4, reverb: 10)
        // Footsteps live in 2-5 kHz: trim the rumble that masks them, widen for position, lift quiet sounds.
        case .gaming: return Preset(hpf: 30, low: -1, mud: -2, presence: 4, air: 2, side: 1.4,
                                    threshold: -26, headroom: 8, makeup: 3.4, attack: 0.005, release: 0.15)
        // Big low shelf; the high-pass keeps it from wasting power on inaudible sub-bass.
        case .bass: return Preset(hpf: 25, low: 6, mud: -1, air: 1,
                                  threshold: -20, headroom: 12, makeup: -0.4, attack: 0.02, release: 0.3)
        // More detail, same character.
        case .clarity: return Preset(hpf: 30, mud: -2, presence: 2, air: 3, mid: 1.05, side: 1.1,
                                     threshold: -18, headroom: 15, attack: 0.02, release: 0.3)
        // Cut the 2-8 kHz range that hurts sensitive ears, warm the bass, tame sharp transients fast.
        case .tinnitus: return Preset(hpf: 25, low: 4, presence: -5, air: -8,
                                      threshold: -24, headroom: 10, makeup: 3, attack: 0.002, release: 0.15,
                                      presenceHz: 4000, airHz: 5000)
        }
    }
}

// MARK: - Core Audio helpers

let system = AudioObjectID(kAudioObjectSystemObject), unknown = AudioObjectID(kAudioObjectUnknown)

func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func check(_ err: OSStatus, _ what: String) throws {
    if err != noErr { throw NSError(domain: "SoundModes", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "\(what) failed (\(err))"]) }
}

func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T) throws -> T {
    var addr = address(sel), value = initial, size = UInt32(MemoryLayout<T>.size)
    let err = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value)
    if err != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(err)) }
    return value
}

/// A variable-size property as 32-bit words; empty if it can't be read.
func words(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [UInt32] {
    var addr = address(sel, scope), size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var out = [UInt32](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &out) == noErr else { return [] }
    return Array(out.prefix(Int(size) / 4))
}

func onSystemChange(_ sel: AudioObjectPropertySelector, _ run: @escaping () -> Void) {
    var addr = address(sel)
    AudioObjectAddPropertyListenerBlock(system, &addr, .main) { _, _ in run() }
}

func ownProcessObject() -> AudioObjectID {
    var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject), pid = getpid(), obj = unknown, size: UInt32 = 4
    AudioObjectGetPropertyData(system, &addr, 4, &pid, &size, &obj)
    return obj
}

/// An app as the user sees it: all of its audio processes (e.g. Chrome's helpers) grouped by name.
struct AudioApp: Identifiable {
    var name: String, bundle = "", objs: [AudioObjectID] = [], playing = false
    var id: String { name }
}

func audioApps() -> [AudioApp] {
    let me = ownProcessObject()
    var byName: [String: AudioApp] = [:]
    for o in words(system, kAudioHardwarePropertyProcessObjectList) where o != me {
        let bundle = ((try? prop(o, kAudioProcessPropertyBundleID, "" as CFString)) ?? "" as CFString) as String
        guard bundle != Bundle.main.bundleIdentifier else { continue }
        // ponytail: name-based grouping ("Google Chrome Helper" -> "Google Chrome"); responsible-PID lookup if it misgroups.
        let parent = bundle.range(of: ".helper", options: .caseInsensitive).map { String(bundle[..<$0.lowerBound]) }
        var name = NSRunningApplication(processIdentifier: (try? prop(o, kAudioProcessPropertyPID, pid_t(0))) ?? 0)?.localizedName
            ?? parent.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first?.localizedName }
            ?? bundle
        if let r = name.range(of: " Helper") { name = String(name[..<r.lowerBound]) }
        if bundle.hasPrefix("com.apple.WebKit") { name = "Safari" }
        guard !name.isEmpty else { continue }
        byName[name, default: AudioApp(name: name, bundle: parent ?? bundle)].objs.append(o)
        if (try? prop(o, kAudioProcessPropertyIsRunningOutput, UInt32(0))) ?? 0 != 0 { byName[name]!.playing = true }
    }
    return byName.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

// MARK: - Audio pipeline

typealias Samples = UnsafeMutablePointer<Float>
func samples(_ n: Int, _ value: Float = 0) -> Samples { let p = Samples.allocate(capacity: n); p.initialize(repeating: value, count: n); return p }

/// DPDFNet-8 through ONNX Runtime: keeps speech more intact than Apple's model, and is nearly silent when nobody talks.
/// So Removed plays its voice, while Apple's model still decides when someone is talking. Mono, 48 kHz only.
/// It takes about a third of a core, too much for the IO thread, so it has its own real-time thread.
final class DeepVoice {
    static let hop = 480, latency = 2880   // samples: one hop of buffering plus the model's own 50 ms
    private static let bins = 481, stateSize = 90228, ringSize = 16384

    /// Loaded once and kept: every start needs the same session and first state.
    private static let model: (api: OrtApi, session: OpaquePointer, state: [Float])? = {
        guard let api = OrtGetApiBase()?.pointee.GetApi(UInt32(ORT_API_VERSION))?.pointee,
              let path = Bundle.main.path(forResource: "dpdfnet", ofType: "onnx") else { return nil }
        var env: OpaquePointer?, options: OpaquePointer?, session: OpaquePointer?, meta: OpaquePointer?, alloc: UnsafeMutablePointer<OrtAllocator>?
        guard api.CreateEnv(ORT_LOGGING_LEVEL_ERROR, "voice", &env) == nil, api.CreateSessionOptions(&options) == nil,
              api.SetIntraOpNumThreads(options, 1) == nil, api.CreateSession(env, path, options, &session) == nil, let session,
              api.SessionGetModelMetadata(session, &meta) == nil, api.GetAllocatorWithDefaultOptions(&alloc) == nil else { return nil }
        // The state starts with typical loudness per band, which the model file carries as text.
        func numbers(_ key: String) -> [Float] {
            var text: UnsafeMutablePointer<CChar>?
            guard api.ModelMetadataLookupCustomMetadataMap(meta, alloc, key, &text) == nil, let text else { return [] }
            defer { _ = api.AllocatorFree(alloc, text) }
            return String(cString: text).split(separator: ",").compactMap { Float($0) }
        }
        let first = numbers("erb_norm_init") + numbers("spec_norm_init")
        guard first.count == 577, numbers("state_size") == [Float(stateSize)] else { return nil }
        return (api, session, first + [Float](repeating: 0, count: stateSize - first.count))
    }()

    private let api: OrtApi, session: OpaquePointer
    private let input = samples(ringSize), ring = samples(ringSize), window = samples(960), tail = samples(hop)
    private let spec = [samples(bins * 2), samples(bins * 2)], state = [samples(stateSize), samples(stateSize)]
    private let re = samples(960), im = samples(960), outRe = samples(960), outIm = samples(960)
    private let forward = vDSP_DFT_zop_CreateSetup(nil, 960, .FORWARD)!, inverse = vDSP_DFT_zop_CreateSetup(nil, 960, .INVERSE)!
    private var specValue: [OpaquePointer?] = [nil, nil], stateValue: [OpaquePointer?] = [nil, nil]   // [in, out]; the states swap every hop
    private var t = 0, hops = 0, started = false, stopping = false
    private let extra: Int
    private let work = DispatchSemaphore(value: 0), ready = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)

    /// `delay`: total samples from input to output, at least `latency`. The more to spare, the less the IO thread waits.
    /// `live`: false when fed faster than real time, because macOS slows down a real-time thread that never rests.
    init?(delay: Int, live: Bool) {
        guard let model = DeepVoice.model, delay >= DeepVoice.latency, delay < 8192 else { return nil }
        (api, session, extra) = (model.api, model.session, delay - DeepVoice.latency)
        memcpy(state[0], model.state, DeepVoice.stateSize * 4)
        for i in 0..<960 { let s = sin(Float.pi * (Float(i) + 0.5) / 960); window[i] = sin(.pi / 2 * s * s) }
        var memory: OpaquePointer?
        guard api.CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory) == nil else { return nil }
        defer { api.ReleaseMemoryInfo(memory) }
        for k in 0..<2 {
            var shape: [Int64] = [1, 1, Int64(DeepVoice.bins), 2], flat = [Int64(DeepVoice.stateSize)]
            guard api.CreateTensorWithDataAsOrtValue(memory, spec[k], DeepVoice.bins * 8, &shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &specValue[k]) == nil,
                  api.CreateTensorWithDataAsOrtValue(memory, state[k], DeepVoice.stateSize * 4, &flat, 1, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &stateValue[k]) == nil
            else { return nil }
        }
        let thread = Thread { [unowned(unsafe) self] in   // deinit waits for it to end
            if live { realTime(period: 0.01, work: 0.005) }
            while true {
                work.wait()
                if stopping { break }
                autoreleasepool { process() }
                ready.signal()
            }
            ended.signal()
        }
        thread.qualityOfService = .userInteractive
        started = true
        thread.start()
    }

    deinit {
        if started { stopping = true; work.signal(); ended.wait() }
        for v in specValue + stateValue { api.ReleaseValue(v) }
        for p in [input, ring, window, tail, re, im, outRe, outIm] + spec + state { p.deallocate() }
        vDSP_DFT_DestroySetup(forward); vDSP_DFT_DestroySetup(inverse)
    }

    /// IO thread. Hands over each full hop, and waits only if the hop it is about to play isn't done.
    func next(_ x: Float) -> Float {
        input[t % DeepVoice.ringSize] = x
        let p = t - DeepVoice.hop - extra
        t += 1
        if p >= 0, p % DeepVoice.hop == 0 { ready.wait() }
        let y = p >= 0 ? ring[p % DeepVoice.ringSize] : 0
        if t % DeepVoice.hop == 0 { work.signal() }
        return y
    }

    /// Own thread: one hop, on a window of this hop and the one before.
    private func process() {
        let hop = DeepVoice.hop, size = DeepVoice.ringSize, start = hops * hop
        for i in 0..<960 { re[i] = start + i < hop ? 0 : input[(start - hop + i) % size] * window[i]; im[i] = 0 }
        vDSP_DFT_Execute(forward, re, im, outRe, outIm)
        for k in 0..<DeepVoice.bins { spec[0][2 * k] = outRe[k]; spec[0][2 * k + 1] = outIm[k] }
        let from = hops % 2, to = 1 - from
        let ok = "spec".withCString { a in "state_in".withCString { b in "spec_e".withCString { c in "state_out".withCString { d in
            var outs = [specValue[1], stateValue[to]]
            let status = api.Run(session, nil, [a, b], [specValue[0], stateValue[from]], 2, [c, d], 2, &outs)
            if let status { api.ReleaseStatus(status) }
            return status == nil
        }}}}
        if !ok { memcpy(spec[1], spec[0], DeepVoice.bins * 8); memcpy(state[to], state[from], DeepVoice.stateSize * 4) }   // failed: let the sound through
        for k in 0..<DeepVoice.bins {
            re[k] = spec[1][2 * k]; im[k] = spec[1][2 * k + 1]
            if k > 0, k < 480 { re[960 - k] = re[k]; im[960 - k] = -im[k] }
        }
        vDSP_DFT_Execute(inverse, re, im, outRe, outIm)
        for i in 0..<hop {
            ring[(start + i) % size] = tail[i] + outRe[i] * window[i] / 960
            tail[i] = outRe[hop + i] * window[hop + i] / 960
        }
        hops += 1
    }
}

/// Asks macOS to run this thread like audio: `work` seconds of computing in every `period`.
func realTime(period: Double, work: Double) {
    var base = mach_timebase_info()
    mach_timebase_info(&base)
    func ticks(_ s: Double) -> UInt32 { UInt32(s * 1e9 * Double(base.denom) / Double(base.numer)) }
    var policy = thread_time_constraint_policy(period: ticks(period), computation: ticks(work), constraint: ticks(period), preemptible: 1)
    let count = MemoryLayout<thread_time_constraint_policy>.size / MemoryLayout<integer_t>.size
    _ = withUnsafeMutablePointer(to: &policy) { $0.withMemoryRebound(to: integer_t.self, capacity: count) {
        thread_policy_set(pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, mach_msg_type_number_t(count))
    }}
}

/// Turns the background down only while someone is talking, like a film mixer would.
/// Apple's isolation unit gives the voice; everything else is (original - voice), so at gain 1 the original comes
/// back exactly. Stereo, any sample rate. Runs on the IO thread; replaced only while the pipeline is stopped.
final class AppleVoice {
    private let au: AUAudioUnit, render: AURenderBlock
    private var pull: AURenderPullInputBlock?   // stored, so the IO thread never allocates a closure
    private let ring = [samples(65536), samples(65536)], out = [samples(4096), samples(4096)], cap = 65536
    private var delay = 0, w = 0, time = 0.0
    var latency: Double { au.latency }   // seconds
    private var input: [Samples?] = [nil, nil]
    private let abl = AudioBufferList.allocate(maximumBuffers: 2)
    private let rate: Float
    private var voice: Float = 0, rest: Float = 0, speech: Float = 0   // mean-square levels; speech = voice while talking
    private var talking: Float = 0   // 0...1, needs a sustained voice, so drum hits don't count
    private var ducking = false, gain: Float = 1
    private var deep: DeepVoice?, warm: Float = 0, deepMix: Float = 0
    var usesDeep: Bool { deep != nil }
    /// Most the background is turned down, dB. >= 60 removes it: silent between words, a trace under them.
    var reduction: Float = 12
    /// Voices this far above the background are already clear, so nothing is turned down.
    static let clearGap: Float = 15
    /// Removed keeps the original this far under each word. The model cuts holes in speech, and over silence you hear them.
    static let fillGap: Float = 16
    /// Measured voice/background: music alone -43 or less (median), speech 10 dB under music about -10 to -17.
    static let voiceGate: Float = -16

    /// A voice at least this far up counts almost at once, so the first word isn't buried. Fainter ones, which drums
    /// and chord changes also reach, need longer. Lower than -3 and music alone starts to dip.
    static let clearVoice: Float = -3

    init?(rate: Double, live: Bool = true) {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        guard let au = try? AUAudioUnit(componentDescription: effect(kAudioUnitSubType_AUSoundIsolation)) else { return nil }
        (self.au, render, self.rate) = (au, au.renderBlock, Float(rate))
        au.maximumFramesToRender = 4096
        func set(_ id: AudioUnitParameterID, _ value: Float) { au.parameterTree?.parameter(withID: id, scope: kAudioUnitScope_Global, element: 0)?.value = value }
        set(1, 1)     // standard: "High Quality" lets drum hits through as voice
        set(0, 100)   // voice only; we do the mixing
        do {
            try au.inputBusses[0].setFormat(format); try au.outputBusses[0].setFormat(format)
            au.inputBusses[0].isEnabled = true   // off by default: rendering fails without it
            try au.allocateRenderResources()
        } catch { return nil }
        delay = Int((au.latency * rate).rounded())
        guard delay + 4096 < cap else { return nil }
        if rate == 48000 { deep = DeepVoice(delay: delay, live: live) }
        pull = { [unowned self] _, _, n, _, data in
            for (b, p) in zip(UnsafeMutableAudioBufferListPointer(data), input) { memcpy(b.mData!, p!, Int(n) * 4) }
            return noErr
        }
    }

    deinit {
        for p in ring + out { p.deallocate() }
        free(abl.unsafeMutablePointer)
    }

    /// In place, at most 4096 frames.
    func process(_ L: Samples, _ R: Samples, _ frames: Int) {
        guard frames > 0 else { return }
        for i in 0..<frames { let k = (w + i) % cap; ring[0][k] = L[i]; ring[1][k] = R[i] }
        input[0] = L; input[1] = R
        for c in 0..<2 { abl[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: out[c]) }
        var flags = AudioUnitRenderActionFlags(), ts = AudioTimeStamp()
        ts.mSampleTime = time; ts.mFlags = .sampleTimeValid
        let ok = render(&flags, &ts, UInt32(frames), 0, abl.unsafeMutablePointer, pull) == noErr
        time += Double(frames)
        // The unit may hand back its own buffers instead of filling ours.
        let vL = abl[0].mData?.assumingMemoryBound(to: Float.self), vR = abl[1].mData?.assumingMemoryBound(to: Float.self)

        func coef(_ seconds: Float) -> Float { 1 - exp(-1 / (seconds * rate)) }
        let fast = coef(0.05), slow = coef(0.3), start = coef(0.3), startClear = coef(0.05), stop = coef(1), down = coef(0.04), up = coef(0.6)
        let gate = pow(10, AppleVoice.voiceGate / 10), clear = pow(10, AppleVoice.clearVoice / 10), gap = pow(10, AppleVoice.clearGap / 10)
        let floor = pow(10, -reduction / 20), always = reduction >= 60
        let fill = pow(10, AppleVoice.fillGap / 10), fade = coef(0.15)
        for i in 0..<frames {
            let k = (w + i - delay + cap) % cap, dl = ring[0][k], dr = ring[1][k]
            guard ok, let vL, let vR else { L[i] = dl; R[i] = dr; continue }   // unit failed: play the original
            var l = vL[i], r = vR[i], rl = dl - l, rr = dr - r
            voice += fast * ((l * l + r * r) / 2 - voice)
            rest += slow * ((rl * rl + rr * rr) / 2 - rest)
            let heard = voice > rest * gate && voice > 1e-8
            talking += heard ? (voice > rest * clear ? startClear : start) * (1 - talking) : -stop * talking   // rides over gaps between words
            if heard { speech += slow * (voice - speech) }
            ducking = talking > (ducking ? 0.35 : 0.6)   // harder to start than to keep going
            var target: Float = 1
            if always { target = heard && rest > 1e-9 ? min(0.32, sqrt(speech / (rest * fill))) : 0 }
            else if ducking && rest > 1e-9 { target = min(1, max(floor, sqrt(speech / (rest * gap)))) }
            gain += (target < gain ? (always ? fade : down) : (always ? down : up)) * (target - gain)
            if let deep, always || deepMix > 0 {
                let v = deep.next((L[i] + R[i]) / 2)
                warm = min(1, warm + 1 / (0.2 * rate))   // its first 0.2 s is left over from last time
                deepMix = min(1, max(0, deepMix + (always && warm == 1 ? 1 : -1) / (0.05 * rate)))
                l += deepMix * (v - l); r += deepMix * (v - r); rl = dl - l; rr = dr - r
            } else { warm = 0 }
            L[i] = l + gain * rl; R[i] = r + gain * rr
        }
        w = (w + frames) % cap
    }
}

/// Shared between the HAL IO thread and the engine's source node.
/// ponytail: plain vars across threads; fine for a prototype (worst case a glitchy buffer on mode change).
final class IOState {
    var inL: Samples?, inR: Samples?, mid: Float = 1, side: Float = 1
    /// Per-tap gain: [0] = everything else, [1...] = Pipeline.apps in order.
    let gains = samples(64, 1), mixL = samples(4096), mixR = samples(4096)
    var voice: AppleVoice?   // only assigned in start(), before the IO proc exists

    /// Fade between the live sound (0, exactly what plays without us) and ours (1), so starting and stopping never cuts out.
    /// Starts at -1: the live sound plays on while the delay and the models fill up.
    var wet: Float = -1, goal: Float = 1
    private let dryL = samples(4096), dryR = samples(4096)
    static let fade = 0.25   // seconds

    func keepDry(_ frames: Int) {
        guard wet < 1 || goal < 1 else { return }
        memcpy(dryL, mixL, frames * 4); memcpy(dryR, mixR, frames * 4)
    }

    func blend(_ L: Samples, _ R: Samples, _ frames: Int, _ rate: Double) {
        guard wet < 1 || goal < 1 else { return }
        let step = Float(1 / (IOState.fade * rate))
        for i in 0..<frames {
            wet = goal > wet ? min(goal, wet + step) : max(goal, wet - step)
            let x = max(0, wet) * .pi / 2, a = sin(x), b = wet >= 1 ? 0 : cos(x)   // equal power: ours is 76 ms late, so the two don't line up
            L[i] = a * L[i] + b * dryL[i]; R[i] = a * R[i] + b * dryR[i]
        }
    }
}

func effect(_ subtype: OSType) -> AudioComponentDescription {
    AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: subtype,
                              componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
}

final class Pipeline {
    // Set these before start().
    /// Apps that get their own tap (and volume); at most 63.
    var apps: [AudioApp] = []
    /// Processes left completely alone.
    var untouched: [AudioObjectID] = []
    var surround = false, voiceIsolation = false
    var voiceReduction: Float = 12 { didSet { state.voice?.reduction = voiceReduction } }   // live

    private var taps: [AudioObjectID] = [], aggID = unknown, procID: AudioDeviceIOProcID?
    private var engine: AVAudioEngine?, scratch: AVAudioPCMBuffer?
    private let eq = AVAudioUnitEQ(numberOfBands: 5), reverb = AVAudioUnitReverb()
    private let comp = AVAudioUnitEffect(audioComponentDescription: effect(kAudioUnitSubType_DynamicsProcessor))
    private let limiter = AVAudioUnitEffect(audioComponentDescription: effect(kAudioUnitSubType_PeakLimiter))
    private let state = IOState()
    private var boost: Float = 0
    private(set) var onBuiltInSpeakers = false
    var running: Bool { procID != nil }
    var voiceUnavailable: Bool { voiceIsolation && state.voice == nil }
    /// Built-in speakers are tiny: boost is capped there. macOS also has its own speaker
    /// protection after this point, and the limiter keeps output at or below full scale.
    static let builtInBoostCap: Float = 6
    /// Level match for the HRTF stage on the flat chain (from `--measure`).
    /// ponytail: one trim for all modes; per-mode presets were matched without HRTF, so expect ~±1 dB drift.
    static let surroundTrim: Float = -2.7

    init() {
        let bands: [(AVAudioUnitEQFilterType, Float)] = [(.highPass, 100), (.lowShelf, 100), (.parametric, 250), (.parametric, 3000), (.highShelf, 9000)]
        for (b, (type, hz)) in zip(eq.bands, bands) { b.filterType = type; b.frequency = hz; b.bandwidth = hz == 3000 ? 1.5 : 1; b.bypass = false }
        reverb.loadFactoryPreset(.mediumHall)
    }

    func apply(_ p: Preset) {
        eq.bands[0].frequency = p.hpf; eq.bands[3].frequency = p.presenceHz; eq.bands[4].frequency = p.airHz
        for (b, gain) in zip(eq.bands.dropFirst(), [p.low, p.mud, p.presence, p.air]) { b.gain = gain }
        state.mid = p.mid; state.side = p.side
        for (id, value) in [(kDynamicsProcessorParam_Threshold, p.threshold), (kDynamicsProcessorParam_HeadRoom, p.headroom),
                            (kDynamicsProcessorParam_AttackTime, p.attack), (kDynamicsProcessorParam_ReleaseTime, p.release),
                            (kDynamicsProcessorParam_OverallGain, p.makeup)] {
            AudioUnitSetParameter(comp.audioUnit, id, kAudioUnitScope_Global, 0, value, 0)
        }
        reverb.wetDryMix = p.reverb
    }

    /// Volume boost in dB, applied before the peak limiter so peaks never clip.
    func setBoost(_ db: Float) {
        boost = db
        AudioUnitSetParameter(limiter.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0,
                              onBuiltInSpeakers ? min(db, Pipeline.builtInBoostCap) : db, 0)
    }

    /// False if the app has no tap of its own yet.
    func setGain(_ name: String, _ gain: Double) -> Bool {
        guard let i = apps.firstIndex(where: { $0.name == name }), i < 63 else { return false }
        state.gains[i + 1] = Float(gain)
        return true
    }

    /// src (mid/side) -> EQ -> compressor -> reverb -> limiter. Source reads from `state.inL/inR`.
    private func makeEngine(_ fmt: AVAudioFormat, _ mode: AVAudioEngineManualRenderingMode) throws -> AVAudioEngine {
        let engine = AVAudioEngine(), st = state
        try engine.enableManualRenderingMode(mode, format: fmt, maximumFrameCount: 4096)
        // Mid/side: center = dialogue, side = width. Side gain applies only above ~150 Hz
        // (one-pole split) so widening never smears the bass.
        let lpCoef = Float(1 - exp(-2 * Double.pi * 150 / fmt.sampleRate))
        // sign nil: stereo out; +1 / -1: mono left / right only (each feeds one virtual speaker).
        func source(_ f: AVAudioFormat, _ sign: Float?) -> AVAudioSourceNode {
            var lp: Float = 0
            return AVAudioSourceNode(format: f) { _, _, frames, abl in
                let out = UnsafeMutableAudioBufferListPointer(abl)
                let A = out[0].mData!.assumingMemoryBound(to: Float.self)
                let B = out.count > 1 ? out[1].mData!.assumingMemoryBound(to: Float.self) : A
                let mg = st.mid * 0.5, sg = st.side
                for i in 0..<Int(frames) {
                    guard let inL = st.inL, let inR = st.inR else { A[i] = 0; B[i] = 0; continue }
                    let l = inL[i], r = inR[i], side = (l - r) * 0.5
                    lp += lpCoef * (side - lp)
                    let m = (l + r) * mg, d = lp + (side - lp) * sg
                    if let sign { A[i] = m + sign * d } else { A[i] = m + d; B[i] = m - d }
                }
                return noErr
            }
        }
        let chain: [AVAudioNode] = [eq, comp, reverb, limiter]
        for n in chain { engine.attach(n) }
        eq.globalGain = surround ? Pipeline.surroundTrim : 0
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
        } else {
            let src = source(fmt, nil)
            engine.attach(src)
            engine.connect(src, to: eq, format: fmt)
        }
        for (a, b) in zip(chain, chain.dropFirst() + [engine.mainMixerNode]) { engine.connect(a, to: b, format: fmt) }
        try engine.start()
        return engine
    }

    /// Output level change (dB) of a preset, played offline through the whole chain on 20 s of pink-ish noise
    /// at -20 dBFS RMS (typical film/TV average level).
    func measure(_ p: Preset) throws -> Float {
        let n = 48000 * 20, fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let L = samples(n), R = samples(n)
        defer { L.deallocate(); R.deallocate() }
        var b = [Float](repeating: 0, count: 9)   // Paul Kellet economy pink filters: common, left, right
        func pink(_ o: Int) -> Float {
            let w = Float.random(in: -1...1)
            b[o] = 0.99765 * b[o] + w * 0.0990460
            b[o+1] = 0.96300 * b[o+1] + w * 0.2965164
            b[o+2] = 0.57000 * b[o+2] + w * 1.0526913
            return b[o] + b[o+1] + b[o+2] + w * 0.1848
        }
        for i in 0..<n { let c = pink(0); L[i] = c + 0.4 * pink(3); R[i] = c + 0.4 * pink(6) }   // mostly-centered stereo
        func rms(_ x: Samples) -> Float { sqrt((0..<n).reduce(0) { $0 + x[$1] * x[$1] } / Float(n)) }
        let g = 0.2 / (rms(L) + rms(R))   // -20 dBFS
        for i in 0..<n { L[i] *= g; R[i] *= g }

        apply(p)
        let engine = try makeEngine(fmt, .offline), out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        defer { engine.stop(); state.inL = nil; state.inR = nil }
        var sum = 0.0, count = 0
        for pos in stride(from: 0, to: n, by: 4096) {
            let k = min(4096, n - pos)
            state.inL = L + pos; state.inR = R + pos
            _ = try engine.renderOffline(AVAudioFrameCount(k), to: out)
            guard pos >= 48000 * 2 else { continue }   // skip 2 s settle (compressor, reverb tail)
            for c in 0..<2 { let d = out.floatChannelData![c]; for i in 0..<k { sum += Double(d[i] * d[i]) } }
            count += 2 * k
        }
        return Float(20 * log10(sqrt(sum / Double(count)) / 0.1))
    }

    func start() throws {
        stop()
        let outDev = try prop(system, kAudioHardwarePropertyDefaultOutputDevice, unknown)
        let outUID = try prop(outDev, kAudioDevicePropertyDeviceUID, "" as CFString) as String

        // 1. Tap every process except us, muting the originals so we don't hear them twice.
        // Each adjusted app gets its own tap, mixed back in with its own gain.
        // The originals play until we start reading. Not for adjusted apps: one turned down would blare meanwhile.
        var tapUUIDs: [UUID] = []
        func addTap(_ tap: CATapDescription, _ mute: CATapMuteBehavior, _ what: String) throws {
            tap.uuid = UUID(); tap.muteBehavior = mute; tap.isPrivate = true
            var id = unknown
            try check(AudioHardwareCreateProcessTap(tap, &id), what)
            taps.append(id); tapUUIDs.append(tap.uuid)
        }
        let me = ownProcessObject()
        apps = Array(apps.prefix(63))
        try addTap(CATapDescription(stereoGlobalTapButExcludeProcesses: (me == unknown ? [] : [me]) + apps.flatMap(\.objs) + untouched), .mutedWhenTapped,
                   "Create tap (allow audio recording in System Settings › Privacy)")
        for app in apps { try addTap(CATapDescription(stereoMixdownOfProcesses: app.objs), .muted, "Create tap for \(app.name)") }

        // 2. Private aggregate device: output device + taps as input.
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SoundModes",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: tapUUIDs.map { [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: $0.uuidString] },
        ]
        try check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggID), "Create aggregate device")
        let rate = try prop(aggID, kAudioDevicePropertyNominalSampleRate, 48000.0)
        // The output device's own input buffers come before the taps'. First word of an AudioBufferList = buffer count.
        let skip = Int(words(outDev, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput).first ?? 0)
        onBuiltInSpeakers = (try? prop(outDev, kAudioDevicePropertyTransportType, UInt32(0))) == kAudioDeviceTransportTypeBuiltIn
        setBoost(boost)   // re-apply with the cap for this device
        state.voice = voiceIsolation ? AppleVoice(rate: rate) : nil
        state.voice?.reduction = voiceReduction
        state.wet = -1; state.goal = 1

        // 3. Engine in realtime manual-rendering mode; we pull it from the IO proc.
        let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let engine = try makeEngine(fmt, .realtime), scratch = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        (self.engine, self.scratch) = (engine, scratch)   // scratch must outlive start(): the IO proc only holds raw pointers into it
        let st = state, render = engine.manualRenderingBlock, rendered = scratch.floatChannelData!
        let list = UnsafeMutableAudioBufferListPointer(scratch.mutableAudioBufferList)

        // 4. IO proc: tap input -> engine -> output device.
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { _, inData, _, outData, _ in
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            let outs = UnsafeMutableAudioBufferListPointer(outData)
            guard outs.count > 0, outs[0].mData != nil else { return }
            let frames = min(Int(outs[0].mDataByteSize) / (4 * max(Int(outs[0].mNumberChannels), 1)), 4096)

            // Mix the taps (in tap-list order) with per-tap gain. A tap is one interleaved buffer or one per channel.
            let mL = st.mixL, mR = st.mixR
            for i in 0..<frames { mL[i] = 0; mR[i] = 0 }
            var j = skip, t = 0
            while j < ins.count {
                let ch = max(Int(ins[j].mNumberChannels), 1), g = st.gains[min(t, 63)]
                if let p = ins[j].mData?.assumingMemoryBound(to: Float.self), g != 0 {
                    let q = ch > 1 ? p + 1 : j + 1 < ins.count ? ins[j + 1].mData?.assumingMemoryBound(to: Float.self) ?? p : p
                    for i in 0..<min(frames, Int(ins[j].mDataByteSize) / (4 * ch)) { mL[i] += p[i * ch] * g; mR[i] += q[i * ch] * g }
                }
                j += ch > 1 ? 1 : 2; t += 1
            }
            st.keepDry(frames)
            st.voice?.process(mL, mR, frames)

            st.inL = mL; st.inR = mR
            for b in list.indices { list[b].mDataByteSize = UInt32(frames * 4) }
            var err: OSStatus = noErr
            _ = render(AVAudioFrameCount(frames), list.unsafeMutablePointer, &err)
            st.inL = nil; st.inR = nil
            st.blend(rendered[0], rendered[1], frames, rate)

            var c = 0   // output channel across buffers; only the first two play
            for buf in outs {
                let ch = Int(buf.mNumberChannels)
                for k in 0..<ch {
                    if let p = buf.mData?.assumingMemoryBound(to: Float.self) {
                        for i in 0..<frames { p[i * ch + k] = c < 2 ? rendered[c][i] : 0 }
                    }
                    c += 1
                }
            }
        }, "Create IO proc")
        try check(AudioDeviceStart(aggID, procID), "Start audio")
    }

    func stop() {
        // Fade back to the live sound first. Gives up if the audio isn't moving (nothing playing, device unplugged).
        // ponytail: holds the main thread for the fade, a quarter second; move start/stop to a queue if the panel ever feels stuck.
        if procID != nil {
            state.goal = 0
            var last = Float.infinity
            while state.wet > 0, state.wet != last { last = state.wet; usleep(100_000) }
        }
        if let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p); procID = nil }
        engine?.stop(); engine = nil
        if aggID != unknown { AudioHardwareDestroyAggregateDevice(aggID); aggID = unknown }
        for t in taps { AudioHardwareDestroyProcessTap(t) }
        taps = []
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

let defaults = UserDefaults.standard

final class Model: ObservableObject {
    /// Master switch. Off bypasses every effect but keeps the settings (and per-app volumes, which aren't an effect).
    @Published var enabled = false
    @Published var mode = Mode.voice
    @Published var boost = 0             // dB, one of boostLevels
    @Published var voiceIsolation = true
    @Published var voiceReduction = defaults.object(forKey: "voiceReduction") as? Double ?? 12   // dB, 60 = max; 12 keeps the music, just well under the voice
    @Published var surround = defaults.bool(forKey: "surround")
    @Published var strength = defaults.object(forKey: "strength") as? Double ?? 1   // 0...1.5
    @Published var apps = audioApps()
    @Published var appVolumes = defaults.dictionary(forKey: "appVolumes") as? [String: Double] ?? [:]
    @Published var error: String?
    @Published var audioDenied = false
    @Published var showMore = false   // here, not @State: that is a macro the Command Line Tools can't expand
    private let pipeline = Pipeline()

    /// Above +9 the limiter starts squashing voices, even after Voice Focus has evened them out.
    static let boostLevels = [(0, "Normal"), (6, "Loud"), (9, "Louder")]
    /// Voice Focus is for talking, so music apps play as if SoundModes weren't there (unless given their own volume).
    static let musicApps: Set = ["com.spotify.client", "com.apple.Music"]

    init() {
        // Start mode: `open SoundModes.app --args voice`, else the last one used.
        let arg = CommandLine.arguments.dropFirst().first?.lowercased()
        let asked = Mode.allCases.first { arg != nil && $0.rawValue.lowercased().hasPrefix(arg!) }
        let saved = defaults.string(forKey: "mode"), fresh = saved == nil
        mode = asked ?? Mode(rawValue: saved ?? "") ?? .voice
        // Fresh installs get Loud (Voice Focus alone plays loud videos quieter) and a lowered background, so the first
        // flip of the switch does what the app promises. They start off, so macOS asks for audio permission on that flip,
        // not at launch. Older versions had boosts of 0/3/6/9/12 and no master switch: any active setting meant "on".
        // Saved right away, so all of this is only decided once.
        let old = defaults.object(forKey: "boost") as? Int ?? (fresh ? 6 : 0)
        boost = old <= 0 ? 0 : old <= 6 ? 6 : 9
        voiceIsolation = defaults.object(forKey: "voiceIsolation") as? Bool ?? fresh
        enabled = defaults.object(forKey: "enabled") as? Bool ?? (!fresh && hasEffects)
        defaults.set(boost, forKey: "boost")
        defaults.set(voiceIsolation, forKey: "voiceIsolation")
        defaults.set(enabled, forKey: "enabled")
        if asked != nil { enabled = true }

        // Rebuild on output change (AirPods connect, HDMI, etc.), and re-tap when an app starts or quits audio.
        onSystemChange(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
            if let self, self.pipeline.running { self.set(self.mode, restart: true) }
        }
        onSystemChange(kAudioHardwarePropertyProcessObjectList) { [weak self] in self?.refreshApps() }
        if needsPipeline { DispatchQueue.main.async { self.set(self.mode) } }

        // ⌃⌥V flips the switch from any app. A registered hot key needs no extra permission.
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)), key: EventHotKeyRef?
        InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
            let model = Unmanaged<Model>.fromOpaque(me!).takeUnretainedValue()   // lives as long as the app
            model.setEnabled(!model.enabled)
            return noErr
        }, 1, &pressed, Unmanaged.passUnretained(self).toOpaque(), nil)
        RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x534D_6F64, id: 1), GetApplicationEventTarget(), 0, &key)
    }

    private var hasEffects: Bool { mode != .off || boost > 0 || surround || voiceIsolation }
    private var needsPipeline: Bool { (enabled && hasEffects) || !appVolumes.isEmpty }
    private var adjustedApps: [AudioApp] { apps.filter { appVolumes[$0.name] != nil } }
    private var untouched: [AudioObjectID] {
        guard enabled, mode == .voice else { return [] }
        return apps.filter { Model.musicApps.contains($0.bundle) && appVolumes[$0.name] == nil }.flatMap(\.objs).sorted()
    }
    var boostCapped: Bool { enabled && pipeline.running && pipeline.onBuiltInSpeakers && Float(boost) > Pipeline.builtInBoostCap }
    var voiceUnavailable: Bool { pipeline.running && pipeline.voiceUnavailable }
    /// How far the background is turned down, dB. 0 = untouched, which switches the AI model off.
    var background: Double { voiceIsolation ? voiceReduction : 0 }

    /// Applies every setting, starting, restarting or stopping the audio if needed.
    func set(_ m: Mode, restart: Bool = false) {
        mode = m
        error = nil
        defaults.set(m.rawValue, forKey: "mode")
        // Denied: don't tap at all. A tap without permission is silent and mutes everything.
        if needsPipeline { audioDenied = audioCaptureDenied() }
        guard needsPipeline, !audioDenied else { pipeline.stop(); return }
        applyCurrent()
        pipeline.setBoost(enabled ? Float(boost) : 0)         // live parameter change, no dropout
        let music = untouched
        guard restart || !pipeline.running || music != pipeline.untouched else { return }
        pipeline.untouched = music
        pipeline.surround = enabled && surround
        pipeline.voiceIsolation = enabled && voiceIsolation
        pipeline.voiceReduction = Float(voiceReduction)
        apps = audioApps()
        pipeline.apps = adjustedApps
        for a in pipeline.apps { _ = pipeline.setGain(a.name, appVolumes[a.name] ?? 1) }
        do { try pipeline.start() } catch {
            pipeline.stop(); enabled = false; self.error = error.localizedDescription
        }
    }

    private func restart() { set(mode, restart: pipeline.running) }

    func setEnabled(_ on: Bool) {
        enabled = on
        defaults.set(on, forKey: "enabled")
        if on && !hasEffects { mode = .voice }   // never "on" with nothing to do
        restart()
    }

    func setBackground(_ db: Double) {
        if db > 0 {
            voiceReduction = db
            defaults.set(db, forKey: "voiceReduction")
            pipeline.voiceReduction = Float(db)
        }
        guard (db > 0) != voiceIsolation else { return }   // restarts audio, so only on crossing 0
        voiceIsolation = db > 0
        defaults.set(voiceIsolation, forKey: "voiceIsolation")
        restart()
    }

    func setSurround(_ on: Bool) {
        surround = on
        defaults.set(on, forKey: "surround")
        restart()
    }

    func setBoost(_ db: Int) {
        boost = db
        defaults.set(db, forKey: "boost")
        set(mode)   // starts/stops the pipeline if needed, otherwise just updates the gain
    }

    func setStrength(_ k: Double) {
        strength = k
        defaults.set(k, forKey: "strength")
        if pipeline.running { applyCurrent() }
    }

    /// nil resets it.
    func setAppVolume(_ name: String, _ v: Double?) {
        appVolumes[name] = v
        defaults.set(appVolumes, forKey: "appVolumes")
        if let v, pipeline.running, pipeline.setGain(name, v) { return }
        set(mode, restart: true)   // first touch: give the app its own tap
    }

    var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }
    func setLaunchAtLogin(_ on: Bool) {
        objectWillChange.send()
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
        catch { self.error = "Launch at login: \(error.localizedDescription)" }
    }

    // ponytail: any process change in an adjusted app restarts the pipeline (brief dropout);
    // fine unless an app churns helper processes constantly.
    func refreshApps() {
        apps = audioApps()
        let key = { (a: [AudioApp]) in a.map { "\($0.name)\($0.objs)" } }
        if (pipeline.running || !appVolumes.isEmpty) && (key(adjustedApps) != key(pipeline.apps) || untouched != pipeline.untouched) { set(mode, restart: true) }
    }

    /// Called whenever the panel opens, so granting access in Settings takes effect without a relaunch.
    func panelOpened() {
        refreshApps()
        if audioDenied && !audioCaptureDenied() { set(mode, restart: true) }
    }

    // Loudness trim for in-between strengths: render pink noise offline (~0.2 s) on a spare pipeline, cache by mode@%.
    private var trims: [String: Float] = [:], measuring = Set<String>()
    private let measurer = Pipeline(), measureQueue = DispatchQueue(label: "soundmodes.measure")

    private func applyCurrent() {
        let mode = enabled ? self.mode : .off, sur = enabled && surround, k = Float(strength)
        let key = "\(mode.rawValue)@\(Int((k * 100).rounded()))\(sur ? "3d" : "")"
        let raw = mode.preset.scaled(k)
        var p = raw
        if let t = trims[key] { p.makeup += t }
        else if k != 0 && k != 1 && measuring.insert(key).inserted {   // 0 is flat, 1 is the hand-matched preset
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
        pipeline.apply(p)
    }

    func quit() { pipeline.stop(); NSApp.terminate(nil) }
}

@main
struct SoundModesApp: App {
    @StateObject private var model = Model()

    init() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--voice-test") { exit(voiceTest(args[i + 1], args[i + 2]) ? 0 : 1) }   // speech.wav outdir
        if let i = args.firstIndex(of: "--screenshot") { screenshot(args[i + 1], more: args.contains("--more")); exit(0) }   // out.png: README image
        if args.contains("--measure") { measureLevels(); exit(0) }
        if args.contains("--apps") {   // debug: what the App Volume list sees
            for a in audioApps() { print(a.playing ? "▶︎" : " ", a.name, a.objs) }
            exit(0)
        }
    }

    var body: some Scene {
        MenuBarExtra("SoundModes", systemImage: model.enabled ? "waveform.badge.plus" : "waveform") { Panel(model: model) }
            .menuBarExtraStyle(.window)
    }
}

struct Panel: View {
    @ObservedObject var model: Model

    private var title: String {
        switch model.mode {
        case .voice: return "Voice Focus"
        case .off: return "SoundModes"
        default: return model.mode.rawValue
        }
    }

    private var caption: String {
        guard model.enabled else { return "Off. Press ⌃⌥V in any app to turn on" }
        let lowered = model.background > 0 && !model.voiceUnavailable
        if lowered && model.background >= 60 { return "Voices only" }
        if model.mode == .voice { return lowered ? "Music dips when someone talks" : "Voices up" }
        return lowered ? "On, music dips when someone talks" : "On"
    }

    private var backgroundWord: String {
        switch model.background {
        case ...0: return "Normal"
        case ...12: return "Softer"
        case ...30: return "Quiet"
        case ..<60: return "Faint"
        default: return "Removed"
        }
    }

    private func bind<T>(_ value: @autoclosure @escaping () -> T, _ set: @escaping (T) -> Void) -> Binding<T> { Binding(get: value, set: set) }

    private func note(_ text: String, _ color: Color = .secondary) -> some View {
        Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    /// A slider in 5% steps with its value next to it.
    @ViewBuilder private func percent(_ value: @autoclosure @escaping () -> Double, upTo max: Double, width: CGFloat, _ set: @escaping (Double) -> Void) -> some View {
        Slider(value: bind(value()) { set(($0 * 20).rounded() / 20) }, in: 0...max)
        Text("\(Int((value() * 100).rounded()))%").monospacedDigit().frame(width: width, alignment: .trailing)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.title3.weight(.semibold))
                    note(caption)
                }
                Spacer()
                Toggle(title, isOn: bind(model.enabled, model.setEnabled)).toggleStyle(.switch).labelsHidden().controlSize(.large)
                    .help("⌃⌥V in any app")
            }

            if model.audioDenied {
                VStack(alignment: .leading, spacing: 6) {
                    note("SoundModes needs permission to process your Mac's audio. Turn on SoundModes under System Audio Recording.", .primary)
                    Button("Open System Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(10)
                .background(.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
            }
            if let e = model.error { note(e, .red) }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Background")
                    Spacer()
                    Text(backgroundWord).foregroundStyle(.secondary)
                }
                Slider(value: bind(60 - model.background) { model.setBackground(60 - $0) }, in: 0...60) { Text("Background level") }
                    .labelsHidden()
                    .accessibilityValue(backgroundWord)
                    .disabled(!model.enabled)
                    .help("How far music and noise dip while someone is talking. All the way left removes them.")
                if model.voiceUnavailable { note("Lowering the background isn't available on this Mac", .orange) }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Boost")
                Picker("Boost", selection: bind(model.boost, model.setBoost)) {
                    ForEach(Model.boostLevels, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .disabled(!model.enabled)
                if model.boostCapped { note("Built-in speakers are limited to Loud") }
            }

            Divider()

            HStack {
                Button { model.showMore.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: model.showMore ? "chevron.down" : "chevron.right").font(.caption).frame(width: 12)
                        Text("More")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(model.showMore ? "Expanded" : "Collapsed")
                Spacer()
                Button("Quit", action: model.quit).buttonStyle(.plain).foregroundStyle(.secondary)
                    .keyboardShortcut("q").help("Quit SoundModes (⌘Q)")
            }

            if model.showMore { more }
        }
        .padding(16)
        .frame(width: 320)
        .onAppear(perform: model.panelOpened)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in model.panelOpened() }
    }

    @ViewBuilder private var more: some View {
        Group {
            Picker("Sound", selection: bind(model.mode) { model.set($0) }) {
                Text("Voice Focus").tag(Mode.voice)
                ForEach(Mode.allCases.filter { $0 != .voice && $0 != .off }) { Text($0.rawValue).tag($0) }
                Text("No EQ").tag(Mode.off)
            }
            LabeledContent("Strength") { HStack { percent(model.strength, upTo: 1.5, width: 40, model.setStrength) } }
                .disabled(model.mode == .off)
            Toggle("3D Surround (headphones)", isOn: bind(model.surround, model.setSurround))
        }
        .disabled(!model.enabled)

        let shown = model.apps.filter { $0.playing || model.appVolumes[$0.name] != nil }
        if !shown.isEmpty {
            Text("App Volume").font(.subheadline).foregroundStyle(.secondary)
            ForEach(shown) { app in
                let v = model.appVolumes[app.name]
                HStack {
                    Text(app.name).lineLimit(1).truncationMode(.tail).frame(width: 90, alignment: .leading)
                    percent(v ?? 1, upTo: 1, width: 44) { model.setAppVolume(app.name, $0) }
                    Button { model.setAppVolume(app.name, nil) } label: { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.borderless).help("Reset").opacity(v == nil ? 0 : 1).disabled(v == nil)
                }
            }
        }

        Toggle("Launch at Login", isOn: bind(model.launchAtLogin, model.setLaunchAtLogin))
    }
}

// MARK: - Developer checks (offline, no audio hardware)

/// `--measure`: how far each sound plays from Off. check.sh reads this.
func measureLevels() {
    let p = Pipeline()
    func db(_ preset: Preset) -> Float { (try? p.measure(preset)) ?? .nan }
    func row(_ name: String, _ level: Float, _ extra: String = "") { print(name.padding(toLength: 22, withPad: " ", startingAt: 0) + String(format: "%+.1f dB", level) + extra) }
    for m in Mode.allCases where m != .off {
        let level = db(m.preset)
        row(m.rawValue, level, String(format: "  (to match Off: makeup %+.1f)", m.preset.makeup - level))
    }
    for m in [Mode.voice, .night, .gaming] {   // half strength: how far off is linear makeup?
        var half = m.preset.scaled(0.5)
        let raw = db(half)
        half.makeup -= raw
        print("\(m.rawValue) @50%: " + String(format: "raw %+.1f dB, trimmed %+.1f dB", raw, db(half)))
    }
    p.surround = true
    row("3D Surround (flat)", db(Preset()))
    p.surround = false
    for b in [6, 9] {   // boost on the flat (Off) chain: should be ~+b dB until the limiter caps peaks
        p.setBoost(Float(b))
        row("Boost +\(b) dB", db(Preset()))
    }
}

/// Renders the real panel offscreen in a demo state (no audio is tapped) on a gradient, for the README.
@MainActor func screenshot(_ path: String, more: Bool) {
    let m = Model()
    m.enabled = true; m.mode = .voice; m.strength = 1; m.surround = false; m.boost = 6; m.appVolumes = [:]
    m.showMore = more; m.voiceIsolation = true; m.voiceReduction = 12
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

    let card = Image(decorative: panel.cgImage!, scale: CGFloat(panel.pixelsWide) / view.bounds.width)
        .clipShape(RoundedRectangle(cornerRadius: 12)).shadow(color: .black.opacity(0.45), radius: 20, y: 16).padding(90)
        .background(LinearGradient(colors: [Color(red: 0.98, green: 0.42, blue: 0.36), Color(red: 0.62, green: 0.25, blue: 0.86),
                                            Color(red: 0.17, green: 0.20, blue: 0.62)], startPoint: .topLeading, endPoint: .bottomTrailing))
    let out = ImageRenderer(content: card)
    out.scale = 2
    try! NSBitmapImageRep(cgImage: out.cgImage!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    print("Wrote \(path)")
}

/// A small movie, over three kinds of music: music / talking over loud music / music / talking over quiet music / music.
/// The voice is centred and the music isn't, so right - left is music only and 1.2 left - 0.7 right is voice only:
/// both are measured in the actual output. Writes before.wav and after.wav.
func voiceTest(_ speechPath: String, _ outDir: String) -> Bool {
    let sr = 48000.0, file = try! AVAudioFile(forReading: URL(fileURLWithPath: speechPath))
    precondition(file.processingFormat.sampleRate == sr, "speech must be 48 kHz")
    let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try! file.read(into: buf)
    let speech = Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
    let part = min(speech.count, Int(8 * sr)), n = part * 5, talk = [false, true, false, true, false]
    let level: [Float] = [1, 1, 1, 0.05, 1], late = 3 * sr   // music must be back this soon after the talking stops
    func rms(_ x: [Float]) -> Float { sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(max(x.count, 1))) + 1e-12 }
    func dB(_ a: [Float], _ b: [Float]) -> Float { 20 * log10(rms(a) / rms(b)) }
    var allOK = true
    for (k, kind) in ["chords", "drums", "melody", "removed"].enumerated() {   // removed: the chords again, at Background = Removed
        var m = (0..<n).map { i -> Float in
            let t = Double(i) / sr, chord = [[220, 261.6, 329.6], [174.6, 220, 261.6], [196, 246.9, 293.7]][Int(t / 2) % 3]
            if k == 2 { let p = (t * 3).truncatingRemainder(dividingBy: 1), f = [440, 523.3, 659.3, 587.3, 392, 493.9][Int(t * 3) % 6]
                return Float(exp(-3 * p) * (sin(2 * .pi * f * t) + 0.5 * sin(4 * .pi * f * t))) }
            var x = 0.0
            for f in chord { for h in 1...5 { x += sin(2 * .pi * f * Double(h) * t) / Double(h) } }
            if k == 1 { x += Double.random(in: -1...1) * 6 * exp(-20 * (t * 2).truncatingRemainder(dividingBy: 1)) }
            return Float(x)
        }
        let g = rms(Array(speech[0..<part])) / rms(m)
        for i in 0..<n { m[i] *= g * level[i / part] }
        var L = (0..<n).map { (talk[$0 / part] ? speech[$0 % part] : 0) + 0.7 * m[$0] }
        var R = (0..<n).map { (talk[$0 / part] ? speech[$0 % part] : 0) + 1.2 * m[$0] }
        let L0 = L, R0 = R
        guard let v = AppleVoice(rate: sr, live: false) else { print("FAIL: Apple's voice isolation didn't start"); return false }
        if kind == "removed" {
            v.reduction = 60
            if !v.usesDeep { print("FAIL: DPDFNet didn't load"); return false }
        }
        let d = Int((v.latency * sr).rounded()), t0 = Date()
        L.withUnsafeMutableBufferPointer { l in R.withUnsafeMutableBufferPointer { r in
            for p in stride(from: 0, to: n, by: 512) { v.process(l.baseAddress! + p, r.baseAddress! + p, min(512, n - p)) }
        }}
        let load = Date().timeIntervalSince(t0) / (Double(n) / sr)
        var line = kind.padding(toLength: 7, withPad: " ", startingAt: 0), ok = true
        for p in 0..<5 {
            let span = (p * part + Int(late))..<((p + 1) * part - d)
            let music = dB(span.map { R[$0 + d] - L[$0 + d] }, span.map { R0[$0] - L0[$0] })
            line += String(format: talk[p] ? " | talking %+.1f" : " | music %+.1f", music)
            switch p {
            case _ where kind == "removed": ok = ok && music < [-15, -8, -15, 0, -15][p] && (p != 1 || music > -16)   // a trace under words (hard zero gives -18), next to nothing without them
            case 1: ok = ok && music < -8
            case 3: ok = ok && music > -3
            default: ok = ok && abs(music) < 2.5   // allows one false dip of about a second (an abrupt chord change can sound like a voice)
            }
            if talk[p] {
                let voice = dB(span.map { 1.2 * L[$0 + d] - 0.7 * R[$0 + d] }, span.map { 1.2 * L0[$0] - 0.7 * R0[$0] })
                line += String(format: " (voice %+.1f)", voice)
                ok = ok && abs(voice) < 1.5
                if p == 1, kind != "removed" {   // music must be down by the first word, not after it
                    let word = part + speech.firstIndex { abs($0) > 0.02 }!, span = (word + Int(0.15 * sr))..<(word + Int(0.35 * sr))
                    let first = dB(span.map { R[$0 + d] - L[$0 + d] }, span.map { R0[$0] - L0[$0] })
                    line += String(format: " (first word %+.1f)", first)
                    ok = ok && first < -5
                }
            }
        }
        print((ok ? "OK    " : "FAIL  ") + line + String(format: " dB | delay %.0f ms, load %.1f%%", v.latency * 1000, load * 100) + (kind == "removed" ? ", DPDFNet" : ""))
        allOK = allOK && ok
        for (name, a, b) in [("before", L0, R0), ("after", L, R)] where k == 0 {
            let f = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!, out = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(n))!
            out.frameLength = AVAudioFrameCount(n)
            for i in 0..<n { out.floatChannelData![0][i] = a[i] * 0.5; out.floatChannelData![1][i] = b[i] * 0.5 }
            try! AVAudioFile(forWriting: URL(fileURLWithPath: outDir).appendingPathComponent(name + ".wav"), settings: f.settings).write(from: out)
        }
    }
    return fadeTest() && allOK
}

/// Starting and stopping: the level must hold through both fades, and end on exactly our sound, then exactly the live one.
func fadeTest() -> Bool {
    let st = IOState(), n = 480, L = samples(n), R = samples(n)
    var worst: Float = 0, ends = [Float]()
    for block in 0..<200 {   // 1 s on (half of it filling up and fading), then 1 s off
        if block == 100 { ends.append(st.wet); st.goal = 0 }
        for i in 0..<n { st.mixL[i] = .random(in: -1...1); st.mixR[i] = st.mixL[i]; L[i] = .random(in: -1...1); R[i] = L[i] }
        let ours = L[n - 1]
        st.keepDry(n); st.blend(L, R, n, 48000)
        if block == 99 { ends.append(abs(L[n - 1] - ours)) }
        if block == 199 { ends.append(abs(L[n - 1] - st.mixL[n - 1])) }
        worst = max(worst, abs(10 * log10((0..<n).reduce(0) { $0 + L[$1] * L[$1] } / Float(n) * 3)))
    }
    let ok = worst < 1.5 && ends[0] < 1e-3 && ends[1] == 1 && ends[2] < 1e-3 && st.wet == 0
    print((ok ? "OK    " : "FAIL  ") + String(format: "switching on and off: level stays within %.1f dB, no gap", worst))
    return ok
}
