import Foundation
import SwiftUI
import AVFoundation
import AudioToolbox
import CoreAudio
import Darwin

// A HAL device has an input bus (1) for capture and an output bus (0) for playback.
private let inputBus: AudioUnitElement = 1
private let outputBus: AudioUnitElement = 0
private let maxFramesPerSlice: UInt32 = 4_096

private func check(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw NSError(domain: "SyncDelay", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "\(operation) failed (OSStatus \(status))"]) }
}

private func atomicLoad(_ value: UnsafeMutablePointer<Int32>) -> UInt32 {
    UInt32(bitPattern: OSAtomicAdd32Barrier(0, value))
}

private func atomicStore(_ value: UnsafeMutablePointer<Int32>, _ newValue: UInt32) {
    // CAS is used as a release-store. Each location has exactly one writer.
    var old = OSAtomicAdd32Barrier(0, value)
    while !OSAtomicCompareAndSwap32Barrier(old, Int32(bitPattern: newValue), value) {
        old = OSAtomicAdd32Barrier(0, value)
    }
}

private func stringProperty(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
    return value?.takeUnretainedValue() as String?
}

private func allDevices() throws -> [AudioDeviceID] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size), "get device list size")
    var devices = Array(repeating: AudioDeviceID(), count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices), "get device list")
    return devices
}

private func findDevice(_ query: String) throws -> (AudioDeviceID, String) {
    let deviceInfo = try allDevices().map { ($0, stringProperty($0, kAudioObjectPropertyName) ?? "Unknown", stringProperty($0, kAudioDevicePropertyDeviceUID) ?? "") }
    if let exact = deviceInfo.first(where: { $0.1 == query || $0.2 == query }) { return (exact.0, exact.1) }
    if let partial = deviceInfo.first(where: { $0.1.localizedCaseInsensitiveContains(query) }) { return (partial.0, partial.1) }
    let names = deviceInfo.map { "  \($0.1)  [\($0.2)]" }.joined(separator: "\n")
    throw NSError(domain: "SyncDelay", code: 1, userInfo: [NSLocalizedDescriptionKey: "No device matches '\(query)'. Available devices:\n\(names)"])
}

private func channelCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) throws -> UInt32 {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size), "get stream configuration size")
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
    try check(AudioObjectGetPropertyData(id, &address, 0, nil, &size, list), "get stream configuration")
    return withUnsafePointer(to: &list.pointee.mBuffers) { first in
        first.withMemoryRebound(to: AudioBuffer.self, capacity: Int(list.pointee.mNumberBuffers)) { buffers in
            (0..<Int(list.pointee.mNumberBuffers)).reduce(0) { $0 + buffers[$1].mNumberChannels }
        }
    }
}

private func bufferAt(_ list: UnsafeMutablePointer<AudioBufferList>, _ index: Int) -> AudioBuffer {
    withUnsafePointer(to: &list.pointee.mBuffers) { first in
        first.withMemoryRebound(to: AudioBuffer.self, capacity: Int(list.pointee.mNumberBuffers)) { $0[index] }
    }
}

private func pcmFormat(channels: UInt32, sampleRate: Double) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: channels * 4, mFramesPerPacket: 1, mBytesPerFrame: channels * 4,
        mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
}

// SPSC frame ring. `read` is the live head; output channel c plays `read - channelDelays[c]`.
private let maxChannels = 32
private final class AudioRing {
    let capacity: UInt32
    let mask: UInt32
    let samples: UnsafeMutablePointer<Float>
    let producerIndex = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    let consumerIndex = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    let channelDelays = UnsafeMutablePointer<Int32>.allocate(capacity: maxChannels) // frames, written by the main thread
    private let delaySnapshot = UnsafeMutablePointer<UInt32>.allocate(capacity: maxChannels) // consumer-only copy per callback
    let peaks = UnsafeMutablePointer<Int32>.allocate(capacity: 2) // Float bit patterns, L/R
    let gain = UnsafeMutablePointer<Int32>.allocate(capacity: 1) // Float bit pattern
    private var appliedGain: Float = 1 // consumer-only; ramps toward `gain` to avoid zipper noise
    let maxDelay: UInt32

    init() {
        capacity = 524_288 // power of two: about 10.9 sec at 48 kHz
        mask = capacity - 1
        maxDelay = capacity / 2 // reserves history even if the producer gets ahead
        samples = .allocate(capacity: Int(capacity) * 2)
        samples.initialize(repeating: 0, count: Int(capacity) * 2)
        producerIndex.initialize(to: 0); consumerIndex.initialize(to: 0)
        channelDelays.initialize(repeating: 0, count: maxChannels); delaySnapshot.initialize(repeating: 0, count: maxChannels)
        peaks.initialize(repeating: 0, count: 2); stats.initialize(repeating: 0, count: 4); gain.initialize(to: Int32(bitPattern: Float(1).bitPattern))
    }
    deinit { samples.deinitialize(count: Int(capacity) * 2); samples.deallocate(); producerIndex.deallocate(); consumerIndex.deallocate(); channelDelays.deallocate(); delaySnapshot.deallocate(); peaks.deallocate(); gain.deallocate(); stats.deallocate() }

    /// Sets every output channel's delay in frames; channels past the array play live.
    func setChannelDelays(_ frames: [UInt32]) {
        for channel in 0..<maxChannels { atomicStore(channelDelays + channel, channel < frames.count ? min(frames[channel], maxDelay) : 0) }
    }
    let stats = UnsafeMutablePointer<Int32>.allocate(capacity: 4) // 0 render errors, 1 underruns, 2 drops, 3 overruns
    func bump(_ i: Int) { _ = OSAtomicIncrement32Barrier(stats + i) }
    func setGain(_ value: Float) { atomicStore(gain, value.bitPattern) }
    func peak(_ channel: Int) -> Float { Float(bitPattern: atomicLoad(peaks + channel)) }
    /// Producer and consumer positions; the watchdog uses them to notice when audio stops flowing.
    func positions() -> (written: UInt32, read: UInt32) { (atomicLoad(producerIndex), atomicLoad(consumerIndex)) }

    // Producer: publish samples only after writing them. Keep maxDelay frames behind the dry head intact.
    func write(_ source: UnsafePointer<Float>, frames: UInt32) {
        var left: Float = 0, right: Float = 0
        for frame in 0..<Int(frames) { left = max(left, abs(source[frame * 2])); right = max(right, abs(source[frame * 2 + 1])) }
        atomicStore(peaks, left.bitPattern); atomicStore(peaks + 1, right.bitPattern)
        let write = atomicLoad(producerIndex), read = atomicLoad(consumerIndex)
        let used = write &- read
        let free = capacity &- used
        let allowed = free > maxDelay ? min(frames, free - maxDelay) : 0
        guard allowed == frames else { bump(3); if allowed == 0 { return }; return writeClamped(source, allowed, write) }
        writeClamped(source, allowed, write)
    }
    private func writeClamped(_ source: UnsafePointer<Float>, _ allowed: UInt32, _ write: UInt32) {
        for frame in 0..<allowed {
            let dest = Int((write &+ frame) & mask) * 2
            let src = Int(frame) * 2
            samples[dest] = source[src]; samples[dest + 1] = source[src + 1]
        }
        atomicStore(producerIndex, write &+ allowed)
    }

