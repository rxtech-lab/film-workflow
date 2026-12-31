"""The lighthouse as a set: painted wooden primitives that lower into place, ending on the camera of the 3D editor screenshot.
blender -b -P film/set.py -- film/frames/set 0-63 [samples] [percent] [wide|tall]"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lib import *
folder, frames, samples, percent, tall = options(); scene = fresh()

def painted(name, color, rough=0.42, grain=26.0):
    """Brushed paint over wood, so each block reads as a real object."""
    m, N, b, t = material(name); pos = N("ShaderNodeTexCoord").outputs["Object"]
    brush = N("ShaderNodeTexNoise", {"Vector": N("ShaderNodeMapping", {0: pos, "Scale": (1, 1, 0.12)}).outputs[0], "Scale": grain, "Detail": 8.0, "Roughness": 0.65}).outputs[0]; patch = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 1.3, "Detail": 8.0}).outputs[0]
    t.links.new(N.mix(N.math("ADD", N.math("MULTIPLY", brush, 0.5), N.math("MULTIPLY", patch, 0.5)), tuple(c * 0.72 for c in color), tuple(min(1, c * 1.18) for c in color)), b.inputs["Base Color"])
    t.links.new(N.math("ADD", rough - 0.1, N.math("MULTIPLY", brush, 0.25)), b.inputs["Roughness"]); t.links.new(N("ShaderNodeBump", {"Height": brush, "Strength": 0.22, "Distance": 0.03}).outputs[0], b.inputs["Normal"]); return m
moss = painted("moss", (0.085, 0.125, 0.060), 0.7); white = painted("white", (0.70, 0.71, 0.68)); red = painted("red", (0.33, 0.055, 0.032), 0.36); grey = painted("grey", (0.17, 0.20, 0.24), 0.75, 5.0)
glow, N, b, t = material("lamp"); b.inputs["Base Color"].default_value = (0.9, 0.66, 0.25, 1); b.inputs["Emission Color"].default_value = (1.0, 0.66, 0.22, 1); power = b.inputs["Emission Strength"]
soft = lambda r, lo, hi, e=0.05: [(0, lo), (r - e, lo), (r, lo + e), (r, hi - e), (r - e, hi), (0, hi)]
def cone(r, h, e=0.05): return [(0, 0), (r - e, 0), (r, e * 0.6), (r - e * 0.4, e * 1.5), (e, h - e * 0.6), (0, h)]
def part(o, home, away, order): o["home"] = home; o["away"] = away; o["order"] = order; return o
ground = lathe("ground", soft(1.0, -1.1, 0.0, 0.012), moss, sides=160); ground.scale = (6.2, 4.4, 1)
parts = [
    part(ground, (1.2, 0.4, 0), (0, 0, -3.4), 0),
    part(lathe("tower", soft(0.78, 0, 6), white), (0, 0, 0), (0, 0, 8.5), 2), part(lathe("gallery", soft(1.12, 0, 0.2, 0.04), red), (0, 0, 5.95), (0, 0, 7), 4.4),
    part(lathe("lantern", soft(0.56, 0, 0.95, 0.03), glow), (0, 0, 6.15), (0, 0, 7), 5.2), part(lathe("roof", cone(0.86, 0.9), red), (0, 0, 7.05), (0, 0, 6.6), 6),
    part(box((2.7, 2.0, 1.5), (0, 0, 0), white, 0, 0.04, 3), (2.9, 0.5, 0.75), (0, 0, 9), 3), part(lathe("eaves", cone(1.8, 0.9), red), (2.9, 0.5, 1.5), (0, 0, 9), 4),
]
rock = boulders(grey, 2, np.random.default_rng(4), 6)
for k, (home, size) in enumerate((((-3.9, -1.7, 0.02), (1.35, 1.25, 0.95)), ((5.6, -1.9, -0.02), (1.1, 0.95, 0.8)))):
    o = bpy.data.objects.new("rock", rock[k]); scene.collection.objects.link(o); o.scale = size; parts.append(part(o, home, (0, 0, 7.5), 1 + k * 0.4))
sea = painted("sea", (0.030, 0.075, 0.105), 0.80, 3.0); box((400, 400, 0.1), (0, 120, -1.12), sea, 0, 0)
lampx = lamp("POINT", "lantern", 0, (1.0, 0.70, 0.32), (0, 0, 6.6), shadow_soft_size=0.6)
world = bpy.data.worlds.new("room"); scene.world = world; world.use_nodes = True; t = world.node_tree; t.nodes.clear(); N = Nodes(t); t.links.new(N("ShaderNodeBackground", {0: (0.012, 0.015, 0.022, 1), 1: 1.0}).outputs[0], N("ShaderNodeOutputWorld").inputs[0])
def soft_light(at, to, size, energy, color): o = lamp("AREA", "area", energy, color, at, Vector(to) - Vector(at), size=size); o.visible_glossy = False; return o
soft_light((-15, -15, 17), (1, 0, 2.5), 7, 5200, (1.0, 0.86, 0.70)); soft_light((17, 5, 12), (1, 0, 2), 6, 3000, (0.52, 0.72, 1.0)); soft_light((2, 24, 9), (1, 0, 3), 9, 900, (0.45, 0.65, 1.0))

sunny = lamp("SUN", "fill", 1.7, (0.75, 0.86, 1.0), toward=(0.35, 0.75, -0.75), angle=0.5); sunny.visible_glossy = False
LAST = 63; EYE, PAN, TILT = Vector((-4.611, -22.821, 6.116)), math.radians(13.609), math.radians(-5.968)
def lens_at_end():
    """The screenshot's 50 mm camera view, seen inside the whole editor window as the page frames it."""
    if tall: return 50 * (36 * 9 / 16) / 36 * 522.9 / 552, 0.0, -(360.25 - 225.6) / (552 * 16 / 9)
    across = 1796.0  # Wide mattes crop the picture to 2.4:1, and the window must still fit inside.
    return 50 * 522.9 / across, -(706.7 - 640) / across, -(360.25 - 225.6) / across
