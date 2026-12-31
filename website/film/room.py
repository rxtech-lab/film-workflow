"""The editing room. One camera move takes the five shots from a storyboard to a ruler to a cut timeline; the same room then holds the sound mix and the live desk.
blender -b -P film/room.py -- film/frames/edit|sound|live <frames> [samples] [percent] [wide|tall]
Its screens show frames of the other shots, so render those first."""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from lib import *
folder, frames, samples, percent, tall = options(); part = os.path.basename(folder).split("-")[0]; reel = os.environ.get("REEL", os.path.join(os.path.dirname(folder), "loop"))
scene = fresh(); rng = np.random.default_rng(5)

def principled(name, color=(0.5, 0.5, 0.5), rough=0.4, metal=0.0, **more):
    m = bpy.data.materials.new(name); m.use_nodes = True; b = next(n for n in m.node_tree.nodes if n.type == "BSDF_PRINCIPLED")
    b.inputs["Base Color"].default_value = (*color, 1); b.inputs["Roughness"].default_value = rough; b.inputs["Metallic"].default_value = metal
    for k, v in more.items(): b.inputs[k.replace("_", " ")].default_value = (*v, 1) if isinstance(v, tuple) else v
    return m, b, m.node_tree
def wear(m, b, t, scale, low, high, bump=0.0):
    N = Nodes(t); n = N("ShaderNodeTexNoise", {"Vector": N("ShaderNodeTexCoord").outputs["Object"], "Scale": scale, "Detail": 12.0}).outputs[0]; r = N("ShaderNodeMapRange", {0: n, 3: low, 4: high}).outputs[0]; t.links.new(r, b.inputs["Roughness"])
    if bump: t.links.new(N("ShaderNodeBump", {"Height": n, "Strength": bump, "Distance": 0.002}).outputs[0], b.inputs["Normal"])
steel, b, t = principled("steel", (0.045, 0.046, 0.05), 0.32, 0.9); wear(steel, b, t, 30, 0.24, 0.42)
table, b, t = principled("table", (0.012, 0.011, 0.011), 0.2); wear(table, b, t, 5, 0.10, 0.30, 0.05)
wall, b, t = principled("wall", (0.028, 0.025, 0.024), 0.8); wear(wall, b, t, 2.2, 0.6, 0.9, 0.6)
TONE = {"voice": principled("voice", (0.80, 0.77, 0.70), 0.28, Transmission_Weight=0.45, IOR=1.46, Subsurface_Weight=0.4, Emission_Color=(1.0, 0.93, 0.82), Emission_Strength=0.02)[0],
    "music": principled("music", (0.90, 0.36, 0.02), 0.16, Transmission_Weight=0.8, IOR=1.46, Emission_Color=(1.0, 0.36, 0.02), Emission_Strength=0.035)[0],
    "air": principled("air", (0.05, 0.36, 0.36), 0.25, Transmission_Weight=0.6, IOR=1.46, Emission_Color=(0.05, 0.55, 0.52), Emission_Strength=0.02)[0]}
brass = principled("caption", (0.50, 0.30, 0.10), 0.27, 1.0)[0]; light = principled("playhead", (1, 0.6, 0.1), 0.4, Emission_Color=(1.0, 0.50, 0.07), Emission_Strength=26.0)[0]; etched = principled("etched", (0.55, 0.52, 0.47), 0.5, Emission_Color=(1, 0.9, 0.75), Emission_Strength=0.12)[0]
box((40, 16, 0.2), (0, 0, -0.1), table, 0, 0); box((40, 0.2, 14), (0, 5.4, 6), wall, 0, 0)