    // Consumer returns the number of real frames provided; the caller silences the rest.
    func read(into output: UnsafeMutablePointer<AudioBufferList>, frames: UInt32) -> UInt32 {
        let write = atomicLoad(producerIndex)
        var read = atomicLoad(consumerIndex)
        var available = write &- read
        // Input and output clocks drift, and capture may start before playback. Drop any backlog so
        // the un-delayed channels stay close to real time instead of trailing by seconds.
        let target = frames &+ 512
        if available > max(frames &* 3, 4_096) { read = write &- target; available = target; bump(2) }
        for channel in 0..<maxChannels { delaySnapshot[channel] = atomicLoad(channelDelays + channel) }
        let startGain = appliedGain, endGain = Float(bitPattern: atomicLoad(gain))
        appliedGain = endGain
        let count = min(frames, available)
        if count < frames { bump(1) }
        var baseChannel: UInt32 = 0
        for bufferIndex in 0..<Int(output.pointee.mNumberBuffers) {
            let buffer = bufferAt(output, bufferIndex)
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { baseChannel += buffer.mNumberChannels; continue }
            for frame in 0..<count {
                let head = read &+ frame
                let g = count > 0 ? startGain + (endGain - startGain) * Float(frame) / Float(count) : endGain
                for channel in 0..<buffer.mNumberChannels {
                    let index = Int(baseChannel + channel)
                    let delay = index < maxChannels ? delaySnapshot[index] : 0
                    let pair = Int((head &- delay) & mask) * 2
                    // Even channels take the left input, odd channels the right.
                    data[Int(frame) * Int(buffer.mNumberChannels) + Int(channel)] = samples[pair + (index & 1)] * g
                }
            }
            baseChannel += buffer.mNumberChannels
        }
        atomicStore(consumerIndex, read &+ count)
        return count
    }
}

// MARK: Equalizer

private let eqFrequencies: [Double] = [60, 150, 400, 1_000, 3_000, 8_000]
private let eqBandCount = 6

private struct EQPreset {
    let name: String
    let gains: [Double]
    static let all: [EQPreset] = [
        EQPreset(name: "Flat", gains: [0, 0, 0, 0, 0, 0]),
        EQPreset(name: "Bass Boost", gains: [6, 4, 0, 0, 0, 1]),
        EQPreset(name: "Vocal", gains: [-2, -1, 1, 3, 3, 1]),
        EQPreset(name: "Rock", gains: [4, 2, -1, 1, 3, 3]),
        EQPreset(name: "Electronic", gains: [5, 3, 0, -1, 2, 4]),
        EQPreset(name: "Acoustic", gains: [2, 1, 0, 1, 2, 2]),
        EQPreset(name: "Podcast", gains: [-4, -1, 2, 3, 2, -1]),
        EQPreset(name: "Late Night", gains: [-3, -1, 1, 2, 1, -2]),
    ]
}

/// Six-band stereo EQ (low shelf, four peaks, high shelf) plus a band analyzer for Auto EQ.
/// Runs on the capture thread; gains arrive from the main thread as atomic Float bit patterns.
private final class Equalizer {
    let sampleRate: Double
    let gains = UnsafeMutablePointer<Int32>.allocate(capacity: eqBandCount)
    let bandPower = UnsafeMutablePointer<Int32>.allocate(capacity: eqBandCount)
    let enabled = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    let version = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    private var seenVersion: Int32 = -1
    private let coeffs = UnsafeMutablePointer<Float>.allocate(capacity: eqBandCount * 5)     // b0 b1 b2 a1 a2
    private let state = UnsafeMutablePointer<Float>.allocate(capacity: eqBandCount * 4)      // per band: L z1 z2, R z1 z2
    private let analysisCoeffs = UnsafeMutablePointer<Float>.allocate(capacity: eqBandCount * 5)
    private let analysisState = UnsafeMutablePointer<Float>.allocate(capacity: eqBandCount * 2)
    private let power = UnsafeMutablePointer<Float>.allocate(capacity: eqBandCount)
    private var preamp: Float = 1

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        gains.initialize(repeating: 0, count: eqBandCount); bandPower.initialize(repeating: 0, count: eqBandCount)
        enabled.initialize(to: 0); version.initialize(to: 0)
        coeffs.initialize(repeating: 0, count: eqBandCount * 5); state.initialize(repeating: 0, count: eqBandCount * 4)
        analysisCoeffs.initialize(repeating: 0, count: eqBandCount * 5); analysisState.initialize(repeating: 0, count: eqBandCount * 2)
        power.initialize(repeating: 0, count: eqBandCount)
        for band in 0..<eqBandCount {
            let w = 2 * Double.pi * eqFrequencies[band] / sampleRate, alpha = sin(w) / (2 * 1.4), a0 = 1 + alpha
            let c = analysisCoeffs + band * 5
            c[0] = Float(alpha / a0); c[1] = 0; c[2] = Float(-alpha / a0); c[3] = Float(-2 * cos(w) / a0); c[4] = Float((1 - alpha) / a0)
        }
    }
    deinit {
        [gains, bandPower, enabled, version].forEach { $0.deallocate() }
        [coeffs, state, analysisCoeffs, analysisState, power].forEach { $0.deallocate() }
    }

    // Main thread
    func set(gains newGains: [Double], enabled isOn: Bool) {
        for band in 0..<eqBandCount { atomicStore(gains + band, Float(newGains[band]).bitPattern) }
        atomicStore(enabled, isOn ? 1 : 0)
        _ = OSAtomicIncrement32Barrier(version)
    }
    func bandLevelsDB() -> [Double] { (0..<eqBandCount).map { 10 * log10(Double(max(Float(bitPattern: atomicLoad(bandPower + $0)), 1e-12))) } }

    private func updateCoefficients() {
        var maxBoost: Double = 0
        for band in 0..<eqBandCount {
            let gain = Double(Float(bitPattern: atomicLoad(gains + band)))
            maxBoost = max(maxBoost, gain)
            let A = pow(10, gain / 40), w = 2 * Double.pi * eqFrequencies[band] / sampleRate, cw = cos(w)
            var b0, b1, b2, a0, a1, a2: Double
            if band == 0 || band == eqBandCount - 1 {
                let alpha = sin(w) / 2 * sqrt(2.0), sa = 2 * sqrt(A) * alpha, sign: Double = band == 0 ? 1 : -1
                b0 = A * ((A + 1) - sign * (A - 1) * cw + sa)
                b1 = sign * 2 * A * ((A - 1) - sign * (A + 1) * cw)
                b2 = A * ((A + 1) - sign * (A - 1) * cw - sa)
                a0 = (A + 1) + sign * (A - 1) * cw + sa
                a1 = -sign * 2 * ((A - 1) + sign * (A + 1) * cw)
                a2 = (A + 1) + sign * (A - 1) * cw - sa
            } else {
                let alpha = sin(w) / (2 * 1.1)
                b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A
                a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
            }
            let c = coeffs + band * 5
            c[0] = Float(b0 / a0); c[1] = Float(b1 / a0); c[2] = Float(b2 / a0); c[3] = Float(a1 / a0); c[4] = Float(a2 / a0)
        }
        // Pull the level down by half of the largest boost; the soft clipper catches the rest.
        preamp = Float(pow(10, -maxBoost * 0.5 / 20))
    }

    // Capture thread: analyze the untouched input, then EQ it in place.
    func process(_ samples: UnsafeMutablePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let smoothing = Float(1 - exp(-Double(frames) / (sampleRate * 0.4)))
        for band in 0..<eqBandCount {
            let c = analysisCoeffs + band * 5, z = analysisState + band * 2
            var sum: Float = 0
            for frame in 0..<frames {
                let x = (samples[frame * 2] + samples[frame * 2 + 1]) * 0.5
                let y = c[0] * x + z[0]
                z[0] = c[1] * x - c[3] * y + z[1]; z[1] = c[2] * x - c[4] * y
                sum += y * y
            }
            power[band] += (sum / Float(frames) - power[band]) * smoothing
            atomicStore(bandPower + band, power[band].bitPattern)
        }

        guard atomicLoad(enabled) == 1 else { return }
        let v = Int32(bitPattern: atomicLoad(version))
        if v != seenVersion { seenVersion = v; updateCoefficients() }
        for band in 0..<eqBandCount {
            let c = coeffs + band * 5
            for channel in 0..<2 {
                let z = state + band * 4 + channel * 2
                for frame in 0..<frames {
                    let i = frame * 2 + channel, x = samples[i]
                    let y = c[0] * x + z[0]
                    z[0] = c[1] * x - c[3] * y + z[1]; z[1] = c[2] * x - c[4] * y
                    samples[i] = y
                }
            }
        }
        for i in 0..<frames * 2 {
            let x = samples[i] * preamp, m = abs(x)
            samples[i] = m <= 0.9 ? x : (x < 0 ? -1 : 1) * (0.9 + 0.1 * tanh((m - 0.9) / 0.1))
        }
    }
}

