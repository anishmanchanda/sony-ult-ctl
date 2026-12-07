// Background Music mode for any headphones (MVP), modelled on Sony XM6's
// Listening mode > Background Music (My room / Living room / Cafe).
//
// Captures all system audio with a Core Audio process tap (macOS 14.2+, no
// BlackHole), mutes the original, runs crossfeed + small-room reverb + "distant
// speaker" EQ, and plays the result on the current output device.
//
// `SonyBGM --selftest` runs the DSP offline and asserts it behaves.

import Cocoa
import CoreAudio
import SwiftUI

// ── Tuning knobs (by ear; Sony doesn't publish theirs) ────────────
// Reviews (SoundGuys, Dec 2025): music sounds like speakers across the room;
// My room = nearby, Living room = wider, Cafe = widest and most distant.
// So distance = less direct sound + more room; width = decorrelated L/R room.

struct Preset {
    let name: String
    let dry: Float            // direct-sound level; lower = further away
    var early: Float = 0      // early-reflection level (the "room size" cue, no echo)
    var erScale: Float = 1    // stretches reflection times: small room 0.4 … cafe 1.0
    let crossfeed: Float      // 0…1, opposite-channel blend
    let roomSize: Float       // comb feedback, 0.70 small … 0.90 big
    let damp: Float           // 0…1, high-frequency loss in the tail
    let wet: Float            // reverb level
    let preDelayMs: Float
    let shelfHz: Float, shelfDb: Float   // treble roll-off
    let highPassHz: Float                // bass roll-off (small speakers)
    var width: Float = 1                 // stereo width (side gain); >1 = wider
    var roomFromSide: Float = 0          // 0 = room fed by everything, 1 = only by side (ambience), keeps dialogue dry
    var bassDb: Float = 0                // low-shelf boost at 120 Hz
}

let presets: [Preset] = [
    Preset(name: "Off",         dry: 1,    crossfeed: 0,    roomSize: 0,    damp: 0,    wet: 0,    preDelayMs: 0,  shelfHz: 6000, shelfDb: 0,  highPassHz: 0),
    // Kuulokenurkka: it "muffles the audio content so that it plays calmly as
    // if in the background" — so mostly treble roll-off, only a hint of room.
    Preset(name: "My room",     dry: 0.90, early: 0.25, erScale: 0.4, crossfeed: 0.20, roomSize: 0.65, damp: 0.60, wet: 0.10, preDelayMs: 3,  shelfHz: 5000, shelfDb: -4, highPassHz: 40),
    Preset(name: "Living room", dry: 0.75, early: 0.35, erScale: 0.7, crossfeed: 0.25, roomSize: 0.72, damp: 0.65, wet: 0.18, preDelayMs: 6,  shelfHz: 4000, shelfDb: -6, highPassHz: 70),
    Preset(name: "Cafe",        dry: 0.55, early: 0.45, erScale: 1.0, crossfeed: 0.30, roomSize: 0.80, damp: 0.70, wet: 0.30, preDelayMs: 12, shelfHz: 3500, shelfDb: -8, highPassHz: 100),
    // Cinema (Sony: "360 Reality Audio Upmix"): upmix-style. The centre
    // (dialogue) stays dry and clear; only side content (ambience, score,
    // effects) is widened and sent into a big room; extra bass for impact.
    Preset(name: "Cinema",      dry: 0.62, early: 0.30, erScale: 1.2, crossfeed: 0, roomSize: 0.82, damp: 0.40, wet: 0.35, preDelayMs: 20, shelfHz: 8000, shelfDb: 1, highPassHz: 0, width: 1.6, roomFromSide: 0.85, bassDb: 3),
]

// ── DSP (no allocation after init; runs on the audio thread) ──────

