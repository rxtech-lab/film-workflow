import React from 'react';
import {AbsoluteFill, Composition, Easing, Img, interpolate, registerRoot, spring, useCurrentFrame, useVideoConfig} from 'remotion';
import icons from './icons.json';

// SetupClip supplies localized labels as props and SF Symbols as an in-memory module.
type Words = {
  font: string; signIn: string; signedIn: string; next: string; makeVideo: string;
  agent: string; model: string; standard: string; play: string; export: string; ask: string;
  moon: string; birthday: string; pet: string; hello: string;
  turnOn: string; cameraOn: string; microphoneOn: string; showMe: string;
};

const W = 1520, H = 648;
const ground = '#ffd23f', ink = '#1c1c1e', paper = '#ffffff', blue = '#007aff', night = '#16213e';

const ease = {extrapolateLeft: 'clamp', extrapolateRight: 'clamp', easing: Easing.bezier(0.4, 0, 0.2, 1)} as const;
const clamp = {extrapolateLeft: 'clamp', extrapolateRight: 'clamp'} as const;
const between = (f: number, a: number, b: number, from = 0, to = 1) => interpolate(f, [a, b], [from, to], ease);
const usePop = (at: number) => {
  const f = useCurrentFrame();
  const {fps} = useVideoConfig();
  return f < at ? 0 : spring({frame: f - at, fps, config: {damping: 15, stiffness: 170, mass: 0.7}});
};

const Stage = ({children, words}: {children: React.ReactNode; words: Words}) => {
  const f = useCurrentFrame();
  const {durationInFrames: end} = useVideoConfig();
  // Both ends rest on the empty ground, which hides the loop point.
  const opacity = interpolate(f, [0, 10, end - 12, end - 1], [0, 1, 1, 0], clamp);
  return <AbsoluteFill style={{backgroundColor: ground, fontFamily: words.font, color: ink, overflow: 'hidden'}}>
    <AbsoluteFill style={{opacity}}>{children}</AbsoluteFill>
  </AbsoluteFill>;
};

const Icon = ({name, size, style}: {name: string; size: number; style?: React.CSSProperties}) =>
  <Img src={icons[name]} style={{width: size, height: size, objectFit: 'contain', ...style}} />;

const Label = ({children, size, weight = 600, color = ink, width}: {
  children: string; size: number; weight?: number; color?: string; width?: number;
}) => <div style={{fontSize: size, fontWeight: weight, color, lineHeight: 1.2, whiteSpace: 'nowrap', textAlign: 'center', width}}>{children}</div>;

// MARK: Pointer

type Stop = {at: number; x: number; y: number; click?: boolean};

const Pointer = ({stops}: {stops: Stop[]}) => {
  const f = useCurrentFrame();
  let x = stops[0].x, y = stops[0].y;
  for (let i = 1; i < stops.length; i++) {
    const a = stops[i - 1], b = stops[i];
    const start = Math.max(a.at + (a.click ? 14 : 0), b.at - 26);
    if (f >= start) {
      const t = between(f, start, b.at - 4);
      x = a.x + (b.x - a.x) * t;
      y = a.y + (b.y - a.y) * t - Math.sin(t * Math.PI) * 26;
    }
  }
  const clicks = stops.filter((s) => s.click);
  const press = clicks.reduce((v, s) => Math.max(v, interpolate(f, [s.at - 3, s.at, s.at + 7], [0, 1, 0], clamp)), 0);
  return <>
    {clicks.map((s) => {
      const t = interpolate(f, [s.at, s.at + 16], [0, 1], clamp);
      if (t <= 0 || t >= 1) return null;
      const r = 24 + 60 * t;
      return <div key={s.at} style={{position: 'absolute', left: s.x - r, top: s.y - r, width: r * 2, height: r * 2,
        borderRadius: r, border: `6px solid ${ink}`, opacity: 1 - t}} />;
    })}
    <svg width={74} height={92} viewBox="0 0 37 46" style={{position: 'absolute', left: x - 8, top: y - 6,
      transformOrigin: '10% 8%', transform: `scale(${1 - 0.16 * press})`}}>
      <path d="M4 3 L4 35 L12 28 L17.5 41 L24 38.2 L18.4 25.6 L29 25 Z" fill={ink} stroke="#ffffff" strokeWidth={3} strokeLinejoin="round" />
    </svg>
  </>;
};