// Configured and torn down on a background queue so slow devices (Bluetooth) can't hang the UI.
private final class Engine: @unchecked Sendable {
    let ring: AudioRing
    let eq: Equalizer
    let sampleRate: Double
    var inputUnit: AudioUnit?
    var outputUnit: AudioUnit?
    let captureABL = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
    let captureStorage = UnsafeMutablePointer<Float>.allocate(capacity: Int(maxFramesPerSlice) * 2)

    init(sampleRate: Double, channelDelays: [UInt32]) {
        self.sampleRate = sampleRate
        self.ring = AudioRing()
        ring.setChannelDelays(channelDelays)
        self.eq = Equalizer(sampleRate: sampleRate)
        captureABL.initialize(to: AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: maxFramesPerSlice * 8, mData: captureStorage)))
    }
    deinit { stop(); captureABL.deinitialize(count: 1); captureABL.deallocate(); captureStorage.deallocate() }

    func configure(inputDevice: AudioDeviceID, outputDevice: AudioDeviceID, outputChannelCount: UInt32) throws {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw NSError(domain: "SyncDelay", code: 1, userInfo: [NSLocalizedDescriptionKey: "HAL Output audio component unavailable"]) }
        var inAU: AudioUnit?; try check(AudioComponentInstanceNew(component, &inAU), "create input unit")
        var outAU: AudioUnit?; try check(AudioComponentInstanceNew(component, &outAU), "create output unit")
        inputUnit = inAU; outputUnit = outAU
        guard let inputUnit = inputUnit, let outputUnit = outputUnit else { return }
        var one: UInt32 = 1
        try check(AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, inputBus, &one, UInt32(MemoryLayout<UInt32>.size)), "enable input IO")
        var inDevice = inputDevice
        try check(AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &inDevice, UInt32(MemoryLayout<AudioDeviceID>.size)), "select input device")
        var inFormat = pcmFormat(channels: 2, sampleRate: sampleRate)
        try check(AudioUnitSetProperty(inputUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, inputBus, &inFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "set input client format")
        var inCallback = AURenderCallbackStruct(inputProc: inputCallback, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(inputUnit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &inCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set input callback")

        try check(AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, outputBus, &one, UInt32(MemoryLayout<UInt32>.size)), "enable output IO")
        var outDevice = outputDevice
        try check(AudioUnitSetProperty(outputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &outDevice, UInt32(MemoryLayout<AudioDeviceID>.size)), "select output device")
        var outFormat = pcmFormat(channels: outputChannelCount, sampleRate: sampleRate)
        try check(AudioUnitSetProperty(outputUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, outputBus, &outFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "set output client format")
        var outCallback = AURenderCallbackStruct(inputProc: outputCallback, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(outputUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, outputBus, &outCallback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set output callback")
        var maxFrames = maxFramesPerSlice
        try check(AudioUnitSetProperty(inputUnit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, UInt32(MemoryLayout<UInt32>.size)), "set input max frames")
        try check(AudioUnitSetProperty(outputUnit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, UInt32(MemoryLayout<UInt32>.size)), "set output max frames")
        try check(AudioUnitInitialize(inputUnit), "initialize input unit")
        try check(AudioUnitInitialize(outputUnit), "initialize output unit")
    }
    func start() throws { if let inputUnit { try check(AudioOutputUnitStart(inputUnit), "start input unit") }; if let outputUnit { try check(AudioOutputUnitStart(outputUnit), "start output unit") } }
    func stop() { if let u = inputUnit { AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u); inputUnit = nil }; if let u = outputUnit { AudioOutputUnitStop(u); AudioUnitUninitialize(u); AudioComponentInstanceDispose(u); outputUnit = nil } }
    func capture(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>, _ frames: UInt32) -> OSStatus {
        guard frames <= maxFramesPerSlice, let inputUnit else { return noErr }
        // AudioUnitRender shrinks mDataByteSize to what it produced; restore it or later, larger requests fail.
        captureABL.pointee.mBuffers.mDataByteSize = frames * 8
        captureABL.pointee.mBuffers.mData = UnsafeMutableRawPointer(captureStorage)
        let status = AudioUnitRender(inputUnit, flags, time, inputBus, frames, captureABL)
        if status == noErr { eq.process(captureStorage, frames: Int(frames)); ring.write(captureStorage, frames: frames) } else { ring.bump(0) }
        return status
    }
    func render(_ ioData: UnsafeMutablePointer<AudioBufferList>, frames: UInt32) -> OSStatus {
        let actual = ring.read(into: ioData, frames: frames)
        if actual < frames {
            for index in 0..<Int(ioData.pointee.mNumberBuffers) {
                let buffer = bufferAt(ioData, index)
                if let data = buffer.mData?.assumingMemoryBound(to: Float.self) {
                    let start = Int(actual) * Int(buffer.mNumberChannels)
                    data.advanced(by: start).initialize(repeating: 0, count: Int(frames - actual) * Int(buffer.mNumberChannels))
                }
            }
        }
        return noErr
    }
}

private let inputCallback: AURenderCallback = { refCon, flags, time, _, frames, _ in
    Unmanaged<Engine>.fromOpaque(refCon).takeUnretainedValue().capture(flags, time, frames)
}
private let outputCallback: AURenderCallback = { refCon, _, _, _, frames, ioData in
    guard let ioData else { return noErr }
    return Unmanaged<Engine>.fromOpaque(refCon).takeUnretainedValue().render(ioData, frames: frames)
}

// MARK: Hardware output volume (per physical device inside the selected output)

/// One physical speaker inside the selected output, with the output channels it occupies.
private struct OutputDevice: Identifiable {
    let id: String // device UID
    let name: String
    let deviceID: AudioDeviceID
    let firstChannel: Int
    let channels: Int
    let symbol: String
    var volume: Double? // nil when the device has no volume control
}

/// An SF Symbol that fits the kind of device: laptop speakers, a Bluetooth speaker, or anything else.
private func deviceSymbol(_ id: AudioDeviceID) -> String {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var transport: UInt32 = 0; var size = UInt32(4)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr else { return "hifispeaker.fill" }
    switch transport {
    case kAudioDeviceTransportTypeBuiltIn: return "laptopcomputer"
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "hifispeaker.fill"
    case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "tv"
    case kAudioDeviceTransportTypeAirPlay: return "airplayaudio"
    case kAudioDeviceTransportTypeUSB: return "cable.connector"
    default: return "speaker.wave.2.fill"
    }
}

/// Physical devices behind an output: an aggregate's sub-devices, or the device itself.
private func outputMemberUIDs(_ id: AudioDeviceID, uid: String) -> [String] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioAggregateDevicePropertyFullSubDeviceList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var list: Unmanaged<CFArray>?
    var size = UInt32(MemoryLayout<Unmanaged<CFArray>?>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &list) == noErr, let uids = list?.takeUnretainedValue() as? [String], !uids.isEmpty else { return [uid] }
    return uids
}

private func volumeAddress(_ element: UInt32) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
}

/// The elements that carry volume: the main control if present, otherwise the individual channels.
private func volumeElements(_ id: AudioDeviceID) -> [UInt32] {
    var main = volumeAddress(kAudioObjectPropertyElementMain)
    if AudioObjectHasProperty(id, &main) { return [kAudioObjectPropertyElementMain] }
    return [1, 2].filter { var a = volumeAddress($0); return AudioObjectHasProperty(id, &a) }
}

