"""Shared by every scene of the film: noise, materials, meshes, sky and rendering."""
import json, math, os, random, sys, time
import bpy
import numpy as np
from mathutils import Vector
from bpy_extras.object_utils import world_to_camera_view

START = time.time()
def log(what): print(f"STEP {what} {time.time() - START:.1f}s", flush=True)

def options():
    """-- <folder> <frames: a-b or a,b,c> [samples] [percent] [wide|tall]"""
    a = sys.argv[sys.argv.index("--") + 1:]
    frames = [f for part in a[1].split(",") for f in (range(int(part.split("-")[0]), int(part.split("-")[1]) + 1) if "-" in part else [int(part)])]
    return a[0], frames, int(a[2]) if len(a) > 2 else 48, int(a[3]) if len(a) > 3 else 100, (a[4] if len(a) > 4 else "wide") == "tall"

def fresh():
    random.seed(7); bpy.ops.wm.read_factory_settings(use_empty=True); return bpy.context.scene

def ease(p): p = min(1, max(0, p)); return p * p * (3 - 2 * p)
def ramp(x, a, b): return ease((x - a) / (b - a))
def mix(a, b, t): return a + (b - a) * t

TABLES = {}
def value_noise(x, y, seed):
    if seed not in TABLES: TABLES[seed] = np.random.default_rng(seed).random((256, 256))
    table = TABLES[seed]
    xi, yi = np.floor(x).astype(int), np.floor(y).astype(int)
    u, v = x - xi, y - yi
    u, v = u * u * u * (u * (u * 6 - 15) + 10), v * v * v * (v * (v * 6 - 15) + 10)
    a = lambda i, j: table[(xi + i) & 255, (yi + j) & 255]
    return (a(0, 0) * (1 - u) + a(1, 0) * u) * (1 - v) + (a(0, 1) * (1 - u) + a(1, 1) * u) * v
def fbm(x, y, seed, octaves=6, ridged=False):
    total, size, amp = 0, 0, 1
    for o in range(octaves):
        n = value_noise(x * 2 ** o + 17 * o, y * 2 ** o + 31 * o, seed + o)
        total = total + amp * ((1 - np.abs(2 * n - 1)) if ridged else n); size += amp; amp *= 0.5
    return total / size
smooth = lambda t: np.clip(t, 0, 1) ** 2 * (3 - 2 * np.clip(t, 0, 1))

class Nodes:
    def __init__(self, tree): self.t = tree
    def __call__(self, kind, inputs=None, **props):
        node = self.t.nodes.new(kind)
        for k, v in props.items(): setattr(node, k, v)
        for k, v in (inputs or {}).items():
            socket = node.inputs[k]
            if isinstance(v, bpy.types.NodeSocket): self.t.links.new(v, socket)
            else: socket.default_value = v
        return node
    def ramp(self, fac, stops):
        node = self("ShaderNodeValToRGB", {0: fac}); e = node.color_ramp.elements
        while len(e) < len(stops): e.new(0.5)
        for el, (p, c) in zip(e, stops): el.position = p; el.color = (*c, 1) if len(c) == 3 else c
        return node.outputs[0]
    def math(self, op, a, b=0.0, clamp=False): return self("ShaderNodeMath", {0: a, 1: b}, operation=op, use_clamp=clamp).outputs[0]
    def mix(self, f, a, b): 
        node = self("ShaderNodeMix", data_type="RGBA"); 
        for s, v in ((node.inputs[0], f), (node.inputs[6], a), (node.inputs[7], b)):
            if isinstance(v, bpy.types.NodeSocket): self.t.links.new(v, s)
            else: s.default_value = (*v, 1) if isinstance(v, tuple) and len(v) == 3 else v
        return node.outputs[2]
def material(name):
    m = bpy.data.materials.new(name); m.use_nodes = True; t = m.node_tree
    bsdf = next(x for x in t.nodes if x.type == "BSDF_PRINCIPLED")
    return m, Nodes(t), bsdf, t