class Screen:
    """A lit picture behind glass. Its four corners, its crop and its film can change every frame."""
    def __init__(self, power, name="screen"):
        self.m, b, t = principled(name, (0.004, 0.004, 0.005), 0.07, Coat_Weight=1.0, Coat_Roughness=0.02); self.node = t.nodes.new("ShaderNodeTexImage"); self.node.extension = "EXTEND"
        t.links.new(self.node.outputs[0], b.inputs["Emission Color"]); self.power = b.inputs["Emission Strength"]; self.power.default_value = power; self.image = None
        self.mesh = bpy.data.meshes.new(name); self.mesh.from_pydata([(0, 0, 0)] * 4, [], [(3, 2, 1, 0)]); self.uv = self.mesh.uv_layers.new(); self.mesh.materials.append(self.m)
        self.ob = bpy.data.objects.new(name, self.mesh); scene.collection.objects.link(self.ob)
    def place(self, corners, middle=0.5):
        a, b_, _, d = (Vector(c) for c in corners); ratio = (b_ - a).length / max(1e-6, (d - a).length) / (16 / 9)
        w, h = (ratio, 1) if ratio < 1 else (1, 1 / ratio); l = min(1 - w, max(0, middle - w / 2)); low = (1 - h) / 2
        self.mesh.vertices.foreach_set("co", np.array(corners, np.float32).ravel())
        for loop, at in zip(self.uv.data, ((l, low), (l + w, low), (l + w, low + h), (l, low + h))): loop.uv = at
        self.mesh.update()
    def show(self, shot, frame):
        path = os.path.join(reel, shot, f"{int(frame) % SPAN:04d}.png")
        if not os.path.exists(path): near = sorted(p for p in os.listdir(os.path.join(reel, shot)) if p.endswith(".png")); path = os.path.join(reel, shot, near[0])
        path = os.path.abspath(path)
        if self.image and self.image.filepath == path: return
        old, self.image = self.image, bpy.data.images.load(path); self.node.image = self.image
        if old: bpy.data.images.remove(old)

MIDDLE = {"coast": 0.62, "shore": 0.52, "road": 0.50, "rain": 0.55, "beacon": 0.62}
def monitor(w, at, power, stand=True, frame=steel, lean=0.0):
    """A thin display. `at` is the middle of its lower edge."""
    x, y, z = at; h = w * 9 / 16; o = box((w + 0.12, 0.10, h + 0.12), (x, y + 0.055, z + h / 2), frame, 0, 0.03, 4); s = Screen(power)
    s.place([(x - w / 2, y, z + h), (x + w / 2, y, z + h), (x + w / 2, y, z), (x - w / 2, y, z)]); s.middle = Vector((x, y, z + h / 2)); s.width = w
    if stand: box((0.5, 0.12, z + 0.08), (x, y + 0.18, z / 2), steel, 0, 0.02); box((1.7, 0.75, 0.035), (x, y + 0.15, 0.0175), steel, 0, 0.012)
    return s
def area(at, to, size, power, color):
    o = lamp("AREA", "area", power, color, at, Vector(to) - Vector(at), shape="RECTANGLE", size=size[0]); o.data.size_y = size[1]; return o
area((-5.5, 1.5, 4.2), (-0.5, 0, 0), (0.5, 5), 330, (0.55, 0.72, 1.0)).visible_glossy = part != "edit"; area((5.5, 2.2, 3.4), (1, -0.4, 0), (0.4, 4), 240, (1.0, 0.66, 0.40)).visible_glossy = part != "edit"; area((0, 4.3, 0.3), (0, 5.4, 2.4), (8, 0.2), 42, (1.0, 0.52, 0.24))
world = bpy.data.worlds.new("w"); scene.world = world; world.use_nodes = True; t = world.node_tree; t.nodes.clear(); N = Nodes(t); t.links.new(N("ShaderNodeBackground", {0: (0.012, 0.014, 0.018, 1), 1: 1.0}).outputs[0], N("ShaderNodeOutputWorld").inputs[0])
film = Film(samples, percent, tall, exposure=0.5, bounces=10)
FILL = 36 / 36 if not tall else 9 / 16
def facing(s, lens, fill=1.0):
    """How far back a camera sits for a 16:9 screen to fill the picture: by width when wide, by height when tall."""
    return (s if not tall else s * 9 / 16) * lens / 36 / fill
