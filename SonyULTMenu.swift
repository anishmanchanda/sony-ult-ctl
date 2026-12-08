import Cocoa
import IOBluetooth
import SwiftUI
import CoreAudio

// ── Configuration ──────────────────────────────────────────────────

private let kDeviceMAC  = "88-92-CC-08-7B-89"
private let kChannel: UInt8 = 18
private let kPollSec: TimeInterval = 5
private let kRefreshSec: TimeInterval = 10

// ── Sony V2 framing ───────────────────────────────────────────────

private let SOF: UInt8 = 0x3E, SEOF: UInt8 = 0x3C, SESC: UInt8 = 0x3D
private let MDR: UInt8 = 0x0C, ACK: UInt8 = 0x01

private func chk(_ d: [UInt8]) -> UInt8 {
    UInt8(truncatingIfNeeded: d.reduce(0) { $0 &+ Int($1) })
}

private func esc(_ d: [UInt8]) -> [UInt8] {
    var o: [UInt8] = []
    for b in d {
        if b == SOF || b == SEOF || b == SESC { o.append(SESC); o.append(b & 0xEF) }
        else { o.append(b) }
    }
    return o
}

private func unesc(_ d: [UInt8]) -> [UInt8] {
    var o: [UInt8] = []; var i = 0
    while i < d.count {
        if d[i] == SESC && i + 1 < d.count { o.append(d[i+1] | 0x10); i += 2 }
        else { o.append(d[i]); i += 1 }
    }
    return o
}

private func buildPkt(_ dt: UInt8, _ sq: UInt8, _ pl: [UInt8]) -> Data {
    let len = UInt32(pl.count)
    var inner: [UInt8] = [
        dt, sq,
        UInt8(len >> 24 & 0xFF), UInt8(len >> 16 & 0xFF),
        UInt8(len >> 8 & 0xFF),  UInt8(len & 0xFF),
    ]
    inner += pl
    inner.append(chk(inner))
    return Data([SOF] + esc(inner) + [SEOF])
}

struct Pkt { let type: UInt8, seq: UInt8, payload: [UInt8] }

private func extract(_ buf: inout [UInt8]) -> [Pkt] {
    var pkts: [Pkt] = []
    while true {
        guard let s = buf.firstIndex(of: SOF) else { buf.removeAll(); break }
        guard let e = buf[(s+1)...].firstIndex(of: SEOF) else {
            buf.removeSubrange(..<s); break
        }
        let inner = unesc(Array(buf[(s+1)..<e]))
        buf.removeSubrange(...e)
        guard inner.count >= 7 else { continue }
        let plen = Int(inner[2]) << 24 | Int(inner[3]) << 16
                 | Int(inner[4]) << 8  | Int(inner[5])
        guard 6 + plen < inner.count else { continue }
        let pay = Array(inner[6 ..< 6+plen])
        if inner[6+plen] == chk(Array(inner[0 ..< 6+plen])) {
            pkts.append(Pkt(type: inner[0], seq: inner[1], payload: pay))
        }
    }
    return pkts
}

// ── RFCOMM controller ─────────────────────────────────────────────

struct ANCState { let enabled: Bool, ambient: Bool, voiceFocus: Bool, level: Int }
struct ULTState { let mode: Int }
struct BatState { let level: Int, charging: Bool }

class Controller: NSObject {
    private var ch: IOBluetoothRFCOMMChannel?
    private var rxBuf: [UInt8] = []
    private var rxPkts: [Pkt] = []
    private var up = false
    private var seq: UInt8 = 0

    /// Called for every packet the headphones send, solicited or not.
    var onPacket: ((Pkt) -> Void)?

    func connect() -> Bool {
        guard let dev = IOBluetoothDevice(addressString: kDeviceMAC) else { return false }
        var rfch: IOBluetoothRFCOMMChannel?
        let r = dev.openRFCOMMChannelSync(&rfch, withChannelID: kChannel, delegate: self)
        guard r == 0 else { return false }
        pump(3) { self.up }
        guard up else { return false }
        ch = rfch
        _ = send([0x00, 0x00])
        return true
    }

    func close() { ch?.close(); ch = nil; up = false }

    private func write(_ d: Data) {
        _ = d.withUnsafeBytes { ptr in
            ch?.writeSync(UnsafeMutableRawPointer(mutating: ptr.baseAddress!),
                          length: UInt16(d.count))
        }
    }