def simple(name, color, rough=0.5, metal=0.0, emit=None, power=0.0, dirt=0.0):
    m, N, b, t = material(name); b.inputs["Roughness"].default_value = rough; b.inputs["Metallic"].default_value = metal
    b.inputs["Base Color"].default_value = (*color, 1)
    if emit: b.inputs["Emission Color"].default_value = (*emit, 1); b.inputs["Emission Strength"].default_value = power
    if dirt:
        co = N("ShaderNodeTexCoord").outputs["Object"]
        stretch = N("ShaderNodeMapping", {0: co, "Scale": (3.0, 3.0, 0.35)}).outputs[0]
        streak = N("ShaderNodeTexNoise", {"Vector": stretch, "Scale": 1.6, "Detail": 9.0}).outputs[0]
        t.links.new(N.mix(N.ramp(streak, [(0.42, (0, 0, 0)), (0.72, (dirt, dirt, dirt))]), color, (0.13, 0.085, 0.05)), b.inputs["Base Color"])
        t.links.new(N("ShaderNodeBump", {"Height": streak, "Strength": 0.12, "Distance": 0.05}).outputs[0], b.inputs["Normal"])
    return m


def grid(name, gx, gy, gz, mat, keep=None):
    """A smooth mesh from three matching arrays."""
    rows, cols = gx.shape; idx = np.arange(rows * cols).reshape(rows, cols)
    faces = np.stack([idx[:-1, :-1], idx[:-1, 1:], idx[1:, 1:], idx[1:, :-1]], -1).reshape(-1, 4)
    if keep is not None: faces = faces[keep.ravel()[faces].max(1)]
    mesh = bpy.data.meshes.new(name); verts = np.stack([gx, gy, gz], -1).reshape(-1, 3)
    mesh.vertices.add(len(verts)); mesh.vertices.foreach_set("co", verts.astype(np.float32).ravel())
    mesh.loops.add(faces.size); mesh.loops.foreach_set("vertex_index", faces.ravel().astype(np.int32))
    mesh.polygons.add(len(faces)); mesh.polygons.foreach_set("loop_start", np.arange(0, faces.size, 4, dtype=np.int32))
    mesh.update(); mesh.polygons.foreach_set("use_smooth", np.ones(len(faces), bool)); mesh.materials.append(mat)
    ob = bpy.data.objects.new(name, mesh); bpy.context.scene.collection.objects.link(ob); return ob

def attribute(ob, name, values):
    ob.data.attributes.new(name, "FLOAT", "POINT").data.foreach_set("value", values.ravel().astype(np.float32))

def boulders(mat, kinds=9, rng=None, detail=5):
    rng = rng or np.random.default_rng(3); made = []
    for k in range(kinds):
        bpy.ops.mesh.primitive_ico_sphere_add(subdivisions=detail, radius=1); o = bpy.context.object
        co = np.empty(len(o.data.vertices) * 3); o.data.vertices.foreach_get("co", co); co = co.reshape(-1, 3); q = co * 1.1 + k * 9.7
        push = 0.62 + 0.75 * fbm(q[:, 0] + q[:, 2] * 0.7, q[:, 1] - q[:, 2] * 0.6, 60 + k, 5, True)
        for _ in range(9):  # Sheared faces, as broken rock has.
            axis = rng.normal(size=3); axis /= np.linalg.norm(axis); cut = 0.62 + 0.3 * rng.random()
            proj = (co * push[:, None]) @ axis; push = np.where(proj > cut, push * cut / np.maximum(proj, 1e-6), push)
        o.data.vertices.foreach_set("co", (co * push[:, None] * (1, 0.85, 0.7)).ravel()); o.data.polygons.foreach_set("use_smooth", np.ones(len(o.data.polygons), bool))
        o.data.update(); o.data.materials.append(mat); made.append(o.data); bpy.data.objects.remove(o)
    return made

