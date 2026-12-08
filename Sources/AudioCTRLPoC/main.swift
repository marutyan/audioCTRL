import CoreAudio
import CoreGraphics
import Foundation
import Synchronization

/// DualDellIndependent 切り分け用サイン波 IOProc コンテキスト。
/// オーディオスレッドでのメモリ確保・ARC・ロック・ログ出力は行わない。
final class ToneGeneratorContext: @unchecked Sendable {
    let frequency: Double
    let sampleRate: Double
    let amplitude: Float
    let callbackCount = Atomic<UInt64>(0)
    var framePhase: UInt64 = 0

    init(frequency: Double, sampleRate: Double, amplitude: Float) {
        self.frequency = frequency
        self.sampleRate = sampleRate
        self.amplitude = amplitude
    }
}

/// 独立デバイスへ安全音量（振幅 0.05）のサイン波を書き込むリアルタイム安全 IOProc。
nonisolated private let independentToneIOProc: AudioDeviceIOProc = {
    _, _, _, _, outOutputData, _, clientData in
    guard let clientData else { return noErr }
    let ctx = Unmanaged<ToneGeneratorContext>.fromOpaque(clientData).takeUnretainedValue()
    _ = ctx.callbackCount.add(1, ordering: .relaxed)

    let buffers = UnsafeMutableAudioBufferListPointer(outOutputData)
    guard buffers.count > 0 else { return noErr }

    let firstCh = max(1, Int(buffers[0].mNumberChannels))
    let frameCount = Int(buffers[0].mDataByteSize) / (MemoryLayout<Float>.size * firstCh)
    guard frameCount > 0 else { return noErr }

    let twoPiFreqOverRate = 2.0 * Double.pi * ctx.frequency / ctx.sampleRate
    let fadeFrames: UInt64 = UInt64(max(1, ctx.sampleRate * 0.01))
    let startPhase = ctx.framePhase

    for bIndex in 0..<buffers.count {
        guard let raw = buffers[bIndex].mData else { continue }
        let chCount = max(1, Int(buffers[bIndex].mNumberChannels))
        let ptr = raw.assumingMemoryBound(to: Float.self)
        for frame in 0..<frameCount {
            let phaseFrame = startPhase + UInt64(frame)
            let env: Float = phaseFrame < fadeFrames
                ? Float(Double(phaseFrame) / Double(fadeFrames))
                : 1.0
            let sample = ctx.amplitude * env * Float(sin(twoPiFreqOverRate * Double(phaseFrame)))
            let base = frame * chCount
            for c in 0..<chCount {
                ptr[base + c] = sample
            }
        }
    }

    ctx.framePhase = startPhase &+ UInt64(frameCount)
    return noErr
}

// MARK: - CoreAudio 列挙ヘルパー

struct ExternalDisplayDevice {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let channels: Int
    let sampleRate: Double
}

private func readString(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
    var addr = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var ref: Unmanaged<CFString>?
    var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &ref) == noErr else { return nil }
    return ref?.takeRetainedValue() as String?
}

private func readUInt32(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> UInt32? {
    var addr = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var val: UInt32 = 0
    var sz = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &val) == noErr else { return nil }
    return val
}

private func readDouble(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> Double? {
    var addr = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var val: Double = 0
    var sz = UInt32(MemoryLayout<Double>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &val) == noErr else { return nil }
    return val
}

func enumerateExternalDisplays() -> [ExternalDisplayDevice] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
          size > 0 else {
        return []
    }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.stride)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
        return []
    }

    var results: [ExternalDisplayDevice] = []
    for id in ids {
        var chAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var chSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &chAddr, 0, nil, &chSize) == noErr, chSize > 0 else { continue }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(chSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &chAddr, 0, nil, &chSize, raw) == noErr else { continue }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let channels = list.reduce(0) { $0 + Int($1.mNumberChannels) }
        guard channels > 0 else { continue }

        let tr = readUInt32(id, selector: kAudioDevicePropertyTransportType) ?? 0
        let uid = readString(id, selector: kAudioDevicePropertyDeviceUID) ?? ""
        if tr == kAudioDeviceTransportTypeBuiltIn || tr == kAudioDeviceTransportTypeAggregate || uid.hasPrefix("com.audioctrl.") {
            continue
        }
        let name = readString(id, selector: kAudioObjectPropertyName) ?? uid
        let sr = readDouble(id, selector: kAudioDevicePropertyNominalSampleRate) ?? 48_000.0
        results.append(ExternalDisplayDevice(id: id, uid: uid, name: name, channels: channels, sampleRate: sr))
    }
    return results.sorted { $0.uid < $1.uid }
}

