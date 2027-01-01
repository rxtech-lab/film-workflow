import type { LiveField, LiveTable } from "./schema";

/**
 * Wraps an agent-designed page. The frame has an opaque origin and no network:
 * this policy is parsed before anything the page contains, and policies only
 * ever get stricter. Its one way out is the message bridge below.
 */
export function frameDocument(page: string, fields: LiveField[], table?: LiveTable | null): string {
  const policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:; form-action 'none'; base-uri 'none'; webrtc 'block'";
  // `<` never appears raw, so a label can't end the script element.
  const data = JSON.stringify({ fields, table }).replace(/</g, "\\u003c").replace(/\u2028/g, "\\u2028").replace(/\u2029/g, "\\u2029");
  return `<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${policy}"><script>${bridge(data)}</script>` + page.replace(/^\s*<!doctype[^>]*>/i, "");
}

/** Holds submissions until the host page first speaks: a tap can come before it's listening. */
function bridge(data: string) {
  return `(()=>{const waiting=new Map(),listeners=[];let next=0,latest=null,early=[];const send=message=>early?early.push(message):parent.postMessage(message,"*");
addEventListener("message",event=>{if(event.source!==parent)return;const data=event.data;if(!data)return;if(early){const held=early;early=null;held.forEach(send)}
if(data.type==="live:saved"){const call=waiting.get(data.id);if(!call)return;waiting.delete(data.id);data.error?call.reject(new Error(data.error)):call.resolve(data.row)}
if(data.type==="live:results"){latest=data.results;for(const listener of listeners){try{listener(latest)}catch(error){console.error(error)}}}});
const {fields,table}=${data};
const request=(type,answers)=>new Promise((resolve,reject)=>{const id=++next;waiting.set(id,{resolve,reject});send({type,id,answers})});
window.live=Object.freeze({fields,submit:answers=>request("live:submit",answers),
table:table?Object.freeze({...table,mine:()=>request("live:mine"),save:cells=>cells?request("live:row",cells):Promise.reject(new Error("Expected a row")),remove:()=>request("live:row",null)}):undefined,
onResults:listener=>{listeners.push(listener);if(latest)listener(latest)}});
parent.postMessage({type:"live:ready"},"*")})()`;
}