def box(size, at, mat, turn=0.0, bevel=0.03, segments=2):
    bpy.ops.mesh.primitive_cube_add(size=1, location=at, rotation=(0, 0, turn)); o = bpy.context.object; o.scale = size
    bpy.ops.object.transform_apply(location=False, rotation=False, scale=True); o.data.materials.append(mat)
    if bevel:
        m = o.modifiers.new("b", "BEVEL"); m.width = bevel; m.segments = segments; m.harden_normals = True
        for p in o.data.polygons: p.use_smooth = True
    return o

def lathe(name, profile, mat, at=(0, 0, 0), sides=96, smooth_it=True):
    vs, fs = [], []
    for r, z in profile: vs += [(at[0] + r * math.cos(a), at[1] + r * math.sin(a), at[2] + z) for a in np.linspace(0, 2 * math.pi, sides, endpoint=False)]
    for i in range(len(profile) - 1): fs += [(i * sides + k, i * sides + (k + 1) % sides, (i + 1) * sides + (k + 1) % sides, (i + 1) * sides + k) for k in range(sides)]
    me = bpy.data.meshes.new(name); me.from_pydata(vs, [], fs); me.materials.append(mat)
    ob = bpy.data.objects.new(name, me); bpy.context.scene.collection.objects.link(ob)
    for p in me.polygons: p.use_smooth = smooth_it
    if smooth_it: e = ob.modifiers.new("edges", "EDGE_SPLIT"); e.split_angle = math.radians(30)
    return ob

def rod(a, b, r, mat, sides=10):
    a, b = Vector(a), Vector(b); d = b - a
    bpy.ops.mesh.primitive_cylinder_add(radius=r, depth=d.length, vertices=sides, location=(a + b) / 2); o = bpy.context.object
    o.rotation_euler = d.to_track_quat("Z", "Y").to_euler(); o.data.materials.append(mat); return o

def lamp(kind, name, energy, color, at=(0, 0, 0), toward=None, **more):
    o = bpy.data.objects.new(name, bpy.data.lights.new(name, kind)); bpy.context.scene.collection.objects.link(o)
    o.data.energy, o.data.color, o.location = energy, color, at
    for k, v in more.items(): setattr(o.data, k, v)
    if toward is not None: o.rotation_euler = Vector(toward).to_track_quat("-Z", "Y").to_euler()
    return o

def haze(density, size, at, color=(0.86, 0.90, 1.0), forward=0.55):
    m = bpy.data.materials.new("haze"); m.use_nodes = True; t = m.node_tree; t.nodes.clear(); N = Nodes(t)
    vol = N("ShaderNodeVolumeScatter", {"Color": (*color, 1), "Density": density, "Anisotropy": forward}); t.links.new(vol.outputs[0], N("ShaderNodeOutputMaterial").inputs["Volume"])
    return box(size, at, m, 0, 0)