private func hardwareVolume(_ id: AudioDeviceID) -> Double? {
    let values = volumeElements(id).compactMap { element -> Float? in
        var a = volumeAddress(element); var v = Float32(0); var size = UInt32(4)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }
    return values.isEmpty ? nil : Double(values.reduce(0, +) / Float(values.count))
}

private func setHardwareVolume(_ id: AudioDeviceID, _ value: Double) {
    for element in volumeElements(id) {
        var a = volumeAddress(element); var v = Float32(min(1, max(0, value)))
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(4), &v)
    }
}

/// Writes hardware volume off the main thread, keeping only the latest value per device.
/// A slider drag fires many changes and each Bluetooth write is a slow round trip.
private final class HardwareVolumeWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SyncDelay.volume", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: [AudioDeviceID: Double] = [:]

    func set(_ id: AudioDeviceID, _ value: Double) {
        lock.lock(); let idle = pending.isEmpty; pending[id] = value; lock.unlock()
        guard idle else { return }
        queue.async { [self] in
            while true {
                lock.lock()
                guard let (device, latest) = pending.first else { lock.unlock(); return }
                pending[device] = nil
                lock.unlock()
                setHardwareVolume(device, latest)
            }
        }
    }
}

// MARK: Updates from GitHub Releases

@MainActor
private final class Updater: ObservableObject {
    static let shared = Updater()
    static let repo = "leviholliday/sync-delay"

    @Published var availableVersion: String?
    @Published var isInstalling = false
    @Published var message: String?
    private var downloadURL: URL?

    var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    private static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    func check(userInitiated: Bool = false) {
        Task {
            do {
                var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                let (data, _) = try await URLSession.shared.data(for: request)
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = json["tag_name"] as? String,
                      let assets = json["assets"] as? [[String: Any]],
                      let zip = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".zip") == true }),
                      let urlString = zip["browser_download_url"] as? String else { throw URLError(.badServerResponse) }
                let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                if Self.isNewer(version, than: currentVersion) {
                    availableVersion = version; downloadURL = URL(string: urlString); message = nil
                    if ProcessInfo.processInfo.environment["SYNCDELAY_TEST_UPDATE"] != nil { install() }
                } else {
                    availableVersion = nil
                    if userInitiated { message = "Sync Delay \(currentVersion) is the latest version." }
                }
            } catch {
                if userInitiated { message = "Couldn't check for updates: \(error.localizedDescription)" }
            }
        }
    }

    /// Downloads the release zip, then a helper shell swaps the bundle in place once this process exits and relaunches it.
    func install() {
        guard let downloadURL, !isInstalling else { return }
        isInstalling = true; message = "Downloading update…"
        Task {
            do {
                let (file, _) = try await URLSession.shared.download(from: downloadURL)
                let work = FileManager.default.temporaryDirectory.appendingPathComponent("SyncDelayUpdate-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let zip = work.appendingPathComponent("update.zip")
                try FileManager.default.moveItem(at: file, to: zip)
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-x", "-k", zip.path, work.path]
                try unzip.run(); unzip.waitUntilExit()
                guard unzip.terminationStatus == 0,
                      let newApp = try FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil).first(where: { $0.pathExtension == "app" })
                else { throw NSError(domain: "SyncDelay", code: 1, userInfo: [NSLocalizedDescriptionKey: "The update archive is invalid."]) }

                let destination = Bundle.main.bundleURL.path
                let script = """
                while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done
                rm -rf "$DEST" && mv "$NEW" "$DEST" && xattr -dr com.apple.quarantine "$DEST"
                open "$DEST"
                """
                let swap = Process()
                swap.executableURL = URL(fileURLWithPath: "/bin/sh")
                swap.arguments = ["-c", script]
                swap.environment = ["DEST": destination, "NEW": newApp.path, "PATH": "/usr/bin:/bin:/usr/sbin"]
                try swap.run()
                NSApplication.shared.terminate(nil)
            } catch {
                isInstalling = false; message = "Update failed: \(error.localizedDescription)"
            }
        }
    }
}

private struct DeviceChoice: Identifiable {
    let id: String
    let name: String
    let uid: String
    let inputChannels: UInt32
    let outputChannels: UInt32
}

/// Level meter values live in their own object so only the meter bars redraw 20 times a second,
/// not the whole window.
@MainActor
private final class MeterModel: ObservableObject {
    @Published private(set) var levels: (left: Float, right: Float) = (0, 0)

    func update(left: Float, right: Float) {
        guard abs(left - levels.left) > 0.003 || abs(right - levels.right) > 0.003 else { return }
        levels = (left, right)
    }
    func reset() { if levels.left != 0 || levels.right != 0 { levels = (0, 0) } }
}

@MainActor
private final class SyncDelayModel: ObservableObject {
    static let maxDelay = 2_000.0

    @Published var devices: [DeviceChoice] = []
    @Published var inputUID: String { didSet { UserDefaults.standard.set(inputUID, forKey: "inputUID") } }
    @Published var outputUID: String { didSet { UserDefaults.standard.set(outputUID, forKey: "outputUID"); reloadOutputs() } }
    /// Delay in ms for each speaker, keyed by device UID, so every speaker keeps its own setting.
    @Published private(set) var deviceDelays: [String: Double] { didSet { UserDefaults.standard.set(deviceDelays, forKey: "deviceDelays"); applyDelays() } }
    /// The speaker that ⌘← / ⌘→ nudge.
    @Published var selectedOutputUID: String?
    @Published var autoStart: Bool { didSet { UserDefaults.standard.set(autoStart, forKey: "autoStart") } }
    @Published var volume: Double { didSet { UserDefaults.standard.set(volume, forKey: "volume"); applyGain() } }
    @Published var muted = false { didSet { applyGain() } }
    @Published var outputs: [OutputDevice] = []
    @Published var eqEnabled: Bool { didSet { UserDefaults.standard.set(eqEnabled, forKey: "eqEnabled"); applyEQ() } }
    @Published var eqPreset: String { didSet { UserDefaults.standard.set(eqPreset, forKey: "eqPreset"); if let p = EQPreset.all.first(where: { $0.name == eqPreset }), p.gains != eqGains { eqGains = p.gains } } }
    @Published var eqGains: [Double] { didSet { UserDefaults.standard.set(eqGains, forKey: "eqGains"); if !autoEQ { appliedGains = eqGains; liveGains = eqGains }; applyEQ() } }
    @Published var autoEQ: Bool { didSet { UserDefaults.standard.set(autoEQ, forKey: "autoEQ"); if !autoEQ { appliedGains = eqGains; liveGains = eqGains; applyEQ() } } }
    /// Gains shown on the sliders; equals eqGains unless Auto EQ is steering them. Published at ~2 Hz.
    @Published var liveGains: [Double] = Array(repeating: 0, count: eqBandCount)
    @Published var isRunning = false
    @Published var isConnecting = false
    @Published var hasError = false
    @Published var status = "Ready to connect"
    let meter = MeterModel()

    /// Gains actually sent to the EQ, updated every Auto EQ step.
    private var appliedGains: [Double] = Array(repeating: 0, count: eqBandCount)
    private var engine: Engine?
    /// Serial queue for Core Audio unit setup and teardown, which can block for seconds on Bluetooth devices.
    private let audioQueue = DispatchQueue(label: "SyncDelay.engine", qos: .userInitiated)
    private var engineGeneration = 0
    private let volumeWriter = HardwareVolumeWriter()
    private var tickTimer: Timer?
    private var tick = 0
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var refreshTask: Task<Void, Never>?
    private var lastPositions: (written: UInt32, read: UInt32)?
    private var stalledSeconds = 0
    private var recentRestarts: [Date] = []