film = Film(samples, percent, tall, exposure=0.55)
def pose(f):
    u = f / LAST
    for o in parts:
        start = 0.02 + o["order"] * 0.095; p = min(1, max(0, (u - start) / 0.24)); left = (1 - p) ** 3; drop = 0.02 * math.sin(p * math.pi * 3) * (1 - p)
        o.location = [h + a * left + (drop if i == 2 else 0) for i, (h, a) in enumerate(zip(o["home"], o["away"]))]
    on = ramp(u, 0.76, 0.90); power.default_value = 0.25 + 6.5 * on; lampx.data.energy = 420 * on
    orbit = 1 - ramp(u, 0.02, 1.0); angle = -1.35 * orbit; middle = Vector((1, 0.4, 0)); arm = EYE - middle; c, s = math.cos(angle), math.sin(angle); back = 1 - 0.18 * orbit
    eye = middle + Vector(((arm.x * c - arm.y * s) * back, (arm.x * s + arm.y * c) * back, arm.z + 3.0 * orbit)); pan = PAN - angle; tilt = TILT - 0.16 * orbit
    aim = Vector((math.sin(pan) * math.cos(tilt), math.cos(pan) * math.cos(tilt), math.sin(tilt))); lens, sx, sy = lens_at_end(); near = 1 - orbit
    film.shoot(eye, eye + aim, mix(23 if not tall else 27, lens, ramp(u, 0.45, 1)), (0.8, 0, 2), 0.9); k = ramp(u, 0.45, 1); film.cam.data.shift_x = sx * k; film.cam.data.shift_y = sy * k
film.run(folder, frames, pose, lambda f: {o.name: o.location + Vector((0, 0, {"tower": 3.4, "roof": 0.5, "lantern": 0.45, "ground": 0}.get(o.name, 0))) for o in parts if o.name[:4] not in ("rock", "eave", "gall", "grou")})