def along(keys, f):
    """Camera keys (frame, eye, to, lens, focus, stop), eased between neighbours."""
    for a, b in zip(keys, keys[1:]):
        if f <= b[0]: p = ramp(f, a[0], b[0]); break
    else: a = b = keys[-1]; p = 0
    v = lambda i: Vector(a[i]).lerp(Vector(b[i]), p); film.shoot(v(1), v(2), mix(a[3], b[3], p), v(4), math.exp(mix(math.log(a[5]), math.log(b[5]), p)))

CLIPS = [("coast", 4.0), ("shore", 3.0), ("road", 5.0), ("rain", 4.0), ("beacon", 5.0)]
SCALE, X0 = 0.40, -4.0
at = lambda second: X0 + second * SCALE
LEVELS, RAILS = {}, []
def bars(count=92):
    step = 20 * SCALE / count
    for lane, y in (("voice", -0.78), ("music", -1.13), ("air", -1.48)):
        RAILS.append(box((20 * SCALE + 0.1, 0.30, 0.03), (at(10), y, 0.015), steel, 0, 0.008)); LEVELS[lane] = []
        for i in range(count):
            p = i / count * 20
            h = {"voice": max(0, math.sin(p * 1.25 + 0.4)) ** 0.5 * (0.35 + 0.65 * abs(math.sin(p * 5.3 + 1))) * 0.24, "music": (0.35 + 0.45 * abs(math.sin(p * 0.9)) + 0.2 * math.sin(p * 2.7)) * 0.25,
                 "air": (0.16 + 0.35 * rng.random() * (0.6 + 0.4 * math.sin(p * 0.5))) * 0.26}[lane] * (0.82 + 0.36 * rng.random()); h = max(0.022, h)
            o = box((step * 0.62, 0.21, h), (X0 + (i + 0.5) * step, y, 0.03 + h / 2), TONE[lane], 0, 0.008, 3); LEVELS[lane].append((o, p, h, rng.random() * 6.28))
def sound(f, up, head, lively=0.0):
    for lane in LEVELS.values():
        for o, p, h, phase in lane:
            near = math.exp(-((p - head) / 0.9) ** 2) * lively; k = max(0.02, ramp(up * 1.5 - p / 20 * 0.5, 0, 1) * (1 + near * (0.45 + 0.5 * math.sin(f * 0.8 + phase)))); o.scale.z = k; o.location.z = 0.03 + h * k / 2; o.hide_render = up <= 0
    for o in RAILS: o.hide_render = up <= 0
def playhead():
    return [box((0.016, 2.72, 0.016), (0, -0.36, 0.168), light, 0, 0.007), box((0.016, 0.016, 0.52), (0, 1.0, 0.27), light, 0, 0.007), box((0.11, 0.05, 0.10), (0, 1.0, 0.56), light, 0, 0.02)]