const pressAt = (f: number, at: number) => 1 - 0.05 * interpolate(f, [at - 3, at, at + 7], [0, 1, 0], clamp);

// MARK: Controls

const MainButton = ({label, clickAt, width = 380}: {label: string; clickAt: number; width?: number}) => {
  const f = useCurrentFrame();
  return <div style={{width, height: 92, borderRadius: 46, backgroundColor: blue, display: 'flex', flexDirection: 'row',
    alignItems: 'center', justifyContent: 'center', transform: `scale(${pressAt(f, clickAt)})`}}>
    <Label size={36} color={paper}>{label}</Label>
  </div>;
};

const Tile = ({icon, label, width, selectedAt}: {icon: string; label: string; width: number; selectedAt?: number}) => {
  const f = useCurrentFrame();
  const on = selectedAt !== undefined && f >= selectedAt;
  // Long labels shrink to fit, as they do in the app.
  const units = Array.from(label).reduce((n, c) => n + (c.charCodeAt(0) > 0x2e80 ? 1 : 0.5), 0);
  const size = Math.min(28, (width - 32) / units);
  return <div style={{width, height: 172, borderRadius: 30, backgroundColor: on ? '#eaf3ff' : '#f4f4f6',
    border: on ? `5px solid ${blue}` : '5px solid #f4f4f6', display: 'flex', flexDirection: 'column', alignItems: 'center',
    justifyContent: 'center', gap: 14, transform: `scale(${selectedAt === undefined ? 1 : pressAt(f, selectedAt)})`}}>
    <Icon name={on ? `${icon}-blue` : icon} size={62} />
    <Label size={size}>{label}</Label>
  </div>;
};

const Panel = ({children, width, height, leaveAt = 9999}: {children: React.ReactNode; width: number; height: number; leaveAt?: number}) => {
  const f = useCurrentFrame();
  const pop = usePop(4);
  return <div style={{position: 'absolute', left: (W - width) / 2, top: (H - height) / 2, width, height, borderRadius: 48,
    backgroundColor: paper, opacity: 1 - between(f, leaveAt, leaveAt + 10), transform: `translateY(${(1 - pop) * 60}px)`}}>{children}</div>;
};

// MARK: The film inside the film

const stars = [[70, 60], [190, 130], [310, 48], [120, 250], [420, 110], [250, 300], [520, 40], [610, 210], [470, 262], [36, 170], [370, 206], [560, 318]];

const MoonFilm = ({width, title, t}: {width: number; title: string; t: number}) => {
  const k = width / 640, height = 360 * k;
  const go = interpolate(t, [0, 0.72], [0, 1], ease);
  const x = 60 + 350 * go, y = 318 - 208 * go - Math.sin(go * Math.PI) * 34;
  const flame = 0.8 + 0.3 * Math.sin(t * 90);
  const words = interpolate(t, [0.6, 0.76], [0, 1], ease);
  const units = Array.from(title).reduce((n, c) => n + (c.charCodeAt(0) > 0x2e80 ? 1 : 0.58), 0);
  return <div style={{position: 'relative', width, height, backgroundColor: night, overflow: 'hidden'}}>
    <svg width={width} height={height} viewBox="0 0 640 360" style={{position: 'absolute', left: 0, top: 0}}>
      {stars.map(([sx, sy], i) => <circle key={i} cx={sx} cy={sy} r={i % 3 === 0 ? 3 : 2} fill="#ffffff"
        opacity={0.45 + 0.45 * Math.sin(t * 14 + i * 1.7)} />)}
      <circle cx={520} cy={96} r={74} fill="#fff1c2" />
      <circle cx={496} cy={76} r={14} fill="#ecd592" />
      <circle cx={546} cy={112} r={19} fill="#ecd592" />
      <circle cx={512} cy={136} r={9} fill="#ecd592" />
      <g transform={`translate(${x} ${y}) rotate(${52 + 12 * go})`}>
        <path d={`M-9 30 L0 ${30 + 34 * flame} L9 30 Z`} fill="#ff9f1c" />
        <path d="M-15 12 L-30 34 L-12 28 Z" fill="#e63946" />
        <path d="M15 12 L30 34 L12 28 Z" fill="#e63946" />
        <path d="M0 -44 C18 -26 18 10 12 30 L-12 30 C-18 10 -18 -26 0 -44 Z" fill="#ffffff" />
        <circle cx={0} cy={-8} r={7.5} fill="#4aa8ff" />
      </g>
    </svg>
    <div style={{position: 'absolute', left: 0, top: 250 * k, width, display: 'flex', flexDirection: 'column', alignItems: 'center',
      opacity: words, transform: `translateY(${(1 - words) * 22 * k}px)`}}>
      <Label size={Math.min(50, 560 / units) * k} weight={800} color={paper}>{title}</Label>
    </div>
  </div>;
};

