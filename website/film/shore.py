"""Black sand at first light: sea stacks, a sheet of foam sliding up the beach, one small figure.
blender -b -P film/shore.py -- film/frames/shore 0-95 [samples] [percent] [wide|tall]"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lib import *
folder, frames, samples, percent, tall = options(); scene = fresh(); rng = np.random.default_rng(11)

# ---------- sand: rises to the right, damp near the water
SLOPE = 0.055
def beach(x, y): return SLOPE * x + 0.10 * (fbm(x / 9, y / 14, 5, 4) - 0.5) + 0.022 * (fbm(x / 1.1, y / 1.9, 9, 4) - 0.5)
sand, N, b, t = material("sand"); pos = N("ShaderNodeNewGeometry").outputs["Position"]; at = N("ShaderNodeSeparateXYZ", {0: pos})
fine = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 55.0, "Detail": 6.0, "Roughness": 0.8}).outputs[0]; broad = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 0.5, "Detail": 6.0}).outputs[0]
wet = N.ramp(N.math("ADD", at.outputs[2], N.math("MULTIPLY", N.math("SUBTRACT", broad, 0.5), 0.35)), [(0.10, (1, 1, 1)), (0.52, (0, 0, 0))])
grain = N.ramp(fine, [(0.35, (0.016, 0.016, 0.018)), (0.62, (0.050, 0.049, 0.050)), (0.78, (0.12, 0.118, 0.115))])
t.links.new(N.mix(wet, grain, (0.012, 0.013, 0.015)), b.inputs["Base Color"]); t.links.new(N.math("SUBTRACT", 0.92, N.math("MULTIPLY", wet, 0.80)), b.inputs["Roughness"])
t.links.new(N("ShaderNodeBump", {"Height": fine, "Strength": N.math("SUBTRACT", 0.6, N.math("MULTIPLY", wet, 0.55)), "Distance": 0.012}).outputs[0], b.inputs["Normal"])
gx, gy = np.meshgrid(np.concatenate([np.linspace(-14, 16, 700), np.linspace(16.2, 90, 160)]), np.concatenate([np.linspace(-4, 40, 800), np.linspace(40.4, 420, 320)]))
grid("sand", gx, gy, beach(gx, gy), sand)

# ---------- basalt: stacks in the water and a headland behind the beach
rock, N, b, t = material("basalt"); pos = N("ShaderNodeNewGeometry").outputs["Position"]
column = N("ShaderNodeTexNoise", {"Vector": N("ShaderNodeMapping", {0: pos, "Scale": (0.9, 0.9, 0.09)}).outputs[0], "Scale": 1.1, "Detail": 12.0, "Roughness": 0.68}).outputs[0]
t.links.new(N.ramp(column, [(0.3, (0.012, 0.012, 0.014)), (0.55, (0.040, 0.038, 0.039)), (0.75, (0.10, 0.095, 0.090))]), b.inputs["Base Color"]); b.inputs["Roughness"].default_value = 0.72
t.links.new(N("ShaderNodeBump", {"Height": column, "Strength": 1.0, "Distance": 1.0}).outputs[0], b.inputs["Normal"])
def stacks(x, y):
    z = np.full(x.shape, -6.0); warp = 9 * (fbm(x / 13, y / 13, 21, 5) - 0.5) + 5 * (np.floor(fbm(x / 5, y / 5, 31, 3) * 9) / 9 - 0.5)
    for cx, cy, r, h, lean in ((-47, 168, 11, 52, 0.55), (-28, 184, 7.5, 34, 0.75), (-66, 196, 13, 40, 0.5), (-17, 176, 4, 17, 0.9)):
        d = np.hypot((x - cx), (y - cy) * 0.8) + warp * r / 11; k = np.clip(1.25 - d / r, 0, 1)
        z = np.maximum(z, -6 + (h + 6) * np.minimum(1, 1.45 * k ** lean) * (0.88 + 0.24 * fbm(x / 6, y / 6, 41, 4)) * (k > 0))
    d = x - 74 - 0.10 * (y - 60) + 2.0 * warp; k = np.clip(d / 26, 0, 1)
    return np.maximum(z, -6 + 66 * smooth(k) * (0.75 + 0.5 * fbm(x / 30, y / 30, 51, 5)) * (y > 40))
sx, sy = np.meshgrid(np.linspace(-90, 10, 620), np.linspace(140, 226, 540)); sz = stacks(sx, sy); grid("stacks", sx, sy, sz, rock, sz > -5.5)
hx, hy = np.meshgrid(np.linspace(52, 190, 420), np.linspace(42, 420, 640)); hz = stacks(hx, hy); grid("headland", hx, hy, hz, rock, hz > -4)
stones = boulders(rock, 9, rng, 4)
for _ in range(150):
    y = 14 + 90 * rng.random() ** 1.6; x = rng.uniform(4, 34); size = 0.05 + 0.55 * rng.random() ** 5
    o = bpy.data.objects.new("stone", stones[rng.integers(9)]); o.location = (x, y, float(beach(np.array(x), np.array(y))) + size * 0.1); o.scale = (size,) * 3; o.rotation_euler = rng.uniform(0, 6.28, 3); scene.collection.objects.link(o)

# ---------- water: the swell, breakers, and the sheet that runs up the sand
tide = ocean((-840, -60, -0.12), wind=9, scale=0.75, chop=1.3, foam=0.16, size=105, repeat=(8, 6), heading=20, deep=(0.006, 0.020, 0.024))
wx, wy = np.meshgrid(np.linspace(-46, 9, 900), np.linspace(-3, 150, 1100)); ground_z = beach(wx, wy)
froth, N, b, t = material("froth"); pos = N("ShaderNodeNewGeometry").outputs["Position"]; wave = N("ShaderNodeAttribute", attribute_name="white").outputs["Fac"]
slide = N("ShaderNodeMapping", {0: pos}); cells = N("ShaderNodeTexVoronoi", {"Vector": N("ShaderNodeVectorMath", {0: slide.outputs[0], 1: N("ShaderNodeVectorMath", {0: N("ShaderNodeTexNoise", {"Vector": slide.outputs[0], "Scale": 1.3, "Detail": 6.0}).outputs["Color"], "Scale": 0.9}, operation="SCALE").outputs[0]}, operation="ADD").outputs[0], "Scale": 2.6}, feature="DISTANCE_TO_EDGE").outputs[0]
bubbles = N("ShaderNodeTexNoise", {"Vector": slide.outputs[0], "Scale": 5.0, "Detail": 12.0, "Roughness": 0.75}).outputs[0]
lace = N.math("ADD", N.math("MULTIPLY", N.math("SUBTRACT", 0.22, cells), 1.7), N.math("MULTIPLY", N.math("SUBTRACT", bubbles, 0.5), 1.2))
cover = N.ramp(N.math("ADD", N.math("MULTIPLY", wave, 1.25), N.math("SUBTRACT", lace, 0.42)), [(0.36, (0, 0, 0)), (0.62, (1, 1, 1))])
t.links.new(N.mix(cover, (0.010, 0.017, 0.020), (0.74, 0.77, 0.78)), b.inputs["Base Color"]); t.links.new(N.math("ADD", 0.04, N.math("MULTIPLY", cover, 0.7)), b.inputs["Roughness"]); b.inputs["IOR"].default_value = 1.33
t.links.new(N("ShaderNodeAttribute", attribute_name="body").outputs["Fac"], b.inputs["Alpha"]); t.links.new(N("ShaderNodeBump", {"Height": N.math("ADD", cover, N.math("MULTIPLY", bubbles, 0.4)), "Strength": 0.5, "Distance": 0.04}).outputs[0], b.inputs["Normal"])
sheet = grid("sheet", wx, wy, ground_z, froth); attribute(sheet, "white", wx * 0); attribute(sheet, "body", wx * 0)
ragged = 2.4 * (fbm(wy / 7, wx * 0, 61, 5) - 0.5) + 5 * (fbm(wy / 24, wx * 0 + 3, 67, 3) - 0.5); crumple = fbm(wx / 2.2, wy / 3.4, 71, 5)
def swash(seconds):
    reach = 3.4 + 2.1 * math.sin(seconds * 1.15 - 0.9) + ragged                                        # where the water stops, in metres up the sand
    inside = reach - wx; thin = 0.03 * (1 - np.exp(-np.clip(inside, 0, None) * 2.2)); level = np.maximum(ground_z + thin, -0.10); white = np.zeros(wx.shape); lift = np.zeros(wx.shape)
    white += np.exp(-np.clip(inside, 0, None) / 0.55) * 0.75 + 0.42 * np.exp(-np.clip(inside, 0, None) / 6.5)
    for k in range(4):                                                                                    # breakers, coming in one behind another
        phase = (seconds * 0.155 + k / 4) % 1; line = -44 + 45 * phase + 3.0 * (fbm(wy / 26 + k * 7, wx * 0, 81, 3) - 0.5) * 2; strong = ramp(phase, 0, 0.25) * (1 - ramp(phase, 0.78, 1))
        d = wx - line; crest = np.where(d > 0, np.exp(-(d / 0.75) ** 2), np.exp(-(d / 2.6) ** 2)); high = strong * (0.55 + 0.6 * fbm(wy / 16 + k * 3, wx * 0, 87, 3))
        lift += 0.95 * high * crest * (0.8 + 0.4 * crumple); white += strong * np.where(d > 0, np.exp(-(d / 1.0) ** 2) * 1.3, np.exp(d / 6.5) * 0.62) * (0.55 + 0.9 * crumple) * ramp(phase, 0.18, 0.4)
    co = np.stack([wx, wy, level + lift], -1).reshape(-1, 3).astype(np.float32); sheet.data.vertices.foreach_set("co", co.ravel())
    sheet.data.attributes["white"].data.foreach_set("value", np.clip(white, 0, 1).ravel().astype(np.float32))
    sheet.data.attributes["body"].data.foreach_set("value", (smooth(inside / 0.08) * smooth((wx + 46) / 9)).ravel().astype(np.float32)); sheet.data.update(); slide.inputs["Location"].default_value[0] = -0.35 * math.sin(seconds * 1.15 - 0.9)

# ---------- the traveler, far enough away to be a shape in a long coat
px, py = 7.4, 25.0; pz = float(beach(np.array(px), np.array(py))); traveler().location = (px, py, pz)

# ---------- light: overcast, with one bright break over the sea
toward, drift = sky((math.radians(7), math.radians(-24)), [(0.0, (0.52, 0.48, 0.45)), (0.06, (0.34, 0.39, 0.44)), (0.2, (0.15, 0.22, 0.30)), (0.5, (0.09, 0.13, 0.18)), (1.0, (0.05, 0.075, 0.11))],
    (0.70, 0.40, 0.20), (0.085, 0.120, 0.160), (0.27, 0.25, 0.25), (1.2, 0.72, 0.42), core=(9.0, 5.6, 3.0), cover=(0.36, 0.60), seed=(1.4, 5.1))
lamp("SUN", "sun", 2.6, (1.0, 0.70, 0.45), toward=-Vector((toward[0], toward[1], toward[2] + 0.06)), angle=math.radians(3)); haze(0.0018, (700, 700, 70), (0, 300, 34), (0.84, 0.92, 1.0), 0.5)

film = Film(samples, percent, tall, exposure=0.35)
def pose(f):
    s = f / 24; tide(3 + s * 1.2); swash(s); drift.inputs["Location"].default_value[0] = 1.4 + s * 0.012
    if tall: film.shoot((5.6, 0.4, 1.35), (3.2, 40, 4.6), 30, (px, py, pz + 1), 5.6)
    else: film.shoot((4.9, 0.6, 1.15), (-1.8, 40, 4.0), 30, (px, py, pz + 1), 5.6)
film.run(folder, frames, pose, lambda f: {"traveler": (px, py, pz + 1.9)})