def sky(sun, bands, halo, cloud, cloud_warm, rim, core=(18.0, 8.0, 2.4), cover=(0.43, 0.62), stars=0.0, seed=(3.1, 0.7)):
    """A graded sky with lit, broken cloud. `sun` is (elevation, heading east of north) in radians."""
    world = bpy.data.worlds.new("sky"); bpy.context.scene.world = world; world.use_nodes = True; t = world.node_tree; t.nodes.clear(); N = Nodes(t)
    toward = (math.sin(sun[1]) * math.cos(sun[0]), math.cos(sun[1]) * math.cos(sun[0]), math.sin(sun[0]))
    scale = lambda c, k: N("ShaderNodeVectorMath", {0: c, "Scale": k}, operation="SCALE").outputs[0]
    plus = lambda a, b: N("ShaderNodeVectorMath", {0: a, 1: b}, operation="ADD").outputs[0]
    direction = N("ShaderNodeTexCoord").outputs["Generated"]; d = N("ShaderNodeSeparateXYZ", {0: direction})
    to_sun = N("ShaderNodeVectorMath", {0: direction, 1: toward}, operation="DOT_PRODUCT").outputs["Value"]; ahead = N.math("MAXIMUM", to_sun, 0.0)
    lift = N.math("MAXIMUM", d.outputs[2], 0.0); clear = N.ramp(lift, bands)
    clear = plus(plus(clear, scale(halo, N.math("POWER", ahead, 5.0))), scale(core, N.math("POWER", ahead, 700.0)))
    if stars:
        points = N("ShaderNodeTexVoronoi", {"Vector": direction, "Scale": 210.0}); size = N("ShaderNodeTexNoise", {"Vector": direction, "Scale": 90.0}).outputs[0]
        clear = plus(clear, scale((0.85, 0.92, 1.0), N.math("MULTIPLY", N.math("MULTIPLY", N.math("LESS_THAN", points.outputs["Distance"], 0.055), N.ramp(size, [(0.5, (0, 0, 0)), (0.75, (1, 1, 1))])), N.math("MULTIPLY", N.math("POWER", lift, 0.6), stars))))
    flat = N("ShaderNodeCombineXYZ", {0: N.math("DIVIDE", d.outputs[0], N.math("ADD", lift, 0.09)), 1: N.math("DIVIDE", d.outputs[1], N.math("ADD", lift, 0.09)), 2: 0.3}).outputs[0]
    drift = N("ShaderNodeMapping", {0: flat, "Scale": (0.55, 1.0, 1.0), "Location": (*seed, 0)}); wide = drift.outputs[0]
    noise = lambda at, detail: N("ShaderNodeTexNoise", {"Vector": at, "Scale": 0.62, "Detail": detail, "Roughness": 0.60, "Distortion": 0.35}).outputs[0]
    puffs = noise(wide, 14.0); behind = noise(plus(wide, (0.10, 0.26, 0.0)), 9.0)
    thick = N.ramp(puffs, [(cover[0], (0, 0, 0)), (cover[1], (1, 1, 1))]); edge = N.math("MULTIPLY", N.math("SUBTRACT", puffs, behind), 7.0, True)
    warm = N.math("POWER", N.math("MULTIPLY", N.math("ADD", to_sun, 1.0), 0.5), 2.2)
    lit = plus(N.mix(warm, cloud, cloud_warm), scale(rim, N.math("MULTIPLY", edge, N.math("POWER", warm, 2.0))))
    fade = N.math("MULTIPLY", thick, N.ramp(lift, [(0.012, (0.25, 0.25, 0.25)), (0.10, (0.94, 0.94, 0.94))]))
    t.links.new(N("ShaderNodeBackground", {0: N.mix(fade, clear, lit), 1: 1.0}).outputs[0], N("ShaderNodeOutputWorld").inputs[0])
    return toward, drift

def ocean(at, wind=13, scale=2.1, chop=1.25, foam=0.3, size=130, repeat=(7, 6), heading=200, resolution=16, deep=(0.004, 0.013, 0.017)):
    bpy.ops.mesh.primitive_plane_add(size=1); sea = bpy.context.object; o = sea.modifiers.new("ocean", "OCEAN"); o.geometry_mode = "GENERATE"
    o.resolution = o.viewport_resolution = resolution; o.spatial_size = size; o.size = 1; o.repeat_x, o.repeat_y = repeat
    o.wave_scale = scale; o.wave_scale_min = 0.02; o.choppiness = chop; o.wind_velocity = wind; o.wave_alignment = 0.35; o.wave_direction = math.radians(heading)
    o.use_foam = True; o.foam_layer_name = "foam"; o.foam_coverage = foam; sea.location = at
    m, N, b, t = material("water"); pos = N("ShaderNodeNewGeometry").outputs["Position"]
    ripple = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 1.6, "Detail": 8.0, "Roughness": 0.62}, noise_dimensions="4D")
    broken = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 1.1, "Detail": 14.0, "Roughness": 0.72}).outputs[0]
    white = N.math("MULTIPLY", N.ramp(N("ShaderNodeAttribute", attribute_name="foam").outputs["Fac"], [(0.02, (0, 0, 0)), (0.55, (1, 1, 1))]), N.ramp(broken, [(0.42, (0, 0, 0)), (0.62, (1, 1, 1))]))
    t.links.new(N.mix(white, deep, (0.62, 0.64, 0.64)), b.inputs["Base Color"]); t.links.new(N.math("ADD", 0.07, N.math("MULTIPLY", white, 0.7)), b.inputs["Roughness"]); b.inputs["IOR"].default_value = 1.333
    t.links.new(N("ShaderNodeBump", {"Height": ripple.outputs[0], "Strength": 0.35, "Distance": 0.10}).outputs[0], b.inputs["Normal"]); sea.data.materials.append(m)
    def tide(seconds): o.time = seconds; ripple.inputs["W"].default_value = seconds * 0.35
    return tide