// MARK: Steps

const Hello = (words: Words) => {
  const f = useCurrentFrame();
  const letters = Array.from(words.moon);
  const typed = letters.slice(0, Math.round(interpolate(f, [14, 50], [0, letters.length], clamp))).join('');
  const lift = between(f, 62, 82);
  const agent = usePop(72);
  const film = usePop(98);
  const leave = between(f, 94, 108);
  return <Stage words={words}>
    <div style={{position: 'absolute', left: 380, top: 270 - 170 * lift, width: 760, height: 108, borderRadius: 54, backgroundColor: paper,
      display: 'flex', flexDirection: 'row', alignItems: 'center', justifyContent: 'center', opacity: 1 - leave,
      transform: `translateY(${leave * 150}px) scale(${1 - 0.6 * leave})`}}>
      <Label size={46}>{typed === '' ? ' ' : typed}</Label>
      <div style={{width: 5, height: 52, marginLeft: 6, borderRadius: 3, backgroundColor: blue, opacity: f < 60 && f % 20 < 13 ? 1 : 0}} />
    </div>
    <div style={{position: 'absolute', left: 680, top: 300, width: 160, height: 160, borderRadius: 80, backgroundColor: ink,
      display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center',
      transform: `scale(${agent * (1 + 0.06 * Math.sin(f * 0.6)) * (1 - between(f, 98, 110))})`}}>
      <Icon name="agent-white" size={92} style={{transform: `rotate(${between(f, 74, 104, -40, 50)}deg)`}} />
    </div>
    {f >= 98 ? <div style={{position: 'absolute', left: 300, top: 65, width: 920, height: 518, borderRadius: 36, overflow: 'hidden',
      transform: `scale(${0.2 + 0.8 * film})`, opacity: Math.min(1, film * 3)}}>
      <MoonFilm width={920} title={words.moon} t={interpolate(f, [106, 208], [0, 1], clamp)} />
      <div style={{position: 'absolute', left: 48, top: 482, height: 8, borderRadius: 4, width: 824, backgroundColor: 'rgba(255, 255, 255, 0.25)'}} />
      <div style={{position: 'absolute', left: 48, top: 482, height: 8, borderRadius: 4, width: interpolate(f, [106, 214], [8, 824], clamp), backgroundColor: paper}} />
    </div> : null}
  </Stage>;
};

const Account = (words: Words) => {
  const f = useCurrentFrame();
  const click = 62;
  const done = f >= click + 14;
  const check = usePop(click + 14);
  return <Stage words={words}>
    <Panel width={760} height={440}>
      <div style={{width: 760, height: 440, display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: 44}}>
        {done
          ? <><Icon name="check" size={190} style={{transform: `scale(${check})`}} /><Label size={46} weight={700}>{words.signedIn}</Label></>
          : <><Icon name="person" size={168} /><MainButton label={words.signIn} clickAt={click} /></>}
      </div>
    </Panel>
    {done ? null : <Pointer stops={[{at: 0, x: 1330, y: 590}, {at: click, x: 890, y: 486, click: true}]} />}
  </Stage>;
};