    private func ack(_ receivedSeq: UInt8) { write(buildPkt(ACK, 1 - receivedSeq, [])) }

    /// Send without waiting. SET commands answer with a transport ACK (handled
    /// in the delegate), not a data reply, so blocking on one only made every
    /// menu click feel sluggish.
    func fire(_ pl: [UInt8]) {
        write(buildPkt(MDR, seq, pl))
        seq = 1 - seq
    }

    /// Send a query and wait for *its* reply — opcode + 1. Anything else that
    /// lands meanwhile is still ACKed and routed by the delegate, so a stray
    /// notification can no longer end the wait early and strand the real reply.
    @discardableResult
    func send(_ pl: [UInt8], timeout: TimeInterval = 2) -> [Pkt] {
        guard let want = pl.first.map({ $0 &+ 1 }) else { return [] }
        write(buildPkt(MDR, seq, pl))
        seq = 1 - seq
        rxPkts.removeAll()
        pump(timeout) { self.rxPkts.contains { $0.type == MDR && $0.payload.first == want } }
        let resp = rxPkts.filter { $0.type == MDR && $0.payload.first == want }
        rxPkts.removeAll()
        return resp
    }

    private func pump(_ sec: TimeInterval, until cond: (() -> Bool)? = nil) {
        let dl = Date(timeIntervalSinceNow: sec)
        while Date() < dl {
            if cond?() == true { return }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }

    // ── setters ──
    // ANC/Ambient use inquired type 0x17. The ambient level (0–20) lives at
    // payload index 6 of a 7-byte SET: [68 17 01 on mode voice level].
    // voice is a boolean (0x00/0x01); the device clamps 0x02 to 0x01. Verified
    // by readback with 66 17 (Leonard013's review of PR #1).
    func setANC()                              { fire([0x68,0x17,0x01,0x01,0x00,0x02,0x00,0x00]) }
    func setOff()                              { fire([0x68,0x17,0x01,0x00,0x00,0x02,0x00,0x00]) }
    func setAmbient(level: UInt8, voice: Bool) { fire([0x68,0x17,0x01,0x01,0x01, voice ? 0x01 : 0x00, level]) }
    func setULT(_ m: UInt8)                    { fire([0x58,0x03,0x00,m,0x06,0x0A,0x0A,0x0A,0x0A,0x0A,0x0A]) }

    // ── queries: replies are handled by the packet router, not returned here ──
    func askANC()     { send([0x66, 0x17], timeout: 0.6) }
    func askULT()     { send([0x56, 0x03], timeout: 0.6) }
    func askBattery() { send([0x22, 0x00], timeout: 0.6) }

    // ── RFCOMM delegate ──
    @objc func rfcommChannelOpenComplete(_ c: IOBluetoothRFCOMMChannel!, status s: IOReturn) {
        up = (s == 0); if up { ch = c }
    }
    @objc func rfcommChannelData(_ c: IOBluetoothRFCOMMChannel!,
                                 data ptr: UnsafeMutableRawPointer!, length len: Int) {
        rxBuf += Array(Data(bytes: ptr, count: len))
        // ACK and route every packet here, including the unsolicited notifies the
        // headphones push when their state changes (physical button, phone, …).
        // Those used to sit in rxPkts until the next send() cleared them unread —
        // which is exactly why button presses never reached the menu.
        for p in extract(&rxBuf) {
            if p.type == MDR { ack(p.seq) }
            rxPkts.append(p)
            onPacket?(p)
        }
    }
    @objc func rfcommChannelClosed(_ c: IOBluetoothRFCOMMChannel!) { up = false; ch = nil }
}

// ── Listening mode: Background Music / Cinema (Mac-side DSP) ──────
// Sony does these in XM6 firmware; the ULT WEAR has no such function, so we
// capture system audio with a Core Audio process tap (macOS 14.2+, no
// BlackHole), mute the original, process it, and play it on the current
// output. Tuning is by ear; Sony doesn't publish theirs.
// Reviews: Background Music sounds like speakers across a room and "muffles
// the audio content"; My room = nearby, Living room = wider, Cafe = widest.
// A few loud reflections read as echo, so reflections are many and irregular.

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
    Preset(name: "My room",     dry: 0.90, early: 0.25, erScale: 0.4, crossfeed: 0.20, roomSize: 0.65, damp: 0.60, wet: 0.10, preDelayMs: 3,  shelfHz: 5000, shelfDb: -4, highPassHz: 40),
    Preset(name: "Living room", dry: 0.75, early: 0.35, erScale: 0.7, crossfeed: 0.25, roomSize: 0.72, damp: 0.65, wet: 0.18, preDelayMs: 6,  shelfHz: 4000, shelfDb: -6, highPassHz: 70),
    Preset(name: "Cafe",        dry: 0.55, early: 0.45, erScale: 1.0, crossfeed: 0.30, roomSize: 0.80, damp: 0.70, wet: 0.30, preDelayMs: 12, shelfHz: 3500, shelfDb: -8, highPassHz: 100),
    // Cinema (Sony: "360 Reality Audio Upmix"): upmix-style. The centre
    // (dialogue) stays dry and clear; only side content (ambience, score,
    // effects) is widened and sent into a big room; extra bass for impact.
    Preset(name: "Cinema",      dry: 0.62, early: 0.30, erScale: 1.2, crossfeed: 0, roomSize: 0.82, damp: 0.40, wet: 0.35, preDelayMs: 20, shelfHz: 8000, shelfDb: 1, highPassHz: 0, width: 1.6, roomFromSide: 0.85, bassDb: 3),
]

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

