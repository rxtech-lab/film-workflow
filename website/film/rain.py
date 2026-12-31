"""Through the windscreen at night: rain on the glass in focus, headlights beyond it.
blender -b -P film/rain.py -- film/frames/rain 0-95 [samples] [percent] [wide|tall]"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lib import *
folder, frames, samples, percent, tall = options(); scene = fresh(); rng = np.random.default_rng(31)
EYE = Vector((0, 0, 1.25)); GLASS = 0.62

# ---------- water on the glass
water = bpy.data.materials.new("water"); water.use_nodes = True; t = water.node_tree; t.nodes.clear(); N = Nodes(t)
t.links.new(N("ShaderNodeBsdfGlass", {"Color": (1, 1, 1, 1), "Roughness": 0.0, "IOR": 1.333}).outputs[0], N("ShaderNodeOutputMaterial").inputs[0])
film_ = bpy.data.materials.new("mist"); film_.use_nodes = True; t = film_.node_tree; t.nodes.clear(); N = Nodes(t)     # A trace of mist on the pane catches the lights.
fog = N("ShaderNodeTexNoise", {"Vector": N("ShaderNodeNewGeometry").outputs["Position"], "Scale": 9.0, "Detail": 9.0}).outputs[0]
t.links.new(N("ShaderNodeMixShader", {0: N.math("MULTIPLY", N.ramp(fog, [(0.35, (0.2, 0.2, 0.2)), (0.7, (1, 1, 1))]), 0.035), 1: N("ShaderNodeBsdfTransparent").outputs[0], 2: N("ShaderNodeBsdfTranslucent", {"Color": (0.8, 0.86, 1, 1)}).outputs[0]}).outputs[0], N("ShaderNodeOutputMaterial").inputs[0])
box((1.8, 0.0004, 1.4), (0, GLASS + 0.004, 1.25), film_, 0, 0)
kinds = []
for k in range(8):
    bpy.ops.mesh.primitive_uv_sphere_add(radius=1, segments=40, ring_count=24); o = bpy.context.object; co = np.empty(len(o.data.vertices) * 3); o.data.vertices.foreach_get("co", co); co = co.reshape(-1, 3)
    lump = 0.78 + 0.45 * fbm(co[:, 0] * 0.9 + k * 7, co[:, 2] * 0.9 + 3, 50 + k, 2); co[:, 0] *= lump; co[:, 2] *= lump * (1.0 + 0.16 * np.clip(-co[:, 2], 0, 1)); co[:, 1] = np.where(co[:, 1] < 0, co[:, 1] * 0.46, co[:, 1] * 0.02)
    o.data.vertices.foreach_set("co", co.ravel()); o.data.polygons.foreach_set("use_smooth", np.ones(len(o.data.polygons), bool)); o.data.materials.append(water); kinds.append(o.data); bpy.data.objects.remove(o)
def drop(x, z, r, k, stretch=1.0):
    o = bpy.data.objects.new("drop", kinds[k % 8]); o.location = (x, GLASS, z); o.scale = (r, r, r * stretch); scene.collection.objects.link(o); return o
WIDE, HIGH = (0.24, 0.40) if tall else (0.42, 0.26)
runners = []
for i in range(9 if tall else 15):
    runners.append(dict(x=(i + rng.random()) / (9 if tall else 15) * 2 * WIDE - WIDE, top=1.25 + HIGH * rng.uniform(-0.2, 1.1), speed=rng.uniform(0.035, 0.13), r=rng.uniform(0.0050, 0.0078), wander=rng.uniform(0, 6), start=rng.uniform(-1.5, 2.2)))
path = lambda q, fall: q["x"] + 0.0035 * math.sin(q["wander"] + fall * 34) + 0.002 * math.sin(q["wander"] * 3 + fall * 90)
taken = []
for i in range(4200):
    r = 0.0008 + 0.0068 * rng.random() ** 5.5; x, z = rng.uniform(-WIDE, WIDE), 1.25 + rng.uniform(-HIGH, HIGH)
    if r > 0.0016:
        if any((x - a) ** 2 + (z - b) ** 2 < (1.25 * (r + c)) ** 2 for a, b, c in taken): continue
        taken.append((x, z, r))
    o = drop(x, z, r, i, rng.uniform(0.95, 1.25)); q = min(runners, key=lambda q: abs(q["x"] - x))
    if abs(path(q, q["top"] - z) - x) < q["r"] * 1.15 and z < q["top"]: q.setdefault("eats", []).append((o, q["top"] - z, o.scale.copy()))
for q in runners:
    q["head"] = drop(q["x"], q["top"], q["r"], int(q["wander"] * 10), 1.5); fall = 0.0; q["trail"] = []
    while fall < 0.7: fall += rng.uniform(0.004, 0.013); o = drop(path(q, fall), q["top"] - fall, rng.uniform(0.0010, 0.0026), len(q["trail"]), 1.3); q["trail"].append((o, fall, o.scale.copy()))
def run(seconds):
    for q in runners:
        go = max(0.0, seconds - q["start"]); fall = q["speed"] * go * (0.85 + 0.15 * math.sin(go * 3 + q["wander"])) + 0.012 * max(0, math.sin(go * 1.7 + q["wander"])); q["head"].location = (path(q, fall), GLASS, q["top"] - fall)
        for o, at, size in q["trail"]: o.scale = size if at < fall - 0.004 else (0, 0, 0)
        for o, at, size in q.get("eats", []): o.scale = size if at > fall else (0, 0, 0)

# ---------- the road outside, all of it out of focus
tar, N, b, t = material("tar"); pos = N("ShaderNodeNewGeometry").outputs["Position"]; b.inputs["Base Color"].default_value = (0.012, 0.013, 0.015, 1)
t.links.new(N.ramp(N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 0.5, "Detail": 6.0}).outputs[0], [(0.38, (0.06, 0.06, 0.06)), (0.62, (0.30, 0.30, 0.30))]), b.inputs["Roughness"])
t.links.new(N("ShaderNodeBump", {"Height": N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 14.0, "Detail": 6.0}).outputs[0], "Strength": 0.5, "Distance": 0.03}).outputs[0], b.inputs["Normal"])
box((240, 420, 0.1), (0, 200, -0.05), tar, 0, 0)
bank = simple("bank", (0.014, 0.018, 0.016), 0.9); line = simple("line", (0.35, 0.35, 0.33), 0.5)
for s in (-1, 1): box((60, 400, 3.0), (s * 37, 205, 0.4), bank, 0, 0)
for k in range(24): box((0.13, 3.2, 0.012), (-1.75, 5 + k * 8, 0.006), line, 0, 0)
white = simple("white", (1, 1, 1), 0.3, emit=(1.0, 0.90, 0.72), power=420); red = simple("red", (1, 0, 0), 0.3, emit=(1.0, 0.045, 0.02), power=70); amber = simple("amber", (1, 0.6, 0.2), 0.3, emit=(1.0, 0.46, 0.12), power=330); cold = simple("cold", (0.6, 0.8, 1), 0.3, emit=(0.50, 0.74, 1.0), power=150)
def bulb(r, m, at=(0, 0, 0)):
    bpy.ops.mesh.primitive_uv_sphere_add(radius=r, location=at, segments=16, ring_count=10); o = bpy.context.object; o.data.materials.append(m); return o
coming = [bulb(0.10, white) for _ in range(4)]; leading = [bulb(0.075, red) for _ in range(2)]
beams = [lamp("SPOT", "beam", 1900, (1.0, 0.86, 0.66), spot_size=math.radians(50), spot_blend=0.8) for _ in range(2)]
for k in range(7): bulb(0.13, amber, (6.4 + 0.2 * k, 26 + k * 23, 6.4)); rod((7.4, 26 + k * 23, 0), (7.4, 26 + k * 23, 6.4), 0.07, bank)
for _ in range(26): bulb(rng.uniform(0.10, 0.22), [amber, cold, amber][rng.integers(3)], (rng.uniform(-110, 110), rng.uniform(190, 330), rng.uniform(4, 22)))
pose_car = lambda f: 66 - f / 24 * 9.5
def traffic(f):
    y = pose_car(f)
    for k, o in enumerate(coming): far = 74 if k > 1 else 0; o.location = (-3.7 + (0.62 if k % 2 else -0.62), y + far, 0.72)
    for o, s in zip(leading, (-1, 1)): o.location = (0.25 + 0.6 * s, 30 + f * 0.03, 0.85)
    for o, s in zip(beams, (-0.62, 0.62)): o.location = (-3.7 + s, y - 0.2, 0.72); o.rotation_euler = Vector((0.09, -1, -0.035)).to_track_quat("-Z", "Y").to_euler()

# ---------- inside the car
dash = simple("dash", (0.010, 0.010, 0.011), 0.55); box((2.4, 0.42, 0.24), (0, 0.60, 0.90 if not tall else 0.80), dash, 0, 0.09, 6); lamp("AREA", "dials", 0.05, (1.0, 0.48, 0.15), (-0.12, 0.36, 1.02), (0, 1, -0.25), size=0.2)
world = bpy.data.worlds.new("night"); scene.world = world; world.use_nodes = True; t = world.node_tree; t.nodes.clear(); N = Nodes(t); up = N("ShaderNodeSeparateXYZ", {0: N("ShaderNodeTexCoord").outputs["Generated"]}).outputs[2]
t.links.new(N("ShaderNodeBackground", {0: N.ramp(N.math("MAXIMUM", up, 0.0), [(0, (0.040, 0.055, 0.080)), (0.12, (0.018, 0.028, 0.046)), (0.6, (0.007, 0.012, 0.022))]), 1: 1.0}).outputs[0], N("ShaderNodeOutputWorld").inputs[0])

film = Film(samples, percent, tall, exposure=0.6, bounces=10); scene.cycles.transmission_bounces = 10; scene.cycles.caustics_refractive = True; scene.cycles.sample_clamp_indirect = 8
def pose(f):
    run(f / 24); traffic(f); film.shoot(EYE, EYE + Vector((-0.05, 1, -0.012)), 40 if not tall else 44, (0, GLASS, 1.25), 2.4)
film.run(folder, frames, pose)