if part in ("edit", "sound"):
    big = monitor(4.7, (0.5, 2.55, 0.42), 1.5); M = big.middle; bars(); head_parts = playhead(); tiles = []
    for name, seconds in CLIPS:
        body = box((1, 1, 1), (0, 0, 0), steel, 0, 0.022, 4); body.modifiers["b"].width = 0.022; tiles.append((name, body, Screen(1.15, name)))
    marks = [box((0.012, 0.20 if s % 5 == 0 else 0.10, 0.012), (at(s), 0.72 + (0.05 if s % 5 == 0 else 0), 0.006), etched, 0, 0) for s in range(0, 22)]
    captions = [(box((length * SCALE, 0.2, 0.075), (at(a + length / 2), 0.78, 0.0375), brass, 0, 0.02), i) for i, (a, length) in enumerate(((0.5, 2.6), (4.4, 1.9), (7.6, 3.4), (12.4, 2.0), (15.6, 3.6)))]
    corner = np.array([(x, y, z) for x in (-0.5, 0.5) for y in (-0.5, 0.5) for z in (-0.5, 0.5)])
    # The upright board: five frames in a shallow arc, or two columns where the picture is tall.
    def upright(i):
        if tall: w = 1.42; col, row = i % 2, i // 2; return Vector(((col - 0.5) * 1.56 if i < 4 else 0, 0.9 + 0.0 * row, 2.42 - row * 0.92)), w, w * 9 / 16, 0.0
        off = i - 2; return Vector((off * 1.56, 0.55 - 0.10 * off * off, 0.56)), 1.46, 1.46 * 9 / 16, -off * 0.12
    def lay(i, f):
        """Where tile i is: middle, width, height, how upright it stands, and its turn."""
        trim = ramp(f, 146, 154); starts = [0, 4, 7, 12, 16 - trim]; long = CLIPS[i][1] - (trim if i == 3 else 0); go = ramp(f, 76 + i * 4, 100 + i * 4)
        a, w0, h0, turn_ = upright(i); b_ = Vector((at(starts[i] + long / 2), 0.0, 0.066)); hop = math.sin(math.pi * go) * 0.55; lift = 0.16 * (ramp(f, 140, 146) - ramp(f, 154, 160)) if i == 3 else 0
        return a.lerp(b_, go) + Vector((0, 0, hop + lift)), mix(w0, long * SCALE - 0.036, go), mix(h0, 1.06, go), mix(math.radians(80 if not tall else 88), 0, go), turn_ * (1 - go)
    def set_tiles(f, clock):
        for i, (name, body, screen) in enumerate(tiles):
            c, w, h, tilt, turn_ = lay(i, f); ct, st, cz, sz = math.cos(tilt), math.sin(tilt), math.cos(turn_), math.sin(turn_)
            def out(p): x, y, z = p; y, z = y * ct - z * st, y * st + z * ct; return (c.x + x * cz - y * sz, c.y + x * sz + y * cz, c.z + z)
            body.data.vertices.foreach_set("co", np.array([out((v.co.x, v.co.y, v.co.z)) for v in []] or [out(q * (w, h, 0.13)) for q in ORDER], np.float32).ravel()); body.data.update()
            e, k = 0.03, 0.0662; screen.place([out(p) for p in ((-w / 2 + e, h / 2 - e, k), (w / 2 - e, h / 2 - e, k), (w / 2 - e, -h / 2 + e, k), (-w / 2 + e, -h / 2 + e, k))], MIDDLE[name]); screen.show(name, clock + i * 17)
    ORDER = []
    co = np.empty(24); tiles[0][1].data.vertices.foreach_get("co", co); ORDER = list(co.reshape(-1, 3))

