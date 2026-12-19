extension BlenderRenderService {
    // Keep all paths, names and settings in JSON, never in executable Python.
    nonisolated static let python = #"""
    import bpy
    import json
    import math
    import os
    import uuid
    from fractions import Fraction
    from pathlib import Path

    root = Path(__file__).parent
    request = json.loads((root / "request.json").read_text())
    result = bpy.ops.wm.open_mainfile(filepath=request["source"], load_ui=False, use_scripts=False)
    if "FINISHED" not in result or not bpy.data.is_saved:
        raise RuntimeError("Could not read the saved Blender project.")
    if bpy.app.autoexec_fail:
        raise RuntimeError("This project requires scripts. Review and bake them in Blender first. "
                           + bpy.app.autoexec_fail_message)

    def publish(name, value):
        temp = root / (name + ".tmp")
        temp.write_text(json.dumps(value))
        os.replace(temp, root / name)

    def describe(s):
        r = s.render
        # Blender stores fps_base as float32, e.g. 1.00100004673 for 1001/1000.
        base = Fraction(str(round(r.fps_base, 6)))
        rate = Fraction(r.fps, 1) / base
        return dict(name=s.name, first=s.frame_start, last=s.frame_end, step=s.frame_step,
                    fpsNumerator=rate.numerator, fpsDenominator=rate.denominator,
                    width=r.resolution_x * r.resolution_percentage // 100,
                    height=r.resolution_y * r.resolution_percentage // 100)

    def dependencies(scene):
        # Follow data-block references from the selected scene. Other scenes
        # in the same .blend may be unfinished or use offline libraries.
        references = {}
        for item, users in bpy.data.user_map().items():
            for user in users:
                references.setdefault(user, []).append(item)
        pending, seen = [scene], set()
        while pending:
            item = pending.pop()
            if item not in seen:
                seen.add(item)
                pending.extend(references.get(item, ()))
                yield item

    def check_dependencies(scene):
        missing = []
        has_sequences = False
        for item in dependencies(scene):
            # A library can be present but no longer contain a linked object.
            if item.library and (item.library.is_missing or item.is_missing):
                missing.append(f"{item.library.filepath} ({item.name})")
                continue
            if isinstance(item, bpy.types.Image):
                if item.source == "SEQUENCE":
                    has_sequences = True
                if item.source not in {"FILE", "MOVIE"} or item.packed_file:
                    continue
            elif not isinstance(item, bpy.types.CacheFile) or item.is_sequence:
                continue
            if item.filepath and not os.path.isfile(bpy.path.abspath(item.filepath, library=item.library)):
                missing.append(item.filepath)
        # A baked cloth cache can still report is_baked after its folder is
        # moved. Check the physical cache before Blender silently simulates it.
        caches = [(obj, mod.point_cache, mod.type) for obj in scene.objects for mod in obj.modifiers
                  if getattr(mod, "point_cache", None)]
        if scene.rigidbody_world:
            caches.append((scene, scene.rigidbody_world.point_cache, "RIGID_BODY"))
        for owner, cache, kind in caches:
            if not cache.use_disk_cache:
                continue
            if not cache.is_baked and not cache.use_external:
                raise RuntimeError(f"Bake the disk simulation for {owner.name} in Blender first.")
            if cache.use_external:
                folder = Path(bpy.path.abspath(cache.filepath, library=owner.library))
            else:
                path = Path(bpy.data.filepath)
                if owner.library and cache.use_library_path:
                    path = Path(bpy.path.abspath(owner.library.filepath, library=owner.library.parent))
                folder = path.with_name("blendcache_" + path.stem)
            # Cloth bakes store one sample per tick. Another simulation's files
            # in this folder must not hide a gap in the requested frame range.
            if kind == "CLOTH" and cache.frame_step == 1 and not cache.use_external and cache.index >= 0:
                prefix = cache.name or owner.name.encode().hex().upper()
                options = request.get("scene", {})
                first = options.get("first", scene.frame_start)
                last = min(cache.frame_end, options.get("last", scene.frame_end))
                for frame in range(first, last + 1, options.get("step", scene.frame_step)):
                    if frame < cache.frame_start:
                        continue
                    sample = folder / f"{prefix}_{frame:06}_{cache.index:02}.bphys"
                    if not sample.is_file() or sample.stat().st_size == 0:
                        missing.append(str(sample))
                        break
            elif not any(folder.glob("*.bphys")):
                missing.append(str(folder))
        if missing:
            raise RuntimeError("Relink missing files in Blender: " + ", ".join(missing[:8]))
        return has_sequences

    def check_sequence_textures(frame):
        # Blender can report success and substitute magenta for a missing
        # texture. Evaluated image users include offsets, looping and drivers.
        for tree in bpy.context.evaluated_depsgraph_get().ids:
            if not isinstance(tree, bpy.types.NodeTree):
                continue
            for node in tree.nodes:
                image = getattr(node, "image", None)
                user = getattr(node, "image_user", None)
                if not user or not image or image.source != "SEQUENCE" or image.packed_file or node.mute:
                    continue
                path = image.filepath_from_user(image_user=user)
                if not os.path.isfile(path):
                    raise RuntimeError(f"Relink the missing texture for Blender frame {frame}: {path}")

    # Keep compositor output nodes from writing to paths chosen by an imported file.
    trees = list(bpy.data.node_groups)
    for s in bpy.data.scenes:
        trees.append(getattr(s, "node_tree", None))
        if hasattr(s, "compositor_effects"):
            trees.extend(effect.node_group for effect in s.compositor_effects)
        elif hasattr(s, "compositing_node_group"):
            trees.append(s.compositing_node_group)
    for tree in filter(None, trees):
        for node in tree.nodes:
            if node.bl_idname == "CompositorNodeOutputFile":
                node.mute = True
                if not node.mute:
                    raise RuntimeError("Disable compositor file outputs in Blender before rendering.")

    def inspect():
        s = bpy.context.scene
        scenes = [describe(item) for item in bpy.data.scenes if item.library is None]
        publish("metadata.json", dict(active=s.name, scenes=scenes))
        if not s.camera:
            return
        check_dependencies(s)
        # A draft in memory only. Loading again for the actual render restores the saved engine.
        r = s.render
        # The draft also fills the editor viewer before the first movie exists.
        scale = min(1, 640 / max(r.resolution_x, r.resolution_y))
        r.resolution_percentage = 100
        r.resolution_x, r.resolution_y = int(r.resolution_x * scale), int(r.resolution_y * scale)
        r.engine = "CYCLES"
        s.cycles.device = "CPU"
        s.cycles.samples = 4
        s.cycles.max_bounces = 1
        s.cycles.use_denoising = True
        s.cycles.denoiser = "OPENIMAGEDENOISE"
        r.use_compositing = False
        r.use_sequencer = False
        r.use_multiview = False
        r.image_settings.file_format = "JPEG"
        r.image_settings.quality = 95
        r.filepath = str(root / "preview.jpg")
        bpy.ops.render.render(write_still=True, scene=s.name)

    def text_id(obj):
        # Matches the editor's IDs: a Film Studio ID, else one derived from the name.
        try:
            return str(uuid.UUID(str(obj.get("_filmstudio_id"))))
        except ValueError:
            return str(uuid.uuid5(uuid.NAMESPACE_URL, "filmstudio:blender:" + obj.name))

    def translate(s):
        # A language variant replaces text bodies in memory only; the source file is never saved.
        texts = {str(uuid.UUID(k)): v for k, v in request.get("texts", {}).items()}
        fonts = {str(uuid.UUID(k)): v for k, v in request.get("fonts", {}).items()}
        for obj in s.objects:
            uid = text_id(obj) if obj.type == "FONT" and not obj.library else None
            if uid not in texts:
                continue
            if obj.data.users > 1:
                obj.data = obj.data.copy()
            obj.data.body = texts[uid]
            if uid in fonts:
                font = bpy.data.fonts.load(fonts[uid], check_existing=True)
                obj.data.font = obj.data.font_bold = obj.data.font_italic = obj.data.font_bold_italic = font

    def render(options):
        scenes = [s for s in bpy.data.scenes if not s.library and s.name == options["name"]]
        if len(scenes) != 1:
            raise RuntimeError("The selected scene has moved or been renamed.")
        s = scenes[0]
        translate(s)
        has_sequences = check_dependencies(s)
        if has_sequences:
            bpy.context.window.scene = s
        r = s.render
        first, last, step = options["first"], options["last"], options["step"]
        s.frame_start, s.frame_end, s.frame_step = first, last, step
        rate = Fraction(options["fpsNumerator"], options["fpsDenominator"])
        if not math.isclose(r.fps / r.fps_base, float(rate), rel_tol=1e-7):
            r.fps = max(1, round(rate))
            r.fps_base = r.fps / float(rate)
            if not math.isclose(r.fps / r.fps_base, float(rate), rel_tol=1e-7):
                raise RuntimeError("Blender could not restore the requested frame rate.")
        r.resolution_percentage = 100
        r.resolution_x, r.resolution_y = options["width"], options["height"]
        r.use_multiview = False
        r.image_settings.file_format = "PNG"
        r.image_settings.color_mode = "RGBA" if request["transparent"] else "RGB"
        r.image_settings.color_depth = "8"
        r.film_transparent = request["transparent"]
        for index, frame in enumerate(range(first, last + 1, step), start=1):
            s.frame_set(frame)
            if has_sequences:
                check_sequence_textures(frame)
            path = root / f"frame-{index}.png"
            r.filepath = str(path)
            result = bpy.ops.render.render(write_still=True, scene=s.name)
            if "FINISHED" not in result or not path.is_file():
                raise RuntimeError(f"Failed to render Blender frame {frame}. Check free disk space.")
            if bpy.app.autoexec_fail:
                raise RuntimeError("Baking scripted animation in Blender is required for this project.")
            publish("completed.json", index)

    if "scene" in request:
        render(request["scene"])
    else:
        try:
            inspect()
        except RuntimeError as error:
            # Do not make missing cameras or draft-render limitations block metadata.
            if not (root / "metadata.json").is_file():
                raise
            print("Draft thumbnail unavailable:", error)
    """#
}
