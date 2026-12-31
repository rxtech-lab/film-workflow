"""The pass: an old saloon climbs a wet mountain road at dusk.
blender -b -P film/road.py -- film/frames/road 0-95 [samples] [percent] [wide|tall]"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lib import *
folder, frames, samples, percent, tall = options(); scene = fresh(); rng = np.random.default_rng(23)

bend = lambda y: 15 * np.sin((y - 6) / 34) * smooth((y + 30) / 60) + 0.0009 * np.clip(y - 90, 0, None) ** 2; climb = lambda y: 0.040 * np.clip(y, None, 200) + 1.6 * np.sin(y / 47) + 0.00035 * np.clip(y - 60, 0, 140) ** 2
def land(x, y):
    off = x - bend(y); away = np.abs(off); road = climb(y)
    ridge = lambda s, seed: fbm(x / s + 3, y / s + 7, seed, 7, True)
    left = 0.33 * np.clip(-off - 7, 0, 120) * (0.55 + 0.9 * ridge(46, 3)); right = -0.42 * np.clip(off - 6, 0, 46) * (0.6 + 0.8 * fbm(x / 21, y / 21, 13, 4)) + 0.50 * np.clip(off - 84, 0, None) * (0.3 + 1.0 * ridge(70, 17))
    far = np.clip(y - 210, 0, 330) * 0.155 * (0.10 + 1.5 * ridge(105, 29))
    rough = smooth((away - 3.9) / 7) * (2.6 * (fbm(x / 8, y / 8, 37, 6, True) - 0.5) + 0.5 * (fbm(x / 1.7, y / 1.7, 41, 4) - 0.5))
    return road - 0.16 * smooth((away - 3.3) / 0.5) - 0.42 * np.exp(-((away - 5.2) / 0.9) ** 2) + left + right + far + rough
rock, N, b, t = material("hill"); geo = N("ShaderNodeNewGeometry"); pos = geo.outputs["Position"]; up = N("ShaderNodeSeparateXYZ", {0: geo.outputs["Normal"]}).outputs[2]; z = N("ShaderNodeSeparateXYZ", {0: pos}).outputs[2]
big = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 0.10, "Detail": 14.0, "Roughness": 0.7}).outputs[0]; small = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 1.9, "Detail": 14.0, "Roughness": 0.78}).outputs[0]
stone = N.ramp(small, [(0.3, (0.030, 0.030, 0.033)), (0.55, (0.105, 0.100, 0.098)), (0.75, (0.24, 0.23, 0.22))]); grass = N.ramp(N.math("ADD", N.math("MULTIPLY", small, 0.6), N.math("MULTIPLY", big, 0.4)), [(0.35, (0.022, 0.024, 0.010)), (0.52, (0.085, 0.072, 0.026)), (0.66, (0.19, 0.145, 0.060))])
flat = N.ramp(N.math("ADD", up, N.math("MULTIPLY", N.math("SUBTRACT", small, 0.5), 0.5)), [(0.70, (0, 0, 0)), (0.86, (1, 1, 1))]); snow = N.math("MULTIPLY", N.ramp(N.math("DIVIDE", N.math("ADD", z, N.math("MULTIPLY", N.math("SUBTRACT", big, 0.5), 44.0)), 62.0), [(0.40, (0, 0, 0)), (0.62, (1, 1, 1))]), N.ramp(up, [(0.45, (0, 0, 0)), (0.72, (1, 1, 1))]))
t.links.new(N.mix(snow, N.mix(flat, stone, grass), (0.60, 0.65, 0.72)), b.inputs["Base Color"]); b.inputs["Roughness"].default_value = 0.86
t.links.new(N("ShaderNodeBump", {"Height": small, "Strength": 0.9, "Distance": 0.5}).outputs[0], b.inputs["Normal"])
gx, gy = np.meshgrid(np.linspace(-62, 62, 1100), np.linspace(-34, 150, 1500)); grid("near", gx, gy, land(gx, gy), rock)
fx, fy = np.meshgrid(np.linspace(-420, 420, 900), np.linspace(-34, 760, 850)); inner = (np.abs(fx) < 60) & (fy < 148); grid("far", fx, fy, land(fx, fy) - 0.4, rock, ~inner)
stones = boulders(rock, 9, rng, 4); placed = 0
while placed < 900:
    x, y = rng.uniform(-58, 50), rng.uniform(-28, 145)
    if abs(x - bend(y)) < 4.6: continue
    size = 0.10 + 1.3 * rng.random() ** 5; o = bpy.data.objects.new("stone", stones[placed % 9]); o.location = (x, y, float(land(np.array(x), np.array(y)))); o.scale = (size,) * 3; o.rotation_euler = rng.uniform(0, 6.28, 3); scene.collection.objects.link(o); placed += 1

# ---------- tufts of dry grass beside the road
blade, N, b, t = material("tuft"); t.links.new(N.ramp(N("ShaderNodeObjectInfo").outputs["Random"], [(0, (0.055, 0.050, 0.018)), (0.5, (0.15, 0.115, 0.045)), (1, (0.26, 0.20, 0.09))]), b.inputs["Base Color"]); b.inputs["Roughness"].default_value = 0.8
kinds = []
for k in range(5):
    vs, fs = [], []
    for _ in range(46):
        a, r, h, w = rng.uniform(0, 6.28), 0.16 * rng.random(), rng.uniform(0.22, 0.55), 0.010; lean = rng.uniform(0.05, 0.30); x, y = r * math.cos(a), r * math.sin(a); nx, ny = -math.sin(a) * w, math.cos(a) * w; i = len(vs)
        vs += [(x - nx, y - ny, 0), (x + nx, y + ny, 0), (x + nx * 0.7 + lean * 0.4 * math.cos(a), y + ny * 0.7 + lean * 0.4 * math.sin(a), h * 0.6), (x - nx * 0.7 + lean * 0.4 * math.cos(a), y - ny * 0.7 + lean * 0.4 * math.sin(a), h * 0.6), (x + lean * math.cos(a), y + lean * math.sin(a), h)]; fs += [(i, i + 1, i + 2, i + 3), (i + 3, i + 2, i + 4)]
    me = bpy.data.meshes.new("tuft"); me.from_pydata(vs, [], fs); me.materials.append(blade); kinds.append(me)
ty = rng.uniform(-26, 95, 9000); side = np.where(rng.random(9000) < 0.6, -1, 1); tx = bend(ty) + side * (3.9 + 15 * rng.random(9000) ** 1.7); tz = land(tx, ty)
for x, y, z_, k in zip(tx.tolist(), ty.tolist(), tz.tolist(), rng.integers(0, 5, 9000).tolist()):
    o = bpy.data.objects.new("tuft", kinds[k]); o.location = (x, y, z_ - 0.03); s = rng.uniform(0.6, 1.5); o.scale = (s, s, s); o.rotation_euler = (0, 0, rng.uniform(0, 6.28)); scene.collection.objects.link(o)

# ---------- the road
v, u = np.meshgrid(np.linspace(-3.5, 3.5, 60), np.arange(-34, 230, 0.4)); slope = np.gradient(bend(u[:, 0]), 0.4)[:, None]; length = np.sqrt(1 + slope ** 2)
tar, N, b, t = material("asphalt"); pos = N("ShaderNodeNewGeometry").outputs["Position"]; across = N("ShaderNodeAttribute", attribute_name="across").outputs["Fac"]; along = N("ShaderNodeAttribute", attribute_name="along").outputs["Fac"]
chips = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 38.0, "Detail": 6.0, "Roughness": 0.8}).outputs[0]; pools = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 0.42, "Detail": 7.0, "Roughness": 0.6}).outputs[0]
worn = N.ramp(N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 9.0, "Detail": 9.0, "Roughness": 0.75}).outputs[0], [(0.36, (0, 0, 0)), (0.50, (1, 1, 1))]); band = lambda at, w: N.math("LESS_THAN", N.math("ABSOLUTE", N.math("SUBTRACT", N.math("ABSOLUTE", across), at)), w)
dash = N.math("LESS_THAN", N.math("MODULO", N.math("ADD", along, 400.0), 9.0), 4.0); lines = N.math("MULTIPLY", N.math("ADD", N.math("MULTIPLY", band(0.0, 0.065), dash), band(3.05, 0.06), True), worn)
wet = N.ramp(N.math("SUBTRACT", pools, N.math("MULTIPLY", band(1.6, 0.35), 0.05)), [(0.40, (1, 1, 1)), (0.60, (0, 0, 0))])
t.links.new(N.mix(lines, N.mix(chips, (0.012, 0.012, 0.013), (0.052, 0.051, 0.052)), (0.55, 0.54, 0.50)), b.inputs["Base Color"]); t.links.new(N.math("SUBTRACT", 0.52, N.math("MULTIPLY", wet, 0.43)), b.inputs["Roughness"])
t.links.new(N("ShaderNodeBump", {"Height": chips, "Strength": N.math("SUBTRACT", 0.55, N.math("MULTIPLY", wet, 0.5)), "Distance": 0.012}).outputs[0], b.inputs["Normal"])
strip = grid("road", bend(u) + v / length, u - v * slope / length, climb(u) + 0.05 - 0.004 * v ** 2, tar); attribute(strip, "across", v); attribute(strip, "along", u)
pole = simple("pole", (0.55, 0.53, 0.48), 0.6); band_ = simple("band", (0.42, 0.06, 0.03), 0.5)
for y in np.arange(-22, 200, 11.0):
    for s in (-4.15, 4.15): x = float(bend(y)) + s; z_ = float(climb(y)); rod((x, y, z_ - 0.5), (x, y, z_ + 1.05), 0.045, pole); rod((x, y, z_ + 0.78), (x, y, z_ + 0.94), 0.049, band_)

# ---------- the car
saloon = car(); lights = [lamp("SPOT", "beam", 15000, (1.0, 0.80, 0.52), spot_size=math.radians(44), spot_blend=0.75, shadow_soft_size=0.07) for _ in range(2)]
glow = lamp("AREA", "tail", 9, (1.0, 0.05, 0.02), size=0.9)
def drive(y):
    x, z_ = float(bend(y)) + 1.65, float(climb(y)) + 0.05; dx, dz = float(bend(y + 0.5) - bend(y - 0.5)), float(climb(y + 0.5) - climb(y - 0.5)); ahead = Vector((dx, 1, dz)).normalized()
    saloon.location = (x, y, z_); saloon.rotation_euler = (0, -math.asin(ahead.z), math.atan2(ahead.y, ahead.x)); right = Vector((ahead.y, -ahead.x, 0))
    for s, o in zip((-1, 1), lights): o.location = Vector((x, y, z_ + 0.62)) + ahead * 2.42 + right * 0.56 * s; o.rotation_euler = (ahead + Vector((0, 0, -0.085)) + right * 0.03 * s).to_track_quat("-Z", "Y").to_euler()
    glow.location = Vector((x, y, z_ + 0.68)) - ahead * 2.5; glow.rotation_euler = (-ahead + Vector((0, 0, -0.5))).to_track_quat("-Z", "Y").to_euler()

# ---------- light: the last of the day behind the peaks
toward, drift = sky((math.radians(3), math.radians(28)), [(0.0, (0.85, 0.52, 0.34)), (0.07, (0.56, 0.44, 0.42)), (0.2, (0.26, 0.33, 0.44)), (0.5, (0.13, 0.21, 0.34)), (1.0, (0.09, 0.16, 0.28))],
    (0.40, 0.20, 0.10), (0.11, 0.14, 0.19), (0.40, 0.24, 0.20), (1.3, 0.55, 0.24), core=(0, 0, 0), cover=(0.42, 0.62), seed=(9.2, 3.3))
lamp("SUN", "sun", 3.0, (1.0, 0.56, 0.32), toward=-Vector((toward[0], toward[1], toward[2] + 0.16)), angle=math.radians(5)); haze(0.0030, (900, 900, 120), (0, 380, 40), (0.70, 0.84, 1.0), 0.45)

film = Film(samples, percent, tall, exposure=0.30)
def pose(f):
    y = 1 + f / 24 * 9.5; drive(y); drift.inputs["Location"].default_value[0] = 9.2 + f * 0.0006
    if tall: film.shoot((float(bend(-16)) + 4.5, -17, 7.6), (6.5, 34, 5.0), 30, (saloon.location.x, y, 1), 8)
    else: film.shoot((float(bend(-16)) + 7.0, -17, 6.6), (3.5, 38, 5.2), 30, (saloon.location.x, y, 1), 8)
film.run(folder, frames, pose, lambda f: {"car": saloon.location + Vector((0, 0, 2.0))})