if part == "edit":
    # 192 frames: 0-24 out of the first frame, -76 the board, -118 the ruler, -168 the cut, -191 into the monitor.
    first, w0, h0, turn0 = upright(0); tilt = math.radians(80 if not tall else 88); normal = Vector((math.sin(turn0) * math.sin(tilt), -math.cos(turn0) * math.sin(tilt), math.cos(tilt)))
    near = first + normal * (0.066 + facing(1.40 if not tall else 1.36, 35, 1.02)); C = (0.0, 0.3, 0.6)
    keys = [(0, near, first, 35, first, 8), (30, (-1.7, -6.5, 1.85), (-0.08, 0.2, 0.40), 29, C, 3.2), (76, (1.4, -6.4, 2.05), (0.08, 0.2, 0.36), 29, C, 3.2), (104, (0.7, -5.9, 5.4), (0.16, 0.25, 0.0), 28, (0, 0, 0), 4.0),
        (120, (0.2, -5.9, 5.3), (0.12, 0.20, 0.0), 28, (0, 0, 0), 4.0), (142, (-2.7, -6.3, 3.35), (0.02, 0.62, 0.98), 28, (-1.5, -0.3, 0.1), 1.4), (168, (-1.7, -6.5, 3.05), (0.12, 0.62, 1.02), 28, (-1.2, -0.3, 0.1), 1.4), (191, M - Vector((0, facing(4.7, 35, 1.02), 0)), M, 35, M, 8)]
    if tall: keys = [(0, near, first, 35, first, 8), (30, (-0.9, -5.3, 2.1), (0, 0.6, 1.16), 31, (0, 0.8, 1.5), 4.0), (76, (0.7, -5.3, 2.2), (0, 0.6, 1.12), 31, (0, 0.8, 1.5), 4.0), (104, (-5.4, -4.6, 5.6), (0.0, 0.35, -0.3), 27, (0, 0, 0), 4.0),
        (120, (-5.5, -4.4, 5.5), (0.0, 0.35, -0.3), 27, (0, 0, 0), 4.0), (142, (-4.2, -5.4, 4.0), (-0.65, 0.7, 0.55), 25, (-1.5, -0.3, 0.1), 2.0), (168, (-3.2, -5.8, 3.7), (-0.35, 0.7, 0.62), 25, (-1.2, -0.3, 0.1), 2.0), (191, M - Vector((0, facing(4.7, 35, 1.02), 0)), M, 35, M, 8)]
    # The cast, as miniatures on the table.
    def maquette():
        white, red, moss = (principled(n, c, 0.5)[0] for n, c in (("mwhite", (0.72, 0.70, 0.66)), ("mred", (0.30, 0.03, 0.018)), ("mstone", (0.075, 0.072, 0.068))))
        stone = boulders(moss, 1, np.random.default_rng(8), 6)[0]; o = bpy.data.objects.new("base", stone); scene.collection.objects.link(o); o.scale = (2.7, 2.1, 1.5); o.location = (0.4, 0, 0.35)
        for lo, hi, m in ((0.9, 2.6, white), (2.6, 3.9, red), (3.9, 5.6, white)): lathe("t", [(0.78 - 0.045 * z, z) for z in np.linspace(lo, hi, 8)], m)
        lathe("g", [(0.5, 5.5), (0.86, 5.62), (0.86, 5.74), (0, 5.74)], white); lathe("l", [(0.40, 5.74), (0.40, 6.45), (0, 6.45)], light); lathe("r", [(0.62, 6.45), (0.60, 6.52), (0.10, 7.05), (0, 7.1)], red)
    cast = [(traveler(), 0.50, -0.35, (-1.75, -1.15, 0)), (group("maquette", maquette), 0.135, 0.4, (0.0, -0.95, 0)), (car(headlights=9, taillights=3), 0.30, -2.62, (1.85, -1.2, 0))]
    if tall: cast = [(o, s * 0.76, a, (x * 0.43, y + 0.25, 0)) for o, s, a, (x, y, _) in cast]
    def pose(f):
        away = ramp(f, 72, 98)
        for o, s, a, (x, y, _) in cast:
            o.scale = (s,) * 3; o.rotation_euler = (0, 0, a + (f - 50) * 0.006); o.location = (x * (1 + 0.8 * away), y - 7.5 * away, 0)
            for c in o.children_recursive: c.hide_render = away >= 1
        set_tiles(f, f); up = ramp(f, 118, 142); head = mix(1.0, 5.6, ramp(f, 122, 170)); sound(f, up, head, up); on = ramp(f, 104, 126)
        for k, o in enumerate(marks): o.scale.y = max(0.001, ramp(f, 92 + k * 0.6, 100 + k * 0.6))
        for o, i in captions: o.scale.x = max(0.001, ramp(f, 124 + i * 3, 134 + i * 3)); o.hide_render = f < 124 + i * 3
        for o in head_parts: o.location.x = at(head); o.hide_render = f < 110
        if f >= 110: head_parts[1].scale.z = max(0.02, on)
        big.show("coast" if head < 4 else "shore", f); big.power.default_value = 1.5 * on; along(keys, f)
    film.run(folder, frames, pose, lambda f: {**{f"clip{i}": lay(i, f)[0] - Vector((lay(i, f)[1] / 2, 0.62 * math.cos(lay(i, f)[3]), 0.60 * math.sin(lay(i, f)[3]))) for i in range(5)}, **{f"top{i}": lay(i, f)[0] + Vector((-lay(i, f)[1] / 2 * math.cos(lay(i, f)[4]), -lay(i, f)[1] / 2 * math.sin(lay(i, f)[4]), lay(i, f)[2] / 2 + 0.03)) for i in range(5)}, **{f"s{s}": (at(s), 0.98, 0) for s in (0, 5, 10, 15, 20)}, **{n: Vector(c[3]) + Vector((0, -0.30, 0)) for n, c in zip(("traveler", "coastline", "sedan"), cast)}})