struct Biquad {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var z1: Float = 0, z2: Float = 0
    mutating func run(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
    mutating func set(b0: Float, b1: Float, b2: Float, a0: Float, a1: Float, a2: Float) {
        self.b0 = b0 / a0; self.b1 = b1 / a0; self.b2 = b2 / a0
        self.a1 = a1 / a0; self.a2 = a2 / a0
    }
    mutating func highShelf(_ f: Float, _ db: Float, _ fs: Float) {    // RBJ cookbook, S = 1
        let A = powf(10, db / 40), w = 2 * Float.pi * f / fs
        let c = cosf(w), al = sinf(w) / 2 * sqrtf(2), sA = 2 * sqrtf(A) * al
        set(b0: A * ((A + 1) + (A - 1) * c + sA), b1: -2 * A * ((A - 1) + (A + 1) * c),
            b2: A * ((A + 1) + (A - 1) * c - sA), a0: (A + 1) - (A - 1) * c + sA,
            a1: 2 * ((A - 1) - (A + 1) * c), a2: (A + 1) - (A - 1) * c - sA)
    }
    mutating func lowShelf(_ f: Float, _ db: Float, _ fs: Float) {     // RBJ cookbook, S = 1
        let A = powf(10, db / 40), w = 2 * Float.pi * f / fs
        let c = cosf(w), al = sinf(w) / 2 * sqrtf(2), sA = 2 * sqrtf(A) * al
        set(b0: A * ((A + 1) - (A - 1) * c + sA), b1: 2 * A * ((A - 1) - (A + 1) * c),
            b2: A * ((A + 1) - (A - 1) * c - sA), a0: (A + 1) + (A - 1) * c + sA,
            a1: -2 * ((A - 1) + (A + 1) * c), a2: (A + 1) + (A - 1) * c - sA)
    }
    mutating func highPass(_ f: Float, _ fs: Float) {                 // RBJ, Q = 0.707
        guard f > 0 else { set(b0: 1, b1: 0, b2: 0, a0: 1, a1: 0, a2: 0); return }
        let w = 2 * Float.pi * f / fs, c = cosf(w), al = sinf(w) / (2 * 0.7071)
        set(b0: (1 + c) / 2, b1: -(1 + c), b2: (1 + c) / 2, a0: 1 + al, a1: -2 * c, a2: 1 - al)
    }
}

/// Fixed-length circular buffer, allocated once.
final class Ring {
    let n: Int; let p: UnsafeMutablePointer<Float>; var i = 0
    init(_ n: Int) { self.n = max(n, 1); p = .allocate(capacity: self.n); p.initialize(repeating: 0, count: self.n) }
    func clear() { p.update(repeating: 0, count: n) }
}

/// Freeverb-style comb + all-pass reverb, one per ear (stereo spread).
final class Tank {
    let combs: [Ring], aps: [Ring], diff: [Ring]; var filt: [Float]
    init(fs: Float, spread: Int) {
        let k = fs / 44100
        // Input diffusers smear transients before the combs, so the tail
        // starts dense instead of as audible repeats (flutter echo).
        diff = [142, 107, 379, 277].map { Ring(Int(Float($0 + spread / 2) * k)) }
        // Full Freeverb set: 8 combs + 4 all-passes. Fewer reads as discrete echoes.
        combs = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617].map { Ring(Int(Float($0 + spread) * k)) }
        aps = [556, 441, 341, 225].map { Ring(Int(Float($0 + spread) * k)) }
        filt = [Float](repeating: 0, count: 8)
    }
    func run(_ x0: Float, fb: Float, damp: Float) -> Float {
        var x = x0
        for d in diff {                                   // Schroeder all-pass, g = 0.7
            let o = d.p[d.i], v = x + 0.7 * o
            d.p[d.i] = v; x = o - 0.7 * v
            d.i += 1; if d.i == d.n { d.i = 0 }
        }
        var s: Float = 0
        for (j, c) in combs.enumerated() {
            let o = c.p[c.i]
            filt[j] = o * (1 - damp) + filt[j] * damp
            c.p[c.i] = x + filt[j] * fb
            c.i += 1; if c.i == c.n { c.i = 0 }
            s += o
        }
        for a in aps {
            let o = a.p[a.i]
            a.p[a.i] = s + o * 0.5
            s = o - s
            a.i += 1; if a.i == a.n { a.i = 0 }
        }
        return s
    }
    func clear() { combs.forEach { $0.clear() }; aps.forEach { $0.clear() }; diff.forEach { $0.clear() }; for j in filt.indices { filt[j] = 0 } }
}

final class DSP {
    let fs: Float
    private var cur = -1
    private var p = presets[0]
    private var lpA: Float, lpL: Float = 0, lpR: Float = 0
    private let xL: Ring, xR: Ring, pre: Ring
    private var preLen = 1
    private let tL: Tank, tR: Tank
    private var shL = Biquad(), shR = Biquad(), hpL = Biquad(), hpR = Biquad()
    private var lsL = Biquad(), lsR = Biquad()
    // Early reflections: 8 irregular taps per ear (ms at erScale 1), so they
    // never line up into a pattern you hear as an echo.
    private let erMsL: [Float] = [7.1, 11.3, 16.9, 23.5, 29.8, 37.2, 44.6, 53.1]
    private let erMsR: [Float] = [8.3, 13.7, 19.1, 25.9, 33.4, 40.8, 48.2, 57.5]
    private let erGain: [Float] = [0.70, 0.62, 0.55, 0.47, 0.40, 0.32, 0.24, 0.17]
    private let er: Ring
    private var erTL = [Int](repeating: 1, count: 8), erTR = [Int](repeating: 1, count: 8)

