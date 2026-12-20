import { request as httpRequest, type IncomingMessage } from "node:http";
import { request as httpsRequest } from "node:https";
import { Readable } from "node:stream";

export function publicIpv4(ip:string):boolean {
  if(!/^(?:\d{1,3}\.){3}\d{1,3}$/.test(ip))return false;
  const [a,b,c,d]=ip.split(".").map(Number);
  if([a,b,c,d].some(n=>n>255||n<0))return false;
  return !(a===0||a===10||a===127||a>=224||
    a===100&&b>=64&&b<=127||a===169&&b===254||
    a===172&&b>=16&&b<=31||a===192&&(b===0||b===168||b===88&&c===99)||
    a===198&&(b===18||b===19||b===51&&c===100)||a===203&&b===0&&c===113);
}
export function validUpstream(raw:string):URL {
  const u=new URL(raw);
  if(!["http:","https:"].includes(u.protocol)||u.username||u.password||u.hash||
    !(publicIpv4(u.hostname)||/^([a-z0-9-]+\.)+[a-z]{2,}$/i.test(u.hostname)))
    throw Error("invalid_upstream");
  return u;
}
export function buildUpstream(account:{base_url:string,login:string,passcode:string},
    kind:string,remote:string,extension:string,direct:string|null):URL {
  if(direct)return validUpstream(direct);
  const u=validUpstream(account.base_url);
  if(u.search)throw Error("invalid_base");
  const route=kind==="episode"?"series":kind==="channel"?"live":"movie";
  u.pathname=u.pathname.replace(/\/+$/,"")+"/"+route+"/"+
    encodeURIComponent(account.login)+"/"+encodeURIComponent(account.passcode)+"/"+remote+"."+extension;
  return u;
}

// DNS pinning prevents rebinding. Keep the provider's original Host and TLS
// server name; the IP is solely the connection address, never a URL rewrite.
export function requestPinned(url:URL,ip:string,method:string,headers:Headers,signal?:AbortSignal):Promise<Response>{
  return new Promise((resolve,reject)=>{
    const outbound:Record<string,string>={Host:url.host,Accept:"*/*","Accept-Encoding":"identity"};
    for(const h of ["range","user-agent"])if(headers.has(h))outbound[h]=headers.get(h)!;
    const request=url.protocol==="https:"?httpsRequest:httpRequest;
    const req=request({hostname:ip,port:Number(url.port||(url.protocol==="https:"?443:80)),
      path:url.pathname+url.search,method,headers:outbound,agent:false,signal,
      ...(url.protocol==="https:"?{servername:url.hostname,rejectUnauthorized:true}:{}),
    },(incoming:IncomingMessage)=>{
      const out=new Headers();
      for(const [name,value] of Object.entries(incoming.headers)){
        if(Array.isArray(value))for(const v of value)out.append(name,v);
        else if(value!==undefined)out.set(name,String(value));
      }
      const code=incoming.statusCode??502;
      const empty=method==="HEAD"||code===204||code===304;
      if(empty)incoming.resume();
      resolve(new Response(empty?null:Readable.toWeb(incoming) as ReadableStream<Uint8Array>,
        {status:code,headers:out}));
    });
    req.on("error",reject);
    req.setTimeout(25000,()=>req.destroy(Error("upstream_timeout")));
    req.end();
  });
}
export async function fetchOriginal(url:URL,method:string,headers:Headers,signal?:AbortSignal,
  resolveHost:(host:string)=>Promise<string[]>=(host)=>Deno.resolveDns(host,"A"),
  transport:typeof requestPinned=requestPinned):Promise<{response:Response,url:URL}>{
  let current=url;
  for(let hop=0;hop<=5;hop++){
    current=validUpstream(current.href);
    const ips=publicIpv4(current.hostname)?[current.hostname]:await resolveHost(current.hostname);
    if(!ips.length||ips.some(ip=>!publicIpv4(ip)))throw Error("blocked_destination");
    const response=await transport(current,ips[0],method,headers,signal);
    if([301,302,303,307,308].includes(response.status)){
      const location=response.headers.get("location");
      await response.body?.cancel();
      if(!location||hop===5)throw Error("invalid_redirect");
      current=new URL(location,current);
      continue;
    }
    return {response,url:current};
  }
  throw Error("too_many_redirects");
}

const encoder=new TextEncoder();
const decoder=new TextDecoder();
function base64url(data:Uint8Array):string {
  return btoa(String.fromCharCode(...data)).replace(/\+/g,"-").replace(/\//g,"_").replace(/=+$/,"");
}
function decode64(value:string):Uint8Array<ArrayBuffer> {
  return Uint8Array.from(atob(value.replace(/-/g,"+").replace(/_/g,"/")),c=>c.charCodeAt(0));
}
export async function segmentKey(secret:string):Promise<CryptoKey>{
  return crypto.subtle.importKey("raw",await crypto.subtle.digest("SHA-256",encoder.encode(secret+":sham-hls-v2")),
    {name:"AES-GCM"},false,["encrypt","decrypt"]);
}
export async function sealSegment(key:CryptoKey,id:string,url:URL):Promise<string>{
  const iv=crypto.getRandomValues(new Uint8Array(12));
  const cipher=await crypto.subtle.encrypt({name:"AES-GCM",iv},key,
    encoder.encode(JSON.stringify({id,url:url.href,until:Date.now()+2*60*60*1000})));
  return base64url(iv)+"."+base64url(new Uint8Array(cipher));
}
export async function openSegment(key:CryptoKey,id:string,token:string):Promise<URL>{
  if(token.length>18000)throw Error("invalid_segment");
  const [iv,cipher,...rest]=token.split(".");
  if(!iv||!cipher||rest.length)throw Error("invalid_segment");
  const decoded=JSON.parse(decoder.decode(await crypto.subtle.decrypt({name:"AES-GCM",iv:decode64(iv)},key,decode64(cipher))));
  if(decoded.id!==id||!Number.isFinite(decoded.until)||decoded.until<Date.now())throw Error("invalid_segment");
  return validUpstream(decoded.url);
}
export async function readPlaylist(response:Response):Promise<string>{
  if(Number(response.headers.get("content-length")||0)>1048576)throw Error("playlist_too_large");
  const reader=response.body?.getReader();
  if(!reader)throw Error("empty_playlist");
  const chunks:Uint8Array[]=[];let size=0;
  try{while(true){
    const {value,done}=await reader.read();if(done)break;
    size+=value.length;if(size>1048576)throw Error("playlist_too_large");chunks.push(value);
  }}finally{await reader.cancel().catch(()=>{});reader.releaseLock();}
  const whole=new Uint8Array(size);let offset=0;
  for(const chunk of chunks){whole.set(chunk,offset);offset+=chunk.length;}
  const text=decoder.decode(whole);
  if(!text.trimStart().startsWith("#EXTM3U"))throw Error("not_playlist");
  return text;
}
export async function rewritePlaylist(text:string,base:URL,makeLink:(url:URL)=>Promise<string>):Promise<string>{
  const out:string[]=[];
  for(const line of text.split(/\r?\n/)){
    if(line.trim()&&!line.trimStart().startsWith("#")){
      out.push(await makeLink(validUpstream(new URL(line.trim(),base).href)));
      continue;
    }
    let revised=line;
    for(const match of line.matchAll(/\bURI="([^"]+)"/g)){
      const link=await makeLink(validUpstream(new URL(match[1],base).href));
      revised=revised.replace(match[0],'URI="'+link+'"');
    }
    out.push(revised);
  }
  return out.join("\n");
}