if part == "sound":
    # 40 frames: back out of the rain on the monitor, then low along the bars.
    keys = [(0, M - Vector((0, facing(4.7, 35, 1.02), 0)), M, 35, M, 8), (18, (-2.6, -4.6, 1.25), (0.5, -0.3, 0.42), 38, (-0.4, -1.1, 0.15), 1.0), (39, (-0.7, -4.2, 0.95), (1.5, -0.2, 0.46), 40, (1.0, -1.1, 0.15), 1.0)]
    if tall: keys = [keys[0], (18, (-2.4, -4.4, 1.7), (0.4, 0.2, 0.62), 28, (-0.4, -1.1, 0.15), 1.4), (39, (-0.9, -4.3, 1.5), (0.9, 0.2, 0.66), 28, (0.6, -1.1, 0.15), 1.4)]
    def pose(f):
        set_tiles(191, f); head = mix(9.6, 13.4, f / 39); sound(f, 1, head, 1.0); big.show("rain", f)
        for o in marks: o.hide_render = True
        for o in head_parts: o.location.x = at(head)
        along(keys, f)
    film.run(folder, frames, pose, lambda f: {"voice": (at(6), -0.62, 0.3), "music": (at(6), -0.97, 0.3), "air": (at(6), -1.32, 0.3)})

