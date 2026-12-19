extension BlenderDesignService {
    // Names, paths and editable values are always JSON data, never executable source.
    nonisolated static let python = #"""
    import bpy
    import array
    import base64
    import json
    import math
    import uuid
    from fractions import Fraction
    from pathlib import Path

    root = Path(__file__).parent
    request = json.loads((root / "request.json").read_text())
    if "source" in request:
        result = bpy.ops.wm.open_mainfile(filepath=request["source"], load_ui=False, use_scripts=False)
        if "FINISHED" not in result or not bpy.data.is_saved or bpy.app.autoexec_fail:
            raise RuntimeError("Read failed. Bake scripted animation in Blender before editing.")
        if "scene" in request:
            bpy.context.window.scene = next(s for s in bpy.data.scenes if not s.library and s.name == request["scene"])
    else:
        bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    render = scene.render

    primitives = dict(cube=bpy.ops.mesh.primitive_cube_add, sphere=bpy.ops.mesh.primitive_uv_sphere_add,
                      cylinder=bpy.ops.mesh.primitive_cylinder_add, cone=bpy.ops.mesh.primitive_cone_add,
                      plane=bpy.ops.mesh.primitive_plane_add)

    def vector(values):
        return dict(zip("xyz", values))

    def color_hex(linear):
        def srgb(v):
            v = min(max(0, v), 1)
            return 12.92 * v if v <= .0031308 else 1.055 * v ** (1 / 2.4) - .055
        return "#" + "".join("%02X" % round(srgb(v) * 255) for v in linear[:3])

    def linear_rgb(color):
        def linear(v):
            return v / 12.92 if v <= .04045 else ((v + .055) / 1.055) ** 2.4
        return tuple(linear(int(color[i:i+2], 16) / 255) for i in (1, 3, 5))

    # Blender 4.5 and 5.x store F-curves on a channel bag per action slot.
    def curves(owner):
        data = owner.animation_data
        if data and data.action and data.action_slot:
            for layer in data.action.layers:
                for strip in layer.strips:
                    bag = strip.channelbag(data.action_slot)
                    if bag:
                        yield from bag.fcurves

    def channels(obj):
        for prop, path in (("location", "location"), ("rotation", "rotation_euler"), ("scale", "scale")):
            for i, axis in enumerate("xyz"):
                yield obj, path, i, prop, axis
        if obj.type == "CAMERA":
            yield obj.data, "lens", -1, "lens", None
            if obj.data.type == "ORTHO":
                yield obj.data, "ortho_scale", -1, "orthoScale", None
            yield obj.data, "dof.use_dof", -1, "usesDepthOfField", None
            yield obj.data, "dof.aperture_fstop", -1, "aperture", None
            yield obj.data, "dof.focus_distance", -1, "focusDistance", None
        elif obj.type == "LIGHT":
            yield obj.data, "energy", -1, "energy", None

    def read_node(obj, ids):
        if obj.type in ("CAMERA", "LIGHT"):
            kind = obj.type.lower()
        elif obj.type == "FONT":
            kind = "text"
        else:
            kind = obj.get("_filmstudio_shape")
            if obj.type != "MESH" or kind not in primitives:
                kind = "mesh"
        color = obj.color
        if obj.type == "LIGHT":
            color = obj.data.color
        elif obj.active_material:
            color = obj.active_material.diffuse_color

        action = {(obj, f.data_path, f.array_index): f for f in curves(obj)}
        if obj.type in ("CAMERA", "LIGHT"):
            action.update({(obj.data, f.data_path, f.array_index): f for f in curves(obj.data)})
        samples, frames = [], set()
        for owner, path, i, prop, axis in channels(obj):
            value = owner.path_resolve(path)
            if prop == "rotation" and obj.rotation_mode != "XYZ":
                value = obj.matrix_basis.to_euler("XYZ")
            curve = action.get((owner, path, max(0, i)))
            if curve:
                frames.update(round(k.co.x) for k in curve.keyframe_points
                              if scene.frame_start <= k.co.x <= scene.frame_end)
            samples.append((prop, axis, value[i] if axis else value, curve))

        def pose(frame):
            result = dict(location={}, rotation={}, scale={}, lens=50, energy=1000)
            for prop, axis, base, curve in samples:
                value = curve.evaluate(frame) if curve else base
                if axis:
                    result[prop][axis] = math.degrees(value) if prop == "rotation" else value
                else:
                    result[prop] = value
            if not result.pop("usesDepthOfField", False):
                result.pop("aperture", None)
                result.pop("focusDistance", None)
            return result

        node = dict(id=ids[obj], name=obj.name, kind=kind, color=color_hex(color), pose=pose(scene.frame_start),
                    keyframes=[dict(frame=f, pose=pose(f)) for f in sorted(frames)])
        if kind == "text":
            body = "".join(c for c in obj.data.body if c == "\n" or c.isprintable())[:1000]
            node["text"] = body if body.strip() else "Text"
        if kind == "camera" and obj.data.type == "ORTHO":
            node["orthoScale"] = obj.data.ortho_scale
        if kind in ("mesh", "text") and obj.bound_box:
            axes = list(zip(*obj.bound_box))
            node["dimensions"] = vector(max(a) - min(a) for a in axes)
            node["center"] = vector((max(a) + min(a)) / 2 for a in axes)
        if obj.parent in ids:
            node["parentID"] = ids[obj.parent]
            node["parentInverse"] = [v for column in obj.matrix_parent_inverse.col for v in column]
        return node

    def preview(obj, node, graph, budget):
        # Use the evaluated first-frame mesh including modifiers. Very large or
        # animated geometry still renders in Blender; the viewport falls back to bounds.
        if budget <= 0 or node["kind"] not in ("mesh", "text") or "center" not in node:
            return 0
        evaluated = obj.evaluated_get(graph)
        if obj.type == "MESH":
            return pack_mesh(evaluated.data, node, budget)
        if obj.type not in ("CURVE", "SURFACE", "FONT"):
            return 0
        # Preserve bevels, glyph layout, alignment and the actual embedded font.
        try:
            count = pack_mesh(evaluated.to_mesh(), node, budget)
            if count and node["kind"] == "text":
                node["previewText"] = node["text"]
            return count
        finally:
            evaluated.to_mesh_clear()

    def pack_mesh(mesh, node, budget):
        if not mesh or len(mesh.polygons) > budget or len(mesh.loops) > budget * 3:
            return 0
        mesh.calc_loop_triangles()
        if len(mesh.loop_triangles) > budget:
            return 0
        center = list(node["center"].values())
        packed = array.array("f")
        for triangle in mesh.loop_triangles:
            if triangle.area <= 0:
                continue
            for index in triangle.vertices:
                vertex = mesh.vertices[index]
                packed.extend(x - c for x, c in zip(vertex.co, center))
                packed.extend(vertex.normal if triangle.use_smooth else triangle.normal)
        if packed and all(abs(v) <= 1_000_000 for v in packed):
            node["preview"] = base64.b64encode(packed).decode("ascii")
            return len(packed) // 18
        return 0

    def read():
        rate = Fraction(render.fps, 1) / Fraction(str(round(render.fps_base, 6)))
        options = dict(name=scene.name, first=scene.frame_start, last=scene.frame_end, step=scene.frame_step,
                       fpsNumerator=rate.numerator, fpsDenominator=rate.denominator,
                       width=render.resolution_x * render.resolution_percentage // 100,
                       height=render.resolution_y * render.resolution_percentage // 100)
        scene.frame_set(scene.frame_start)
        # Stable IDs for imported files, including objects duplicated from a Film Studio primitive.
        ids, seen = {}, set()
        for obj in sorted((o for o in scene.objects if not o.library), key=lambda o: o != scene.camera):
            fallback = str(uuid.uuid5(uuid.NAMESPACE_URL, "filmstudio:blender:" + obj.name))
            try:
                value = str(uuid.UUID(str(obj.get("_filmstudio_id"))))
            except ValueError:
                value = fallback
            ids[obj] = fallback if value in seen else value
            seen.add(ids[obj])
        graph = bpy.context.evaluated_depsgraph_get()
        remaining = request["previewTriangles"]
        nodes = []
        for obj in ids:
            node = read_node(obj, ids)
            remaining -= preview(obj, node, graph, min(remaining, request["previewTrianglesPerMesh"]))
            nodes.append(node)
        result = dict(scene=options, nodes=nodes)
        if render.use_motion_blur and render.motion_blur_shutter > 0:
            result["shutterSpeed"] = render.motion_blur_shutter / float(rate)
        (root / "design.json").write_text(json.dumps(result, allow_nan=False))

    def create(kind):
        if kind == "camera":
            bpy.ops.object.camera_add()
        elif kind == "light":
            bpy.ops.object.light_add(type="POINT")
        elif kind == "text":
            bpy.ops.object.text_add()
            data = bpy.context.object.data
            data.align_x, data.align_y = "CENTER", "CENTER"
            data.extrude = .05
            data.bevel_depth = .004
        else:
            primitives[kind]()
            bpy.context.object["_filmstudio_shape"] = kind
            if kind == "sphere":
                bpy.ops.object.shade_smooth()
        return bpy.context.object

    def paint(obj, node):
        rgb = linear_rgb(node["color"])
        if obj.type == "LIGHT":
            obj.data.color = rgb
        elif node["kind"] in primitives or node["kind"] == "text":
            mat = bpy.data.materials.new(obj.name)
            if not mat.node_tree:
                mat.use_nodes = True
            shader = next(n for n in mat.node_tree.nodes if n.type == "BSDF_PRINCIPLED")
            shader.inputs["Base Color"].default_value = mat.diffuse_color = (*rgb, 1)
            obj.active_material = mat

    def set_text(obj, text, font_path):
        if obj.data.users > 1:
            obj.data = obj.data.copy()
        obj.data.body = text
        # The built-in font lacks CJK and many other scripts. Use a system font that covers them.
        font = bpy.data.fonts.load(font_path or "<builtin>", check_existing=True)
        obj.data.font = obj.data.font_bold = obj.data.font_italic = obj.data.font_bold_italic = font

    def apply_channel(obj, node, old, owner, path, i, prop, axis):
        # Early drafts can lack the projection hint or have just one span for
        # the whole camera. Resolve old poses the same way as the viewport.
        if prop == "orthoScale" and prop not in node:
            return

        def value(n, pose):
            if prop == "orthoScale":
                return pose.get(prop, n["pose"].get(prop, n.get(prop, owner.ortho_scale)))
            if prop == "usesDepthOfField":
                return "aperture" in pose or "focusDistance" in pose
            if prop == "aperture":
                return pose.get(prop, \#(BlenderPose.defaultAperture))
            if prop == "focusDistance":
                return pose.get(prop, \#(BlenderPose.defaultFocusDistance))
            v = pose[prop][axis] if axis else pose[prop]
            return math.radians(v) if prop == "rotation" else v

        def keys(n):
            return {k["frame"]: value(n, k["pose"]) for k in n["keyframes"]} if n else {}

        before, after = keys(old), keys(node)
        base = value(node, node["pose"])
        same_base = old and base == value(old, old["pose"])
        if same_base and before == after:
            return
        # Do not replace a Blender focus target when editing another property.
        # A manually chosen distance must take precedence over that target.
        if prop == "focusDistance" and owner.dof.focus_object:
            if same_base and all(before.get(frame, base) == v for frame, v in after.items()):
                return
            owner.dof.focus_object = None
        if prop == "rotation" and obj.rotation_mode != "XYZ":
            if same_base and all(v == base for v in after.values()):
                return
            raise RuntimeError(f"Edit {obj.name}'s non-XYZ rotation in Blender.")

        def assign(v):
            if axis:
                getattr(owner, path)[i] = v
            elif path.startswith("dof."):
                setattr(owner.dof, path[4:], v)
            else:
                setattr(owner, path, v)

        # Each editor key holds a complete pose. A channel sampled at another
        # channel's key needs a real key here, or editing an adjacent value
        # would silently change that sample when the file is reopened.
        curve = next((f for f in curves(owner) if f.data_path == path and f.array_index == max(0, i)), None)
        existing = {p.co.x for p in curve.keyframe_points} if curve else set()
        for frame in (before.keys() - after.keys()) & existing:
            owner.keyframe_delete(data_path=path, index=i, frame=frame)
        assign(base)
        for frame, v in sorted(after.items()):
            if frame in existing and before.get(frame) == v:
                continue
            assign(v)
            if not owner.keyframe_insert(data_path=path, index=i, frame=frame):
                raise RuntimeError(f"Could not keyframe {obj.name} at frame {frame}.")

    def write(design, previous):
        settings = design["scene"]
        old_settings = previous.get("scene", {})
        if not previous:
            scene.world = bpy.data.worlds.new("World")
            scene.world.color = (.055, .065, .09)
            render.engine = "CYCLES"
            scene.cycles.samples = 12
            scene.cycles.max_bounces = 4
            scene.cycles.use_denoising = True
        scene.name = settings["name"]
        if scene.name != settings["name"]:
            raise RuntimeError("A scene with this name already exists.")
        scene.frame_start, scene.frame_end, scene.frame_step = settings["first"], settings["last"], settings["step"]
        if any(settings[k] != old_settings.get(k) for k in ("width", "height")):
            render.resolution_percentage = 100
            render.resolution_x, render.resolution_y = settings["width"], settings["height"]
        fps = settings["fpsNumerator"] / settings["fpsDenominator"]
        if not math.isclose(render.fps / render.fps_base, fps, rel_tol=1e-7):
            render.fps = max(1, round(fps))
            render.fps_base = render.fps / fps
            if not math.isclose(render.fps / render.fps_base, fps, rel_tol=1e-7):
                raise RuntimeError("Blender does not support this frame rate.")
        shutter = design.get("shutterSpeed")
        if shutter != previous.get("shutterSpeed") or (shutter and fps != old_settings.get("fpsNumerator", 0) / old_settings.get("fpsDenominator", 1)):
            render.use_motion_blur = shutter is not None
            if shutter is not None:
                render.motion_blur_shutter = shutter * fps

        originals = {n["id"]: n for n in previous.get("nodes", [])}
        current = {n["id"]: n for n in design["nodes"]}
        lookup = {o.name: o for o in scene.objects if not o.library}
        objects = {uid: lookup[n["name"]] for uid, n in originals.items()}
        for uid, obj in objects.items():
            if uid not in current:
                if len(obj.users_scene) > 1 or len(obj.children):
                    raise RuntimeError(f"Delete shared or parent objects such as {obj.name} in Blender.")
                bpy.data.objects.remove(obj, do_unlink=True)
            elif obj.name != current[uid]["name"]:
                obj.name = uid  # Free names before applying swaps.

        bpy.context.preferences.edit.keyframe_new_interpolation_type = "LINEAR"
        active = None
        for uid, node in current.items():
            old = originals.get(uid)
            obj = objects[uid] if old else create(node["kind"])
            if node["kind"] == "camera" and active is None:
                active = obj
            if old == node:
                continue
            obj.name = node["name"]
            if obj.name != node["name"]:
                raise RuntimeError(f"An object named {node['name']} already exists.")
            obj["_filmstudio_id"] = uid
            if obj.data and obj.data.users > 1 and node["kind"] != "mesh":
                obj.data = obj.data.copy()
            if not old and node["kind"] == "camera" and "orthoScale" in node:
                obj.data.type = "ORTHO"
            if not old or node["color"] != old["color"]:
                paint(obj, node)
            if node["kind"] == "text" and (not old or node.get("text") != old.get("text")):
                set_text(obj, node["text"], request.get("fonts", {}).get(uid))
            for channel in channels(obj):
                apply_channel(obj, node, old, *channel)

        scene.camera = active
        scene.frame_set(scene.frame_start)
        if previous:
            # The job file will move to a different package directory after publication.
            bpy.ops.file.make_paths_absolute()
        target = root / "Scene.blend"
        if target.exists():
            raise RuntimeError("Use a fresh job directory.")
        result = bpy.ops.wm.save_as_mainfile(filepath=str(target), relative_remap=False, copy=True)
        if "FINISHED" not in result:
            raise RuntimeError("Cannot save the new Blender file.")

    if "design" in request:
        write(request["design"], request.get("previous", {}))
    else:
        read()
    """#
}
