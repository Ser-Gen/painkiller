// Verifies the generated alarm tone by measuring the waveform rather than trusting it
// by ear. Guards the shape of the sound: four beeps per loop, no clipping, and a seam
// that does not click when the buffer repeats.
import AVFoundation
import Foundation

let sr = 44100.0
guard let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1),
      let buffer = AlarmSound.makePattern(format: format),
      let samples = buffer.floatChannelData?[0] else {
    check("pattern generates", false, "makePattern returned nil")
    summarize()
}

let count = Int(buffer.frameLength)
var peak: Float = 0
var sumSquares = 0.0
for i in 0..<count {
    peak = max(peak, abs(samples[i]))
    sumSquares += Double(samples[i]) * Double(samples[i])
}
let rms = (sumSquares / Double(count)).squareRoot()
let seconds = Double(count) / sr

check("loop is roughly 1.4 s", abs(seconds - 1.42) < 0.05, String(format: "%.3f s", seconds))
check("audible", peak > 0.5, String(format: "peak %.3f", peak))
check("does not clip", peak <= 1.0, String(format: "peak %.3f", peak))
check("carries energy", rms > 0.15, String(format: "rms %.3f", rms))

// Envelope = sliding max over 3 ms, which spans several cycles at 1 kHz. Thresholding
// raw samples instead would shatter each beep at every zero crossing.
let window = Int(0.003 * sr)
var beeps: [(start: Double, length: Double)] = []
var inBeep = false
var beepStart = 0
for i in 0..<count {
    var envelope: Float = 0
    for j in max(0, i - window)...min(count - 1, i + window) { envelope = max(envelope, abs(samples[j])) }
    let loud = envelope > 0.15
    if loud && !inBeep { inBeep = true; beepStart = i }
    else if !loud && inBeep {
        inBeep = false
        beeps.append((Double(beepStart) / sr, Double(i - beepStart) / sr))
    }
}
if inBeep { beeps.append((Double(beepStart) / sr, Double(count - beepStart) / sr)) }

check("four beeps per loop", beeps.count == 4, "\(beeps.count)")
if beeps.count == 4 {
    let lengths = beeps.map(\.length)
    check("beeps are ~110 ms", lengths.allSatisfy { abs($0 - 0.111) < 0.02 },
          lengths.map { String(format: "%.3f", $0) }.joined(separator: ", "))
    let gap = beeps[1].start - (beeps[0].start + beeps[0].length)
    check("burst gap is short", gap > 0.05 && gap < 0.15, String(format: "%.3f s", gap))
    let tail = seconds - (beeps[3].start + beeps[3].length)
    check("silence before repeating", tail > 0.4, String(format: "%.3f s", tail))
}

// A non-zero sample at either end would pop every time the buffer loops.
check("loop seam is silent", abs(samples[0]) < 0.001 && abs(samples[count - 1]) < 0.001,
      String(format: "first %.4f last %.4f", abs(samples[0]), abs(samples[count - 1])))

summarize()