private func formatStatus(_ status: OSStatus) -> String {
    if status == noErr { return "0 (noErr)" }
    let bytes: [UInt8] = [
        UInt8((UInt32(bitPattern: status) >> 24) & 0xFF),
        UInt8((UInt32(bitPattern: status) >> 16) & 0xFF),
        UInt8((UInt32(bitPattern: status) >> 8) & 0xFF),
        UInt8(UInt32(bitPattern: status) & 0xFF)
    ]
    let fourCC = String(bytes: bytes, encoding: .ascii) ?? "????"
    return "\(status) ('\(fourCC)')"
}

func toggleSampleRate(deviceID: AudioDeviceID) {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let original = readDouble(deviceID, selector: kAudioDevicePropertyNominalSampleRate) ?? 48_000.0
    var tempRate: Double = (original == 44_100.0) ? 48_000.0 : 44_100.0
    let s1 = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Double>.size), &tempRate)
    Thread.sleep(forTimeInterval: 0.4)
    var restoreRate = original
    let s2 = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Double>.size), &restoreRate)
    Thread.sleep(forTimeInterval: 0.4)
    print("  [Recovery] SampleRate toggle on ID=\(deviceID): \(original)->\(tempRate) (\(formatStatus(s1))), restore->\(original) (\(formatStatus(s2)))")
}

func toggleRefreshRateOnExternalDisplays() {
    var count: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetOnlineDisplayList(count, &ids, &count)
    let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary

    for dID in ids where CGDisplayIsBuiltin(dID) == 0 {
        guard let curMode = CGDisplayCopyDisplayMode(dID) else { continue }
        let curW = curMode.pixelWidth
        let curH = curMode.pixelHeight
        let curRate = curMode.refreshRate
        let modes = (CGDisplayCopyAllDisplayModes(dID, options) as? [CGDisplayMode]) ?? []
        let altMode = modes.first {
            $0.pixelWidth == curW && $0.pixelHeight == curH && abs($0.refreshRate - curRate) > 1.0
        }
        guard let altMode else {
            print("  [Recovery] CGDisplay \(dID): no alternative refresh rate for \(curW)x\(curH)@\(curRate)Hz")
            continue
        }
        var cfg: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg)
        CGConfigureDisplayWithDisplayMode(cfg, dID, altMode, nil)
        let e1 = CGCompleteDisplayConfiguration(cfg, .forSession)
        Thread.sleep(forTimeInterval: 1.0)

        var cfg2: CGDisplayConfigRef?
        CGBeginDisplayConfiguration(&cfg2)
        CGConfigureDisplayWithDisplayMode(cfg2, dID, curMode, nil)
        let e2 = CGCompleteDisplayConfiguration(cfg2, .forSession)
        Thread.sleep(forTimeInterval: 1.5)
        print("  [Recovery] CGDisplay \(dID) Hz toggle: \(curRate)->\(altMode.refreshRate)Hz (err=\(e1.rawValue)), restore->\(curRate)Hz (err=\(e2.rawValue))")
    }
}

func runSingleDeviceTest(label: String, dev: ExternalDisplayDevice, frequency: Double, durationSec: Int) {
    print("=== SingleDell\(label) Test (duration: \(durationSec)s) ===")
    print("  Device \(label): ID=\(dev.id) sr=\(dev.sampleRate) ch=\(dev.channels) freq=\(Int(frequency))Hz uid=\(dev.uid)")

    let ctx = ToneGeneratorContext(frequency: frequency, sampleRate: dev.sampleRate, amplitude: 0.05)
    var procID: AudioDeviceIOProcID?
    let reg = AudioDeviceCreateIOProcID(dev.id, independentToneIOProc, Unmanaged.passUnretained(ctx).toOpaque(), &procID)
    print("  CreateIOProcID: \(formatStatus(reg))")

    var started = false
    if reg == noErr, let procID {
        let t0 = Date()
        let st = AudioDeviceStart(dev.id, procID)
        let dt = Date().timeIntervalSince(t0)
        started = (st == noErr)
        print("  Start \(label) (ID=\(dev.id)): status=\(formatStatus(st)) elapsed=\(String(format: "%.3f", dt))s")
    }

    for tick in 1...durationSec {
        Thread.sleep(forTimeInterval: 1.0)
        let count = ctx.callbackCount.load(ordering: .relaxed)
        print("  [\(tick)s] callbacks \(label)(\(Int(frequency))Hz)=\(count)")
    }

    if started, let procID {
        AudioDeviceStop(dev.id, procID)
    }
    if let procID {
        AudioDeviceDestroyIOProcID(dev.id, procID)
    }
    print("  Final callbacks: \(label)=\(ctx.callbackCount.load(ordering: .relaxed))")
    print("=== Cleanup complete ===")
}