    init(fs: Float) {
        self.fs = fs
        lpA = 1 - expf(-2 * Float.pi * 700 / fs)      // crossfeed low-pass, 700 Hz
        let d = max(1, Int(0.0003 * fs))               // 0.3 ms interaural delay
        xL = Ring(d); xR = Ring(d)
        pre = Ring(Int(0.05 * fs))                     // up to 50 ms pre-delay
        tL = Tank(fs: fs, spread: 0); tR = Tank(fs: fs, spread: 23)
        er = Ring(Int(0.07 * fs))                      // up to 70 ms of reflections
    }

    /// Called from the audio thread when the preset index changes. No allocation.
    private func load(_ idx: Int) {
        cur = idx; p = presets[idx]
        preLen = max(1, min(pre.n, Int(p.preDelayMs / 1000 * fs)))
        shL.highShelf(p.shelfHz, p.shelfDb, fs); shR = shL
        hpL.highPass(p.highPassHz, fs); hpR = hpL
        lsL.lowShelf(120, p.bassDb, fs); lsR = lsL
        for k in 0..<8 {
            erTL[k] = max(1, min(er.n - 1, Int(erMsL[k] * p.erScale / 1000 * fs)))
            erTR[k] = max(1, min(er.n - 1, Int(erMsR[k] * p.erScale / 1000 * fs)))
        }
        tL.clear(); tR.clear(); pre.clear(); xL.clear(); xR.clear(); er.clear()
    }

    func process(_ l: Float, _ r: Float, preset idx: Int) -> (Float, Float) {
        if idx != cur { load(idx) }
        if idx == 0 { return (l, r) }

        // 1. Crossfeed: low-passed, slightly delayed opposite channel.
        lpL += lpA * (l - lpL); lpR += lpA * (r - lpR)
        let dL = xL.p[xL.i], dR = xR.p[xR.i]
        xL.p[xL.i] = lpL; xR.p[xR.i] = lpR
        xL.i = (xL.i + 1) % xL.n; xR.i = (xR.i + 1) % xR.n
        let g = p.dry / (1 + p.crossfeed)
        var oL = (l + p.crossfeed * dR) * g
        var oR = (r + p.crossfeed * dL) * g
        if p.width != 1 {                              // mid/side widening
            let m = (oL + oR) * 0.5, s = (oL - oR) * 0.5 * p.width
            oL = m + s; oR = m - s
        }

        // Room feed: everything, or (Cinema) mostly the side signal, so
        // centred dialogue never gets smeared by the room.
        let mono = (l + r) * 0.5 * (1 - p.roomFromSide) + (l - r) * 0.75 * p.roomFromSide

        // 2. Early reflections: different tap times per ear = width + distance.
        if p.early > 0 {
            er.p[er.i] = mono
            var eL: Float = 0, eR: Float = 0
            for k in 0..<8 {
                eL += erGain[k] * er.p[(er.i - erTL[k] + er.n) % er.n]
                eR += erGain[k] * er.p[(er.i - erTR[k] + er.n) % er.n]
            }
            er.i = (er.i + 1) % er.n
            oL += p.early * eL * 0.3; oR += p.early * eR * 0.3
        }

        // 3. Late room: pre-delayed mono feed into two decorrelated tanks.
        let w = pre.i, rd = (w - preLen + pre.n) % pre.n
        let delayed = pre.p[rd]; pre.p[w] = mono; pre.i = (w + 1) % pre.n
        let inGain: Float = 0.015                     // Freeverb's fixed gain for 8 combs
        oL += p.wet * 3 * tL.run(delayed * inGain, fb: p.roomSize, damp: p.damp)
        oR += p.wet * 3 * tR.run(delayed * inGain, fb: p.roomSize, damp: p.damp)

        // 3. Distant-speaker EQ.
        oL = hpL.run(shL.run(oL)); oR = hpR.run(shR.run(oR))
        if p.bassDb != 0 { oL = lsL.run(oL); oR = lsR.run(oR) }
        return (max(-1, min(1, oL)), max(-1, min(1, oR)))
    }
}