/// Freeverb-style reverb (8 combs + 4 all-passes) with input diffusion, one per ear.
final class Tank {
    let combs: [Ring], aps: [Ring], diff: [Ring]; var filt: [Float]
    init(fs: Float, spread: Int) {
        let k = fs / 44100
        // Input diffusers smear transients so the tail starts dense, not as repeats.
        diff = [142, 107, 379, 277].map { Ring(Int(Float($0 + spread / 2) * k)) }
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

/// Per-sample processor. No allocation after init; runs on the audio thread.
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
    // Early reflections: 8 irregular taps per ear (ms at erScale 1).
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
        // Room feed: everything, or (Cinema) mostly side, so dialogue stays dry.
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
        // 3. Late room: pre-delayed feed into two decorrelated tanks.
        let w = pre.i, rd = (w - preLen + pre.n) % pre.n
        let delayed = pre.p[rd]; pre.p[w] = mono; pre.i = (w + 1) % pre.n
        let inGain: Float = 0.015                     // Freeverb's fixed gain for 8 combs
        oL += p.wet * 3 * tL.run(delayed * inGain, fb: p.roomSize, damp: p.damp)
        oR += p.wet * 3 * tR.run(delayed * inGain, fb: p.roomSize, damp: p.damp)
        // 4. Speaker EQ.
        oL = hpL.run(shL.run(oL)); oR = hpR.run(shR.run(oR))
        if p.bassDb != 0 { oL = lsL.run(oL); oR = lsR.run(oR) }
        return (max(-1, min(1, oL)), max(-1, min(1, oR)))
    }
}

func getProp<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ def: T,
                qualifier: UnsafeRawPointer? = nil, qSize: UInt32 = 0) -> (OSStatus, T) {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var v = def; var size = UInt32(MemoryLayout<T>.size)
    let st = AudioObjectGetPropertyData(obj, &addr, qSize, qualifier, &size, &v)
    return (st, v)
}

func deviceString(_ dev: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var s: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &s) == 0, let v = s else { return nil }
    return v.takeRetainedValue() as String
}

let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SonyULTMenu.log")
func log(_ s: String) {
    let line = "\(Date()) \(s)\n"
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: logURL, atomically: true, encoding: .utf8) }
}