// MARK: - Main

let args = CommandLine.arguments
let reverseOrder = args.contains("--reverse")
let singleB = args.contains("--single-b")
let doToggleSRB = args.contains("--toggle-sr-b")
let doToggleHz = args.contains("--toggle-hz")
var durationSec = 4
if let dIdx = args.firstIndex(of: "--duration"), dIdx + 1 < args.count {
    durationSec = max(1, Int(args[dIdx + 1]) ?? 4)
}

var displays = enumerateExternalDisplays()
guard displays.count >= 2 else {
    fputs("Error: 2 external displays are required (found \(displays.count)).\n", stderr)
    exit(1)
}

if doToggleHz {
    toggleRefreshRateOnExternalDisplays()
    displays = enumerateExternalDisplays()
}
if doToggleSRB {
    toggleSampleRate(deviceID: displays[1].id)
}

let devA = displays[0]
let devB = displays[1]

if singleB {
    runSingleDeviceTest(label: "B", dev: devB, frequency: 660.0, durationSec: durationSec)
    exit(0)
}
let first = reverseOrder ? (label: "B", dev: devB, freq: 660.0) : (label: "A", dev: devA, freq: 440.0)
let second = reverseOrder ? (label: "A", dev: devA, freq: 440.0) : (label: "B", dev: devB, freq: 660.0)

print("=== DualDellIndependent Test (order: \(first.label) -> \(second.label), duration: \(durationSec)s) ===")
print("  Device A: ID=\(devA.id) sr=\(devA.sampleRate) ch=\(devA.channels) freq=440Hz uid=\(devA.uid)")
print("  Device B: ID=\(devB.id) sr=\(devB.sampleRate) ch=\(devB.channels) freq=660Hz uid=\(devB.uid)")

let ctxFirst = ToneGeneratorContext(frequency: first.freq, sampleRate: first.dev.sampleRate, amplitude: 0.05)
let ctxSecond = ToneGeneratorContext(frequency: second.freq, sampleRate: second.dev.sampleRate, amplitude: 0.05)

var procFirst: AudioDeviceIOProcID?
var procSecond: AudioDeviceIOProcID?

let reg1 = AudioDeviceCreateIOProcID(first.dev.id, independentToneIOProc, Unmanaged.passUnretained(ctxFirst).toOpaque(), &procFirst)
let reg2 = AudioDeviceCreateIOProcID(second.dev.id, independentToneIOProc, Unmanaged.passUnretained(ctxSecond).toOpaque(), &procSecond)
print("  CreateIOProcID: \(first.label)=\(formatStatus(reg1)), \(second.label)=\(formatStatus(reg2))")

var startedFirst = false
var startedSecond = false

if reg1 == noErr, let procFirst {
    let t0 = Date()
    let st1 = AudioDeviceStart(first.dev.id, procFirst)
    let dt1 = Date().timeIntervalSince(t0)
    startedFirst = (st1 == noErr)
    print("  Start \(first.label) (ID=\(first.dev.id)): status=\(formatStatus(st1)) elapsed=\(String(format: "%.3f", dt1))s")
}

if reg2 == noErr, let procSecond {
    let t0 = Date()
    let st2 = AudioDeviceStart(second.dev.id, procSecond)
    let dt2 = Date().timeIntervalSince(t0)
    startedSecond = (st2 == noErr)
    print("  Start \(second.label) (ID=\(second.dev.id)): status=\(formatStatus(st2)) elapsed=\(String(format: "%.3f", dt2))s")
}

for tick in 1...durationSec {
    Thread.sleep(forTimeInterval: 1.0)
    let cA = (reverseOrder ? ctxSecond : ctxFirst).callbackCount.load(ordering: .relaxed)
    let cB = (reverseOrder ? ctxFirst : ctxSecond).callbackCount.load(ordering: .relaxed)
    print("  [\(tick)s] callbacks A(440Hz)=\(cA), B(660Hz)=\(cB)")
}

if startedSecond, let procSecond {
    AudioDeviceStop(second.dev.id, procSecond)
}
if let procSecond {
    AudioDeviceDestroyIOProcID(second.dev.id, procSecond)
}
if startedFirst, let procFirst {
    AudioDeviceStop(first.dev.id, procFirst)
}
if let procFirst {
    AudioDeviceDestroyIOProcID(first.dev.id, procFirst)
}

let finalA = (reverseOrder ? ctxSecond : ctxFirst).callbackCount.load(ordering: .relaxed)
let finalB = (reverseOrder ? ctxFirst : ctxSecond).callbackCount.load(ordering: .relaxed)
print("  Final callbacks: A=\(finalA), B=\(finalB)")
print("=== Cleanup complete ===")
