import { createClient } from "npm:@supabase/supabase-js@2";
import {buildUpstream,fetchOriginal,segmentKey,sealSegment,openSegment,readPlaylist,rewritePlaylist} from "./upstream.ts";
const secret=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const project=Deno.env.get("SUPABASE_URL")!;
const db=createClient(project,secret,{auth:{persistSession:false}});
const key=segmentKey(secret);
const fail=(reason:string,status=404)=>{
  // Only a fixed diagnostic label; never log an upstream address or credential.
  console.warn("sham-stream:",reason);
  return new Response(null,{status,headers:{"Cache-Control":"no-store"}});
};
Deno.serve(async req=>{
  try{
    if(!["GET","HEAD"].includes(req.method))return fail("method");
    const incoming=new URL(req.url);
    const id=incoming.pathname.split("/").pop()?.split(".")[0];
    if(!id||!/^([0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})$/i.test(id))return fail("row_id");
    const {data:p}=await db.from("playback_servers").select("stream_url,source_key,source_id,movie_id,channel_id,episode_id").eq("id",id).eq("is_active",true).single();
    const parts=/^https:\/\/xtream\.invalid\/([a-f0-9-]{36})\/(movie|channel|episode)\/(\d{1,16})\.([a-z0-9]{2,5})$/.exec(p?.stream_url);
    if(!p||!parts)return fail("inactive_or_unknown_server");
    const [,account,kind,remote,extension]=parts;
    if(p.source_id!=="shamx:"+account||p.source_key!==p.source_id+":"+kind+":"+remote)return fail("source_mismatch");
    const local=kind==="movie"?p.movie_id:kind==="channel"?p.channel_id:p.episode_id;
    // A linked existing record deliberately has managed=false. Valid ownership
    // for this server is the exact account + remote ID + target ID, not managed.
    const {data:item}=await db.from("sham_xtream_items").select("local_id,upstream_url")
      .eq("account",account).eq("kind",kind).eq("local_id",local).eq("remote_key",remote).single();
    if(!item)return fail("missing_source_item");
    const {data:visible}=await db.from(kind+"s").select("id").eq("id",local).eq("is_published",true).single();
    if(!visible)return fail("unpublished");
    const {data:a}=await db.from("sham_xtream_accounts").select("base_url,login,passcode").eq("id",account).eq("active",true).single();
    if(!a)return fail("disabled_account");
    const part=incoming.searchParams.get("part");
    const original=part?await openSegment(await key,id,part):buildUpstream(a,kind,remote,extension,item.upstream_url);
    const headers=new Headers();
    const range=req.headers.get("range");
    if(range&&/^bytes=\d*-\d*$/.test(range)&&!(original.pathname.toLowerCase().endsWith(".m3u8")))headers.set("range",range);
    const ua=req.headers.get("user-agent");
    if(ua&&ua.length<512)headers.set("user-agent",ua);
    const {response:upstream,url}=await fetchOriginal(original,req.method,headers,req.signal);
    if(![200,206].includes(upstream.status)){await upstream.body?.cancel();return fail("upstream_"+upstream.status,502);}
    const contentType=upstream.headers.get("content-type")??"";
    const isHls=/mpegurl/i.test(contentType)||url.pathname.toLowerCase().endsWith(".m3u8")||(!part&&extension==="m3u8");
    const out=new Headers({"Cache-Control":"private, no-store","X-Content-Type-Options":"nosniff"});
    if(isHls){
      out.set("Content-Type","application/vnd.apple.mpegurl");
      if(req.method==="HEAD"){await upstream.body?.cancel();return new Response(null,{status:200,headers:out});}
      const text=await readPlaylist(upstream);
      const playlist=await rewritePlaylist(text,url,async child=>{
        const token=await sealSegment(await key,id,child);
        const ext=/\.(m3u8|ts|m4s|mp4|aac|mp3|vtt|key)$/i.exec(child.pathname)?.[1]??"bin";
        return project.replace(/\/+$/,"")+"/functions/v1/sham-stream/"+id+"."+ext+"?part="+token;
      });
      return new Response(playlist,{status:200,headers:out});
    }
    // Many Xtream CDNs label valid media as octet-stream or omit the MIME.
    // Reject explicit HTML/JSON rather than treating an error page as playback.
    if(!/^((video|audio)\/|application\/(?:octet-stream|mp4)|binary\/octet-stream|text\/vtt)/i.test(contentType)&&
       !(contentType===""&&/\.(?:ts|mp4|mkv|m4s|aac|mp3)$/i.test(url.pathname))){
      await upstream.body?.cancel();return fail("unsupported_media_type",502);
    }
    for(const h of ["content-type","content-length","content-range","accept-ranges"])if(upstream.headers.has(h))out.set(h,upstream.headers.get(h)!);
    if(req.method==="HEAD"){await upstream.body?.cancel();return new Response(null,{status:upstream.status,headers:out});}
    return new Response(upstream.body,{status:upstream.status,headers:out});
  }catch{return fail("upstream_or_validation_error",502);}
});