const Agents = (words: Words) => {
  const row = usePop(66);
  return <Stage words={words}>
    <Panel width={1080} height={520}>
      <div style={{width: 1080, height: 520, display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: 34}}>
        <div style={{display: 'flex', flexDirection: 'row', gap: 24}}>
          <Tile icon="agent" label="Flowcy" width={300} selectedAt={50} />
          <Tile icon="claude" label="Claude Code" width={300} />
          <Tile icon="codex" label="Codex" width={300} />
        </div>
        <div style={{height: 64, display: 'flex', flexDirection: 'row', alignItems: 'center', gap: 20, opacity: Math.min(1, row),
          transform: `translateY(${(1 - row) * -18}px)`}}>
          <Label size={30}>{words.model}</Label>
          <div style={{height: 64, borderRadius: 18, paddingLeft: 26, paddingRight: 20, backgroundColor: '#f4f4f6', display: 'flex',
            flexDirection: 'row', alignItems: 'center', gap: 16}}>
            <Label size={30} weight={500}>{words.standard}</Label>
            <svg width={22} height={32} viewBox="0 0 22 32">
              <path d="M4 12 L11 5 L18 12 M4 20 L11 27 L18 20" fill="none" stroke={blue} strokeWidth={4} strokeLinecap="round" strokeLinejoin="round" />
            </svg>
          </div>
        </div>
        <MainButton label={words.next} clickAt={136} />
      </div>
    </Panel>
    <Pointer stops={[{at: 0, x: 1400, y: 600}, {at: 50, x: 556, y: 246, click: true}, {at: 136, x: 880, y: 480, click: true}]} />
  </Stage>;
};

const FirstVideo = (words: Words) => {
  const f = useCurrentFrame();
  const film = usePop(132);
  return <Stage words={words}>
    <Panel width={1240} height={460} leaveAt={130}>
      <div style={{width: 1240, height: 460, display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: 48}}>
        <div style={{display: 'flex', flexDirection: 'row', gap: 22}}>
          <Tile icon="moon" label={words.moon} width={272} selectedAt={52} />
          <Tile icon="birthday" label={words.birthday} width={272} />
          <Tile icon="pet" label={words.pet} width={272} />
          <Tile icon="hello" label={words.hello} width={272} />
        </div>
        <MainButton label={words.makeVideo} clickAt={114} width={430} />
      </div>
    </Panel>
    {f < 132 ? <Pointer stops={[{at: 0, x: 1400, y: 600}, {at: 52, x: 404, y: 292, click: true}, {at: 114, x: 924, y: 446, click: true}]} /> : null}
    {f >= 132 ? <div style={{position: 'absolute', left: 300, top: 65, width: 920, height: 518, borderRadius: 36, overflow: 'hidden',
      transform: `scale(${0.2 + 0.8 * film})`, opacity: Math.min(1, film * 3)}}>
      <MoonFilm width={920} title={words.moon} t={interpolate(f, [138, 222], [0, 1], clamp)} />
    </div> : null}
  </Stage>;
};

// A pared-down editor: the three buttons sit where they do in the app.
const RoundButton = ({icon, x, y, at, until}: {icon: string; x: number; y: number; at: number; until: number}) => {
  const f = useCurrentFrame();
  const on = interpolate(f, [at - 10, at, until, until + 8], [0, 1, 1, 0], ease);
  return <div style={{position: 'absolute', left: x - 38, top: y - 38, width: 76, height: 76, borderRadius: 38,
    backgroundColor: on > 0.5 ? ground : paper, display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center',
    transform: `scale(${(1 + 0.18 * on) * pressAt(f, at + 8)})`}}>
    <Icon name={icon} size={40} />
  </div>;
};

const Name = ({text, x, y, at, until}: {text: string; x: number; y: number; at: number; until: number}) => {
  const f = useCurrentFrame();
  const show = interpolate(f, [at - 8, at, until, until + 8], [0, 1, 1, 0], ease);
  return <div style={{position: 'absolute', left: x - 200, top: y, width: 400, display: 'flex', flexDirection: 'column', alignItems: 'center',
    opacity: show, transform: `translateY(${(1 - show) * 10}px)`}}>
    <div style={{height: 68, borderRadius: 34, paddingLeft: 30, paddingRight: 30, backgroundColor: ground, display: 'flex',
      flexDirection: 'column', justifyContent: 'center'}}><Label size={34} weight={700}>{text}</Label></div>
  </div>;
};