/// Tap → private aggregate device → IOProc → DSP → current output.
@available(macOS 14.2, *)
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
        guard s1 == 0, out != 0, let outUID = deviceString(out, kAudioDevicePropertyDeviceUID) else { return "no output device" }
        outputName = deviceString(out, kAudioObjectPropertyName) ?? "?"
        // Exclude ourselves so our processed output isn't tapped (and muted) again.
        var pid = getpid()
        let (_, me) = getProp(AudioObjectID(kAudioObjectSystemObject),
                              kAudioHardwarePropertyTranslatePIDToProcessObject, AudioObjectID(0),
                              qualifier: &pid, qSize: UInt32(MemoryLayout<pid_t>.size))
        let td = CATapDescription(stereoGlobalTapButExcludeProcesses: me != 0 ? [me] : [])
        td.uuid = UUID()
        td.muteBehavior = .mutedWhenTapped
        td.isPrivate = true
        td.name = "SonyULTMenu tap"
        var st = AudioHardwareCreateProcessTap(td, &tap)
        guard st == 0 else { return "create tap failed (\(st))" }
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SonyULTMenu",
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
        log("listening: output=\(outputName) rate=\(sr)")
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

    /// Calls `cb` on the main queue whenever the default output device changes.
    /// The aggregate is bound to the output it started on, so without this a
    /// switch (e.g. headphones → MacBook speakers) leaves the Mac silent: the tap
    /// still mutes everything while processed audio goes to the old device.
    func watchOutput(_ cb: @escaping () -> Void) {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { _, _ in cb() }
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

/// `--selftest`: every preset finite and within full scale; Off is a pure
/// pass-through; presets with a room leave a tail.
func selftest() -> Int32 {
    let fs: Float = 48000, n = Int(fs)
    for (i, p) in presets.enumerated() {
        let d = DSP(fs: fs)
        var peak: Float = 0, tail: Float = 0, offBleed: Float = 0
        for f in 0..<n {
            let (l, r) = d.process(f == 0 ? 1 : 0, 0, preset: i)     // left-only impulse
            precondition(l.isFinite && r.isFinite, "\(p.name): NaN/inf")
            peak = max(peak, abs(l), abs(r))
            if f > Int(0.08 * fs) { tail = max(tail, abs(l), abs(r)) }
            if i == 0 && f > 0 { offBleed = max(offBleed, abs(l), abs(r)) }
            if i == 0 && f == 0 { precondition(l == 1 && r == 0, "Off must pass through") }
        }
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

// ── SwiftUI ambient controls (nested under "Ambient Sound") ───────

final class AmbientModel: ObservableObject {
    @Published var level: Double = 20     // 0…20
    @Published var voice: Bool = true
    var suppress = false                   // true while we sync from the device
    var onLevel: ((Int) -> Void)?
    var onVoice: ((Bool) -> Void)?
}

struct AmbientControls: View {
    @ObservedObject var model: AmbientModel
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "speaker.wave.1.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                Slider(value: $model.level, in: 0...20, step: 1, onEditingChanged: { editing in
                    if !editing && !model.suppress { model.onLevel?(Int(model.level)) }   // send on release only
                })
                Text("\(Int(model.level))").font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary).frame(width: 18, alignment: .trailing)
            }
            // Setter only runs on a user click, so syncing model.voice from the
            // device never echoes a SET back.
            Toggle("Voice Passthrough", isOn: Binding(
                get: { model.voice },
                set: { model.voice = $0; model.onVoice?($0) }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(.blue)
                .font(.system(size: 12))
        }
    }
}

// ── Card-style menu panel (macOS Control Center / BetterDisplay look) ──

final class UIModel: ObservableObject {
    @Published var connected = false
    @Published var battery: Int? = nil
    @Published var charging = false
    @Published var anc = -1            // 0 Noise Cancelling, 1 Ambient, 2 Off, -1 unknown
    @Published var ult = -1            // 0 off, 1 ULT 1, 2 ULT 2, -1 unknown
    // Listening mode (Mac-side, any output device)
    var listenAvailable = false        // macOS 14.2+
    @Published var listen = 0          // 0 Standard, 1 Background Music, 2 Cinema
    @Published var distance = 3        // 1 My room, 2 Living room, 3 Cafe
    @Published var listenStatus = ""
    @Published var listenError = false
    var onANC: ((Int) -> Void)?
    var onULT: ((Int) -> Void)?
    var onListen: (() -> Void)?
    var onQuit: (() -> Void)?
    /// Index into `presets`.
    var preset: Int { listen == 0 ? 0 : listen == 2 ? 4 : distance }
}

/// Selectable row: round icon that fills with the accent colour when on.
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