// ── Core Audio helpers ────────────────────────────────────────────

func getProp<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ def: T,
                qualifier: UnsafeRawPointer? = nil, qSize: UInt32 = 0) -> (OSStatus, T) {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var v = def; var size = UInt32(MemoryLayout<T>.size)
    let st = AudioObjectGetPropertyData(obj, &addr, qSize, qualifier, &size, &v)
    return (st, v)
}

func deviceUID(_ dev: AudioObjectID) -> String? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var uid: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &uid) == 0, let u = uid else { return nil }
    return u.takeRetainedValue() as String
}

func deviceName(_ dev: AudioObjectID) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var n: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &n) == 0, let s = n else { return "?" }
    return s.takeRetainedValue() as String
}

// ── Log (main thread only) ────────────────────────────────────────

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SonyBGM.log")
func log(_ s: String) {
    let line = "\(Date()) \(s)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: logURL, atomically: true, encoding: .utf8) }
}

// ── Engine: tap → aggregate device → IOProc → DSP → output ────────

final class Engine {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var agg = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var dsp: DSP?
    // Shared with the audio thread. ponytail: plain Int/Float races are benign
    // here (one writer each); move to atomics if this grows.
    var preset = 0
    var rmsIn: Float = 0, rmsOut: Float = 0, callbacks = 0
    private(set) var running = false
    private(set) var outputName = ""

    func start() -> String? {
        stop()
        let (s1, out) = getProp(AudioObjectID(kAudioObjectSystemObject),
                                kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
        guard s1 == 0, out != 0, let outUID = deviceUID(out) else { return "no default output device" }
        outputName = deviceName(out)

        // Exclude ourselves so our processed output isn't tapped (and muted) again.
        var pid = getpid()
        let (_, me) = getProp(AudioObjectID(kAudioObjectSystemObject),
                              kAudioHardwarePropertyTranslatePIDToProcessObject, AudioObjectID(0),
                              qualifier: &pid, qSize: UInt32(MemoryLayout<pid_t>.size))
        let excl: [AudioObjectID] = me != 0 ? [me] : []

        let td = CATapDescription(stereoGlobalTapButExcludeProcesses: excl)
        td.uuid = UUID()
        td.muteBehavior = .mutedWhenTapped
        td.isPrivate = true
        td.name = "SonyBGM tap"
        var st = AudioHardwareCreateProcessTap(td, &tap)
        guard st == 0 else { return "create tap failed (\(st))" }

        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SonyBGM",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: td.uuid.uuidString]],
        ]
        st = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg)
        guard st == 0 else { stop(); return "create aggregate failed (\(st))" }

        let (_, sr) = getProp(agg, kAudioDevicePropertyNominalSampleRate, Float64(48000))
        let (_, tf) = getProp(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        log("output=\(outputName) rate=\(sr) tapFormat rate=\(tf.mSampleRate) ch=\(tf.mChannelsPerFrame) flags=\(tf.mFormatFlags) bits=\(tf.mBitsPerChannel)")
        let dsp = DSP(fs: Float(sr)); self.dsp = dsp

        st = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { [unowned self] _, inData, _, outData, _ in
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            let outs = UnsafeMutableAudioBufferListPointer(outData)
            guard let ob = outs.first, let od = ob.mData?.assumingMemoryBound(to: Float.self) else { return }
            let och = Int(ob.mNumberChannels)
            let frames = Int(ob.mDataByteSize) / (MemoryLayout<Float>.size * max(och, 1))
            // Input: interleaved stereo in one buffer, or one buffer per channel.
            var iL: UnsafeMutablePointer<Float>?, iR: UnsafeMutablePointer<Float>?, istride = 1
            if let b = ins.first, let d = b.mData?.assumingMemoryBound(to: Float.self) {
                if b.mNumberChannels >= 2 { iL = d; iR = d + 1; istride = Int(b.mNumberChannels) }
                else { iL = d; iR = ins.count > 1 ? ins[1].mData?.assumingMemoryBound(to: Float.self) : d }
            }
            // Second output channel: same buffer (interleaved) or next buffer.
            let oR: UnsafeMutablePointer<Float>? = och >= 2 ? od + 1
                : (outs.count > 1 ? outs[1].mData?.assumingMemoryBound(to: Float.self) : nil)
            let ostride = max(och, 1)
            let p = self.preset
            var si: Float = 0, so: Float = 0
            for f in 0..<frames {
                let l = iL?[f * istride] ?? 0, r = iR?[f * istride] ?? 0
                let (yl, yr) = dsp.process(l, r, preset: p)
                od[f * ostride] = yl
                if och >= 2 { od[f * ostride + 1] = yr; for c in 2..<och { od[f * ostride + c] = 0 } }
                else { oR?[f] = yr }
                si += l * l; so += yl * yl
            }
            if frames > 0 { self.rmsIn = sqrtf(si / Float(frames)); self.rmsOut = sqrtf(so / Float(frames)) }
            self.callbacks += 1
        }
        guard st == 0, let proc else { stop(); return "create IOProc failed (\(st))" }
        st = AudioDeviceStart(agg, proc)
        guard st == 0 else { stop(); return "start failed (\(st))" }
        running = true
        return nil
    }