    var inputDevices: [DeviceChoice] { devices.filter { $0.inputChannels >= 2 } }
    var outputDevices: [DeviceChoice] { devices.filter { $0.outputChannels >= 2 } }
    var selectedOutput: OutputDevice? { outputs.first { $0.id == selectedOutputUID } ?? outputs.first }

    init() {
        let defaults = UserDefaults.standard
        inputUID = defaults.string(forKey: "inputUID") ?? "BlackHole2ch_UID"
        outputUID = defaults.string(forKey: "outputUID") ?? ""
        deviceDelays = defaults.dictionary(forKey: "deviceDelays") as? [String: Double] ?? [:]
        autoStart = defaults.bool(forKey: "autoStart")
        volume = defaults.object(forKey: "volume") as? Double ?? 1
        eqEnabled = defaults.bool(forKey: "eqEnabled")
        eqPreset = defaults.string(forKey: "eqPreset") ?? "Flat"
        let savedGains = defaults.array(forKey: "eqGains") as? [Double]
        eqGains = savedGains?.count == eqBandCount ? savedGains! : Array(repeating: 0, count: eqBandCount)
        autoEQ = defaults.bool(forKey: "autoEQ")
        liveGains = eqGains
        appliedGains = eqGains
        refreshDevices()
        watchDevices()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in guard let self else { return }; Task { @MainActor in self.reloadOutputs() } }
        // Audio units often stop delivering audio after sleep; reconnect once the hardware is back.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard self.isRunning else { return }
                self.startEngine(note: "reconnected after sleep")
            }
        }
        // A second copy would play everything twice; it hands off to the running one and quits.
        if autoStart, !outputUID.isEmpty, alreadyRunningCopy == nil { start() }
    }
    deinit { engine?.stop(); tickTimer?.invalidate() }

    private func watchDevices() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in guard let self else { return }; Task { @MainActor in self.scheduleRefresh() } }
        deviceListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)
    }

    /// Device changes arrive in bursts (a Bluetooth connect or aggregate rebuild fires several); refresh once they settle.
    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.refreshDevices()
        }
    }

    func reloadOutputs() {
        guard !outputUID.isEmpty, let all = try? allDevices() else { outputs = []; return }
        // One pass over the device list instead of a full re-scan per aggregate member.
        var byUID: [String: (AudioDeviceID, String)] = [:]
        for id in all {
            if let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) { byUID[uid] = (id, stringProperty(id, kAudioObjectPropertyName) ?? "Unknown") }
        }
        guard let (outputID, _) = byUID[outputUID] else { outputs = []; return }
        // An aggregate lays its members' channels out back to back, in sub-device order.
        var nextChannel = 0
        outputs = outputMemberUIDs(outputID, uid: outputUID).compactMap { uid in
            guard let (id, name) = byUID[uid] else { return nil }
            let channels = Int((try? channelCount(id, scope: kAudioDevicePropertyScopeOutput)) ?? 0)
            defer { nextChannel += channels }
            guard channels > 0 else { return nil }
            return OutputDevice(id: uid, name: name, deviceID: id, firstChannel: nextChannel, channels: channels, symbol: deviceSymbol(id), volume: hardwareVolume(id))
        }
        migrateChannelDelays()
        if !outputs.contains(where: { $0.id == selectedOutputUID }) { selectedOutputUID = outputs.first?.id }
        applyDelays()
    }

    /// Versions before 1.4 had one delay applied to a set of channels. Carry it over to the speakers
    /// that owned those channels, once.
    private func migrateChannelDelays() {
        let defaults = UserDefaults.standard
        guard !outputs.isEmpty, defaults.object(forKey: "deviceDelays") == nil else { return }
        let oldDelay = defaults.object(forKey: "delayMS") as? Double ?? 0
        let oldChannels = Set((defaults.string(forKey: "delayedChannels") ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) })
        var delays: [String: Double] = [:]
        for output in outputs where (output.firstChannel..<output.firstChannel + output.channels).contains(where: oldChannels.contains) {
            delays[output.id] = oldDelay
        }
        deviceDelays = delays
    }

    func delay(for uid: String) -> Double { deviceDelays[uid] ?? 0 }
    func setDelay(_ uid: String, _ ms: Double) {
        deviceDelays[uid] = min(Self.maxDelay, max(0, ms.isFinite ? ms.rounded() : 0))
    }
    func adjustDelay(_ uid: String, by amount: Double) { setDelay(uid, delay(for: uid) + amount) }
    /// Nudges the selected speaker (keyboard shortcuts).
    func adjustSelectedDelay(by amount: Double) { if let uid = selectedOutput?.id { adjustDelay(uid, by: amount) } }

    /// Per-channel delays in frames, from each speaker's delay and the channels it occupies.
    private func channelDelayFrames(sampleRate: Double) -> [UInt32] {
        var frames = [UInt32](repeating: 0, count: maxChannels)
        for output in outputs {
            let value = UInt32((delay(for: output.id) * sampleRate / 1000).rounded())
            for channel in output.firstChannel..<min(maxChannels, output.firstChannel + output.channels) { frames[channel] = value }
        }
        return frames
    }
    private func applyDelays() { guard let engine else { return }; engine.ring.setChannelDelays(channelDelayFrames(sampleRate: engine.sampleRate)) }

    func setOutputVolume(_ uid: String, _ value: Double) {
        guard let index = outputs.firstIndex(where: { $0.id == uid }) else { return }
        volumeWriter.set(outputs[index].deviceID, value)
        outputs[index].volume = value
    }

    func refreshDevices() {
        do {
            devices = try allDevices().compactMap { id in
                guard let name = stringProperty(id, kAudioObjectPropertyName), let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else { return nil }
                return DeviceChoice(id: uid, name: name, uid: uid,
                    inputChannels: (try? channelCount(id, scope: kAudioDevicePropertyScopeInput)) ?? 0,
                    outputChannels: (try? channelCount(id, scope: kAudioDevicePropertyScopeOutput)) ?? 0)
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if !devices.contains(where: { $0.uid == inputUID }), let blackHole = devices.first(where: { $0.name.localizedCaseInsensitiveContains("BlackHole") }) { inputUID = blackHole.uid }
            if isRunning || isConnecting {
                if !devices.contains(where: { $0.uid == inputUID }) || !devices.contains(where: { $0.uid == outputUID }) {
                    stop(); hasError = true; status = "A selected device disconnected. Reconnect it and press Start Sync."
                }
            } else if !hasError || status.hasPrefix("A selected device") { hasError = false; status = "Ready to connect" }
            reloadOutputs()
        } catch { hasError = true; status = error.localizedDescription }
    }

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startEngine()
        case .notDetermined:
            status = "Allow microphone access to receive audio from BlackHole…"
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    if granted {
                        self.startEngine()
                    } else {
                        self.hasError = true
                        self.status = "Microphone access is required. Enable Sync Delay in System Settings → Privacy & Security → Microphone."
                    }
                }
            }
        case .denied, .restricted:
            hasError = true
            status = "Microphone access is required. Enable Sync Delay in System Settings → Privacy & Security → Microphone."
        @unknown default:
            hasError = true
            status = "Unable to determine microphone permission."
        }
    }

    /// Stops the current engine on the audio queue and invalidates any start still in flight.
    private func tearDownEngine() {
        engineGeneration += 1
        if let old = engine { engine = nil; audioQueue.async { old.stop() } }
        isRunning = false; isConnecting = false
        stopTicks()
    }

    private func startEngine(note: String? = nil) {
        tearDownEngine()
        do {
            guard !inputUID.isEmpty, !outputUID.isEmpty else { throw NSError(domain: "SyncDelay", code: 1, userInfo: [NSLocalizedDescriptionKey: "Select both an input device and an Aggregate Device."]) }
            let (inputID, inputName) = try findDevice(inputUID)
            let (outputID, outputName) = try findDevice(outputUID)
            let inputs = try channelCount(inputID, scope: kAudioDevicePropertyScopeInput)
            guard inputs >= 2 else { throw NSError(domain: "SyncDelay", code: 1, userInfo: [NSLocalizedDescriptionKey: "The selected input is not stereo."]) }
            let outputs = try channelCount(outputID, scope: kAudioDevicePropertyScopeOutput)
            guard outputs >= 2 else { throw NSError(domain: "SyncDelay", code: 1, userInfo: [NSLocalizedDescriptionKey: "The selected output has fewer than two channels."]) }
            let sampleRate = 48_000.0
            if self.outputs.isEmpty { reloadOutputs() }
            let engine = Engine(sampleRate: sampleRate, channelDelays: channelDelayFrames(sampleRate: sampleRate))
            engine.ring.setGain(gainValue)
            engine.eq.set(gains: appliedGains, enabled: eqEnabled)
            let generation = engineGeneration
            isConnecting = true
            hasError = false
            status = "Connecting · \(inputName) → \(outputName)…"
            audioQueue.async { [weak self] in
                let failure: Error?
                do {
                    try engine.configure(inputDevice: inputID, outputDevice: outputID, outputChannelCount: outputs)
                    try engine.start()
                    failure = nil
                } catch { engine.stop(); failure = error }
                guard let self else { engine.stop(); return }
                Task { @MainActor in
                    guard generation == self.engineGeneration else {
                        // Stopped or restarted while this start was in flight.
                        self.audioQueue.async { engine.stop() }
                        return
                    }
                    self.isConnecting = false
                    if let failure { self.hasError = true; self.status = failure.localizedDescription; return }
                    self.engine = engine
                    self.isRunning = true
                    self.status = "In sync · \(inputName) → \(outputName) · \(outputs) channels" + (note.map { " · \($0)" } ?? "")
                    self.startTicks()
                }
            }
        } catch { hasError = true; status = error.localizedDescription }
    }

    func stop() { tearDownEngine(); hasError = false; status = "Stopped · your settings are saved" }
    private var gainValue: Float { muted ? 0 : Float(volume * volume) } // squared for a natural-feeling taper
    private func applyGain() { engine?.ring.setGain(gainValue) }
    private func applyEQ() { engine?.eq.set(gains: appliedGains, enabled: eqEnabled) }
    func setBand(_ band: Int, _ gain: Double) {
        var gains = eqGains; gains[band] = gain; eqGains = gains
        if EQPreset.all.first(where: { $0.name == eqPreset })?.gains != gains { eqPreset = "Custom" }
    }

    /// Typical long-term music balance per band (dB, relative) as measured by the analyzer.
    private static let referenceBalance: [Double] = [4, 3, 1, 0, -3, -7]
    private var autoSteps = 0
    /// Nudges each band so the song's measured balance moves toward the reference, then layers the preset on top.
    private func stepAutoEQ() {
        guard autoEQ, eqEnabled, let eq = engine?.eq else { return }
        let levels = eq.bandLevelsDB()
        let mean = levels.reduce(0, +) / Double(eqBandCount)
        guard mean > -70 else { return } // silence or a quiet gap: hold the current curve
        var correction = (0..<eqBandCount).map { min(6, max(-6, (Self.referenceBalance[$0] - (levels[$0] - mean)) * 0.5)) }
        let offset = correction.reduce(0, +) / Double(eqBandCount)
        correction = correction.map { $0 - offset }
        appliedGains = (0..<eqBandCount).map { band in
            let target = min(12, max(-12, eqGains[band] + correction[band]))
            return appliedGains[band] + (target - appliedGains[band]) * 0.04 // ~2.5 s glide
        }
        applyEQ()
        // The sliders only need to follow along; publishing every step redraws the whole window.
        autoSteps += 1
        if autoSteps % 5 == 0 { liveGains = appliedGains }
    }


    /// True when a Sync Delay window is on screen and not fully covered. The menu bar item doesn't count.
    private var windowVisible: Bool {
        NSApp.windows.contains { $0.isVisible && $0.canBecomeMain && $0.occlusionState.contains(.visible) }
    }

    /// One 20 Hz timer while running: meters (only when visible), Auto EQ at 10 Hz, and a 1 Hz stall watchdog.
    private func startTicks() {
        tickTimer?.invalidate()
        tick = 0; lastPositions = nil; stalledSeconds = 0
        let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.onTick() }
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }
    private func stopTicks() { tickTimer?.invalidate(); tickTimer = nil; meter.reset() }

    private func onTick() {
        guard let ring = engine?.ring else { return }
        tick += 1
        if windowVisible {
            func shape(_ peak: Float, _ previous: Float) -> Float {
                let db = 20 * log10(max(peak, 0.000_001))
                return max(min(1, max(0, (db + 60) / 60)), previous * 0.8)
            }
            let previous = meter.levels
            meter.update(left: shape(ring.peak(0), previous.left), right: shape(ring.peak(1), previous.right))
        } else {
            meter.reset()
        }
        if tick % 2 == 0 { stepAutoEQ() }
        if tick % 20 == 0 { checkForStall(ring) }
    }

    /// If either side of the ring stops moving for 3 seconds the devices stopped delivering audio
    /// (a Bluetooth speaker dropped out of the aggregate, a sample-rate switch, etc.). Reconnect,
    /// but give up after 3 tries in a minute so a missing device doesn't cause a restart loop.
    private func checkForStall(_ ring: AudioRing) {
        let now = ring.positions()
        defer { lastPositions = now }
        if ProcessInfo.processInfo.environment["SYNCDELAY_DEBUG"] != nil {
            let st = ring.stats; NSLog("SD stats err=%d under=%d drop=%d over=%d", st[0], st[1], st[2], st[3])
        }
        guard let last = lastPositions else { return }
        stalledSeconds = (last.written == now.written || last.read == now.read) ? stalledSeconds + 1 : 0
        guard stalledSeconds >= 3 else { return }
        recentRestarts = recentRestarts.filter { $0.timeIntervalSinceNow > -60 } + [Date()]
        if recentRestarts.count > 3 {
            stop(); hasError = true
            status = "Audio stopped flowing and reconnecting didn't help. Check your speakers, then press Start."
        } else {
            NSLog("Sync Delay: audio stalled, reconnecting")
            startEngine(note: "reconnected after audio stalled")
        }
    }
}