const Buttons = (words: Words) => {
  const f = useCurrentFrame();
  const left = 170, top = 36, width = 1180, height = 576;
  const agentX = left + width - 66, exportX = left + width - 166, barY = top + 58;
  const viewer = 560, viewerX = left + 60, viewerY = top + 30, playX = viewerX + viewer / 2, playY = viewerY + 361;
  const chat = interpolate(f, [54, 66, 218, 226], [0, 1, 1, 0], ease);
  const playing = interpolate(f, [124, 176], [0, 1], clamp);
  const shared = usePop(206);
  const pop = usePop(4);
  return <Stage words={words}>
    <div style={{position: 'absolute', left, top, width, height, borderRadius: 36, backgroundColor: '#2a2a2d',
      transform: `translateY(${(1 - pop) * 60}px)`}} />
    <div style={{position: 'absolute', left: 0, top: 0, width: W, height: H, transform: `translateY(${(1 - pop) * 60}px)`}}>
      <div style={{position: 'absolute', left: viewerX, top: viewerY, width: viewer, height: 315, borderRadius: 14, overflow: 'hidden'}}>
        <MoonFilm width={viewer} title={words.moon} t={0.12 + 0.88 * playing} />
      </div>
      {/* Timeline */}
      <div style={{position: 'absolute', left, top: top + 444, width, height: 132, backgroundColor: '#1d1d20', borderRadius: '0px 0px 36px 36px'}} />
      <div style={{position: 'absolute', left: left + 60, top: top + 464, width: 640, height: 40, borderRadius: 10, backgroundColor: '#3d8b7d'}} />
      <div style={{position: 'absolute', left: left + 710, top: top + 464, width: 350, height: 40, borderRadius: 10, backgroundColor: '#4d7fc4'}} />
      <div style={{position: 'absolute', left: left + 60, top: top + 514, width: 1000, height: 34, borderRadius: 10, backgroundColor: '#3f9b57'}} />
      <div style={{position: 'absolute', left: left + 60 + 1000 * (0.12 + 0.86 * playing), top: top + 452, width: 5, height: 108, borderRadius: 3, backgroundColor: '#ff453a'}} />
      {/* What the agent button opens */}
      <div style={{position: 'absolute', left: left + 690, top: top + 208, width: 430, height: 104, borderRadius: 34, backgroundColor: blue,
        display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', opacity: f < 100 ? chat : interpolate(f, [100, 110], [1, 0], clamp),
        transform: `scale(${0.8 + 0.2 * chat})`}}><Label size={34} color={paper}>{words.ask}</Label></div>
      {f >= 206 ? <div style={{position: 'absolute', left: left + 835, top: top + 206, transform: `scale(${shared})`}}><Icon name="check" size={150} /></div> : null}
      <RoundButton icon="export" x={exportX} y={barY} at={188} until={222} />
      <RoundButton icon="agent" x={agentX} y={barY} at={42} until={92} />
      <RoundButton icon={f >= 124 && f < 178 ? 'pause' : 'play'} x={playX} y={playY} at={112} until={168} />
      <Name text={words.agent} x={exportX - 210} y={barY - 34} at={42} until={92} />
      <Name text={words.play} x={playX + 170} y={playY - 34} at={112} until={168} />
      <Name text={words.export} x={exportX - 210} y={barY - 34} at={188} until={222} />
    </div>
    <Pointer stops={[{at: 0, x: 900, y: 600}, {at: 50, x: agentX + 8, y: barY + 12, click: true},
      {at: 120, x: playX + 8, y: playY + 12, click: true}, {at: 196, x: exportX + 8, y: barY + 12, click: true}]} />
  </Stage>;
};

// MARK: Streaming welcome