class Film:
    """The camera, the renderer, and one picture per scroll frame."""
    def __init__(self, samples, percent, tall, exposure=0.35, bounces=6, look="AgX - Medium High Contrast", blur=False):
        s = self.scene = bpy.context.scene; self.tall = tall
        self.cam = bpy.data.objects.new("cam", bpy.data.cameras.new("cam")); s.collection.objects.link(self.cam); s.camera = self.cam
        self.cam.data.clip_end = 5000; self.cam.data.sensor_fit = "VERTICAL" if tall else "HORIZONTAL"
        if tall: self.cam.data.sensor_height = 36
        s.render.engine = "CYCLES"; c = s.cycles; prefs = bpy.context.preferences.addons["cycles"].preferences; prefs.compute_device_type = "METAL"; prefs.get_devices()
        for dev in prefs.devices: dev.use = dev.type != "CPU"
        c.device = "GPU"; c.samples = samples; c.use_adaptive_sampling = True; c.adaptive_threshold = 0.02; c.use_denoising = True
        c.volume_bounces = 0; c.max_bounces = bounces; c.transmission_bounces = 8; c.sample_clamp_indirect = 3; c.seed = 1
        s.render.use_persistent_data = True; s.render.resolution_x, s.render.resolution_y = (720, 1280) if tall else (1440, 810); s.render.resolution_percentage = percent
        s.view_settings.view_transform = "AgX"; s.view_settings.look = look; s.view_settings.exposure = exposure
        s.render.image_settings.file_format = "PNG"
    def shoot(self, eye, to, lens, focus=None, stop=8.0, roll=0.0):
        eye, to = Vector(eye), Vector(to); c = self.cam; c.location = eye; q = (to - eye).to_track_quat("-Z", "Y"); c.rotation_euler = q.to_euler(); c.data.lens = lens
        c.data.dof.use_dof = focus is not None
        if focus is not None: c.data.dof.focus_distance = (Vector(focus) - eye).length; c.data.dof.aperture_fstop = stop
    def place(self, point):
        """A world point as a fraction of the picture, from the top left."""
        bpy.context.view_layer.update(); v = world_to_camera_view(self.scene, self.cam, Vector(point)); return [round(v.x, 4), round(1 - v.y, 4)]
    def run(self, folder, frames, pose, anchors=None):
        os.makedirs(folder, exist_ok=True)
        for f in frames:
            if os.path.exists(f"{folder}/{f:04d}.png"): continue
            pose(f)
            if anchors:
                with open(f"{folder}/{f:04d}.json", "w") as out: json.dump({k: self.place(v) for k, v in anchors(f).items()}, out)
            self.scene.render.filepath = f"{folder}/{f:04d}.png"; bpy.ops.render.render(write_still=True); log(f"frame {f}")