private struct LevelBar: View {
    let level: Float
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(level > 0.985 ? Color.red : Color.green).frame(width: max(3, geo.size.width * CGFloat(level)))
                    .opacity(level > 0.01 ? 1 : 0)
                    .animation(.linear(duration: 0.06), value: level)
            }
        }
        .frame(height: 5)
    }
}

private struct EQBandSlider: View {
    let label: String
    @Binding var gain: Double
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(spacing: 6) {
            Text(gain.rounded() == 0 ? "0" : String(format: "%+.0f", gain.rounded()))
                .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            GeometryReader { geo in
                let h = geo.size.height, y = CGFloat((12 - gain) / 24) * h, mid = h / 2
                ZStack(alignment: .top) {
                    Capsule().fill(.quaternary).frame(width: 4, height: h)
                    Rectangle().fill(.tertiary).frame(width: 12, height: 1).offset(y: mid)
                    Capsule().fill(isEnabled ? Color.accentColor : Color.secondary)
                        .frame(width: 4, height: abs(y - mid)).offset(y: min(y, mid))
                    Circle().fill(.white).shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
                        .frame(width: 16, height: 16).offset(y: y - 8)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .animation(isEnabled ? nil : .easeInOut(duration: 0.5), value: gain)
                .gesture(DragGesture(minimumDistance: 0).onChanged { g in gain = min(12, max(-12, 12 - Double(g.location.y / h) * 24)) })
                .onTapGesture(count: 2) { gain = 0 }
            }
            .frame(height: 130)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct ClearInitialFocus: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { view.window?.makeFirstResponder(nil) }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// A small dot beside the status: green and gently pulsing while in sync.
private struct StatusDot: View {
    let running: Bool, connecting: Bool, error: Bool
    @State private var pulse = false
    private var color: Color { error ? .red : running ? .green : connecting ? .orange : Color.secondary.opacity(0.5) }
    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .overlay(Circle().stroke(color.opacity(running ? 0.5 : 0), lineWidth: 6).scaleEffect(pulse ? 1.6 : 0.6).opacity(pulse ? 0 : 1))
            .animation(running ? .easeOut(duration: 1.6).repeatForever(autoreverses: false) : .default, value: pulse)
            .onAppear { pulse = true }
            .onChange(of: running) { _ in pulse.toggle(); DispatchQueue.main.async { pulse = true } }
            .animation(.easeInOut(duration: 0.25), value: color)
    }
}

/// Springy animation shared by delay changes, so nudges and the number move together.
private let nudgeAnimation = Animation.spring(response: 0.3, dampingFraction: 0.8)

/// One speaker: its delay (the main control) and its hardware volume.
private struct SpeakerRow: View {
    @ObservedObject var model: SyncDelayModel
    let output: OutputDevice
    let selected: Bool

    private var delay: Binding<Double> {
        Binding(get: { model.delay(for: output.id) }, set: { model.setDelay(output.id, $0) })
    }
    private func nudge(_ amount: Double) {
        model.selectedOutputUID = output.id
        withAnimation(nudgeAnimation) { model.adjustDelay(output.id, by: amount) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: output.symbol)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 22)
                Text(output.name).fontWeight(.medium).lineLimit(1).truncationMode(.tail).help(output.name)
                Spacer(minLength: 8)
                DelayValue(value: delay, active: model.delay(for: output.id) > 0)
            }
            HStack(spacing: 6) {
                Text("Delay").font(.callout).foregroundStyle(.secondary).frame(width: 50, alignment: .leading)
                Slider(value: delay, in: 0...1_000).labelsHidden()
            }
            HStack(spacing: 4) {
                Spacer().frame(width: 50)
                ForEach([-10.0, -5, -1], id: \.self) { step in NudgeButton(step: step) { nudge(step) } }
                Spacer(minLength: 8)
                ForEach([1.0, 5, 10], id: \.self) { step in NudgeButton(step: step) { nudge(step) } }
            }
            HStack(spacing: 6) {
                Text("Volume").font(.callout).foregroundStyle(.secondary).frame(width: 50, alignment: .leading)
                if let volume = output.volume {
                    Image(systemName: "speaker.fill").font(.caption).foregroundStyle(.tertiary).frame(width: 20)
                    Slider(value: Binding(get: { volume }, set: { model.setOutputVolume(output.id, $0) }), in: 0...1).labelsHidden()
                    Text("\(Int((volume * 100).rounded()))%")
                        .monospacedDigit().font(.callout).foregroundStyle(.secondary).frame(width: 38, alignment: .trailing)
                } else {
                    Text("Set on the device").font(.callout).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(selected ? 0.07 : 0))
                .padding(.horizontal, -8).padding(.vertical, -2)
        )
        .contentShape(Rectangle())
        .onTapGesture { model.selectedOutputUID = output.id }
        .animation(.easeOut(duration: 0.2), value: selected)
    }
}