    /// Tears everything down; system audio un-mutes as soon as the tap is gone.
    func stop() {
        if agg != kAudioObjectUnknown, let p = proc { AudioDeviceStop(agg, p); AudioDeviceDestroyIOProcID(agg, p) }
        proc = nil
        if agg != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(agg); agg = AudioObjectID(kAudioObjectUnknown) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap); tap = AudioObjectID(kAudioObjectUnknown) }
        running = false
    }
}

// ── Menu bar UI ───────────────────────────────────────────────────

enum Mode { case standard, background, cinema }

final class UIModel: ObservableObject {
    @Published var mode: Mode = .standard
    @Published var distance = 3            // 1 My room, 2 Living room, 3 Cafe
    @Published var status = "Off"
    @Published var isError = false
    var apply: (() -> Void)?
    var quit: (() -> Void)?
    /// Index into `presets`.
    var preset: Int { switch mode { case .standard: 0; case .background: distance; case .cinema: 4 } }
}

struct ModeRow: View {
    let icon: String, title: String, subtitle: String, on: Bool, tap: () -> Void
    var body: some View {
        Button(action: tap) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(on ? Color.white : Color.primary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(on ? Color.accentColor : Color.primary.opacity(0.1)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13))
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.primary.opacity(0.08) : .clear))
        }
        .buttonStyle(.plain)
    }
}

/// Grouped card, like macOS Control Center / BetterDisplay sections.
struct Card<C: View>: View {
    @ViewBuilder let content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 2) { content }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
    }
}

struct Panel: View {
    @ObservedObject var m: UIModel
    func set(_ mode: Mode) { m.mode = mode; m.apply?() }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Listening Mode").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 6)
            Card {
                ModeRow(icon: "waveform", title: "Standard", subtitle: "No processing",
                        on: m.mode == .standard) { set(.standard) }
                ModeRow(icon: "cup.and.saucer.fill", title: "Background Music",
                        subtitle: "Distant, like speakers across a room",
                        on: m.mode == .background) { set(.background) }
                ModeRow(icon: "film.fill", title: "Cinema", subtitle: "Wide, theatre-like space",
                        on: m.mode == .cinema) { set(.cinema) }
            }
            Card {
                Text("Distance").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.top, 4)
                HStack(spacing: 4) {
                    ForEach([(1, "My room", "house"), (2, "Living room", "sofa"), (3, "Cafe", "cup.and.saucer")], id: \.0) { tag, name, icon in
                        let on = m.distance == tag
                        Button { m.distance = tag; m.apply?() } label: {
                            VStack(spacing: 3) {
                                Image(systemName: icon).font(.system(size: 12, weight: .medium))
                                Text(name).font(.system(size: 11))
                            }
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8).fill(on ? Color.accentColor : Color.primary.opacity(0.06)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 4).padding(.bottom, 4)
            }
            .disabled(m.mode != .background)
            .opacity(m.mode == .background ? 1 : 0.45)
            HStack(spacing: 8) {
                Image(systemName: m.isError ? "exclamationmark.triangle.fill" : "headphones")
                    .foregroundStyle(m.isError ? Color.orange : Color.secondary)
                Text(m.status).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button { m.quit?() } label: {
                    Image(systemName: "power").font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.1)))
                }
                .buttonStyle(.plain).help("Quit")
            }
            .padding(.horizontal, 6)
        }
        .padding(12)
        .frame(width: 300)
    }
}

final class App: NSObject, NSApplicationDelegate {
    let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let engine = Engine()
    let ui = UIModel()

