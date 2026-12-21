import {publicIpv4,validUpstream,requestPinned} from "./upstream.ts";
type Obj=Record<string,any>;
const endpoint=Deno.env.get("SUPABASE_URL")!;
const service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const media=new Set(["m3u8","ts","mp4","mkv","avi","mov","webm","mpg","mpeg","flv","m4v","mp3","aac"]);
async function rpc(name:string,params:Obj):Promise<any>{
 const res=await fetch(endpoint+"/rest/v1/rpc/"+name,{method:"POST",headers:{apikey:service,Authorization:"Bearer "+service,"Content-Type":"application/json"},body:JSON.stringify(params),signal:AbortSignal.timeout(30000)});
 if(!res.ok){await res.body?.cancel();throw Error("db_error");}
 const data=await res.text();return data?JSON.parse(data):null;
}
async function api(job:Obj,action:string,args:Obj={}):Promise<any>{
 const u=validUpstream(job.base_url);
 if(u.search)throw Error("invalid_base");
 u.pathname=u.pathname.replace(/\/+$/,"")+"/player_api.php";
 u.search=new URLSearchParams({username:job.login,password:job.passcode,...(action?{action}:{}),...args}).toString();
 const ips=publicIpv4(u.hostname)?[u.hostname]:await Deno.resolveDns(u.hostname,"A");
 if(!ips.length||ips.some(ip=>!publicIpv4(ip)))throw Error("blocked_destination");
 const res=await requestPinned(u,ips[0],"GET",new Headers(),AbortSignal.timeout(45000));
 if(res.status!==200){await res.body?.cancel();throw Error("source_error");}
 const reader=res.body?.getReader();if(!reader)throw Error("empty_response");
 const decoder=new TextDecoder();let body="",size=0;
 try{while(true){const {done,value}=await reader.read();if(done)break;size+=value.length;if(size>30*1024*1024)throw Error("too_large");body+=decoder.decode(value,{stream:true});}body+=decoder.decode();}
 finally{await reader.cancel().catch(()=>{});reader.releaseLock();}
 return JSON.parse(body);
}
function direct(item:Obj):string|null{
 for(const v of [item.direct_source,item.stream_url,item.url]){
  const raw=String(v??"").trim();if(!raw||raw.length>8192||/\s/.test(raw))continue;
  try{const u=new URL(raw);if(["http:","https:"].includes(u.protocol)&&u.hostname&&!u.username&&!u.password)return raw;}catch{}
 }return null;
}
function ext(kind:string,item:Obj,formats:any):string{
 const url=direct(item),suffix=url?new URL(url).pathname.match(/\.([a-zA-Z0-9]{2,5})$/)?.[1]?.toLowerCase():null;
 if(suffix&&media.has(suffix))return suffix;
 const e=String(item.container_extension??"").trim().toLowerCase();if(media.has(e))return e;
 if(kind==="channel"){const allowed=Array.isArray(formats)?formats.map(f=>String(f).toLowerCase()):[];return allowed.includes("ts")||allowed.includes("mpegts")?"ts":allowed.includes("hls")||allowed.includes("m3u8")?"m3u8":"ts";}
 return "mp4";
}
function year(item:Obj):number|null{
 const y=Number(item.year??item.release_year??0);if(Number.isInteger(y)&&y>=1880&&y<=2100)return y;
 const match=String(item.releaseDate??item.release_date??"").match(/^(19\d{2}|20\d{2})/)??String(item.name??"").match(/\((19\d{2}|20\d{2})\)\s*$/);
 return match?Number(match[1]):null;
}
function cover(job:Obj,item:Obj):string|null{
 const raw=String(item.cover??item.stream_icon??"");try{const u=new URL(raw);return u.protocol==="https:"&&!u.username&&!u.password&&!u.search&&!raw.includes(job.login)&&!raw.includes(job.passcode)?raw:null;}catch{return null;}
}
function remote(kind:string,item:Obj):string{
 const id=String(kind==="series"?item.series_id:item.stream_id??item.id);
 return /^[0-9]{1,16}$/.test(id)&&Number.isSafeInteger(Number(id))&&Number(id)>0?id:"";
}
function inCategory(item:Obj,c:string):boolean{
 const id=String(item.category_id??"");const ids=Array.isArray(item.category_ids)?item.category_ids.map(String):[];
 return id? id===c||ids.includes(c):ids.length?ids.includes(c):true;
}
Deno.serve(async req=>{
 if(req.method!=="POST")return new Response(null,{status:405});
 const token=req.headers.get("Authorization")?.match(/^Bearer ([0-9a-f]{64})$/)?.[1];if(!token)return new Response(null,{status:401});
 let job:Obj|null=null;try{job=await rpc("sham_xtream_worker_claim",{p_token:token});}catch{return new Response(null,{status:401});}
 if(!job)return new Response(null,{status:204});
 const counts={created:0,linked:0,saved:0,unchanged:0,failed:0,review:0};
 let cursor=Number(job.cursor),done=false,error=false;const started=Date.now();
 try{
  const info=await api(job,"");if(String(info?.user_info?.auth)!=="1"||String(info?.user_info?.status).toLowerCase()!=="active")throw Error("inactive");
  const kind=job.kind;const action=kind==="series"?"get_series":kind==="movie"?"get_vod_streams":"get_live_streams";
  const list=await api(job,action,{category_id:job.category});if(!Array.isArray(list))throw Error("invalid_list");
  const allow=Array.isArray(job.selected_remote_keys)?new Set(job.selected_remote_keys.map(String)):null;
  const items=list.filter(a=>a&&typeof a==="object"&&inCategory(a,job!.category)).map(item=>({item,id:remote(kind,item)})).filter(a=>a.id&&Number(a.id)>cursor&&(!allow||allow.has(a.id))).sort((a,b)=>Number(a.id)-Number(b.id));
  let processed=0;
  for(const {item,id} of items){
   if(processed>0&&Date.now()-started>35000)break;
   try{
    const result=await rpc("sham_xtream_worker_item",{p_lease:job.lease,p_item:{remote:id,title:String(item.name??""),year:year(item),ext:ext(kind,item,info.user_info.allowed_output_formats),cover:cover(job,item),direct_url:direct(item)}});
    if(result.skipped){/* category selection changed while the worker was running */}
    else if(result.review){counts.review++;}
    else{
     if(result.created)counts.created++;else counts.linked++;
     if(kind==="series"){
      const data=await api(job,"get_series_info",{series_id:id});
      if(!data?.episodes||typeof data.episodes!=="object"||Array.isArray(data.episodes))throw Error("invalid_episodes");
      for(const [season,rows] of Object.entries(data.episodes)){
       if(!/^\d{1,4}$/.test(season)||!Array.isArray(rows)){counts.review++;continue;}
       for(let start=0;start<rows.length;start+=100){
        const batch=rows.slice(start,start+100).map((item:Obj)=>({remote:remote("episode",item),en:Number(item.episode_num),ext:ext("episode",item,info.user_info.allowed_output_formats),direct_url:direct(item)}));
        const result=await rpc("sham_xtream_worker_episodes",{p_lease:job.lease,p_remote:id,p_season:Number(season),p_episodes:batch});
        counts.saved+=Number(result.saved??0);counts.unchanged+=Number(result.unchanged??0);counts.failed+=Number(result.failed??0);counts.review+=Number(result.review??0);
       }
      }
     }
    }
   }catch{counts.failed++;}
   cursor=Number(id);processed++;
  }
  done=processed===items.length;
 }catch{error=true;counts.failed++;}
 try{await rpc("sham_xtream_worker_finish",{p_lease:job.lease,p_cursor:cursor,p_done:done,p_error:error,p_counts:counts});}catch{return new Response(null,{status:503});}
 return new Response(JSON.stringify({done,error}),{headers:{"Content-Type":"application/json"}});
});