/// Grouped rounded section with an optional small heading.
struct Card<C: View>: View {
    var title: String? = nil
    @ViewBuilder let content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let t = title {
                Text(t).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 2)
            }
            content
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// Row of pill buttons (one selected).
struct Chips: View {
    let items: [(label: String, icon: String)]
    let selected: Int
    let tap: (Int) -> Void
    var body: some View {
        HStack(spacing: 4) {
            ForEach(items.indices, id: \.self) { i in
                let on = i == selected
                Button { tap(i) } label: {
                    VStack(spacing: 3) {
                        Image(systemName: items[i].icon).font(.system(size: 12, weight: .medium))
                        Text(items[i].label).font(.system(size: 11))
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
}

func batterySymbol(_ b: Int, charging: Bool) -> String {
    if charging { return "battery.100.bolt" }
    return b >= 88 ? "battery.100" : b >= 63 ? "battery.75" : b >= 38 ? "battery.50" : b >= 13 ? "battery.25" : "battery.0"
}

struct Panel: View {
    @ObservedObject var m: UIModel
    @ObservedObject var amb: AmbientModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "headphones").font(.system(size: 15, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.primary.opacity(0.1)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Sony ULT WEAR").font(.system(size: 13, weight: .semibold))
                    Text(m.connected ? "Connected" : "Not connected")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                if let b = m.battery {
                    HStack(spacing: 4) {
                        Image(systemName: batterySymbol(b, charging: m.charging))
                        Text("\(b)%").font(.system(size: 12, weight: .medium).monospacedDigit())
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
            }
            .padding(.horizontal, 4)

            Group {
                Card(title: "Noise Control") {
                    ModeRow(icon: "waveform.slash", title: "Noise Cancelling", subtitle: "Block outside sound",
                            on: m.anc == 0) { m.onANC?(0) }
                    ModeRow(icon: "ear", title: "Ambient Sound", subtitle: "Hear your surroundings",
                            on: m.anc == 1) { m.onANC?(1) }
                    AmbientControls(model: amb)
                        .padding(.leading, 44).padding(.trailing, 10).padding(.bottom, 6)
                        .disabled(m.anc != 1)
                        .opacity(m.anc == 1 ? 1 : 0.45)
                    ModeRow(icon: "circle.slash", title: "Off", subtitle: "No noise control",
                            on: m.anc == 2) { m.onANC?(2) }
                }
                Card(title: "ULT Bass") {
                    Chips(items: [("Off", "speaker.fill"), ("ULT 1", "speaker.wave.2.fill"), ("ULT 2", "speaker.wave.3.fill")],
                          selected: m.ult) { m.onULT?($0) }
                }
            }
            .disabled(!m.connected)
            .opacity(m.connected ? 1 : 0.45)

            // Mac-side processing: works on any output, so never dimmed for Bluetooth.
            if m.listenAvailable {
                Card(title: "Listening Mode") {
                    ModeRow(icon: "waveform", title: "Standard", subtitle: "No processing",
                            on: m.listen == 0) { m.listen = 0; m.onListen?() }
                    ModeRow(icon: "cup.and.saucer.fill", title: "Background Music",
                            subtitle: "Distant, like speakers across a room",
                            on: m.listen == 1) { m.listen = 1; m.onListen?() }
                    Chips(items: [("My room", "house"), ("Living room", "sofa"), ("Cafe", "cup.and.saucer")],
                          selected: m.distance - 1) { m.distance = $0 + 1; m.onListen?() }
                        .padding(.leading, 40)
                        .disabled(m.listen != 1)
                        .opacity(m.listen == 1 ? 1 : 0.45)
                    ModeRow(icon: "film.fill", title: "Cinema", subtitle: "Wide, theatre-like space",
                            on: m.listen == 2) { m.listen = 2; m.onListen?() }
                }
            }

            HStack {
                if !m.listenStatus.isEmpty {
                    Image(systemName: m.listenError ? "exclamationmark.triangle.fill"
                          : m.listen == 2 ? "film.fill" : "cup.and.saucer.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(m.listenError ? Color.orange : Color.secondary)
                    Text(m.listenStatus).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { m.onQuit?() } label: {
                    Image(systemName: "power").font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.1)))
                }
                .buttonStyle(.plain).help("Quit")
            }
            .padding(.horizontal, 4)
        }
        .padding(12)
        .frame(width: 300)
    }
}

// ── Menu bar app ──────────────────────────────────────────────────

internal class App: NSObject, NSApplicationDelegate {
    let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var ctl: Controller?
    var linked = false, busy = false, lastRefresh: TimeInterval = 0
    var lastLvl = 20

    let ambModel = AmbientModel()
    let ui = UIModel()
    private var engineBox: AnyObject?          // Engine (macOS 14.2+), created on first use

    func applicationDidFinishLaunching(_ n: Notification) {
        // Always launch in Standard (no tap): starting a tap at login before the
        // audio permission is granted would leave the Mac silently muted.
        if #available(macOS 14.2, *) { ui.listenAvailable = true }
        ui.onListen = { [weak self] in self?.applyListen() }
        for s in [SIGINT, SIGTERM, SIGHUP] { signal(s) { _ in appDelegate.stopAudio(); exit(0) } }
        buildMenu()
        let a = CommandLine.arguments
        if let k = a.firstIndex(of: "--listen"), k + 1 < a.count, let n = Int(a[k + 1]), (1...4).contains(n) {
            ui.listen = n == 4 ? 2 : 1; if n < 4 { ui.distance = n }
            applyListen()
        }
        let img = NSImage(systemSymbolName: "headphones", accessibilityDescription: "Sony ULT WEAR")
        img?.isTemplate = true
        si.button?.image = img
        si.isVisible = true
        Timer.scheduledTimer(withTimeInterval: kPollSec, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    private func buildMenu() {
        ambModel.onLevel = { [weak self] lvl in self?.levelChanged(lvl) }
        ambModel.onVoice = { [weak self] v in self?.voiceChanged(v) }
        ui.onANC = { [weak self] i in i == 0 ? self?.doNC() : i == 1 ? self?.doAmb() : self?.doOff() }
        ui.onULT = { [weak self] i in self?.doULT(i) }
        ui.onQuit = { [weak self] in self?.doQuit() }
        let m = NSMenu()
        let row = NSMenuItem()
        let host = NSHostingView(rootView: Panel(m: ui, amb: ambModel))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        row.view = host
        m.addItem(row)
        si.menu = m
    }

    // ── Connection ──
    private func tick() {
        guard !busy else { return }
        let btUp = IOBluetoothDevice(addressString: kDeviceMAC)?.isConnected() ?? false
        if btUp && !linked       { open() }
        else if !btUp && linked  { shut() }
        else if linked, ProcessInfo.processInfo.systemUptime - lastRefresh > kRefreshSec { refresh() }
    }

    private func open() {
        let c = Controller()
        c.onPacket = { [weak self] p in self?.handle(p) }
        guard c.connect() else { return }
        ctl = c; linked = true
        ui.connected = true
        si.isVisible = true
        refresh()
    }

    private func shut() {
        ctl?.close(); ctl = nil; linked = false
        ui.connected = false
        ui.battery = nil
        ui.anc = -1; ui.ult = -1
    }

    // ── Refresh ──
    /// Backstop poll. The menu is normally kept current by the notifications the
    /// headphones push, so this only covers the case where one was missed.
    private func refresh() {
        lastRefresh = ProcessInfo.processInfo.systemUptime
        guard linked, let c = ctl else { return }
        c.askBattery(); c.askANC(); c.askULT()
    }

    // ── live state from the headphones ──
    // Same payload layout whether it arrived as a reply (0x67/0x57/0x23) or as an
    // unprompted notify (0x69/0x59/0x25) — the device sends the latter whenever
    // its state changes, including from the button on the earcup.
    private func handle(_ p: Pkt) {
        guard p.type == MDR, let op = p.payload.first else { return }
        let d = p.payload
        switch op {
        case 0x67, 0x69:
            guard d.count >= 7 else { return }
            applyANC(enabled: d[3] != 0, ambient: d[4] != 0, voice: d[5] != 0, level: Int(d[6]))
        case 0x57, 0x59:
            guard d.count >= 5 else { return }
            applyULT(Int(d[3]))
        case 0x23, 0x25:
            guard d.count >= 4 else { return }
            ui.battery = Int(d[2]); ui.charging = d[3] != 0
        default: break
        }
    }

    private func applyANC(enabled: Bool, ambient: Bool, voice: Bool, level: Int) {
        ui.anc = !enabled ? 2 : (ambient ? 1 : 0)
        guard enabled, ambient else { return }
        lastLvl = level
        ambModel.suppress = true
        ambModel.level = Double(level)
        ambModel.voice = voice
        ambModel.suppress = false
    }

    private func applyULT(_ m: Int) {
        guard (0...2).contains(m) else { return }
        ui.ult = m
    }

    // ── Ambient sub-controls ──
    private func levelChanged(_ lvl: Int) {
        lastLvl = lvl
        guard linked, let c = ctl, !busy else { return }
        busy = true
        c.setAmbient(level: UInt8(lvl), voice: ambModel.voice)
        busy = false
        ui.anc = 1
    }

    private func voiceChanged(_ v: Bool) {
        guard linked, let c = ctl, !busy else { return }
        busy = true
        DispatchQueue.main.async {                 // let the switch animate before the blocking send
            c.setAmbient(level: UInt8(self.lastLvl), voice: v)
            self.busy = false
            self.ui.anc = 1
        }
    }

    // ── Commands ──
    // SETs are fire-and-forget: the headphones answer each with a 69/59 notify
    // that the router applies. No refresh() here — its queries pump the run loop
    // and would freeze the open menu (SwiftUI buttons act while it's open).
    @discardableResult
    private func run(_ fn: (Controller) -> Void, _ snd: String) -> Bool {
        guard !busy, linked, let c = ctl else { return false }
        busy = true; fn(c); NSSound(named: NSSound.Name(snd))?.play(); busy = false
        return true
    }

    func doNC()  { if run({ $0.setANC() }, "Glass") { ui.anc = 0 } }
    // Voice passthrough defaults ON when switching into Ambient; the switch shows it.
    func doAmb() {
        ambModel.voice = true
        if run({ $0.setAmbient(level: UInt8(self.lastLvl), voice: true) }, "Tink") { ui.anc = 1 }
    }
    func doOff() { if run({ $0.setOff() }, "Pop") { ui.anc = 2 } }
    func doULT(_ m: Int) { if run({ $0.setULT(UInt8(m)) }, "Submarine") { ui.ult = m } }

    func doQuit() { stopAudio(); shut(); NSApp.terminate(nil) }

    // ── Listening mode ──
    func applyListen() {
        guard #available(macOS 14.2, *) else { return }
        let e = (engineBox as? Engine) ?? {
            let x = Engine(); engineBox = x
            x.watchOutput { [weak self] in self?.outputChanged() }
            return x
        }()
        let i = ui.preset
        if i == 0 {
            e.stop()                                   // Standard = untouched system audio
        } else if !e.running, let err = e.start() {
            log("listening ERROR \(err)")
            ui.listen = 0; ui.listenError = true; ui.listenStatus = "Couldn't start: \(err)"
            return
        }
        e.preset = i
        if i != 0 {   // one level reading 3 s in: zeros while audio plays = no capture permission
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                log(String(format: "listening levels in=%.4f out=%.4f callbacks=%d", e.rmsIn, e.rmsOut, e.callbacks))
            }
        }
        ui.listenError = false
        ui.listenStatus = i == 0 ? "" : "\(presets[i].name) · \(e.outputName)"
        log("listening: \(presets[i].name)")
    }

    /// Output switched while a mode is on: rebuild on the new device. If that
    /// fails, applyListen drops back to Standard, which un-mutes the Mac.
    private func outputChanged() {
        guard #available(macOS 14.2, *), let e = engineBox as? Engine, e.running else { return }
        log("listening: output changed, restarting")
        e.stop()
        applyListen()
    }

    func stopAudio() {
        if #available(macOS 14.2, *), let e = engineBox as? Engine { e.stop() }
    }
}

// ── Entry point ───────────────────────────────────────────────────

if CommandLine.arguments.contains("--selftest") { exit(selftest()) }
// `--listen N` starts in preset N (testing only; normal launch is Standard).
// `--snapshot out.png` renders the menu panel with sample state to a PNG
// (native slider/switch render as placeholders there; they're fine live).
if let k = CommandLine.arguments.firstIndex(of: "--snapshot"), k + 1 < CommandLine.arguments.count {
    MainActor.assumeIsolated {
        let m = UIModel(); m.connected = true; m.battery = 80; m.anc = 1; m.ult = 1
        m.listenAvailable = true; m.listen = 1; m.distance = 3; m.listenStatus = "Cafe · ULT WEAR"
        let a = AmbientModel(); a.level = 12
        let r = ImageRenderer(content: Panel(m: m, amb: a).background(Color(white: 0.16)).environment(\.colorScheme, .dark))
        r.scale = 2
        if let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[k + 1]))
        }
    }
    exit(0)
}

let nsApp = NSApplication.shared
nsApp.setActivationPolicy(.prohibited)
let appDelegate = App()
nsApp.delegate = appDelegate
nsApp.run()
