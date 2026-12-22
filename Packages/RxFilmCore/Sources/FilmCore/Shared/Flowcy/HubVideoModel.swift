import Foundation

nonisolated extension HubModelPackage {
    /// An install keeps its own repository, revision and identity even when a
    /// compatible worker also ships with a sample checkpoint.
    var videoModel: LocalVideoModelDescriptor? {
        guard variant == nil else { return nil }
        let paths = Set(files.map(\.path))
        if paths.contains("model_index.json") {
            return diffusersModel(paths: paths)
        }

        // Native Wan layouts have auxiliary pickle/ONNX files. Only accept
        // trusted companions and config, allowing fine-tuned safetensors.
        guard paths.contains("models_t5_umt5-xxl-enc-bf16.pth") else { return nil }
        let byPath = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        // The Swift worker's original manifest uses SHA-256 even for small
        // Git files. The Hub API identifies these by their Git blob IDs.
        let nativeBlobs = [
            "config.json": "d203bef600b2f3c64fe1f5f53d70a2087f4ccd2f",
            "google/umt5-xxl/special_tokens_map.json": "14855e7052ffbb595057dfd791d293c1c940db2c",
            "google/umt5-xxl/tokenizer_config.json": "4e1cc1cd85599ce0b47fd0a746af188fe4043ff2"
        ]
        for template in LocalVideoModelCatalog.bundled {
            guard template.files.allSatisfy({ file in
                if file.component == .license { return true }
                guard let input = byPath[file.path] else { return false }
                if template.pythonRuntime == nil, let blob = nativeBlobs[file.path], input.gitBlobID == blob { return true }
                return file.path.hasSuffix(".safetensors") || input.digest == file.digest
            }) else { continue }
            let expected = Set(template.files.map(\.path))
            guard paths.subtracting(expected).allSatisfy({ $0.lowercased().hasPrefix("license") }) else { continue }
            return LocalVideoModelDescriptor(
                id: id, displayName: displayName, summary: template.summary, repository: repository, revision: revision,
                files: files, presets: template.presets, defaultPresetID: template.defaultPresetID,
                stepRange: template.stepRange, defaultSteps: template.defaultSteps,
                minimumMemoryGB: template.minimumMemoryGB, recommendedMemoryGB: template.recommendedMemoryGB,
                workerModelName: template.workerModelName, runtimeVersion: template.runtimeVersion,
                license: license ?? "Unknown", pythonRuntime: template.pythonRuntime)
        }
        return nil
    }

    static func videoTask(for pipeline: String?) -> String? {
        guard let name = pipeline?.lowercased(), name.hasSuffix("pipeline") else { return nil }
        if name.contains("imagetovideo") || name.contains("image2video") || name.contains("i2v") { return "image-to-video" }
        if name.contains("videotovideo") || name.contains("video2video") { return nil }
        return name.contains("video") || name.contains("t2v") ? "text-to-video" : nil
    }

    private func diffusersModel(paths: Set<String>) -> LocalVideoModelDescriptor? {
        let task = task ?? Self.videoTask(for: pipelineClass)
        guard task == "text-to-video" || task == "image-to-video",
              paths.contains("scheduler/scheduler_config.json"),
              paths.contains("vae/config.json"),
              paths.contains(where: { $0.hasPrefix("vae/") && $0.hasSuffix(".safetensors") }),
              ["transformer", "unet"].contains(where: { component in
                  paths.contains(component + "/config.json") &&
                  paths.contains(where: { $0.hasPrefix(component + "/") && $0.hasSuffix(".safetensors") })
              }), Self.completeShards(paths) else { return nil }

        let runtime: PythonVideoRuntime = task == "image-to-video" ? .diffusersImage : .diffusersText
        let bytes = files.filter { $0.path.hasSuffix(".safetensors") }.reduce(Int64(0)) { $0 + $1.size }
        let memory = max(8, Int(ceil(Double(bytes) / 1_073_741_824)) + 4)
        let presets = [17, 33, 49, 81].map {
            LocalVideoPreset(id: "480p-\($0)f", frames: $0, width: 832, height: 480, fps: 16,
                             estimatedPeakMemoryGB: Double(memory), isBenchmarked: false)
        }
        return LocalVideoModelDescriptor(
            id: id, displayName: displayName, summary: String(localized: "Experimental Diffusers video on Metal. Setup checks the pipeline and loads the weights."),
            repository: repository, revision: revision, files: files, presets: presets, defaultPresetID: presets[0].id,
            stepRange: 1...100, defaultSteps: 30, minimumMemoryGB: memory + 4, recommendedMemoryGB: memory + 8,
            workerModelName: runtime.rawValue, runtimeVersion: runtime.runtimeVersion,
            license: license ?? "Unknown", pythonRuntime: runtime)
    }

    private static func completeShards(_ paths: Set<String>) -> Bool {
        var counts: [String: Set<Substring>] = [:]
        var totals: [String: Int] = [:]
        for path in paths {
            guard let match = path.wholeMatch(of: #/(.+)-([0-9]{5})-of-([0-9]{5})\.safetensors/#) else { continue }
            let prefix = String(match.1)
            guard let index = Int(match.2), let total = Int(match.3), index > 0, index <= total,
                  totals[prefix] == nil || totals[prefix] == total else { return false }
            totals[prefix] = total
            counts[prefix, default: []].insert(match.2)
        }
        return totals.allSatisfy { counts[$0.key]?.count == $0.value }
    }
}
