#if os(macOS)
import Foundation
import SwiftData

extension Notification.Name {
    /// Posted when `remotion_generate_image` saves a new image into a composition's
    /// `public/generated/`, so the parameters view can refresh its gallery.
    ///
    /// Declared here rather than in the agent because this handler is the only
    /// thing that posts it — it previously lived on the in-app Remotion agent,
    /// which no longer exists.
    static let remotionGeneratedImageWritten = Notification.Name("remotionGeneratedImageWritten")
}

/// The file/screenshot/image-gen toolset for Remotion compositions — the
/// library items whose footage is rendered from TSX. Agents call these to
/// iterate on a composition's source; the composition renders itself when a
/// sequence that uses it is rendered.
@MainActor
enum RemotionMCPHandlers {
    /// Shared by MCP tool descriptions and every in-app agent backend.
    static let authoringInstructions = """
        Compositions render natively with MotionSwift (Skia on Metal, no browser), which supports a defined \
        subset of Remotion. Code outside it fails to compile or render, so stay inside it. \
        Bundled imports, available without installation: react, remotion, @remotion/paths, @remotion/shapes, \
        @remotion/transitions (with /fade, /slide, /wipe), @remotion/three, @react-three/fiber, three, \
        three/addons/loaders/USDLoader.js, and @motionswift/map for OpenStreetMap, Apple Maps and Mapbox maps \
        with routes and markers. No other packages or subpath imports are available (no react-dom, drei, \
        leaflet, mapbox-gl, tsparticles, lottie or gif), and there is no npm installation, Node API or server code. \
        remotion APIs: useCurrentFrame, useVideoConfig, Composition, AbsoluteFill, Sequence, Series, Loop, Freeze, \
        interpolate, interpolateColors, Easing, spring, random, Img, staticFile, OffthreadVideo/Video, Audio, \
        delayRender/continueRender. Elements: div, span, p, h1–h6 and other block boxes, img, and inline svg shapes \
        (path, rect, circle, ellipse, line, polyline, polygon, g, gradients, clipPath, mask; no svg text). \
        No canvas, iframe, table, form elements, raw video/audio tags or dangerouslySetInnerHTML. \
        Style with inline style props only (no className, stylesheets or Tailwind): flexbox and absolute layout, \
        backgrounds and gradients, borders and radii, opacity, box-shadow, filter, mix-blend-mode, \
        backdrop-filter blur, clip-path, 2D/3D transforms, and text styling. \
        Declare each export on its own line (export const COMPOSITION_FPS = 30;), not comma-separated. \
        Drive all animation from useCurrentFrame(); no wall-clock time, timers or accumulated state. \
        Use Film Studio's 3D film tools for new 3D scenes. Only use ThreeCanvas for an existing or \
        explicitly requested Remotion composition. Import it from @remotion/three and set width and \
        height from useVideoConfig(). Meshes, \
        standard geometries and materials, lights, fog and USDZ models via useLoader(USDLoader, staticFile(...)) \
        are supported, but not textures, shadows or useFrame. \
        Use local assets via staticFile() from public/; give images an explicit width and height. \
        When the item's transparentBackground is true, the composition overlays other footage: give the root \
        AbsoluteFill no background and paint no full-frame fills, so only the graphics are opaque and the \
        video below shows through the transparent pixels.
        """

