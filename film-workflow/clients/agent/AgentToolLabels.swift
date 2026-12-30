import Foundation

/// Plain-language names for what a tool is doing.
nonisolated enum AgentToolLabels {
    static func progressLabel(for tool: String) -> String {
        if let known = labels[tool] { return known }
        // `sequence_add_clip` reads better as "Sequence add clip…" than as
        // nothing at all.
        let words = tool.split(separator: "_").joined(separator: " ")
        guard let first = words.first else { return "Working…" }
        return first.uppercased() + words.dropFirst() + "…"
    }

    private static let labels: [String: String] = [
        "web_read": String(localized: "Reading the website…"),
        "marketplace_list": String(localized: "Searching the marketplace…"),
        "marketplace_get": String(localized: "Reading a template…"),
        "show_marketplace_item": String(localized: "Showing a marketplace item…"),
        "marketplace_install": String(localized: "Installing an asset…"),
        "marketplace_add_to_film": String(localized: "Adding an asset to the film…"),
        "project_template_apply": String(localized: "Applying the template…"),
        "analytics_list_videos": String(localized: "Looking at your published videos…"),
        "analytics_get_report": String(localized: "Reading past results…"),
        "models_list": String(localized: "Checking available models…"),
        "footage_list": String(localized: "Looking at your footage…"),
        "footage_get": String(localized: "Looking at your footage…"),
        "footage_import": String(localized: "Importing footage…"),
        "footage_create": String(localized: "Adding to the library…"),
        "footage_update": String(localized: "Updating footage…"),
        "image_generate": String(localized: "Generating an image…"),
        "video_generate": String(localized: "Generating video…"),
        "music_generate": String(localized: "Composing music…"),
        "narration_generate": String(localized: "Recording narration…"),
        "sequence_create": String(localized: "Creating the sequence…"),
        "sequence_get": String(localized: "Reading the timeline…"),
        "sequence_list": String(localized: "Reading the timeline…"),
        "sequence_add_track": String(localized: "Adding a track…"),
        "sequence_reorder_tracks": String(localized: "Reordering tracks…"),
        "sequence_add_clip": String(localized: "Placing a clip…"),
        "sequence_remove_clip": String(localized: "Removing a clip…"),
        "sequence_set_timeline": String(localized: "Arranging the timeline…"),
        "sequence_find_gaps": String(localized: "Checking for gaps…"),
        "sequence_close_gap": String(localized: "Closing a gap…"),
        "blender_create_scene": String(localized: "Creating a 3D film…"),
        "blender_get_scene": String(localized: "Reading a 3D film…"),
        "blender_update_scene": String(localized: "Saving a 3D film…"),
        "blender_render": String(localized: "Rendering a 3D film…"),
        "blender_render_status": String(localized: "Checking the 3D film render…"),
        "blender_set_translation": String(localized: "Translating a 3D film…"),
        "remotion_write_file": String(localized: "Writing a card…"),
        "remotion_edit_file": String(localized: "Editing a card…"),
        "remotion_generate_image": String(localized: "Generating an image…"),
        "remotion_take_screenshot": String(localized: "Checking how it looks…"),
        "remotion_take_screenshots": String(localized: "Checking how it looks…"),
        "caption_create": String(localized: "Adding captions…"),
        "caption_transcribe": String(localized: "Transcribing…"),
        "caption_translate": String(localized: "Translating captions…"),
        "caption_set_translations": String(localized: "Saving caption translations…"),
        "podcast_set_translation": String(localized: "Saving narration translation…"),
        "sequence_set_language": String(localized: "Updating sequence languages…"),
        // The engine's own tools. Capitalised, so the `_`-splitting fallback
        // would leave them as bare "Bash…".
        "Bash": String(localized: "Running a command…"),
        "BashOutput": String(localized: "Checking a command…"),
        "KillShell": String(localized: "Stopping a command…"),
        "Read": String(localized: "Reading a file…"),
        "Glob": String(localized: "Looking for files…"),
        "Grep": String(localized: "Searching files…"),
        "LS": String(localized: "Looking for files…"),
        "Write": String(localized: "Writing a file…"),
        "Edit": String(localized: "Editing a file…"),
        "MultiEdit": String(localized: "Editing a file…"),
        "NotebookEdit": String(localized: "Editing a file…"),
        "WebFetch": String(localized: "Reading the website…"),
        "WebSearch": String(localized: "Searching the web…"),
        "Task": String(localized: "Running a sub-task…"),
        "Agent": String(localized: "Running a sub-task…"),
        "TaskOutput": String(localized: "Checking a sub-task…"),
        "TodoRead": String(localized: "Working…"),
        "TodoWrite": String(localized: "Working…"),
    ]
}
