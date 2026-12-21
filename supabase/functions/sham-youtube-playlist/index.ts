// Public/unlisted playlist catalogue via official YouTube Data API.
const API = "https://www.googleapis.com/youtube/v3/";
const json = (data: unknown, status = 200) => Response.json(data, {status, headers: {"Cache-Control":"no-store"}});
const idPattern = /^[A-Za-z0-9_-]{1,150}$/;
const videoPattern = /^[A-Za-z0-9_-]{11}$/;
function thumb(s: any): string {
  for (const k of ["high","medium","default"]) {
    const v = s?.thumbnails?.[k]?.url;
    if (typeof v === "string" && /^https:\/\/i\.ytimg\.com\//.test(v)) return v;
  }
  return "";
}
async function yt(path:string, params:Record<string,string>) {
  const key = Deno.env.get("YOUTUBE_API_KEY");
  if (!key) throw new Error("missing_key");
  const u = new URL(path, API);
  for (const [k,v] of Object.entries(params)) u.searchParams.set(k,v);
  const res = await fetch(u,{headers:{"X-Goog-Api-Key":key},signal:AbortSignal.timeout(12000)});
  if (!res.ok) {
    const data=await res.json().catch(()=>({}));
    const reason=data?.error?.errors?.[0]?.reason;
    if (["quotaExceeded","dailyLimitExceeded","rateLimitExceeded"].includes(reason)) throw new Error("quota");
    if (res.status===404) throw new Error("not_found");
    throw new Error("youtube_unavailable");
  }
  return await res.json();
}
Deno.serve(async req=>{
  if(req.method!=="POST")return json({error:"method"},405);
  const token=req.headers.get("Authorization");
  if(!token?.startsWith("Bearer "))return json({error:"unauthorized"},401);
  try {
    const endpoint=Deno.env.get("SUPABASE_URL");
    const apikey=Deno.env.get("SUPABASE_ANON_KEY");
    if(!endpoint||!apikey)return json({error:"configuration"},503);
    const user=await fetch(endpoint+"/auth/v1/user",{headers:{Authorization:token,apikey},signal:AbortSignal.timeout(8000)});
    if(!user.ok)return json({error:"unauthorized"},401);
    await user.body?.cancel();
    const admin=await fetch(endpoint+"/rest/v1/rpc/is_app_admin",{method:"POST",headers:{Authorization:token,apikey,"Content-Type":"application/json"},body:"{}",signal:AbortSignal.timeout(8000)});
    if(!admin.ok||await admin.json()!==true)return json({error:"forbidden"},403);
    const raw=await req.text();
    if(raw.length>2000)return json({error:"invalid_request"},400);
    const body=JSON.parse(raw);
    const playlistId=String(body.playlist_id??"");
    const pageToken=String(body.page_token??"");
    if(!idPattern.test(playlistId)||pageToken.length>500||playlistId==="WL"||playlistId==="HL")return json({error:"invalid_playlist"},400);
    const meta=pageToken?null:await yt("playlists",{part:"snippet,contentDetails",id:playlistId});
    if(meta&&!meta.items?.length)return json({error:"not_found"},404);
    const page=await yt("playlistItems",{part:"snippet,contentDetails",playlistId,maxResults:"50",...(pageToken?{pageToken}:{})});
    const ids=[...new Set<string>((page.items??[]).map((i:any)=>String(i.contentDetails?.videoId??"")).filter((id:string)=>videoPattern.test(id)))];
    const videos=ids.length?await yt("videos",{part:"snippet,status,contentDetails",id:ids.join(",")}):{items:[]};
    const lookup=new Map<string,any>((videos.items??[]).map((v:any)=>[v.id,v]));
    const items=(page.items??[]).flatMap((i:any)=>{
      const id=String(i.contentDetails?.videoId??"");const v=lookup.get(id);
      // Only return videos whose owners allow embedding; private/unavailable
      // and child-directed titles are not imported by this general audience app.
      if(!v||v.status?.embeddable!==true||v.status?.madeForKids!==false||v.contentDetails?.contentRating?.ytRating==="ytAgeRestricted")return [];
      const position=Number(i.snippet?.position);
      if(!Number.isSafeInteger(position)||position<0)return [];
      return [{video_id:id,title:String(v.snippet?.title??id),thumbnail:thumb(v.snippet),position,duration:String(v.contentDetails?.duration??"")}];
    });
    const p=meta?.items?.[0];
    return json({playlist:p?{id:playlistId,title:String(p.snippet?.title??playlistId),thumbnail:thumb(p.snippet),total:Number(p.contentDetails?.itemCount??0)}:null,items,next_page_token:page.nextPageToken??null,skipped:(page.items??[]).length-items.length});
  }catch(e){
    const code=e instanceof Error?e.message:"unknown";
    const allowed=["missing_key","quota","not_found","youtube_unavailable"];
    return json({error:allowed.includes(code)?code:"request_failed"},code==="not_found"?404:code==="quota"?429:503);
  }
});