// The host of every streaming clip. `title` is the name bar, once it has slid in.
const CatShow = ({width, title, radius, titleAt = 9999, talks = true}: {width: number; title: string; radius: number; titleAt?: number; talks?: boolean}) => {
  const f = useCurrentFrame();
  const k = width / 640;
  const blink = f % 74 > 69;
  const mouth = talks ? 5 + 9 * Math.abs(Math.sin(f * 0.32)) : 5;
  const bar = between(f, titleAt, titleAt + 14);
  return <div style={{position: 'relative', width, height: 360 * k, borderRadius: radius, backgroundColor: '#2f7fd1', overflow: 'hidden'}}>
    <svg width={width} height={360 * k} viewBox="0 0 640 360" style={{position: 'absolute', left: 0, top: 0}}>
      <circle cx={320} cy={190} r={230} fill="#3f92e6" />
      <g transform={`translate(${320 + 4 * Math.sin(f * 0.12)} ${168 + 4 * Math.sin(f * 0.24)})`}>
        <path d="M-104 200 C-104 60 104 60 104 200 Z" fill="#f08a24" />
        <g transform={`translate(96 96) rotate(${18 + 16 * Math.sin(f * 0.36)})`}>
          <path d="M-22 40 L-16 -52 L24 -52 L22 44 Z" fill="#f08a24" />
          <circle cx={4} cy={-60} r={27} fill="#ffe3bd" />
        </g>
        <path d="M-80 -28 L-74 -112 L-16 -72 Z" fill="#ff9f3d" />
        <path d="M80 -28 L74 -112 L16 -72 Z" fill="#ff9f3d" />
        <path d="M-66 -52 L-63 -88 L-36 -70 Z" fill="#ffb8a8" />
        <path d="M66 -52 L63 -88 L36 -70 Z" fill="#ffb8a8" />
        <circle cx={0} cy={0} r={88} fill="#ff9f3d" />
        <circle cx={-20} cy={32} r={29} fill="#ffe3bd" />
        <circle cx={20} cy={32} r={29} fill="#ffe3bd" />
        {blink
          ? <><path d="M-48 -9 L-24 -9 L-24 -4 L-48 -4 Z" fill={ink} /><path d="M24 -9 L48 -9 L48 -4 L24 -4 Z" fill={ink} /></>
          : <><circle cx={-36} cy={-8} r={13} fill={ink} /><circle cx={36} cy={-8} r={13} fill={ink} />
            <circle cx={-32} cy={-13} r={4.5} fill="#ffffff" /><circle cx={40} cy={-13} r={4.5} fill="#ffffff" /></>}
        <circle cx={0} cy={41} r={mouth} fill="#a8323a" />
        <path d="M-11 13 L11 13 L0 26 Z" fill="#e8636b" />
      </g>
    </svg>
    <div style={{position: 'absolute', left: 40 * k, top: 270 * k, height: 60 * k, borderRadius: 30 * k, paddingLeft: 28 * k, paddingRight: 28 * k,
      backgroundColor: paper, display: 'flex', flexDirection: 'column', justifyContent: 'center', opacity: bar,
      transform: `translateX(${(1 - bar) * -80 * k}px)`}}><Label size={30 * k} weight={700}>{title}</Label></div>
  </div>;
};

const Badge = ({icon, x, at}: {icon: string; x: number; at: number}) => {
  const f = useCurrentFrame();
  const join = between(f, 50, 68);
  return <div style={{position: 'absolute', left: x + (W / 2 - x) * join - 110, top: H / 2 - 110, width: 220, height: 220, borderRadius: 110,
    backgroundColor: ink, display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center',
    transform: `scale(${usePop(at) * (1 - between(f, 60, 74))})`}}><Icon name={icon} size={118} /></div>;
};

const ShowHello = (words: Words) => {
  const f = useCurrentFrame();
  const film = usePop(66);
  return <Stage words={words}>
    <Badge icon="camera-white" x={600} at={8} />
    <Badge icon="microphone-white" x={920} at={24} />
    {f >= 66 ? <div style={{position: 'absolute', left: 300, top: 65, width: 920, height: 518, borderRadius: 36, overflow: 'hidden',
      transform: `scale(${0.2 + 0.8 * film})`, opacity: Math.min(1, film * 3)}}>
      <CatShow radius={36} width={920} title={words.hello} titleAt={104} />
    </div> : null}
  </Stage>;
};

