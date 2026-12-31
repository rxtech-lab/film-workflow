"""The lighthouse on its headland: at last light, and at night.
blender -b -P film/coast.py -- film/frames/coast 0-47 [samples] [percent] [wide|tall]   (a folder named beacon* is the night)"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lib import *
folder, frames, samples, percent, tall = options(); night = "beacon" in os.path.basename(folder)
scene = fresh(); rng = np.random.default_rng(7)

LIGHT = (34.0, 96.0)           # lighthouse position
def ground(x, y):
    warp = 26 * (fbm(x / 60, y / 60, 11) - 0.5) + 9 * (fbm(x / 13, y / 13, 21, 4) - 0.5)
    # A long headland reaching right, and a nearer shoulder on the left.
    head = np.minimum((x + 150) / 1.0, 74 - x) - 0.0
    band = 34 - np.abs(y - 100 - 0.10 * x)
    d1 = np.minimum(head, band) + warp
    d2 = np.minimum(-(x + 16) * 0.9 - 0.25 * (y - 10), 70 - np.abs(y - 6)) + warp * 0.8
    d = np.maximum(d1, d2)                                  # metres inland
    cliff = 17 + 6 * fbm(x / 40, y / 40, 31, 3) - np.where(d2 > d1, 8.5, 0)
    step = fbm(x / 9, y / 9, 41, 5, True)
    # Broken faces: blocks a few metres across, then smaller chips.
    block = np.floor(fbm(x / 7, y / 7, 101, 3) * 9) / 9 + 0.35 * np.floor(fbm(x / 2.6, y / 2.6, 111, 3) * 8) / 8
    chips = fbm(x / 1.7, y / 1.7, 121, 4, True)
    face = smooth((d + 3.0 * step + 5.5 * (block - 0.65) + 1.5 * (chips - 0.5)) / 9.0)
    terraces = face + 0.042 * np.sin(face * 24 + 4 * step + 7 * fbm(x / 23, y / 23, 81, 3)) * smooth(2.2 * fbm(x / 11, y / 11, 91, 3) - 0.3)
    top = 3.2 * (fbm(x / 28, y / 28, 51, 5) - 0.4) + np.clip(d - 10, 0, 60) * 0.06
    z = -7 + (cliff + 7) * terraces + top * face + 1.5 * (step - 0.5) * (1 - np.abs(2 * face - 1)) * 2.2
    near = np.hypot(x - LIGHT[0], y - LIGHT[1])
    flat = 23.2
    return z * smooth((near - 7) / 9) + flat * (1 - smooth((near - 7) / 9))

def height(x, y): return float(ground(np.array([x], float), np.array([y], float))[0])


rock, N, b, t = material("rock")
geo = N("ShaderNodeNewGeometry"); pos = geo.outputs["Position"]; xyz = N("ShaderNodeSeparateXYZ", {0: pos}); up = N("ShaderNodeSeparateXYZ", {0: geo.outputs["Normal"]}).outputs[2]
strata = N("ShaderNodeMapping", {0: pos, "Scale": (0.35, 0.35, 1.5)}).outputs[0]
big = N("ShaderNodeTexNoise", {"Vector": strata, "Scale": 0.5, "Detail": 14.0, "Roughness": 0.66}).outputs[0]
fine = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 3.2, "Detail": 12.0, "Roughness": 0.7}).outputs[0]
cracks = N("ShaderNodeTexVoronoi", {"Vector": strata, "Scale": 1.3}, feature="DISTANCE_TO_EDGE").outputs[0]
stone = N.ramp(big, [(0.3, (0.030, 0.027, 0.027)), (0.52, (0.095, 0.083, 0.076)), (0.75, (0.25, 0.215, 0.185))])
patch = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 0.22, "Detail": 10.0}).outputs[0]
turf = N.mix(fine, N.ramp(patch, [(0.35, (0.045, 0.060, 0.018)), (0.65, (0.15, 0.13, 0.045))]), (0.09, 0.085, 0.03))
steep = N.math("ADD", up, N.math("MULTIPLY", N.math("SUBTRACT", fine, 0.5), 0.45))
grass = N.math("MULTIPLY", N.ramp(steep, [(0.74, (0, 0, 0)), (0.88, (1, 1, 1))]), N.ramp(N.math("DIVIDE", xyz.outputs[2], 30.0), [(0.18, (0, 0, 0)), (0.32, (1, 1, 1))]))
wet = N.ramp(N.math("DIVIDE", N.math("ADD", xyz.outputs[2], N.math("MULTIPLY", big, 5.0)), 10.0), [(0.35, (1, 1, 1)), (0.72, (0, 0, 0))])
base = N.mix(wet, N.mix(grass, stone, turf), (0.010, 0.010, 0.011))
t.links.new(base, b.inputs["Base Color"])
t.links.new(N.math("SUBTRACT", 0.86, N.math("MULTIPLY", wet, 0.62)), b.inputs["Roughness"])
bump = N("ShaderNodeBump", {"Height": big, "Strength": 1.0, "Distance": 1.3}).outputs[0]
bump = N("ShaderNodeBump", {"Height": N.math("MINIMUM", cracks, 0.12), "Strength": 0.5, "Distance": 1.2, "Normal": bump}).outputs[0]
bump = N("ShaderNodeBump", {"Height": fine, "Strength": 0.9, "Distance": 0.22, "Normal": bump}).outputs[0]
t.links.new(bump, b.inputs["Normal"])
gx, gy = np.meshgrid(np.linspace(-170, 120, 1300), np.linspace(-28, 150, 798))
grid("land", gx, gy, ground(gx, gy), rock)
stones = boulders(rock, rng=rng); count = 0
tries = np.stack([rng.uniform(-70, 95, 26000), rng.uniform(30, 98, 26000)]); depth = ground(*tries)
for x, y, z in zip(*tries.tolist(), depth.tolist()):
    if -3.4 < z < 1.6 and count < 950:
        size = 0.35 + 2.3 * rng.random() ** 3.2
        o = bpy.data.objects.new("stone", stones[count % 9]); o.location = (x, y, z + 0.12 * size); o.scale = (size,) * 3; o.rotation_euler = rng.uniform(0, 6.28, 3); scene.collection.objects.link(o); count += 1
tide = ocean((-330, -190, 0))
# Surf: broken foam hugging the rocks, on a sheet just over the water.
sx, sy = np.meshgrid(np.linspace(-80, 110, 900), np.linspace(-20, 110, 620)); sz = ground(sx, sy)
edge = np.exp(-np.clip(-sz - 0.4, 0, None) / 1.7) * (sz < 2.0)
sm = bpy.data.meshes.new("surf"); r, c = sx.shape; si = np.arange(r * c).reshape(r, c)
sf = np.stack([si[:-1, :-1], si[:-1, 1:], si[1:, 1:], si[1:, :-1]], -1).reshape(-1, 4); keep = edge.ravel()[sf].max(1) > 0.03; sf = sf[keep]
lift = 0.30 + 1.2 * (fbm(sx / 5, sy / 5, 71, 5) - 0.42) + 0.8 * edge * fbm(sx / 2.2, sy / 2.2, 77, 5)
sm.from_pydata(np.stack([sx, sy, lift], -1).reshape(-1, 3).tolist(), [], sf.tolist())
attr = sm.attributes.new("surf", "FLOAT", "POINT"); attr.data.foreach_set("value", edge.ravel().astype(np.float32)); sm.polygons.foreach_set("use_smooth", np.ones(len(sf), bool))
so = bpy.data.objects.new("surf", sm); scene.collection.objects.link(so)
froth, N, b, t = material("froth"); pos = N("ShaderNodeNewGeometry").outputs["Position"]
near = N("ShaderNodeAttribute", attribute_name="surf").outputs["Fac"]
lace = N("ShaderNodeTexNoise", {"Vector": pos, "Scale": 0.7, "Detail": 15.0, "Roughness": 0.74, "Distortion": 0.8}).outputs[0]
alpha = N.ramp(N.math("ADD", N.math("MULTIPLY", near, 0.82), N.math("MULTIPLY", N.math("SUBTRACT", lace, 0.5), 1.9)), [(0.42, (0, 0, 0)), (0.66, (1, 1, 1))])
b.inputs["Base Color"].default_value = (0.66, 0.68, 0.68, 1); b.inputs["Roughness"].default_value = 0.85
b.inputs["Subsurface Weight"].default_value = 0.2; b.inputs["Emission Color"].default_value = (0.5, 0.56, 0.62, 1); b.inputs["Emission Strength"].default_value = 0.05
t.links.new(alpha, b.inputs["Alpha"]); t.links.new(N("ShaderNodeBump", {"Height": lace, "Strength": 0.8, "Distance": 0.3}).outputs[0], b.inputs["Normal"]); sm.materials.append(froth)


# The lighthouse and the keeper's house
white_paint = simple("white", (0.70, 0.68, 0.63), 0.55, dirt=0.75); red = simple("red", (0.30, 0.028, 0.016), 0.42, dirt=0.5)
iron = simple("iron", (0.018, 0.018, 0.02), 0.45, 0.6); concrete = simple("concrete", (0.22, 0.21, 0.19), 0.9, dirt=0.6)
glow = simple("glow", (1, 0.8, 0.5), 0.5, emit=(1.0, 0.63, 0.27), power=260); window = simple("window", (1, 0.7, 0.4), 0.3, emit=(1.0, 0.52, 0.19), power=9)
dark = simple("dark", (0.02, 0.022, 0.026), 0.12); slate = simple("slate", (0.045, 0.045, 0.05), 0.55, dirt=0.4)
glass = bpy.data.materials.new("glass"); glass.use_nodes = True; tr = glass.node_tree; tr.nodes.clear(); NG = Nodes(tr)
mixs = NG("ShaderNodeMixShader", {0: 0.12, 1: NG("ShaderNodeBsdfTransparent").outputs[0], 2: NG("ShaderNodeBsdfGlossy", {"Roughness": 0.03}).outputs[0]}); tr.links.new(mixs.outputs[0], NG("ShaderNodeOutputMaterial").inputs[0])
L = (LIGHT[0], LIGHT[1], 23.1)
radius = lambda z: 2.75 - 0.95 * (z / 17) ** 0.8
lathe("base", [(3.7, -1.5), (3.7, 0.55), (3.35, 0.7), (0, 0.7)], concrete, L)
for lo, hi, m in ((0.6, 6.2, white_paint), (6.2, 10.6, red), (10.6, 17.0, white_paint)):
    lathe("tower", [(radius(z), z) for z in np.linspace(lo, hi, 14)], m, L)
lathe("corbel", [(1.8, 16.2), (1.9, 16.6), (2.5, 17.0), (2.95, 17.05), (2.95, 17.3), (0, 17.3)], white_paint, L)
lathe("murette", [(1.62, 17.3), (1.62, 18.2), (1.72, 18.25), (1.72, 18.35), (0, 18.35)], red, L)
lathe("panes", [(1.5, 18.35), (1.5, 20.6)], glass, L, 16, False)
lathe("cornice", [(0, 20.6), (1.72, 20.6), (1.8, 20.72), (1.72, 20.85), (1.5, 21.25), (1.05, 21.8), (0.5, 22.15), (0.24, 22.25), (0.24, 22.6), (0.36, 22.75), (0.24, 22.95), (0.03, 23.05), (0.02, 24.6)], red, L)
lathe("lens", [(0, 18.75), (0.34, 18.85), (0.5, 19.45), (0.34, 20.05), (0, 20.15)], glow, L, 32)
for k in range(16):
    a = k / 16 * 2 * math.pi; p = lambda r, z: (L[0] + r * math.cos(a), L[1] + r * math.sin(a), L[2] + z)
    rod(p(1.5, 18.35), p(1.5, 20.6), 0.035, iron); rod(p(2.82, 17.3), p(2.82, 18.42), 0.028, iron)
for z in (17.65, 18.05, 18.42):
    bpy.ops.mesh.primitive_torus_add(major_radius=2.82, minor_radius=0.028, major_segments=72, minor_segments=8, location=(L[0], L[1], L[2] + z)); bpy.context.object.data.materials.append(iron)
for z, a in ((4.2, -1.9), (9, -1.55), (13.6, -1.75)):
    r = radius(z); box((0.5, 0.16, 0.95), (L[0] + r * math.cos(a), L[1] + r * math.sin(a), L[2] + z), window if z == 9 else dark, a + math.pi / 2)
# Keeper's house
hx, hy, hz, ht = L[0] - 9.5, L[1] + 0.5, 23.0, 0.12
def rot(px, py): return hx + px * math.cos(ht) - py * math.sin(ht), hy + px * math.sin(ht) + py * math.cos(ht)
box((9, 5.2, 4.4), (hx, hy, hz + 1.2), white_paint, ht)
rv = [(-4.8, -3, 3.2), (4.8, -3, 3.2), (4.8, 3, 3.2), (-4.8, 3, 3.2), (-4.8, 0, 5.7), (4.8, 0, 5.7)]
rm = bpy.data.meshes.new("roof"); rm.from_pydata([(*rot(px, py), hz + pz) for px, py, pz in rv], [], [(0, 1, 5, 4), (2, 3, 4, 5), (0, 4, 3), (1, 2, 5), (0, 3, 2, 1)]); rm.materials.append(slate)
ro = bpy.data.objects.new("roof", rm); scene.collection.objects.link(ro); so2 = ro.modifiers.new("s", "SOLIDIFY"); so2.thickness = 0.16
for px in (-3.0, 0.2, 3.0):
    lit = px != 0.2
    box((1.24 if lit else 1.1, 0.1, 1.5 if lit else 2.3), (*rot(px, -2.62), hz + (1.7 if lit else 1.35)), dark, ht)
    if lit:
        for q in (-0.28, 0.28): box((0.48, 0.1, 1.3), (*rot(px + q, -2.66), hz + 1.7), window, ht, 0)
box((0.9, 0.9, 2.0), (*rot(3.3, 0), hz + 6.0), concrete, ht)


# ---------- light
SUN = (math.radians(4.5), math.radians(-112))
if night:
    toward, drift = sky((math.radians(24), math.radians(-128)), [(0.0, (0.030, 0.052, 0.085)), (0.06, (0.018, 0.036, 0.066)), (0.25, (0.007, 0.016, 0.036)), (1.0, (0.002, 0.006, 0.016))],
        (0.030, 0.045, 0.070), (0.010, 0.016, 0.027), (0.030, 0.042, 0.062), (0.05, 0.07, 0.10), core=(0, 0, 0), cover=(0.50, 0.70), stars=2.6, seed=(7.4, 2.2))
    lamp("SUN", "moon", 0.95, (0.50, 0.68, 1.0), toward=-Vector(toward), angle=math.radians(1.0))
    haze(0.0008, (900, 900, 90), (0, 200, 44), (0.80, 0.90, 1.0))
else:
    toward, drift = sky(SUN, [(0.0, (0.30, 0.20, 0.17)), (0.05, (0.21, 0.185, 0.20)), (0.16, (0.085, 0.125, 0.175)), (0.42, (0.030, 0.062, 0.115)), (1.0, (0.012, 0.028, 0.060))],
        (0.62, 0.25, 0.09), (0.030, 0.040, 0.060), (0.17, 0.085, 0.070), (1.5, 0.48, 0.14))
    lamp("SUN", "sun", 7.5, (1.0, 0.50, 0.23), toward=-Vector((toward[0], toward[1], toward[2] + 0.05)), angle=math.radians(1.2))
    haze(0.0007, (900, 900, 90), (0, 200, 44))
beams = [lamp("SPOT", "beam", 1.6e7 if night else 7e6, (1.0, 0.74, 0.42), spot_size=math.radians(4.2), spot_blend=0.7, shadow_soft_size=0.12) for _ in range(2)]
lantern = Vector((L[0], L[1], L[2] + 19.45))
def turn(heading):
    for k, o in enumerate(beams):
        a = heading + k * math.pi; aim = Vector((math.sin(a), math.cos(a), 0)); o.location = lantern + aim * 1.9; o.rotation_euler = aim.to_track_quat("-Z", "Y").to_euler()

# ---------- camera
film = Film(samples, percent, tall, exposure=0.9 if night else 0.35)
def pose(f):
    tide(4.2 + f * 0.050); drift.inputs["Location"].default_value[0] = (7.4 if night else 3.1) + f * 0.0010; turn(math.radians((-150 if night else -128) + f * 180 / SPAN))
    if night: film.shoot((93, 13, 7), (15, 92, 29) if tall else (6, 92, 28.5), 27)
    else: film.shoot((114, 2, 6), (16, 92, 21) if tall else (11, 92, 21.0), 28)
film.run(folder, frames, pose, lambda f: {"lantern": lantern, "tower": (L[0], L[1], L[2] + 8), "house": (hx, hy, hz + 5)})