/// The big delay number. It rolls to new values; click it to type an exact one.
private struct DelayValue: View {
    @Binding var value: Double
    let active: Bool
    @State private var editing = false
    @State private var draft = 0.0
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            if editing {
                TextField("", value: $draft, format: .number.precision(.fractionLength(0)))
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .font(.system(.title3, design: .rounded).weight(.semibold).monospacedDigit())
                    .frame(width: 60)
                    .focused($focused)
                    .onSubmit { commit() }
                    .onChange(of: focused) { isFocused in if !isFocused { commit() } }
                    .onExitCommand { editing = false }
            } else {
                Text("\(Int(value.rounded()))")
                    .font(.system(.title3, design: .rounded).weight(.semibold).monospacedDigit())
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                    .contentTransition(.numericText(countsDown: false))
                    .frame(minWidth: 60, alignment: .trailing)
                    .contentShape(Rectangle())
                    .onTapGesture { draft = value; editing = true; DispatchQueue.main.async { focused = true } }
                    .help("Click to type an exact delay")
            }
            Text("ms").font(.callout).foregroundStyle(.secondary)
        }
    }
    private func commit() {
        guard editing else { return }
        editing = false
        withAnimation(nudgeAnimation) { value = draft }
    }
}

/// A small pill that steps the delay; it squishes when pressed and brightens on hover.
private struct NudgeButton: View {
    let step: Double
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Text(step > 0 ? "+\(Int(step))" : "−\(Int(-step))")
                .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                .frame(minWidth: 30, minHeight: 20)
                .padding(.horizontal, 2)
                .background(Capsule().fill(hovering ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.quaternary)))
                .contentShape(Capsule())
        }
        .buttonStyle(SquishStyle())
        .foregroundStyle(.secondary)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help("\(step > 0 ? "Add" : "Remove") \(Int(abs(step))) ms")
    }
}

private struct SquishStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

/// The two level bars watch the meter on their own, so meter updates don't redraw the rest of the window.
private struct MeterRow: View {
    @ObservedObject var meter: MeterModel
    var body: some View {
        LabeledContent("Level") {
            VStack(spacing: 3) { LevelBar(level: meter.levels.left); LevelBar(level: meter.levels.right) }.frame(width: 160)
        }
    }
}

/// Menu bar controls, so sync keeps running and stays reachable with the window closed.
private struct MenuBarContent: View {
    @ObservedObject var model: SyncDelayModel
    @Environment(\.openWindow) private var openWindow

    private var summary: String {
        if model.isRunning { return model.muted ? "In sync · muted" : "In sync" }
        if model.isConnecting { return "Connecting…" }
        return model.hasError ? "Not running · open the window for details" : "Stopped"
    }

    private func showWindow() { showMainWindow(fallback: openWindow) }

    var body: some View {
        Text(summary)
        if model.isRunning || model.isConnecting {
            Button("Stop Sync") { model.stop() }
        } else {
            Button("Start Sync") { model.start() }
        }
        Divider()
        ForEach(model.outputs) { output in
            Menu("\(output.name): \(Int(model.delay(for: output.id))) ms") {
                Button("+10 ms") { model.adjustDelay(output.id, by: 10) }
                Button("+5 ms") { model.adjustDelay(output.id, by: 5) }
                Button("+1 ms") { model.adjustDelay(output.id, by: 1) }
                Button("−1 ms") { model.adjustDelay(output.id, by: -1) }
                Button("−5 ms") { model.adjustDelay(output.id, by: -5) }
                Button("−10 ms") { model.adjustDelay(output.id, by: -10) }
                Divider()
                Button("No delay") { model.setDelay(output.id, 0) }
            }
        }
        Toggle("Mute", isOn: $model.muted)
        Divider()
        Button("Open Sync Delay") { showWindow() }
        Button("Check for Updates…") { Updater.shared.check(userInitiated: true); showWindow() }
        Divider()
        Button("Quit Sync Delay") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

private let mainWindowID = "main"

/// Brings the main window back. SwiftUI keeps the closed window object (id "main") alive but
/// `openWindow` doesn't re-show it, so order the existing window front and only fall back to
/// `openWindow` if it's really gone.
@MainActor
private func showMainWindow(fallback: OpenWindowAction? = nil) {
    NSApp.setActivationPolicy(.regular)
    if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == mainWindowID }) {
        window.makeKeyAndOrderFront(nil)
    } else {
        fallback?(id: mainWindowID)
    }
    NSApp.activate(ignoringOtherApps: true)
}

