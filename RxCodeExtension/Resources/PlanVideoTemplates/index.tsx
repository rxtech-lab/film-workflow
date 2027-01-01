import React from 'react';
import { AbsoluteFill, Audio, Composition, Sequence, registerRoot, staticFile, useCurrentFrame } from 'remotion';

const data = /*PLAN_DATA*/;
const total = data.frames.reduce((a, b) => a + b, 0);
const editorial = data.style === 'Editorial';
const product = data.style === 'Product walkthrough';
const ink = editorial ? '#251827' : '#F4F7FF';
const accent = editorial ? '#DA4431' : product ? '#C3A5FF' : '#4DE7CD';
const panel = editorial ? '#FFE2C1' : product ? '#302D52' : '#173849';
const field = editorial ? '#FFF3DF' : product ? '#16142E' : '#091C29';
const clamp = (x) => Math.min(1, Math.max(0, x));
const ease = (x) => 1 - Math.pow(1 - clamp(x), 3);
const at = (x, y) => ({ position: 'absolute', left: x, top: y });
function Beat({ scene, index }) {
  const t = useCurrentFrame();
  const end = data.frames[index];
  const p = t / end;
  const n = scene.labels.length;
  const step = 520;
  const first = 960 - step * (n - 1) / 2;
  const compare = scene.kind === 'comparison';
  const intro = scene.kind === 'opening' || scene.kind === 'closing';
  const chunks = Array.from(scene.narration);
  const count = Math.ceil(chunks.length / 35);
  const chunk = Math.min(count - 1, Math.floor(p * count));
  const caption = chunks.slice(chunk * 35, chunk * 35 + 35).join('');
  return <AbsoluteFill style={{color: ink, fontFamily: 'Helvetica Neue', opacity: Math.min(ease(t/10), clamp((end-t)/9))}}>
    <Audio src={staticFile('scene-' + index + '.mp3')}/>
    <div style={{...at(130,102),fontSize:34,color:accent,fontWeight:700}}>{String(index+1).padStart(2,'0')} / {String(data.scenes.length).padStart(2,'0')}</div>
    <div style={{...at(130,185+40*(1-ease(t/18))),fontSize:Math.min(intro?108:90,1580/Array.from(scene.title).length),fontWeight:800}}>{scene.title}</div>
    {product && <div style={{...at(100,357),width:1720,height:442,borderRadius:32,backgroundColor:'#272444',border:'2px solid #57487F'}}>
      <div style={{...at(38,15),fontSize:40,color:accent}}>• • •</div>
    </div>}
    {!compare && n>1 && <div style={{...at(first,565),height:7,width:step*(n-1)*ease(p*1.5),backgroundColor:accent}}/>}
    {scene.labels.map((label,i)=>{
      const enter = ease((p-i*0.60/n)*7);
      const active = clamp((p-i/n)*10);
      const x = first + i*step;
      const y = 453 + (scene.motion==='rise'?88:20)*(1-enter) + (scene.kind==='journey'?(1-i)*36:0);
      return <div key={i} style={{...at(x-214,y),width:428,height:226,borderRadius:editorial?0:28,
        backgroundColor:panel,border:'3px solid '+(active?accent:panel),opacity:enter,transform:'scale('+(0.9+enter*0.1)+')'}}>
        <div style={{...at(35,28),fontSize:30,fontWeight:600,color:accent}}>{compare?String.fromCharCode(65+i):'0'+(i+1)}</div>
        <div style={{...at(26,97),width:376,textAlign:'center',fontSize:Math.min(52,370/Array.from(label).length),fontWeight:700}}>{label}</div>
      </div>;
    })}
    {n>1 && !compare && scene.motion==='flow' && <div style={{...at(first-15+step*(n-1)*clamp((p-.08)*1.24),704),width:30,height:30,borderRadius:15,backgroundColor:accent}}/>}
    <div style={{...at(100,882),width:1720,textAlign:'center',fontSize:45,fontWeight:500}}>{caption}</div>
  </AbsoluteFill>;
}
function Movie() {
  const frame = useCurrentFrame();
  return <AbsoluteFill style={{backgroundColor:field}}>
    {data.scenes.map((scene,i)=><Sequence key={i} from={data.frames.slice(0,i).reduce((a,b)=>a+b,0)} durationInFrames={data.frames[i]}>
      <Beat scene={scene} index={i}/>
    </Sequence>)}
    <div style={{...at(0,1070),height:10,width:1920*(frame+1)/total,backgroundColor:accent}}/>
  </AbsoluteFill>;
}
registerRoot(() => <Composition id="PlanVideo" component={Movie} durationInFrames={total} fps={30} width={1920} height={1080}/>);
