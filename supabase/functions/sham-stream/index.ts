import { createClient } from "npm:@supabase/supabase-js@2";
const db=createClient(Deno.env.get("SUPABASE_URL")!,Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,{auth:{persistSession:false}});
const fail=()=>new Response(null,{status:404});
Deno.serve(async req=>{
  try{
    // Public catalogue: a random active playback row is the capability. No arbitrary upstream URL.
    if(!["GET","HEAD"].includes(req.method))return fail();
    const id=new URL(req.url).pathname.split("/").pop()?.split(".")[0];
    if(!id||!/^([0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})$/i.test(id))return fail();
    const {data:p}=await db.from("playback_servers").select("stream_url,source_key,source_id,movie_id,channel_id,episode_id").eq("id",id).eq("is_active",true).single();
    const parts=/^https:\/\/xtream\.invalid\/([a-f0-9-]{36})\/(movie|channel|episode)\/(\d{1,16})\.([a-z0-9]{2,5})$/.exec(p?.stream_url);
    if(!p||!parts)return fail();
    const [,account,kind,remote,extension]=parts;
    if(p.source_id!=="shamx:"+account || p.source_key!==p.source_id+":"+kind+":"+remote)return fail();
    const local=p[kind+"_id"];
    const {data:item}=await db.from("sham_xtream_items").select("local_id").eq("account",account).eq("kind",kind).eq("local_id",local).eq("remote_key",remote).eq("managed",true).single();
    if(!item)return fail();
    const {data:visible}=await db.from(kind+"s").select("id").eq("id",local).eq("is_published",true).single();
    if(!visible)return fail();
    const {data:a}=await db.from("sham_xtream_accounts").select("base_url,login,passcode").eq("id",account).eq("active",true).single();
    if(!a)return fail();
    const u=new URL(a.base_url);
    if(u.protocol!=="https:"||u.username||u.password||u.search||u.hash||!/^([a-z0-9-]+\.)+[a-z]{2,}$/i.test(u.hostname))return fail();
    const ips=await Deno.resolveDns(u.hostname,"A");
    if(!ips.length||ips.some(ip=>/^(0|10|100|127|169|172|192|198|203|22[4-9]|23\d|24\d|25\d)\./.test(ip)))return fail();
    const route=kind==="episode"?"series":kind==="channel"?"live":"movie";
    u.pathname=u.pathname.replace(/\/+$/,"")+"/"+route+"/"+encodeURIComponent(a.login)+"/"+encodeURIComponent(a.passcode)+"/"+remote+"."+extension;
    const range=req.headers.get("range");
    const headers=new Headers();
    if(range&&/^bytes=\d*-\d*$/.test(range)) headers.set("range",range);
    const upstream=await fetch(u,{method:req.method,headers,redirect:"manual",signal:req.signal});
    if(![200,206].includes(upstream.status)||!/^((video|audio)\/|application\/octet-stream)/i.test(upstream.headers.get("content-type")??"")){
      await upstream.body?.cancel();return fail();
    }
    const out=new Headers({"Cache-Control":"private, no-store","X-Content-Type-Options":"nosniff"});
    for(const h of ["content-type","content-length","content-range","accept-ranges"])if(upstream.headers.has(h))out.set(h,upstream.headers.get(h)!);
    return new Response(upstream.body,{status:upstream.status,headers:out});
  }catch{return fail();}
});