    static let descriptors: [MCPToolDescriptor] = [
        MCPToolDescriptor(
            name: "remotion_list_files",
            description: "List a Remotion composition's source files (relative paths under src/, public/, plus root configs). Pass `language` (BCP-47, e.g. 'zh-Hans') to inspect a translated variant; omit for original. Excludes node_modules / build output.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "language": ["type": "string", "description": "Optional BCP-47 language code for a translated variant (e.g. 'zh-Hans', 'ja'). Omit or empty for original."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_read_file",
            description: "Read a file in a Remotion composition. Pass `language` (BCP-47) to read a translated variant; omit for original. Capped at 200KB; the response indicates truncation when applicable.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "path": ["type": "string", "description": "Relative path inside the composition, e.g. 'src/Composition.tsx'."] as [String: Any],
                    "language": ["type": "string", "description": "Optional BCP-47 language code for a translated variant. Omit or empty for original."] as [String: Any]
                ],
                "required": ["footage_id", "path"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_write_file",
            description: "Write (create or overwrite) a file in a Remotion composition. Pass `language` (BCP-47, e.g. 'zh-Hans') to write a translated variant without modifying the original. Writing src/Composition.tsx also updates the item's compositionSource (or that language's translation). Parent directories are created. NOTE: package.json, package-lock.json, bun.lockb, tsconfig.json, remotion.config.ts and anything under node_modules/ are protected and will be rejected — you cannot add npm packages. " + authoringInstructions,
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "path": ["type": "string"] as [String: Any],
                    "content": ["type": "string"] as [String: Any],
                    "language": ["type": "string", "description": "Optional BCP-47 language code for a translated variant. Omit or empty for original."] as [String: Any]
                ],
                "required": ["footage_id", "path", "content"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_edit_file",
            description: "Targeted edit. Pass `language` (BCP-47) to edit a translated variant without modifying the original. If file exists: replace a single exact occurrence of old_string with new_string (must occur exactly once; pass empty old_string to overwrite). If file doesn't exist: create it with new_string. Same protected-paths list as remotion_write_file applies.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "path": ["type": "string"] as [String: Any],
                    "old_string": ["type": "string"] as [String: Any],
                    "new_string": ["type": "string"] as [String: Any],
                    "language": ["type": "string", "description": "Optional BCP-47 language code for a translated variant. Omit or empty for original."] as [String: Any]
                ],
                "required": ["footage_id", "path", "old_string", "new_string"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_take_screenshot",
            description: "Capture a deterministic PNG of the composition at the given timestamp and return it as an image. Pass `language` (BCP-47) to capture a translated variant. Use it to check your work before telling the user it is done.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "time_seconds": ["type": "number", "minimum": 0] as [String: Any],
                    "language": ["type": "string", "description": "Optional BCP-47 language code for a translated variant. Omit or empty for original."] as [String: Any]
                ],
                "required": ["footage_id", "time_seconds"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_take_screenshots",
            description: "Render N evenly-spaced PNG frames covering the composition's duration (count between 2 and 8). Pass `language` (BCP-47) to capture a translated variant.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "count": ["type": "integer", "minimum": 2, "maximum": 8] as [String: Any],
                    "language": ["type": "string", "description": "Optional BCP-47 language code for a translated variant. Omit or empty for original."] as [String: Any]
                ],
                "required": ["footage_id", "count"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_generate_image",
            description: "Generate an image from a text prompt and save it under public/generated/ in the composition. Returns the relative `staticFile()` path.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "prompt": ["type": "string"] as [String: Any],
                    "transparent": ["type": "boolean", "description": "Best-effort transparent background (PNG only)."] as [String: Any],
                    "filename_hint": ["type": "string"] as [String: Any]
                ],
                "required": ["footage_id", "prompt"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_add_image",
            description: "Attach an image asset to a Remotion composition (max 10) by copying a file from disk. Format-agnostic — PNG / JPEG / WebP / GIF / SVG / AVIF / BMP — the file's extension is preserved; never re-encode the bytes elsewhere before calling this tool. Reads `source_path` (absolute or file:// URL on the local filesystem), copies it into the app's image library, appends the relative path to the item's imagePaths, and stages it into public/upload/ so `staticFile(\"upload/<filename>\")` resolves. Returns `path` (film-relative) and `static_path` (the staticFile arg).",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "source_path": ["type": "string", "description": "Absolute filesystem path or file:// URL of the image on the local machine. The file is copied (not moved); the source is left untouched."] as [String: Any]
                ],
                "required": ["footage_id", "source_path"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_remove_image",
            description: "Detach a user-uploaded image from a Remotion composition. Identify it by zero-based `index` in imagePaths or by `path` (the relative path stored in imagePaths). Deletes the underlying file and the corresponding public/upload/ copy.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "index": ["type": "integer", "minimum": 0, "description": "Zero-based index in imagePaths. One of `index` or `path` is required."] as [String: Any],
                    "path": ["type": "string", "description": "Relative path stored in imagePaths (e.g. \"images/<uuid>.png\"). One of `index` or `path` is required."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_add_audio",
            description: "Attach any audio file to a Remotion composition by copying it from disk. Covers ALL audio kinds — background music, sound effects, foley, voiceover / narration, ambience, dialogue stems, jingles, etc. Format-agnostic: mp3, wav, m4a, aac, ogg, flac, etc.; the file's extension is preserved, never re-encode. Reads `source_path` (absolute or file:// URL on the local filesystem), copies into the app's library, appends the relative path to the item's audioFilePaths, and stages into public/audio/ so `staticFile(\"audio/<filename>\")` resolves from <Audio src={…} />. Returns `path` (film-relative) and `static_path` (the staticFile arg). Multiple tracks are supported — call this tool once per file.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "source_path": ["type": "string", "description": "Absolute filesystem path or file:// URL of the audio file on the local machine. The file is copied (not moved); the source is left untouched."] as [String: Any]
                ],
                "required": ["footage_id", "source_path"]
            ]
        ),
        MCPToolDescriptor(
            name: "remotion_remove_audio",
            description: "Detach an audio file (music, SFX, narration, etc.) from a Remotion composition. Identify it by zero-based `index` in audioFilePaths or by `path` (the relative path stored in audioFilePaths). Deletes the underlying file and the corresponding public/audio/ copy.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A Remotion composition's id from footage_list."] as [String: Any],
                    "index": ["type": "integer", "minimum": 0, "description": "Zero-based index in audioFilePaths. One of `index` or `path` is required."] as [String: Any],
                    "path": ["type": "string", "description": "Relative path stored in audioFilePaths (e.g. \"images/<uuid>.mp3\"). One of `index` or `path` is required."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        )
    ]

    private static let maxUploadedImages = 10

    /// Resolves the `source_path` argument (absolute filesystem path or `file://` URL)
    /// into a URL pointing at an existing regular file on disk. The user/agent is
    /// expected to hand us a real local path; we don't fetch over the network.
    private static func resolveLocalSourcePath(_ arguments: [String: Any]) throws -> URL {
        guard let raw = (arguments["source_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            throw MCPToolError.invalidArguments("missing source_path")
        }
        let url: URL
        if raw.hasPrefix("file://"), let parsed = URL(string: raw) {
            url = parsed
        } else if raw.hasPrefix("/") {
            url = URL(fileURLWithPath: raw)
        } else {
            throw MCPToolError.invalidArguments("source_path must be an absolute path or file:// URL")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw MCPToolError.invalidArguments("source_path does not point to a readable file: \(url.path)")
        }
        return url
    }

    /// Mirror an on-disk edit of `src/Composition.tsx` back into `project.compositionSource`
    /// (or into the matching `RemotionTranslation` when `language` is non-empty).
    private static func syncCompositionSourceIfNeeded(
        project: RemotionProject,
        projectDir: URL,
        language: String,
        path: String,
        content: String,
        context: ModelContext
    ) {
        let isComposition = (try? RemotionTools.resolveProjectPath(path, projectDir: projectDir))?.standardizedFileURL.path
            == (try? RemotionTools.resolveProjectPath("src/Composition.tsx", projectDir: projectDir))?.standardizedFileURL.path
        if language.isEmpty {
            guard isComposition else { return }
            project.compositionSource = content
            project.updatedAt = Date()
        } else {
            let compSource: String
            if isComposition {
                compSource = content
            } else {
                let compURL = projectDir.appendingPathComponent("src/Composition.tsx")
                compSource = (try? String(contentsOf: compURL, encoding: .utf8)) ?? project.compositionSource(for: language)
            }
            project.upsertTranslation(languageCode: language, compositionSource: compSource)
        }
        try? context.save()
        NotificationCenter.default.post(name: .remotionPreviewChanged, object: nil,
                                        userInfo: ["directory": project.projectDir.standardizedFileURL])
    }

    static let toolNames: Set<String> = Set(descriptors.map(\.name))

    static func canHandle(_ name: String) -> Bool { toolNames.contains(name) }

    static func handle(
        name: String,
        arguments: [String: Any],
        context: ModelContext
    ) async throws -> [String: Any] {
        guard let footageID = arguments["footage_id"] as? String else {
            throw MCPToolError.invalidArguments("missing footage_id")
        }
        let project = try MCPLibraryHandlers.fetchRemotion(id: footageID, context: context)
        let storage = ProjectStorage.forContainer(context.container)
        let language: String
        if let rawLang = arguments["language"] as? String, !rawLang.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                language = try CaptionLanguage.normalized(rawLang)
            } catch {
                throw MCPToolError.invalidArguments("invalid language code: \(rawLang)")
            }
        } else {
            language = ""
        }
        let rootProjectDir = project.projectDir
        await RemotionFileWorker.shared.perform {
            _ = try? RemotionRuntime.scaffold(at: rootProjectDir, includeComposition: false)
        }
        let targetDir: URL
        if language.isEmpty {
            targetDir = rootProjectDir
        } else {
            targetDir = try project.prepareTranslationDirectory(for: language)
        }

        switch name {
        case "remotion_list_files":
            let entries = await RemotionFileWorker.shared.perform {
                RemotionProjectFiles.list(projectDir: targetDir)
            }
            return MCPToolRegistry.jsonResult(["files": entries, "language": language] as [String: Any])

        case "remotion_read_file":
            guard let path = arguments["path"] as? String else {
                throw MCPToolError.invalidArguments("missing path")
            }
            let result = try await RemotionFileWorker.shared.perform {
                try RemotionTools.readFile(projectDir: targetDir, path: path)
            }
            return MCPToolRegistry.jsonResult([
                "path": path,
                "language": language,
                "bytes": result.bytes,
                "truncated": result.truncated,
                "content": result.text
            ] as [String: Any])

        case "remotion_write_file":
            guard let path = arguments["path"] as? String,
                  let content = arguments["content"] as? String else {
                throw MCPToolError.invalidArguments("missing path or content")
            }
            try await RemotionFileWorker.shared.perform {
                try RemotionTools.writeFile(projectDir: targetDir, path: path, content: content)
            }
            syncCompositionSourceIfNeeded(
                project: project, projectDir: targetDir, language: language, path: path, content: content, context: context
            )
            return MCPToolRegistry.jsonResult([
                "ok": true, "path": path, "language": language, "bytes": content.utf8.count
            ] as [String: Any])

        case "remotion_edit_file":
            guard let path = arguments["path"] as? String else {
                throw MCPToolError.invalidArguments("missing path")
            }
            let oldStr = (arguments["old_string"] as? String) ?? ""
            let newStr = (arguments["new_string"] as? String) ?? ""
            let res = try await RemotionFileWorker.shared.perform {
                try RemotionTools.editFile(
                    projectDir: targetDir, path: path, oldString: oldStr, newString: newStr
                )
            }
            syncCompositionSourceIfNeeded(
                project: project, projectDir: targetDir, language: language, path: res.path, content: res.content, context: context
            )
            return MCPToolRegistry.jsonResult([
                "ok": true, "path": res.path, "language": language, "summary": res.summary,
                "bytes": res.content.utf8.count
            ] as [String: Any])

        case "remotion_take_screenshot":
            let t = (arguments["time_seconds"] as? Double)
                ?? (arguments["time_seconds"] as? Int).map(Double.init) ?? 0
            let fps = max(1, project.compositionFps)
            let durationFrames = max(1, Int((project.durationSeconds * Double(fps)).rounded()))
            let frame = max(0, min(Int((t * Double(fps)).rounded()), durationFrames - 1))
            let runId = UUID().uuidString.prefix(8).lowercased()
            defer { RemotionStillCapture.cleanup(projectDir: targetDir, runId: String(runId)) }
            let url = try await RemotionStillCapture.still(
                projectDir: targetDir, frame: frame, runId: String(runId)
            )
            let image = try await RemotionFileWorker.shared.perform {
                let data = try Data(contentsOf: url)
                return (base64: data.base64EncodedString(), bytes: data.count)
            }
            return [
                "content": [
                    [
                        "type": "image",
                        "data": image.base64,
                        "mimeType": "image/png"
                    ] as [String: Any]
                ],
                "structuredContent": [
                    "frame": frame,
                    "time_seconds": Double(frame) / Double(fps),
                    "language": language,
                    "bytes": image.bytes
                ]
            ]

        case "remotion_take_screenshots":
            let count = max(2, min(8,
                (arguments["count"] as? Int)
                    ?? Int((arguments["count"] as? Double) ?? 4)
            ))
            let fps = max(1, project.compositionFps)
            let durationFrames = max(1, Int((project.durationSeconds * Double(fps)).rounded()))
            let runId = UUID().uuidString.prefix(8).lowercased()
            defer { RemotionStillCapture.cleanup(projectDir: targetDir, runId: String(runId)) }
            let results = try await RemotionStillCapture.stills(
                projectDir: targetDir, count: count, durationFrames: durationFrames, runId: String(runId)
            )
            var contentParts: [[String: Any]] = []
            var structured: [[String: Any]] = []
            for r in results {
                let url = r.url
                let image = try await RemotionFileWorker.shared.perform {
                    let data = try Data(contentsOf: url)
                    return (base64: data.base64EncodedString(), bytes: data.count)
                }
                contentParts.append([
                    "type": "text",
                    "text": "Frame \(r.frame) (\(String(format: "%.2f", Double(r.frame) / Double(fps)))s):"
                ] as [String: Any])
                contentParts.append([
                    "type": "image",
                    "data": image.base64,
                    "mimeType": "image/png"
                ] as [String: Any])
                structured.append([
                    "frame": r.frame,
                    "time_seconds": Double(r.frame) / Double(fps),
                    "bytes": image.bytes
                ] as [String: Any])
            }
            return [
                "content": contentParts,
                "structuredContent": ["frames": structured, "language": language]
            ]

        case "remotion_add_image":
            if project.imagePaths.count >= maxUploadedImages {
                throw MCPToolError.invalidArguments("the composition already has the maximum of \(maxUploadedImages) uploaded images")
            }
            let sourceURL = try resolveLocalSourcePath(arguments)
            let imageData = try Data(contentsOf: sourceURL)
            let ext = sourceURL.pathExtension.isEmpty ? "png" : sourceURL.pathExtension.lowercased()
            let stored = try storage.saveImage(imageData, fileExtension: ext)
            project.imagePaths.append(stored)
            project.updatedAt = Date()
            try context.save()
            _ = try? RemotionCodeBuilder.prepareAssets(project: project)
            let publicName = (stored as NSString).lastPathComponent
            return MCPToolRegistry.jsonResult([
                "ok": true,
                "path": stored,
                "static_path": "upload/\(publicName)",
                "index": project.imagePaths.count - 1,
                "bytes": imageData.count
            ] as [String: Any])

        case "remotion_remove_image":
            let projectDir = rootProjectDir
            var resolvedIndex: Int?
            if let n = arguments["index"] as? Int { resolvedIndex = n }
            else if let n = arguments["index"] as? Double { resolvedIndex = Int(n) }
            if resolvedIndex == nil, let p = arguments["path"] as? String {
                resolvedIndex = project.imagePaths.firstIndex(of: p)
            }
            guard let idx = resolvedIndex, project.imagePaths.indices.contains(idx) else {
                throw MCPToolError.invalidArguments("provide a valid `index` or `path` matching an entry in imagePaths")
            }
            let removedPath = project.imagePaths.remove(at: idx)
            storage.deleteFile(at: removedPath)
            let uploadCopy = projectDir
                .appendingPathComponent("public", isDirectory: true)
                .appendingPathComponent("upload", isDirectory: true)
                .appendingPathComponent((removedPath as NSString).lastPathComponent)
            try? FileManager.default.removeItem(at: uploadCopy)
            project.updatedAt = Date()
            try context.save()
            return MCPToolRegistry.jsonResult([
                "ok": true,
                "removed_path": removedPath,
                "remaining": project.imagePaths.count
            ] as [String: Any])

        case "remotion_add_audio":
            let sourceURL = try resolveLocalSourcePath(arguments)
            let audioData = try Data(contentsOf: sourceURL)
            let ext = sourceURL.pathExtension.isEmpty ? "mp3" : sourceURL.pathExtension.lowercased()
            let stored = try storage.saveAudio(audioData, extension: ext, kind: .imported)
            let filename = (stored as NSString).lastPathComponent
            project.audioFilePaths.append(stored)
            project.updatedAt = Date()
            try context.save()
            _ = try? RemotionCodeBuilder.prepareAssets(project: project)
            return MCPToolRegistry.jsonResult([
                "ok": true,
                "path": stored,
                "static_path": "audio/\(filename)",
                "index": project.audioFilePaths.count - 1,
                "bytes": audioData.count
            ] as [String: Any])

        case "remotion_remove_audio":
            let projectDir = rootProjectDir
            var resolvedIndex: Int?
            if let n = arguments["index"] as? Int { resolvedIndex = n }
            else if let n = arguments["index"] as? Double { resolvedIndex = Int(n) }
            if resolvedIndex == nil, let p = arguments["path"] as? String {
                resolvedIndex = project.audioFilePaths.firstIndex(of: p)
            }
            guard let idx = resolvedIndex, project.audioFilePaths.indices.contains(idx) else {
                throw MCPToolError.invalidArguments("provide a valid `index` or `path` matching an entry in audioFilePaths")
            }
            let removedPath = project.audioFilePaths.remove(at: idx)
            storage.deleteFile(at: removedPath)
            let publicCopy = projectDir
                .appendingPathComponent("public", isDirectory: true)
                .appendingPathComponent("audio", isDirectory: true)
                .appendingPathComponent((removedPath as NSString).lastPathComponent)
            try? FileManager.default.removeItem(at: publicCopy)
            project.updatedAt = Date()
            try context.save()
            return MCPToolRegistry.jsonResult([
                "ok": true,
                "removed_path": removedPath,
                "remaining": project.audioFilePaths.count
            ] as [String: Any])

        case "remotion_generate_image":
            let projectDir = rootProjectDir
            guard let prompt = arguments["prompt"] as? String, !prompt.isEmpty else {
                throw MCPToolError.invalidArguments("missing prompt")
            }
            let transparent = (arguments["transparent"] as? Bool) ?? false
            let hint = (arguments["filename_hint"] as? String) ?? ""
            let out = try await RemotionTools.generateImage(
                projectDir: projectDir,
                prompt: prompt,
                transparent: transparent,
                filenameHint: hint
            )
            NotificationCenter.default.post(name: .remotionGeneratedImageWritten, object: project.id)
            return MCPToolRegistry.jsonResult([
                "ok": true,
                "filename": out.staticName,
                "bytes": out.bytes,
                "model": out.model,
                "transparent_applied": out.transparentApplied
            ] as [String: Any])

        default:
            throw MCPToolError.invalidArguments("unrecognized: \(name)")
        }
    }
}
#endif