    func applicationDidFinishLaunching(_ n: Notification) {
        let m = NSMenu()
        let row = NSMenuItem()
        let host = NSHostingView(rootView: Panel(m: ui))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        row.view = host
        m.addItem(row)
        si.menu = m
        ui.apply = { [weak self] in self.map { $0.select($0.ui.preset) } }
        ui.quit = { quitNow() }
        // `--preset N` starts in that preset (for testing without the menu).
        let a = CommandLine.arguments
        if let k = a.firstIndex(of: "--preset"), k + 1 < a.count, let n = Int(a[k + 1]), presets.indices.contains(n) {
            ui.mode = n == 0 ? .standard : n == 4 ? .cinema : .background
            if (1...3).contains(n) { ui.distance = n }
        }
        select(ui.preset)
        // Log levels so a silent tap (missing permission) is visible.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let e = self?.engine, e.running else { return }
            log(String(format: "preset=%@ in=%.4f out=%.4f cb=%d", presets[e.preset].name, e.rmsIn, e.rmsOut, e.callbacks))
        }
        for s in [SIGINT, SIGTERM, SIGHUP] { signal(s) { _ in quitNow() } }
    }

    func select(_ i: Int) {
        if i == 0 {
            engine.stop()                       // Standard = untouched system audio
        } else if !engine.running {
            if let err = engine.start() {
                log("ERROR \(err)")
                ui.status = "Couldn't start: \(err)"; ui.isError = true; ui.mode = .standard
                setIcon(0); return
            }
        }
        engine.preset = i
        ui.isError = false
        ui.status = i == 0 ? "Off" : "\(presets[i].name) · \(engine.outputName)"
        setIcon(i)
        log("selected \(presets[i].name)")
    }

    private func setIcon(_ i: Int) {
        let sym = i == 0 ? "waveform" : i == 4 ? "film.fill" : "cup.and.saucer.fill"
        let img = NSImage(systemSymbolName: sym, accessibilityDescription: presets[i].name)
        img?.isTemplate = true
        si.button?.image = img
        si.button?.title = ""
    }
}

func quitNow() { app?.engine.stop(); exit(0) }
var app: App?

// ── Self-test: DSP must be bounded, finite, reverberant, transparent when Off ──

func selftest() -> Int32 {
    let fs: Float = 48000, n = Int(fs)               // 1 s
    for (i, p) in presets.enumerated() {
        let d = DSP(fs: fs)
        var peak: Float = 0, tail: Float = 0, offBleed: Float = 0
        for f in 0..<n {
            let x: Float = f == 0 ? 1 : 0             // impulse, left only
            let (l, r) = d.process(x, 0, preset: i)
            precondition(l.isFinite && r.isFinite, "\(p.name): NaN/inf")
            peak = max(peak, abs(l), abs(r))
            if f > Int(0.08 * fs) { tail = max(tail, abs(l), abs(r)) }
            if i == 0 && f > 0 { offBleed = max(offBleed, abs(l), abs(r)) }
            if i == 0 && f == 0 { precondition(l == 1 && r == 0, "Off must pass through") }
        }
        // Sine at 0.5 FS for 1 s must stay within [-1, 1].
        let d2 = DSP(fs: fs); var sPeak: Float = 0
        for f in 0..<n { let s = 0.5 * sinf(2 * .pi * 440 * Float(f) / fs); let (l, r) = d2.process(s, s, preset: i); sPeak = max(sPeak, abs(l), abs(r)) }
        precondition(peak <= 1 && sPeak <= 1, "\(p.name): exceeds full scale")
        if i == 0 { precondition(offBleed == 0, "Off leaks") }
        else if p.wet > 0 { precondition(tail > 1e-4, "\(p.name): no reverb tail") }
        print(String(format: "%-12@ impulsePeak=%.3f tail(>80ms)=%.5f sinePeak=%.3f", p.name as NSString, peak, tail, sPeak))
    }
    print("selftest OK")
    return 0
}

if CommandLine.arguments.contains("--selftest") { exit(selftest()) }
// `--snapshot out.png` renders the menu panel (Background Music, Cafe) to a PNG.
if let k = CommandLine.arguments.firstIndex(of: "--snapshot"), k + 1 < CommandLine.arguments.count {
    MainActor.assumeIsolated {
        let m = UIModel(); m.mode = .background; m.distance = 3; m.status = "Cafe · ULT WEAR"
        let r = ImageRenderer(content: Panel(m: m).background(Color(white: 0.16)).environment(\.colorScheme, .dark))
        r.scale = 2
        if let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[k + 1]))
        }
    }
    exit(0)
}
let nsapp = NSApplication.shared
nsapp.setActivationPolicy(.accessory)
app = App()
nsapp.delegate = app
nsapp.run()