// Both devices work the same way: press Turn On, and see or hear it work.
const TurnOn = ({words, icon, done, children}: {words: Words; icon: string; done: string; children: React.ReactNode}) => {
  const f = useCurrentFrame();
  const click = 62;
  const on = f >= click + 14;
  const pop = usePop(click + 14);
  return <Stage words={words}>
    <Panel width={760} height={480}>
      <div style={{width: 760, height: 480, display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: on ? 30 : 44}}>
        {on
          ? <><div style={{transform: `scale(${pop})`}}>{children}</div><Label size={46} weight={700}>{done}</Label></>
          : <><Icon name={icon} size={168} /><MainButton label={words.turnOn} clickAt={click} /></>}
      </div>
    </Panel>
    {on ? null : <Pointer stops={[{at: 0, x: 1330, y: 590}, {at: click, x: 890, y: 446, click: true}]} />}
  </Stage>;
};

const ShowCamera = (words: Words) => <TurnOn words={words} icon="camera" done={words.cameraOn}>
  <div style={{width: 520, height: 292, borderRadius: 30, overflow: 'hidden'}}><CatShow radius={30} width={520} title={words.hello} talks={false} /></div>
</TurnOn>;

const ShowMicrophone = (words: Words) => {
  const f = useCurrentFrame();
  return <TurnOn words={words} icon="microphone" done={words.microphoneOn}>
    <div style={{width: 520, height: 260, display: 'flex', flexDirection: 'row', alignItems: 'center', justifyContent: 'center', gap: 20}}>
      {Array.from({length: 11}, (_, i) => {
        const tall = 1 - Math.abs(i - 5) * 0.12;
        const height = 34 + 200 * tall * Math.abs(Math.sin(f * 0.17 + i * 0.9));
        return <div key={i} style={{width: 26, height, borderRadius: 13, backgroundColor: blue}} />;
      })}
    </div>
  </TurnOn>;
};

// A pared-down desk: your picture waits on the left, and the button puts it on
// the big screen.
const ShowReady = (words: Words) => {
  const f = useCurrentFrame();
  const click = 66;
  const pop = usePop(4);
  const shown = usePop(click + 8);
  return <Stage words={words}>
    <div style={{position: 'absolute', left: 0, top: 0, width: W, height: H, transform: `translateY(${(1 - pop) * 60}px)`}}>
      <div style={{position: 'absolute', left: 170, top: 30, width: 1180, height: 588, borderRadius: 36, backgroundColor: '#2a2a2d'}} />
      <div style={{position: 'absolute', left: 220, top: 153, width: 380, height: 214, borderRadius: 22, overflow: 'hidden'}}>
        <CatShow radius={22} width={380} title={words.hello} /></div>
      <div style={{position: 'absolute', left: 660, top: 80, width: 640, height: 360, borderRadius: 26, overflow: 'hidden', backgroundColor: '#111113'}}>
        {f >= click + 8 ? <div style={{width: 640, height: 360, transform: `scale(${0.3 + 0.7 * shown})`, opacity: Math.min(1, shown * 3)}}>
          <CatShow radius={26} width={640} title={words.hello} titleAt={click + 36} /></div> : null}
      </div>
      <div style={{position: 'absolute', left: W / 2 - 190, top: 484, width: 380, height: 92}}><MainButton label={words.showMe} clickAt={click} /></div>
    </div>
    <Pointer stops={[{at: 0, x: 1400, y: 610}, {at: click, x: 890, y: 540, click: true}, {at: 104, x: 1090, y: 566}]} />
  </Stage>;
};

const clips: [string, React.FC<Words>, number][] = [
  ['hello', Hello, 228], ['account', Account, 144], ['agent', Agents, 174], ['buttons', Buttons, 246], ['video', FirstVideo, 240],
  ['broadcast-hello', ShowHello, 210], ['broadcast-camera', ShowCamera, 168],
  ['broadcast-microphone', ShowMicrophone, 168], ['broadcast-ready', ShowReady, 198],
];
registerRoot(() => <>{clips.map(([id, component, frames]) =>
  <Composition key={id} id={id} component={component} width={W} height={H} fps={30} durationInFrames={frames} />)}</>);
