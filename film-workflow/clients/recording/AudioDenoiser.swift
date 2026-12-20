import Accelerate
import Foundation

/// Post-recording spectral audio denoiser powered by Accelerate (`vDSP`).
///
/// Uses a gentle 70 Hz Butterworth high-pass filter followed by 75%-overlap STFT
/// Ephraim-Malah decision-directed Wiener noise reduction with automatic noise-floor
/// estimation, preserving voice clarity without musical-noise artifacts.
nonisolated enum AudioDenoiser {
    /// Denoises an audio file and writes the processed output in `format` and `quality`.
    @concurrent
    static func denoise(
        inputURL: URL,
        outputURL: URL,
        format: AudioRecordingFormat,
        quality: AudioRecordingQuality,
        strength: Double = AudioDenoisePreset.balanced.strength,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Double {
        let clampedStrength = min(1.0, max(0.0, strength))
        let (channels, sampleRate) = try await AudioRecordingExporter.readFloatSamples(from: inputURL)
        let totalChannels = max(1, channels.count)

        var processed: [[Float]] = []
        processed.reserveCapacity(channels.count)

        for (idx, samples) in channels.enumerated() {
            try Task.checkCancellation()
            let denoised = denoiseChannel(samples, sampleRate: Double(sampleRate), strength: clampedStrength) { fraction in
                let overall = (Double(idx) + fraction) / Double(totalChannels) * 0.85
                progress?(overall)
            }
            processed.append(denoised)
        }

        return try await AudioRecordingExporter.writeSamples(
            channels: processed,
            sampleRate: sampleRate,
            to: outputURL,
            format: format,
            quality: quality
        ) { writeFraction in
            progress?(0.85 + writeFraction * 0.15)
        }
    }

    /// Pure single-channel Float32 denoiser (also directly unit-testable).
    static func denoiseChannel(
        _ input: [Float],
        sampleRate: Double,
        strength: Double = AudioDenoisePreset.balanced.strength,
        progress: ((Double) -> Void)? = nil
    ) -> [Float] {
        let count = input.count
        let clampedStrength = Float(min(1.0, max(0.0, strength)))
        guard count > 0, clampedStrength > 0.001, sampleRate > 0 else { return input }

        // 1. Gentle 70 Hz high-pass filter to remove sub-bass rumble / desk hum.
        let filtered = highPassFilter(input, sampleRate: sampleRate, cutoffHz: 70.0)

        // Choose FFT size proportional to sample rate (2048 at 44.1/48 kHz).
        let log2n: vDSP_Length
        if sampleRate >= 88_200 {
            log2n = 12 // 4096
        } else if sampleRate <= 24_000 {
            log2n = 10 // 1024
        } else {
            log2n = 11 // 2048
        }
        let fftSize = 1 << Int(log2n)
        let halfN = fftSize / 2
        let binCount = halfN + 1
        let hopSize = fftSize / 4

        guard count >= fftSize, let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return filtered
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        // Periodic Hann window for exact COLA reconstruction at 75% overlap.
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        // Pad signal by half a window on each side so edges reconstruct cleanly.
        let pad = hopSize * 2
        let paddedCount = count + pad * 2
        var padded = [Float](repeating: 0, count: paddedCount)
        padded.replaceSubrange(pad..<(pad + count), with: filtered)

        let frameCount = max(1, (paddedCount - fftSize) / hopSize + 1)

        // Pass 1: Analyze STFT frames and compute magnitude-squared spectra.
        var realFrames = Array(repeating: [Float](repeating: 0, count: halfN), count: frameCount)
        var imagFrames = Array(repeating: [Float](repeating: 0, count: halfN), count: frameCount)
        var powerFrames = Array(repeating: [Float](repeating: 0, count: binCount), count: frameCount)
        var frameEnergies = [Float](repeating: 0, count: frameCount)

        var windowed = [Float](repeating: 0, count: fftSize)
        var tempReal = [Float](repeating: 0, count: halfN)
        var tempImag = [Float](repeating: 0, count: halfN)

        for f in 0..<frameCount {
            let start = f * hopSize
            padded.withUnsafeBufferPointer { src in
                vDSP_vmul(src.baseAddress!.advanced(by: start), 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
            }

            tempReal.withUnsafeMutableBufferPointer { rBuf in
                tempImag.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    windowed.withUnsafeBytes { raw in
                        let complexPtr = raw.bindMemory(to: DSPComplex.self)
                        vDSP_ctoz(complexPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }

            realFrames[f] = tempReal
            imagFrames[f] = tempImag

            // Extract power per bin (bin 0 = DC in real[0], bin halfN = Nyquist in imag[0]).
            var power = [Float](repeating: 0, count: binCount)
            power[0] = tempReal[0] * tempReal[0]
            power[halfN] = tempImag[0] * tempImag[0]
            var energy = power[0] + power[halfN]
            for k in 1..<halfN {
                let p = tempReal[k] * tempReal[k] + tempImag[k] * tempImag[k]
                power[k] = p
                energy += p
            }
            powerFrames[f] = power
            frameEnergies[f] = energy
            if f % 64 == 0 {
                progress?(Double(f) / Double(frameCount) * 0.45)
            }
        }

        // Pass 2: Estimate stationary noise floor from quietest active frames.
        let noisePSD = estimateNoisePSD(powerFrames: powerFrames, frameEnergies: frameEnergies, binCount: binCount)

        // Pass 3: Ephraim-Malah decision-directed Wiener spectral attenuation & overlap-add synthesis.
        let alpha: Float = 0.96
        let overSubtraction: Float = 0.45 + 2.55 * clampedStrength
        let gainFloor: Float = pow(10.0, -(6.0 + 24.0 * clampedStrength) / 20.0)
        let invScale: Float = 1.0 / Float(2 * fftSize)

        var prevGain = [Float](repeating: 1.0, count: binCount)
        var prevPower = [Float](repeating: 0.0, count: binCount)
        var gains = [Float](repeating: 1.0, count: binCount)
        var smoothedGains = [Float](repeating: 1.0, count: binCount)

        var outputPadded = [Float](repeating: 0, count: paddedCount)
        var windowSqNorm = [Float](repeating: 0, count: paddedCount)
        var windowSq = [Float](repeating: 0, count: fftSize)
        vDSP_vsq(window, 1, &windowSq, 1, vDSP_Length(fftSize))

        var synthTime = [Float](repeating: 0, count: fftSize)

        for f in 0..<frameCount {
            let power = powerFrames[f]
            for k in 0..<binCount {
                let n = max(noisePSD[k], 1e-12)
                let gamma = power[k] / n
                let priorTerm: Float = f == 0
                    ? max(gamma - 1.0, 0.0)
                    : alpha * (prevGain[k] * prevGain[k] * prevPower[k] / n) + (1.0 - alpha) * max(gamma - 1.0, 0.0)
                let xi = max(priorTerm, 1e-6)
                let wiener = xi / (xi + overSubtraction)
                gains[k] = max(gainFloor, min(1.0, wiener))
            }

            // Light 3-tap frequency smoothing suppresses isolated musical-noise peaks.
            smoothedGains[0] = gains[0]
            smoothedGains[halfN] = gains[halfN]
            for k in 1..<halfN {
                smoothedGains[k] = 0.2 * gains[k - 1] + 0.6 * gains[k] + 0.2 * gains[k + 1]
            }

            prevGain = smoothedGains
            prevPower = power

            var r = realFrames[f]
            var im = imagFrames[f]
            r[0] *= smoothedGains[0]
            im[0] *= smoothedGains[halfN]
            for k in 1..<halfN {
                let g = smoothedGains[k]
                r[k] *= g
                im[k] *= g
            }

            r.withUnsafeMutableBufferPointer { rBuf in
                im.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
                    synthTime.withUnsafeMutableBytes { raw in
                        let complexPtr = raw.bindMemory(to: DSPComplex.self)
                        vDSP_ztoc(&split, 1, complexPtr.baseAddress!, 2, vDSP_Length(halfN))
                    }
                }
            }

            // Apply inverse FFT scale and synthesis Hann window, then overlap-add.
            var scale = invScale
            vDSP_vsmul(synthTime, 1, &scale, &synthTime, 1, vDSP_Length(fftSize))
            vDSP_vmul(synthTime, 1, window, 1, &synthTime, 1, vDSP_Length(fftSize))

            let start = f * hopSize
            for i in 0..<fftSize {
                outputPadded[start + i] += synthTime[i]
                windowSqNorm[start + i] += windowSq[i]
            }

            if f % 64 == 0 {
                progress?(0.45 + Double(f) / Double(frameCount) * 0.55)
            }
        }

        // Normalize by accumulated squared window and unpad.
        var output = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let norm = windowSqNorm[pad + i]
            let val = norm > 1e-6 ? outputPadded[pad + i] / norm : filtered[i]
            output[i] = max(-1.0, min(1.0, val))
        }
        progress?(1.0)
        return output
    }

    private static func estimateNoisePSD(
        powerFrames: [[Float]],
        frameEnergies: [Float],
        binCount: Int
    ) -> [Float] {
        let frameCount = powerFrames.count
        guard frameCount > 0 else { return [Float](repeating: 1e-12, count: binCount) }

        // Exclude strictly zero frames (e.g. edge padding) unless all frames are zero.
        let nonZeroIndices = frameEnergies.indices.filter { frameEnergies[$0] > 1e-12 }
        let candidates = nonZeroIndices.isEmpty ? Array(frameEnergies.indices) : nonZeroIndices
        let sorted = candidates.sorted { frameEnergies[$0] < frameEnergies[$1] }

        // Quietest 15% of frames represent the ambient room/mic noise floor.
        let sampleCount = max(3, min(sorted.count, Int(ceil(Double(sorted.count) * 0.15))))
        let quietIndices = Array(sorted.prefix(sampleCount))

        var noise = [Float](repeating: 0, count: binCount)
        let invCount = 1.0 / Float(quietIndices.count)
        for idx in quietIndices {
            let p = powerFrames[idx]
            for k in 0..<binCount {
                noise[k] += p[k] * invCount
            }
        }
        return noise
    }

    /// 2nd-order Butterworth high-pass biquad filter.
    private static func highPassFilter(_ input: [Float], sampleRate: Double, cutoffHz: Double) -> [Float] {
        guard cutoffHz > 0, cutoffHz < sampleRate * 0.45 else { return input }
        let omega = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW = cos(omega)
        let sinW = sin(omega)
        let alpha = sinW / sqrt(2.0)

        let b0 = (1.0 + cosW) / 2.0
        let b1 = -(1.0 + cosW)
        let b2 = (1.0 + cosW) / 2.0
        let a0 = 1.0 + alpha
        let a1 = -2.0 * cosW
        let a2 = 1.0 - alpha

        let coeffs: [Double] = [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
        guard let setup = vDSP_biquad_CreateSetup(coeffs, 1) else { return input }
        defer { vDSP_biquad_DestroySetup(setup) }

        var delay = [Float](repeating: 0, count: 4)
        var output = [Float](repeating: 0, count: input.count)
        vDSP_biquad(setup, &delay, input, 1, &output, 1, vDSP_Length(input.count))
        return output
    }
}