/// Another copy of Sync Delay (same bundle ID) that was already running when this one launched.
private let alreadyRunningCopy: NSRunningApplication? = NSRunningApplication
    .runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.syncdelay.app")
    .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }

private struct ContentView: View {
    @ObservedObject var model: SyncDelayModel
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
        Form {
            Section("Devices") {
                Picker("Input", selection: $model.inputUID) {
                    Text("None").tag("")
                    ForEach(model.inputDevices) { Text($0.name).tag($0.uid) }
                }
                Picker("Output", selection: $model.outputUID) {
                    Text("None").tag("")
                    ForEach(model.outputDevices) { Text($0.name).tag($0.uid) }
                }
            }

            Section {
                if model.outputs.isEmpty {
                    Text(model.outputUID.isEmpty ? "Choose an output above to see its speakers." : "No speakers found in this output.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.outputs) { output in
                        SpeakerRow(model: model, output: output, selected: model.outputs.count > 1 && output.id == model.selectedOutput?.id)
                    }
                }
            } header: {
                Text("Speakers")
            } footer: {
                if model.outputs.count > 1 {
                    Text("Delay whichever speaker plays first until it lines up with the slowest one; that one usually stays at 0. ⌘← ⌘→ nudge the highlighted speaker by 1 ms; add ⌥ for 5 or ⇧ for 10.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("Volume") {
                HStack(spacing: 8) {
                    Button { model.muted.toggle() } label: {
                        Image(systemName: model.muted || model.volume == 0 ? "speaker.slash.fill" : (model.volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"))
                            .frame(width: 18)
                    }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .help("Mute (⇧⌘M)")
                    Slider(value: $model.volume, in: 0...1)
                        .onReceive(model.$volume.dropFirst()) { _ in model.muted = false }
                    Text("\(Int((model.volume * 100).rounded()))%")
                        .monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
                }
                if model.isRunning {
                    MeterRow(meter: model.meter)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }

            Section {
                HStack {
                    StatusDot(running: model.isRunning, connecting: model.isConnecting, error: model.hasError)
                    Text(model.status)
                        .font(.callout)
                        .foregroundStyle(model.hasError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    if model.isRunning || model.isConnecting {
                        Button("Stop") { model.stop() }.keyboardShortcut(".", modifiers: .command)
                    } else {
                        Button("Start") { model.start() }.keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent)
                    }
                }
                if let version = updater.availableVersion {
                    HStack {
                        Label("Sync Delay \(version) is available", systemImage: "arrow.down.circle")
                            .font(.callout)
                        Spacer()
                        Button(updater.isInstalling ? "Installing…" : "Install & Relaunch") { updater.install() }
                            .disabled(updater.isInstalling)
                    }
                }
                if let message = updater.message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Toggle("Start on launch", isOn: $model.autoStart)
                    Spacer()
                    Button("Refresh Devices") { model.refreshDevices() }.buttonStyle(.link)
                }
                .font(.callout)
                Text("Closing this window keeps sync running. Use the menu bar icon to reopen it or quit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .animation(.easeInOut(duration: 0.25), value: model.isRunning)
        .animation(.easeInOut(duration: 0.25), value: model.outputs.map(\.id))

        Form {
            Section("Equalizer") {
                Toggle("Equalizer", isOn: $model.eqEnabled)
                Picker("Preset", selection: $model.eqPreset) {
                    ForEach(EQPreset.all, id: \.name) { Text($0.name).tag($0.name) }
                    if model.eqPreset == "Custom" { Divider(); Text("Custom").tag("Custom") }
                }
                .disabled(!model.eqEnabled)
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Auto EQ", isOn: $model.autoEQ)
                    Text("Adjusts during each song, steering toward the preset's sound.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .disabled(!model.eqEnabled)
                HStack(spacing: 0) {
                    ForEach(0..<eqBandCount, id: \.self) { band in
                        EQBandSlider(
                            label: eqFrequencies[band] >= 1_000 ? "\(Int(eqFrequencies[band] / 1_000))k" : "\(Int(eqFrequencies[band]))",
                            gain: Binding(get: { model.liveGains[band] }, set: { model.setBand(band, $0) }))
                    }
                }
                .padding(.vertical, 4)
                .disabled(!model.eqEnabled || model.autoEQ)
                .opacity(model.eqEnabled ? 1 : 0.5)
                HStack {
                    if model.autoEQ && model.eqEnabled {
                        Text(model.isRunning ? "Auto EQ is adjusting live" : "Auto EQ starts when sync is running")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset to Preset") {
                        if let p = EQPreset.all.first(where: { $0.name == model.eqPreset }) { model.eqGains = p.gains } else { model.eqPreset = "Flat" }
                    }
                    .disabled(!model.eqEnabled)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 360)
        }
        .frame(height: max(470, 420 + CGFloat(max(1, model.outputs.count)) * 140 + (model.outputs.count > 1 ? 40 : 0) + (model.isRunning ? 36 : 0)) + (updater.availableVersion == nil ? 0 : 44) + (updater.message == nil ? 0 : 24))
        .background(ClearInitialFocus())
        .background {
            // Keyboard nudges for the highlighted speaker.
            ZStack {
                Button("") { withAnimation(nudgeAnimation) { model.adjustSelectedDelay(by: -10) } }.keyboardShortcut(.leftArrow, modifiers: [.command, .shift])
                Button("") { withAnimation(nudgeAnimation) { model.adjustSelectedDelay(by: -5) } }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("") { withAnimation(nudgeAnimation) { model.adjustSelectedDelay(by: -1) } }.keyboardShortcut(.leftArrow, modifiers: .command)
                Button("") { withAnimation(nudgeAnimation) { model.adjustSelectedDelay(by: 1) } }.keyboardShortcut(.rightArrow, modifiers: .command)
                Button("") { withAnimation(nudgeAnimation) { model.adjustSelectedDelay(by: 5) } }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("") { withAnimation(nudgeAnimation) { model.adjustSelectedDelay(by: 10) } }.keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
            }
            .opacity(0).allowsHitTesting(false)
        }
        .onAppear { NSApp.setActivationPolicy(.regular) }
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Keep running (and syncing) with no window open; the menu bar item reopens it or quits.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    /// Opening the app again (Finder, Spotlight, Dock) while it runs with no window shows the window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { Task { @MainActor in showMainWindow() } }
        return false
    }
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard let other = alreadyRunningCopy else { return }
        // Ask the running copy to show its window (sends it a reopen event), then quit this one.
        if let url = other.bundleURL {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
        } else {
            NSApp.terminate(nil)
        }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let path = Bundle.main.path(forResource: "AppIcon", ofType: "png"), let icon = NSImage(contentsOfFile: path) {
            NSApplication.shared.applicationIconImage = icon
        }
        // Drop the Dock icon while the window is closed; the app lives in the menu bar until it reopens.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            guard let closing = note.object as? NSWindow, closing.canBecomeMain else { return }
            let othersOpen = NSApp.windows.contains { $0 !== closing && $0.isVisible && $0.canBecomeMain }
            if !othersOpen { NSApp.setActivationPolicy(.accessory) }
        }
        Task { @MainActor in Updater.shared.check() }
        // The app can run in the menu bar for weeks, so look again once a day too.
        Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { _ in Task { @MainActor in Updater.shared.check() } }
    }
}

@main
private struct SyncDelayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = SyncDelayModel()

    var body: some Scene {
        Window("Sync Delay", id: mainWindowID) { ContentView(model: model) }
            .commands {
                CommandGroup(after: .appInfo) {
                    Button("Check for Updates…") { Updater.shared.check(userInitiated: true) }
                }
            }
            .windowResizability(.contentSize)
        MenuBarExtra {
            MenuBarContent(model: model)
        } label: {
            Image(systemName: model.isRunning ? "speaker.wave.2.circle.fill" : "speaker.slash.circle")
        }
    }
}