def loft(name, stations, mat, sides=48, power=4.0):
    """A closed hull through (x, half width, bottom, top) stations with rounded-square sections."""
    vs, fs = [], []
    for x, w, lo, hi in stations:
        for a in np.linspace(0, 2 * math.pi, sides, endpoint=False):
            c, s = math.cos(a), math.sin(a); vs.append((x, w * abs(c) ** (2 / power) * (1 if c > 0 else -1), (lo + hi) / 2 + (hi - lo) / 2 * abs(s) ** (2 / power) * (1 if s > 0 else -1)))
    n = len(stations)
    for i in range(n - 1): fs += [(i * sides + k, i * sides + (k + 1) % sides, (i + 1) * sides + (k + 1) % sides, (i + 1) * sides + k) for k in range(sides)]
    fs += [tuple(range(sides))[::-1], tuple((n - 1) * sides + k for k in range(sides))]
    me = bpy.data.meshes.new(name); me.from_pydata(vs, [], fs); me.materials.append(mat); me.validate(); ob = bpy.data.objects.new(name, me); bpy.context.scene.collection.objects.link(ob)
    for p in me.polygons: p.use_smooth = True
    return ob

def curve(points, count=40):
    """Smooth stations through a few hand-set ones."""
    p = np.array(points, float); x = np.linspace(p[0, 0], p[-1, 0], count); out = [x]
    for k in range(1, p.shape[1]):
        y = np.interp(x, p[:, 0], p[:, k]); pad = np.pad(y, 2, mode="edge"); out.append(np.convolve(pad, [0.12, 0.22, 0.32, 0.22, 0.12], "valid"))
    return list(zip(*out))

def car(paint=(0.55, 0.53, 0.47), headlights=60.0, taillights=14.0):
    """An old four-door saloon, 4.5 m long, facing +x with its wheels on z = 0. Returns the empty that carries it."""
    root = bpy.data.objects.new("car", None); bpy.context.scene.collection.objects.link(root); before = set(bpy.data.objects)
    body = simple("paint", paint, 0.26); b = next(n for n in body.node_tree.nodes if n.type == "BSDF_PRINCIPLED"); b.inputs["Coat Weight"].default_value = 0.9; b.inputs["Coat Roughness"].default_value = 0.06
    glass = simple("carglass", (0.010, 0.012, 0.014), 0.05); rubber = simple("rubber", (0.012, 0.012, 0.012), 0.85); chrome = simple("chrome", (0.62, 0.62, 0.62), 0.18, 1.0); black = simple("trim", (0.01, 0.01, 0.01), 0.5)
    front = simple("headlight", (1, 1, 1), 0.2, emit=(1.0, 0.83, 0.58), power=headlights); rear = simple("taillight", (0.4, 0.01, 0.005), 0.25, emit=(1.0, 0.035, 0.015), power=taillights)
    loft("body", curve([(-2.26, 0.70, 0.40, 0.72), (-2.16, 0.80, 0.30, 0.90), (-1.5, 0.86, 0.24, 0.97), (0, 0.87, 0.22, 0.94), (0.9, 0.87, 0.22, 0.93), (1.7, 0.84, 0.25, 0.84), (2.14, 0.78, 0.30, 0.74), (2.26, 0.68, 0.38, 0.62)]), body, power=5)
    loft("cabin", curve([(-1.66, 0.62, 0.80, 0.94), (-1.15, 0.70, 0.80, 1.30), (-0.75, 0.71, 0.80, 1.40), (0.1, 0.71, 0.80, 1.41), (0.45, 0.70, 0.80, 1.31), (1.05, 0.64, 0.80, 0.94)]), glass, power=3.2)
    loft("roof", curve([(-1.02, 0.56, 1.30, 1.36), (-0.75, 0.62, 1.32, 1.425), (0.1, 0.62, 1.33, 1.435), (0.32, 0.57, 1.31, 1.38)], 16), body, power=3)
    for side in (-1, 1):
        for x0, x1 in ((-1.12, -1.66), (0.36, 1.02)): rod((x0, 0.60 * side, 1.33), (x1, 0.66 * side, 0.92), 0.030, body, 12)
        rod((-0.33, 0.675 * side, 1.34), (-0.30, 0.735 * side, 0.92), 0.030, body, 12); rod((-2.1, 0.875 * side, 0.56), (2.0, 0.86 * side, 0.56), 0.012, chrome)
        for x in (-1.36, 1.38):
            w = lathe("tyre", [(0, -0.10), (0.20, -0.11), (0.29, -0.10), (0.325, -0.06), (0.325, 0.06), (0.29, 0.10), (0.20, 0.11), (0, 0.10)], rubber); w.location = (x, 0.80 * side, 0.325); w.rotation_euler = (math.pi / 2, 0, 0)
            h = lathe("hub", [(0, 0.03), (0.08, 0.035), (0.17, 0.02), (0.195, 0.0)], chrome); h.location = (x, 0.905 * side, 0.325); h.rotation_euler = (-math.pi / 2 * side, 0, 0)
            a = lathe("arch", [(0.0, 0.0), (0.385, 0.0)], black); a.location = (x, 0.868 * side, 0.345); a.rotation_euler = (math.pi / 2, 0, 0)
        for r, y, m in ((0.095, 0.56, front), (0.115, 0.56, chrome)):
            l = lathe("lamp", [(0, 0.03 if m is front else 0.0), (r, 0.015 if m is front else 0.01), (r, -0.10)], m); l.location = (2.225, y * side, 0.62); l.rotation_euler = (0, math.pi / 2, 0)
        box((0.05, 0.30, 0.12), (-2.245, 0.53 * side, 0.68), rear, 0, 0.02)
    for x in (-2.30, 2.30): box((0.07, 1.56, 0.09), (x, 0, 0.40), chrome, 0, 0.03)
    box((0.03, 0.72, 0.13), (2.25, 0, 0.60), black, 0, 0.02); box((0.02, 0.42, 0.11), (-2.30, 0, 0.53), simple("plate", (0.6, 0.6, 0.55), 0.5), 0, 0.005)
    for o in set(bpy.data.objects) - before: o.parent = root
    return root