if part == "live":
    # 84 frames: out of the program monitor to the whole desk, three cuts by the director, and back in.
    red = principled("tally", (0.5, 0.01, 0.005), 0.35, Emission_Color=(1.0, 0.035, 0.015), Emission_Strength=9.0)[0]
    if tall: program = monitor(3.5, (0, 2.2, 1.62), 1.5, False); preview = monitor(1.66, (-0.92, 2.1, 0.52), 1.1, False); feeds = [monitor(0.80, (0.42 + (k % 2) * 0.96, 2.1, 1.02 - (k // 2) * 0.60), 1.1, False) for k in range(4)]
    else: program = monitor(4.3, (1.0, 2.55, 1.02), 1.5, False); preview = monitor(2.5, (-2.72, 2.3, 2.02), 1.1, False); feeds = [monitor(1.18, (-3.38 + (k % 2) * 1.32, 2.3, 1.12 - (k // 2) * 0.82), 1.1, False) for k in range(4)]
    P = program.middle; tally = box((0.55, 0.05, 0.05), (P.x, P.y - 0.02, P.z + program.width * 9 / 32 + 0.11), red, 0, 0.02)
    # The switcher: a sloped panel of keys with a fader.
    desk = bpy.data.objects.new("desk", None); scene.collection.objects.link(desk); before = set(bpy.data.objects); box((3.0, 1.15, 0.16), (0, 0, 0.08), steel, 0, 0.04, 4); keysets = []
    unlit = principled("key", (0.10, 0.10, 0.105), 0.45)[0]; amber = principled("keyamber", (0.5, 0.25, 0.04), 0.4, Emission_Color=(1.0, 0.46, 0.06), Emission_Strength=2.6)[0]; soft = principled("keysoft", (0.3, 0.3, 0.28), 0.5, Emission_Color=(1.0, 0.90, 0.75), Emission_Strength=0.35)[0]
    for row in range(3):
        for k in range(9):
            o = box((0.19, 0.19, 0.07), (-1.24 + k * 0.235, -0.30 + row * 0.27, 0.19), soft if (row, k) in ((1, 7), (2, 3), (2, 6)) else unlit, 0, 0.018, 3); keysets.append((row, k, o))
    box((0.05, 0.70, 0.02), (1.12, 0, 0.165), unlit, 0, 0.004); fader = box((0.34, 0.10, 0.16), (1.12, 0, 0.24), principled("fader", (0.45, 0.45, 0.45), 0.3, 1.0)[0], 0, 0.03, 3)
    for o in set(bpy.data.objects) - before: o.parent = desk
    desk.location = (0.75, -0.2, 0.12) if not tall else (0.1, 0.0, 0.10); desk.rotation_euler = (math.radians(11), 0, math.radians(-7))
    # A microphone on its arm.
    mesh_, b, t = principled("grille", (0.10, 0.10, 0.10), 0.35, 1.0); N = Nodes(t); holes = N("ShaderNodeTexVoronoi", {"Vector": N("ShaderNodeTexCoord").outputs["Object"], "Scale": 42.0}).outputs["Distance"]; t.links.new(N("ShaderNodeBump", {"Height": holes, "Strength": 1.0, "Distance": 0.02}).outputs[0], b.inputs["Normal"])
    mic = bpy.data.objects.new("mic", None); scene.collection.objects.link(mic); before = set(bpy.data.objects)
    lathe("grille", [(0, 0.40), (0.10, 0.385), (0.155, 0.33), (0.17, 0.25), (0.17, 0.02)], mesh_, sides=80); lathe("mbody", [(0.178, 0.03), (0.182, 0.0), (0.182, -0.04), (0.165, -0.06), (0.150, -0.36), (0.12, -0.42), (0, -0.43)], steel, sides=80)
    lathe("ring", [(0.184, -0.005), (0.188, -0.015), (0.188, -0.03), (0.184, -0.038)], brass, sides=80)
    for o in set(bpy.data.objects) - before: o.parent = mic
    mic.location = (-2.75, -1.5, 1.30) if not tall else (-1.15, -1.5, 1.30); mic.rotation_euler = (math.radians(16), math.radians(38), 0); m = Vector(mic.location)
    rod(m + Vector((-0.22, 0.05, -0.30)), m + Vector((-1.5, 0.5, 0.55)), 0.032, steel, 20); rod(m + Vector((-1.5, 0.5, 0.55)), m + Vector((-2.3, 0.9, -1.4)), 0.032, steel, 20)
    CUTS = [(0, "beacon", 1), (34, "road", 2), (50, "coast", 0), (64, "beacon", 1)]; SOURCES = ["coast", "beacon", "road", "rain"]
    push = lambda k: P - Vector((0, facing(program.width, 35, k), 0))
    keys = [(0, push(1.02), P, 35, P, 8), (24, (-2.0, -6.4, 1.85), (-0.35, 1.2, 1.36), 27, P, 2.0), (66, (1.1, -6.5, 2.05), (-0.10, 1.2, 1.36), 27, P, 2.0), (83, push(1.02), P, 35, P, 8)]
    if tall: keys = [keys[0], (24, (-0.75, -5.8, 2.1), (0.0, 1.2, 1.55), 27, P, 2.4), (66, (0.75, -5.8, 2.2), (0.0, 1.2, 1.55), 27, P, 2.4), keys[3]]
    def pose(f):
        k = max(i for i, c in enumerate(CUTS) if f >= c[0]); shot = CUTS[k][1]; ahead = CUTS[min(k + 1, 3)]; program.show(shot, f); preview.show(ahead[1], f)
        for screen, name in zip(feeds, SOURCES): screen.show(name, f + 9)
        fader.location.y = mix(-0.26, 0.26, (k % 2) + (0 if k == 3 else ramp(f, ahead[0] - 4, ahead[0]) * (1 - 2 * (k % 2))))
        for row, c, o in keysets:
            if row < 2: o.data.materials[0] = (red if row == 1 else amber) if c == SOURCES.index(shot if row == 1 else ahead[1]) * 2 else (soft if (row, c) == (1, 7) else unlit)
        along(keys, f)
    def spots(f):
        w = program.width / 2; h = w * 9 / 16; out = {"tl": P + Vector((-w, 0, h)), "tr": P + Vector((w, 0, h)), "br": P + Vector((w, 0, -h)), "bl": P + Vector((-w, 0, -h)), "preview": preview.middle + Vector((-preview.width / 2, 0, preview.width * 9 / 32))}
        for name, s in zip(SOURCES, feeds): out[name] = s.middle + Vector((-s.width / 2, 0, -s.width * 9 / 32))
        out["mic"] = Vector(mic.location) + Vector((0.25, 0, 0.45)); return out
    film.run(folder, frames, pose, spots)