def group(name, build):
    """Everything `build` makes, carried by one empty."""
    root = bpy.data.objects.new(name, None); bpy.context.scene.collection.objects.link(root); before = set(bpy.data.objects); build()
    for o in set(bpy.data.objects) - before: o.parent = o.parent or root
    return root

def traveler():
    """Someone in a long coat and a cap, seen from behind."""
    coat = simple("coat", (0.055, 0.018, 0.012), 0.85); dark = simple("dark", (0.012, 0.012, 0.014), 0.8); skin = simple("skin", (0.32, 0.20, 0.15), 0.6)
    def build():
        for side in (-1, 1): rod((0.09 * side, 0, 0), (0.075 * side, 0.02, 0.85), 0.065, dark, 14); box((0.10, 0.27, 0.09), (0.09 * side, -0.03, 0.045), dark, 0, 0.03)
        body = lathe("coat", [(0.27, 0.42), (0.265, 0.46), (0.225, 0.80), (0.185, 1.02), (0.205, 1.22), (0.225, 1.36), (0.17, 1.45), (0.075, 1.50), (0.07, 1.56), (0, 1.57)], coat, sides=48); body.scale = (1.0, 0.68, 1)
        fold = body.modifiers.new("fold", "DISPLACE"); cloth = bpy.data.textures.new("cloth", "CLOUDS"); cloth.noise_scale = 0.16; fold.texture = cloth; fold.strength = 0.05
        for side in (-1, 1): rod((0.21 * side, 0, 1.38), (0.27 * side, -0.05, 0.98), 0.062, coat, 14); rod((0.27 * side, -0.05, 0.99), (0.20 * side, -0.13, 0.80), 0.055, coat, 14)
        bpy.ops.mesh.primitive_uv_sphere_add(radius=0.105, location=(0, 0, 1.66), segments=32, ring_count=20); head = bpy.context.object; head.scale = (0.86, 1.0, 1.14); head.data.materials.append(skin); [setattr(p, "use_smooth", True) for p in head.data.polygons]
        lathe("cap", [(0.118, 0.0), (0.124, 0.06), (0.112, 0.13), (0.07, 0.175), (0, 0.185)], dark, (0, 0, 1.67), 40)
    return group("traveler", build)

SPAN, FADE = 84, 12  # A location runs 96 frames. Its last 12 dissolve into its first 12, so 84 play as a loop.
