import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import "jsr:@supabase/functions-js/edge-runtime.d.ts";

declare const EdgeRuntime: { waitUntil(promise: Promise<unknown>): void };

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-shamflix-monitor-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
function chunks<T>(items: T[], size: number): T[][] {
  const result: T[][] = [];
  for (let i = 0; i < items.length; i += size) result.push(items.slice(i, i + size));
  return result;
}
// Exact URL reconciliation in small windows; never inspect already-known detail pages.
async function knownSectionItems(db:any,table:"movies"|"series",kind:"movie"|"series",urls:string[],packages:string[]):Promise<Set<string>> {
  const known=new Set<string>();
  for(let start=0;start<urls.length;start+=10){
    const {data:rows,error}=await db.from(table).select("id,source_page_url").in("source_page_url",urls.slice(start,start+10));
    if(error)throw error;
    const existing=(rows||[]) as Array<{id:string,source_page_url:string}>;
    for(const row of existing)known.add(row.source_page_url);
    if(!existing.length||!packages.length)continue;
    const ids=[...new Set(existing.map(row=>row.id))];
    const {data:members,error:memberError}=await db.from("content_package_items").select("content_id,package_id")
      .eq("content_type",kind).in("content_id",ids).in("package_id",packages);
    if(memberError)throw memberError;
    const already=new Set((members||[]).map((row:any)=>row.content_id+"|"+row.package_id));
    const missing=ids.flatMap(id=>packages.filter(pkg=>!already.has(id+"|"+pkg)).map(pkg=>({package_id:pkg,content_type:kind,content_id:id})));
    if(missing.length){
      const {error:writeError}=await db.from("content_package_items").upsert(missing,{onConflict:"package_id,content_type,content_id",ignoreDuplicates:true});
      if(writeError)throw writeError;
    }
  }
  return known;
}
const discoveryPause=(ms:number)=>new Promise<void>(resolve=>setTimeout(resolve,ms));
function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: { ...corsHeaders, "Content-Type": "application/json" } });
}
function clean(value: string): string {
  return value.replace(/<[^>]*>/g, " ").replace(/&amp;/g, "&").replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'").replace(/&nbsp;/g, " ").replace(/\s+/g, " ").trim();
}
function attrs(tag: string): Record<string, string> {
  const result: Record<string, string> = {};
  const pattern = /([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/g;
  for (const m of tag.matchAll(pattern)) result[m[1].toLowerCase()] = m[2] ?? m[3] ?? m[4] ?? "";
  return result;
}
function validateUrl(raw: string): URL {
  const url = new URL(raw);
  if (!["http:", "https:"].includes(url.protocol) || url.username || url.password ||
      (url.port && !["80", "443"].includes(url.port))) throw new Error("رابط المصدر غير صالح");
  const host = url.hostname.toLowerCase();
  if (host === "http" || host === "https") throw new Error("رابط مشوّه");
  if (host === "localhost" || host.endsWith(".localhost") || host === "0.0.0.0" || host === "::1" ||
      /^127\./.test(host) || /^10\./.test(host) || /^192\.168\./.test(host) || /^172\.(1[6-9]|2\d|3[01])\./.test(host)) {
    throw new Error("تم رفض عنوان شبكة محلية");
  }
  url.hash = "";
  return url;
}
async function fetchHtml(raw: string, originalHost?: string): Promise<{ html: string; url: URL }> {
  let url = validateUrl(raw);
  const allowedHost = originalHost ?? url.hostname;
  for (let redirect = 0; redirect <= 4; redirect++) {
    const response = await fetch(url, {
      redirect: "manual", signal: AbortSignal.timeout(12000),
      headers: {
        "User-Agent": "Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36",
        "Accept": "text/html,application/xhtml+xml;q=0.9,*/*;q=0.5",
      },
    });
    if ([301,302,303,307,308].includes(response.status)) {
      const location = response.headers.get("location");
      if (!location || redirect === 4) throw new Error("تجاوز الموقع عدد التحويلات المسموح");
      const next = validateUrl(new URL(location, url).toString());
      if (next.hostname !== allowedHost) throw new Error("تم رفض تحويل الصفحة إلى نطاق آخر");
      url = next; continue;
    }
    if (!response.ok) throw new Error("رفض الموقع قراءة الصفحة: HTTP " + response.status);
    const type = response.headers.get("content-type")?.toLowerCase() ?? "";
    if (type && !type.includes("text/html") && !type.includes("application/xhtml")) throw new Error("الرابط لا يشير إلى صفحة HTML");
    const html = await response.text();
    if (new TextEncoder().encode(html).length > 2 * 1024 * 1024) throw new Error("حجم الصفحة أكبر من الحد المسموح");
    return { html, url };
  }
  throw new Error("تعذر قراءة الصفحة");
}
function titleFromHtml(html: string): string {
  const og = /<meta\b[^>]*(?:property|name)=["'](?:og:title|twitter:title)["'][^>]*>/i.exec(html)?.[0];
  return clean((og ? attrs(og).content : "") || /<title\b[^>]*>([\s\S]*?)<\/title>/i.exec(html)?.[1] || "");
}
function parseSeason(text: string, fallback: number): number {
  const n = Number(/(?:season|الموسم)\s*[-:#]?\s*(\d{1,2})/i.exec(text)?.[1]);
  return Number.isInteger(n) && n > 0 && n <= 100 ? n : fallback;
}
function parseEpisodeNumber(text:string):number|null{
  const normalized=text.replace(/[٠-٩۰-۹]/g,d=>String(d.charCodeAt(0)&15)).trim();
  const match=/(?:الحلقة|حلقة|\bepisode|\bep)\s*[-:#_]?\s*(\d+)/i.exec(normalized);
  const n=Number(match?.[1]??(/^\d+$/.test(normalized)?normalized:""));
  return Number.isSafeInteger(n)&&n>0?n:null;
}
function extractEpisodeLinks(html: string, base: URL) {
  const found = new Map<string, { url: string; title: string; number: number }>();
  for (const m of html.matchAll(/<a\b[^>]*>[\s\S]*?<\/a>/gi)) {
    const opening = /^<a\b[^>]*>/i.exec(m[0])?.[0];
    if (!opening) continue;
    const href = attrs(opening).href;
    if (!href || /^javascript:|^#|^mailto:/i.test(href)) continue;
    let target: URL;
    try { target = validateUrl(new URL(href, base).toString()); } catch { continue; }
    const title = clean(m[0]);
    if (target.hostname !== base.hostname ||
        (!/(?:episode|episodes|الحلقة)/i.test(target.pathname) && !/(?:episode|الحلقة|حلقة)\s*[-:#_]?\s*\d+/i.test(title))) continue;
    let slug="";
    try { slug=decodeURIComponent(target.pathname.split("/").slice(3).join(" ")); } catch { /* use title */ }
    const number = (/(?:حلقة|episode|\bep)/i.test(slug)?parseEpisodeNumber(slug):null) ?? parseEpisodeNumber(title);
    if (!number) continue;
    target.search = "";
    found.set(target.toString(), { url: target.toString(), title, number });

  }
  return [...found.values()].sort((a,b) => a.number-b.number);
}

function isDirectMediaUrl(url: URL): boolean {
  return /\.(?:m3u8|mp4|mkv|m4v|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|mpd)(?:$)/i.test(url.pathname);
}

// Select up to three distinct valid direct video links from fresh source metadata.
function selectFreshDirectSources<T extends {url:string;name:string}>(sources:T[]):T[] {
  const selected:T[]=[]; const seen=new Set<string>();
  for (const source of sources) {
    try {
      const url=validateUrl(source.url);
      if (!isDirectMediaUrl(url) || seen.has(url.toString())) continue;
      seen.add(url.toString()); selected.push({...source,url:url.toString()});
      if (selected.length===3) break;
    } catch { /* invalid source URL */ }
  }
  return selected;
}

function isGenericPageUrl(url: URL): boolean {
  return url.pathname === "/" ||
    /\.(?:jpe?g|png|gif|webp|svg|css|js|pdf|zip|woff2?|ico)$/i.test(url.pathname) ||
    /\/(?:movies?|films?|series|shows?|episodes?|episode|seasons?|profile|favorite|favorites|contactus|recent|category|categories|tag|genre|login|register|search|about)(?:\/|$)/i.test(url.pathname);
}
function isPlayerEmbedUrl(raw: string, page: URL): boolean {
  try {
    const url = validateUrl(new URL(raw, page).toString());
    if (isDirectMediaUrl(url) || isGenericPageUrl(url)) return isDirectMediaUrl(url);
    const playerPath = /\/(?:embed|player|video|stream|e|d|v)\/(?:[^/]+)(?:\/|$)/i.test(url.pathname) ||
      /\/(?:embed|player)\.php$/i.test(url.pathname);
    if (!playerPath) return false;
    if (url.hostname === page.hostname && !/\/(?:embed|player|video|stream)\//i.test(url.pathname)) return false;
    if (/(?:facebook\.com|fbcdn\.net|instagram\.com|twitter\.com|x\.com|tiktok\.com|pinterest\.com)$/i.test(url.hostname)) return false;
    return true;
  } catch { return false; }
}

function extractSources(html: string, base: URL) {
  const found = new Map<string,{url:string;name:string}>();
  const add = (raw: string | undefined, name: string, tag: "embed" | "media") => {
    if (!raw) return;
    try {
      const value = raw.replace(/&amp;/g,"&").replace(/\\\//g,"/").replace(/\\u0026/g,"&").trim();
      const url = validateUrl(new URL(value,base).toString());
      if (tag === "media" ? !isDirectMediaUrl(url) : !isPlayerEmbedUrl(url.toString(),base)) return;
      found.set(url.toString(),{url:url.toString(),name});
    } catch {}
  };
  for (const match of html.matchAll(/<(?:iframe|frame|embed)\b[^>]*>/gi)) {
    const a = attrs(match[0]);
    for (const key of ["src","data-src","data-lazy-src","data-url","data-embed","data-video","data-href","data-file"]) {
      add(a[key],"مشغل الحلقة","embed");
    }
  }
  for (const match of html.matchAll(/<(?:video|source)\b[^>]*>/gi)) {
    const a = attrs(match[0]);
    for (const key of ["src","data-src","data-lazy-src","data-url","data-file"]) add(a[key],"رابط فيديو مباشر","media");
  }
  const normalized = html.replace(/\\\//g,"/").replace(/\\u0026/g,"&").replace(/&amp;/g,"&");
  const directPattern = /https?:\/\/[^\s"'<>\\]+?\.(?:m3u8|mp4|mkv|m4v|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|mpd)(?:\?[^\s"'<>]*)?/gi;
  for (const match of normalized.matchAll(directPattern)) add(match[0],"رابط فيديو مباشر","media");
  return [...found.values()].slice(0,60);
}

async function inspectEpisode(link: {url:string;title:string;number:number}, host: string, fallbackSeason: number) {
  const page = await fetchHtml(link.url, host);
  const sourceTitle = titleFromHtml(page.html) || link.title || "";
  const title = "الحلقة " + link.number;
  let watchUrl: string | null = null;
  for (const m of page.html.matchAll(/<a\b[^>]*>/gi)) {
    const href = attrs(m[0]).href; if (!href) continue;
    try {
      const candidate = validateUrl(new URL(href,page.url).toString());
      if (candidate.hostname === host && /\/watch(?:\/|$)/i.test(candidate.pathname)) { watchUrl = candidate.toString(); break; }
    } catch { /* ignore */ }
  }
  let sources = extractSources(page.html,page.url);
  if (watchUrl) {
    try { const watch = await fetchHtml(watchUrl,host); sources = [...sources,...extractSources(watch.html,watch.url)]; } catch { /* fallback to watch page */ }
  }
  const unique = selectFreshDirectSources(sources);
  return {
    number: link.number,
    seasonNumber: parseSeason(sourceTitle + " " + link.url, fallbackSeason),
    title,
    sourcePageUrl: link.url,
    streamUrl: unique[0]?.url ?? null,
    sources: unique,
  };
}


function extractSeriesCards(html: string, base: URL) {
 const found=new Map<string,{url:string;title:string;poster:string}>();
 for(const match of html.matchAll(/<a\b[^>]*>[\s\S]*?<\/a>/gi)){
  const opening=/^<a\b[^>]*>/i.exec(match[0])?.[0]; if(!opening)continue;
  const a=attrs(opening),href=a.href;if(!href||/^javascript:|^#|^mailto:/i.test(href))continue;
  let target:URL;try{target=validateUrl(new URL(href,base).toString());}catch{continue;}
  if(target.hostname!==base.hostname)continue;
  const path=target.pathname.toLowerCase();
  if(!path||path==="/"||/(?:episode|episodes|الحلقة|season|الموسم)/i.test(path)||/\.(jpg|jpeg|png|webp|gif|css|js|pdf|zip)$/i.test(path))continue;
  const imageTag=/<img\b[^>]*>/i.exec(match[0])?.[0],image=imageTag?attrs(imageTag):{};
  const raw=image["data-src"]||image["data-lazy-src"]||image.src||image["data-original"]||"";
  let poster="";try{if(raw)poster=new URL(raw,base).toString();}catch{}
  const title=clean(a.title||(imageTag?match[0].replace(imageTag,""):match[0]));
  const seriesPath=/\/(series|tv|show|shows|anime|drama)\//i.test(path);
  const descriptive=path.split("/").filter(Boolean).length>=2&&!/\/(page|category|tag|genre|author|login|register|movie|movies|film|films)\//i.test(path);
  if(title.length<2||(!seriesPath&&!poster&&!descriptive))continue;
  target.search="";found.set(target.toString(),{url:target.toString(),title,poster});if(found.size>=500)break;
 }
 return [...found.values()];
}
function seriesMetadata(html:string,page:URL,fallbackTitle:string,fallbackPoster:string,fallbackCategory:string){
 const meta:Record<string,string>={};
 for(const m of html.matchAll(/<meta\b[^>]*>/gi)){const a=attrs(m[0]),key=(a.property||a.name||a.itemprop||"").toLowerCase();if(key&&a.content)meta[key]=clean(a.content);}
 let structured:Record<string,unknown>={};
 for(const m of html.matchAll(/<script\b[^>]*type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi)){
  try{const parsed=JSON.parse(m[1].trim());const visit=(v:unknown)=>{if(Array.isArray(v))v.forEach(visit);else if(v&&typeof v==="object"){const o=v as Record<string,unknown>;if(!Object.keys(structured).length&&o.name)structured=o;if(o["@graph"])visit(o["@graph"]);}};visit(parsed);}catch{}
 }
 const titleTag=/<title\b[^>]*>([\s\S]*?)<\/title>/i.exec(html)?.[1]||"";
 const title=clean(String(structured.name||structured.headline||meta["og:title"]||meta["twitter:title"]||titleTag||fallbackTitle));
 const iv=structured.image,ir=typeof iv==="string"?iv:Array.isArray(iv)?String(iv[0]||""):iv&&typeof iv==="object"?String((iv as Record<string,unknown>).url||""):"";
 const pr=ir||meta["og:image"]||meta["twitter:image"]||fallbackPoster;
 const description=clean(String(structured.description||meta["og:description"]||meta.description||""));
 const date=String(structured.datePublished||structured.dateCreated||meta["article:published_time"]||"");
 const year=Number(/\b(19|20)\d{2}\b/.exec(date)?.[0]||/\b(19|20)\d{2}\b/.exec(title)?.[0]||0)||null;
 const genre=structured.genre||meta.genre||fallbackCategory;
 const category=Array.isArray(genre)?genre.map(x=>clean(String(x))).filter(Boolean).join("، "):clean(String(genre||""));
 let poster="";try{if(pr)poster=new URL(String(pr),page).toString();}catch{}
 return {title:title||fallbackTitle,poster_url:poster||null,description:description||null,release_year:year,category:category||fallbackCategory||null};
}
function findSeriesNext(html:string,base:URL):string|null{
 for(const m of html.matchAll(/<a\b[^>]*>/gi)){const a=attrs(m[0]),rel=(a.rel||"").toLowerCase(),label=clean(a["aria-label"]||a.title||"");
  if(!a.href||!(rel.split(/\s+/).includes("next")||/^(next|التالي|التالية|›|»|→)$/i.test(label)))continue;
  try{const u=validateUrl(new URL(a.href,base).toString());if(u.hostname===base.hostname)return u.toString();}catch{}
 }return null;
}


async function collectEpisodeLinks(startHtml: string, startUrl: URL, host: string) {
  const all = new Map<string,{url:string;title:string;number:number}>();
  const visited = new Set<string>();
  let next: string | null = startUrl.toString();
  let html = startHtml;
  let pageUrl = startUrl;
  for (let pageNo = 0; next; pageNo++) {
    if (visited.has(next)) break;
    visited.add(next);
    if (pageNo > 0) {
      const page = await fetchHtml(next, host);
      html = page.html;
      pageUrl = page.url;
    }
    const before=all.size;
    for (const link of extractEpisodeLinks(html, pageUrl)) all.set(link.url, link);
    if(pageNo>0&&all.size===before)break;
    next = findSeriesNext(html, pageUrl);
  }
  return [...all.values()].sort((a,b) => a.number-b.number);
}

async function replaceEpisodePageServers(db: any, episodeId: string, pageUrl: string, sources: {url:string;name:string}[]) {
  const fresh = selectFreshDirectSources(sources);
  if (!fresh.length || !pageUrl.trim()) return null;
  // Only rows owned by this exact public source may be replaced.
  const managed = (row: any) => !String(row.source_id || "").trim() &&
    !String(row.source_key || "").trim() && !String(row.drm_key || "").trim() &&
    !String(row.license_url || "").trim();
  const readRows = async () => {
    const result: any[] = [];
    for (let offset = 0; ; offset += 500) {
      const {data,error} = await db.from("playback_servers")
        .select("id,stream_url,server_name,sort_order,is_active,source_id,source_key,drm_key,license_url")
        .eq("episode_id",episodeId).eq("source_page_url",pageUrl)
        .order("id").range(offset,offset+499);
      if (error) throw error;
      result.push(...(data || []));
      if (!data || data.length < 500) return result;
    }
  };
  const old = await readRows();
  const pending: any[] = [];
  for (let index = 0; index < fresh.length; index++) {
    const source = fresh[index];
    const name = "S" + (index+1);
    const matches = old.filter(row => row.stream_url === source.url);
    const existing = matches.find(managed);
    if (existing) {
      if (!existing.is_active || existing.server_name !== name || existing.sort_order !== index+1) {
        const {error} = await db.from("playback_servers").update({
          is_active:true,server_name:name,sort_order:index+1,
        }).eq("id",existing.id).eq("episode_id",episodeId).eq("source_page_url",pageUrl);
        if (error) throw error;
      }
    } else if (!matches.some(row => row.is_active)) {
      pending.push({episode_id:episodeId,source_page_url:pageUrl,server_name:name,
        stream_url:source.url,sort_order:index+1,is_active:true});
    }
  }
  // Persist all replacements before touching any stale server.
  if (pending.length) {
    const {error} = await db.from("playback_servers").insert(pending);
    if (error) throw error;
  }
  const saved = await readRows();
  const activeUrls = new Set(saved.filter(row => row.is_active).map(row => row.stream_url));
  if (!fresh.every(source => activeUrls.has(source.url))) {
    throw new Error("تعذر التأكد من حفظ جميع السيرفرات الجديدة؛ تم الاحتفاظ بالقديمة");
  }
  const keep = new Set(fresh.map(source => source.url));
  const retainedIds = new Set(fresh.map(source=>saved.find(row=>row.is_active && managed(row) && row.stream_url===source.url)?.id).filter(Boolean));
  const stale = old.filter(row => managed(row) && (!keep.has(row.stream_url) || !retainedIds.has(row.id))).map(row => row.id);
  for (let offset = 0; offset < stale.length; offset += 100) {
    const ids = stale.slice(offset,offset+100);
    const {error} = await db.from("playback_servers").delete()
      .eq("episode_id",episodeId).eq("source_page_url",pageUrl).in("id",ids);
    if (error) throw error;
  }
  return fresh[0].url;
}

async function verifyAdminBearer(db: any, req: Request): Promise<boolean> {
  const authorization = req.headers.get("authorization") || "";
  const match = authorization.match(/^Bearer\s+(.+)$/i);
  if (!match) return false;
  const { data, error } = await db.auth.getUser(match[1]);
  if (error || !data?.user) return false;
  const user = data.user as any;
  return user.id === "dda16adb-3b6e-4244-a028-83df88b7801d" ||
    ["admin", "manager"].includes(String(user.app_metadata?.role || ""));
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok",{headers:corsHeaders});
  if (req.method !== "POST") return json({error:"Method not allowed"},405);
  const cronToken = req.headers.get("x-shamflix-monitor-secret") ?? "";
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceKey) return json({error:"Server configuration missing"},500);
  const db = createClient(supabaseUrl,serviceKey,{auth:{autoRefreshToken:false,persistSession:false}});
  const {data:tokenValid,error:tokenError} = cronToken
    ? await db.rpc("verify_series_monitor_cron_secret",{candidate_secret:cronToken})
    : {data:false,error:null};
  const adminAuthorized = tokenValid !== true && await verifyAdminBearer(db,req);
  if ((tokenError || tokenValid !== true) && !adminAuthorized) return json({error:"Unauthorized"},401);
  const { data: scanControl, error: scanControlError } = await db
    .from("content_scan_control")
    .select("scan_active,lease_expires_at")
    .eq("id", true)
    .maybeSingle();
  if (scanControlError) return json({ error: scanControlError.message }, 500);
  const scanLeaseExpiry = scanControl?.lease_expires_at
    ? Date.parse(String(scanControl.lease_expires_at)) : 0;
  if (scanControl?.scan_active === true && scanLeaseExpiry > Date.now()) {
    return json({ success: true, status: "paused_for_manual_scan", paused: true }, 202);
  }
  let body: Record<string,unknown> = {};
  try { body = await req.json(); } catch {}
  const force = adminAuthorized && body.force === true;
  const runId = force && typeof body.run_id === "string" && /^[0-9a-f-]{36}$/i.test(body.run_id)
    ? body.run_id : null;
  // Resolve enabled series IDs first, then query monitors by their FK directly.
  const {data:enabledSeries,error:enabledSeriesError} = await db.from("series")
    .select("id,poster_url,description,category,release_year").eq("source_monitor_enabled",true);
  if (enabledSeriesError) return json({error:enabledSeriesError.message,stage:"enabled_series"},500);
  const enabledSeriesIds = (enabledSeries || []).map((row:any)=>row.id);
  const metadataById = new Map((enabledSeries||[]).map((row:any)=>[row.id,row]));
  const monitors: any[] = [];
  for (const ids of chunks(enabledSeriesIds, 100)) {
    let query = db.from("series_source_monitors")
      .select("id,series_id,source_url,season_number,check_interval_minutes,last_checked_at,last_run_id,last_status,last_started_at")
      .eq("is_active",true).in("series_id",ids)
      .order("last_checked_at",{ascending:true,nullsFirst:true}).limit(500);
    if (runId) query = query.neq("last_run_id",runId);
    const {data,error} = await query;
    if (error) return json({error:error.message,stage:"series_monitors"},500);
    monitors.push(...(data || []));
  }
  const runningLeaseMs = 20 * 60 * 1000;
  const eligibleMonitors = monitors.filter((monitor:any) =>
    monitor.last_status !== "running" || !monitor.last_started_at ||
    Date.now() - Date.parse(monitor.last_started_at) >= runningLeaseMs
  );
  eligibleMonitors.sort((a,b) => (a.last_checked_at ? Date.parse(a.last_checked_at) : 0) -
    (b.last_checked_at ? Date.parse(b.last_checked_at) : 0));
  eligibleMonitors.splice(2);
  monitors.splice(0,monitors.length,...eligibleMonitors);
  const now = Date.now();
  const summary = {checked:0,added:0,skipped:0,failed:0,results:[] as unknown[]};
  let processedSeriesMonitors = 0;
  // Keep each invocation's upstream fetch and database write concurrency bounded.
  await Promise.all((monitors ?? []).map(async (monitor:any) => {
    const last = monitor.last_checked_at ? new Date(monitor.last_checked_at).getTime() : 0;
    const interval = Math.max(15,Number(monitor.check_interval_minutes)||15)*60000;
    if (!force && last && now-last < interval) return;
    processedSeriesMonitors++;
    const startedAt = new Date().toISOString();
    await db.from("series_source_monitors").update({
      last_status:"running",last_started_at:startedAt,last_error:null,
      ...(runId ? {last_run_id:runId} : {}),
    }).eq("id",monitor.id);
    let added = 0; let errorMessage: string | null = null;
    try {
      const source = validateUrl(monitor.source_url);
      const allLinks=new Map<string,{url:string;title:string;number:number}>();
      const visitedPages=new Set<string>();
      let nextPage:string|null=source.toString(),listingTitle="";
      let listingHtml="";
      for(let pageNo=0;nextPage;pageNo++){
        if(visitedPages.has(nextPage))break;
        visitedPages.add(nextPage);
        const listing=await fetchHtml(nextPage,source.hostname);
        if(!listingTitle){listingTitle=titleFromHtml(listing.html);listingHtml=listing.html;}
        const before=allLinks.size;
        for(const link of extractEpisodeLinks(listing.html,listing.url))allLinks.set(link.url,link);
        if(pageNo>0&&allLinks.size===before)break;
        nextPage=findSeriesNext(listing.html,listing.url);
      }
      const links=[...allLinks.values()].sort((a,b)=>a.number-b.number);
      if (!links.length) throw new Error("لم يتم العثور على روابط حلقات عامة واضحة في صفحات المسلسل");
      const defaultSeason = Number(monitor.season_number)||parseSeason(listingTitle,1);
      const seriesMeta = seriesMetadata(listingHtml,source,listingTitle,"","");
      const seriesUpdates: Record<string,unknown> = {source_page_checked_at:new Date().toISOString(),source_page_last_error:null};
      const currentMeta=metadataById.get(monitor.series_id) as Record<string,unknown>|undefined;
      if (currentMeta && !currentMeta.poster_url && seriesMeta.poster_url) seriesUpdates.poster_url = seriesMeta.poster_url;
      if (currentMeta && !currentMeta.description && seriesMeta.description) seriesUpdates.description = seriesMeta.description;
      if (currentMeta && !currentMeta.category && seriesMeta.category) seriesUpdates.category = seriesMeta.category;
      if (currentMeta && !currentMeta.release_year && seriesMeta.release_year) seriesUpdates.release_year = seriesMeta.release_year;
      const {error:seriesUpdateError} = await db.from("series").update(seriesUpdates).eq("id",monitor.series_id);
      if (seriesUpdateError) throw seriesUpdateError;
      // A slow provider must not make every invocation restart at episode one.
      const {data:season,error:readSeason}=await db.from("seasons").select("id")
        .eq("series_id",monitor.series_id).eq("season_number",defaultSeason).maybeSingle();
      if(readSeason)throw readSeason;
      const existing=new Set<number>();
      if(season){
        for(let start=0;;){
          const {data:batch,error}=await db.from("episodes").select("episode_number")
            .eq("season_id",season.id).order("episode_number").range(start,start+499);
          if(error)throw error;
          if(!batch?.length)break;
          for(const e of batch)existing.add(Number(e.episode_number));
          start+=batch.length;
        }
      }
      links.sort((a,b)=>Number(existing.has(a.number))-Number(existing.has(b.number))||a.number-b.number);
      const deadline=Date.now()+60000;
      let processedLinks=0;
      for (const link of links) {
        if (!force && existing.has(link.number) && parseSeason(link.title,defaultSeason)===defaultSeason) continue;
        if (processedLinks>0 && processedLinks%5===0) await discoveryPause(1000);
        if (!force && processedLinks>=10) { errorMessage="ستُستكمل الحلقات الجديدة في الجولة التالية"; break; }
        processedLinks++;
        if(Date.now()>deadline){
          if(!existing.has(link.number))errorMessage="لم ينته فحص الحلقات الناقصة، ستُفحص أولاً في الجولة التالية";
          break;
        }
        try {
          const episode = await inspectEpisode(link,source.hostname,defaultSeason);
          // Keep discovered episode even if its stream URL is not exposed yet.
          const {data:oldSeason,error:seasonReadError} = await db.from("seasons").select("id")
            .eq("series_id",monitor.series_id).eq("season_number",episode.seasonNumber).maybeSingle();
          if (seasonReadError) throw seasonReadError;
          let seasonId = oldSeason?.id;
          if (!seasonId) {
            const {data:newSeason,error:seasonInsertError} = await db.from("seasons").insert({
              series_id:monitor.series_id,season_number:episode.seasonNumber,name:"الموسم "+episode.seasonNumber,
            }).select("id").single();
            if (seasonInsertError) throw seasonInsertError;
            seasonId = newSeason.id;
          }
          const {data:oldEpisode,error:duplicateError} = await db.from("episodes").select("id")
            .eq("season_id",seasonId).eq("episode_number",episode.number).maybeSingle();
          if (duplicateError) throw duplicateError;
          if (oldEpisode) {
            if (!force) { summary.skipped++; continue; }
            const primaryUrl = await replaceEpisodePageServers(db,oldEpisode.id,episode.sourcePageUrl,episode.sources);
            const episodeUpdates:Record<string,unknown>={
              title:"الحلقة "+episode.number,source_page_url:episode.sourcePageUrl,
              source_monitor_enabled:true,source_monitor_interval_minutes:monitor.check_interval_minutes,
              source_page_checked_at:new Date().toISOString(),source_page_last_error:null,
            };
            if(primaryUrl) episodeUpdates.stream_url=primaryUrl;
            const {error:updateEpisode}=await db.from("episodes").update(episodeUpdates).eq("id",oldEpisode.id);
            if(updateEpisode)throw updateEpisode;
            summary.skipped++; continue;
          }
          const {data:saved,error:saveError} = await db.from("episodes").insert({
            season_id:seasonId,episode_number:episode.number,title:"الحلقة "+episode.number,
                 stream_url:episode.streamUrl||null,is_published:true,source_page_url:episode.sourcePageUrl,
            source_monitor_enabled:true,source_monitor_interval_minutes:monitor.check_interval_minutes,
            source_page_checked_at:new Date().toISOString(),
          }).select("id").single();
          if (saveError) throw saveError;
          if (episode.sources.length) {
            const rows = episode.sources.map((server,index)=>({
              episode_id:saved.id,source_page_url:episode.sourcePageUrl,
              server_name:("S"+(index+1)),
              stream_url:server.url,sort_order:index+1,is_active:true,
            }));
            const {error:serverError} = await db.from("playback_servers").insert(rows);
            if (serverError) throw serverError;
          }
          added++; summary.added++;
        } catch (episodeError) {
          summary.failed++;
          errorMessage = episodeError instanceof Error ? episodeError.message : "تعذر استيراد حلقة";
        }
      }
    } catch (monitorError) {
      errorMessage = monitorError instanceof Error ? monitorError.message : "تعذر فحص صفحة المسلسل";
      summary.failed++;
    }
    const finishedAt = new Date().toISOString();
    await db.from("series_source_monitors").update({
      last_checked_at:finishedAt,last_error:errorMessage,last_added_count:added,
      last_status:errorMessage ? (added > 0 ? "partial" : "failed") : (added > 0 ? "updated" : "no_new"),
      last_run_id:runId || monitor.last_run_id,last_finished_at:finishedAt,updated_at:finishedAt,
    }).eq("id",monitor.id);
    await db.from("series").update({
      source_page_checked_at:new Date().toISOString(),source_page_last_error:errorMessage,
    }).eq("id",monitor.series_id);
    summary.checked++;
    summary.results.push({monitor_id:monitor.id,added,error:errorMessage});
  }));

  let sectionQuery = db.from("series_section_monitors")
    .select("id,package_id,source_url,category,check_interval_minutes,last_checked_at,last_run_id,last_status,last_started_at")
    .eq("is_active",true).order("last_checked_at",{ascending:true,nullsFirst:true}).limit(500);
  if (runId) sectionQuery = sectionQuery.neq("last_run_id",runId);
  const {data:sectionMonitors,error:sectionListError}=await sectionQuery;
  if(sectionListError)return json({error:sectionListError.message},500);
  const sectionGroups = new Map<string, any[]>();
  for (const row of sectionMonitors || []) {
    const key = String(row.source_url || "");
    if (!sectionGroups.has(key)) sectionGroups.set(key, []);
    sectionGroups.get(key)!.push(row);
  }
  const groupedSectionMonitors = [...sectionGroups.values()].map(group => ({
    ...group[0],
    package_ids: [...new Set(group.map(row => row.package_id))],
    association_ids: group.map(row => row.id),
    check_interval_minutes: Math.min(...group.map(row => Number(row.check_interval_minutes) || 60)),
    last_checked_at: group.some(row => !row.last_checked_at) ? null :
      group.map(row => new Date(row.last_checked_at).getTime()).sort((a,b)=>a-b)[0],
    has_recent_running: group.some(row => row.last_status === "running" && row.last_started_at &&
      Date.now() - new Date(row.last_started_at).getTime() < runningLeaseMs),
  })).filter(group => !group.has_recent_running);
  let processedSectionMonitors = 0;
  for(const monitor of groupedSectionMonitors){
    if (processedSectionMonitors >= 1) break;
    const last=monitor.last_checked_at?new Date(monitor.last_checked_at).getTime():0;
    const interval=Math.max(15,Number(monitor.check_interval_minutes)||15)*60000;
    if(!force&&last&&now-last<interval)continue;
    processedSectionMonitors++;
    const startedAt = new Date().toISOString();
    await db.from("series_section_monitors").update({
      last_status:"running",last_started_at:startedAt,last_error:null,
      ...(runId ? {last_run_id:runId} : {}),
    }).in("id",monitor.association_ids);
    let added=0,errorMessage:string|null=null;
    try{
      const source=validateUrl(monitor.source_url),cards=new Map<string,{url:string;title:string;poster:string}>(),visited=new Set<string>();
      let next:string|null=source.toString();
      for(let pageNo=0;pageNo<20&&next&&cards.size<500;pageNo++){
        if(visited.has(next))break;visited.add(next);
        const listing=await fetchHtml(next,source.hostname);
        for(const card of extractSeriesCards(listing.html,listing.url)){cards.set(card.url,card);if(cards.size>=500)break;}
        next=findSeriesNext(listing.html,listing.url);
      }
      if(!cards.size)throw new Error("لم يتم العثور على روابط مسلسلات عامة واضحة في صفحة القسم");
      const known=await knownSectionItems(db,"series","series",[...cards.values()].map(card=>card.url),monitor.package_ids);
      let newAttempts=0;
      const deadline=Date.now()+45000;
      for(const card of cards.values()){
        if(known.has(card.url)){summary.skipped++;continue;}
        if(newAttempts>=5 || Date.now()>deadline)break;
        if(newAttempts>0)await discoveryPause(1000);
        newAttempts++;
        try{
          const page=await fetchHtml(card.url,source.hostname);
          const meta=seriesMetadata(page.html,page.url,card.title,card.poster,monitor.category||"");
          if(!meta.title||meta.title.length<2){summary.skipped++;continue;}
          // Only retry missing descriptive fields on newly discovered entries.
          for(let attempt=1;attempt<3 && (!meta.poster_url || !meta.description) && Date.now()<deadline;attempt++){
            await discoveryPause(1000*attempt);
            try{
              const next=await fetchHtml(card.url,source.hostname);
              const extra=seriesMetadata(next.html,next.url,card.title,card.poster,monitor.category||"");
              if(!meta.poster_url&&extra.poster_url)meta.poster_url=extra.poster_url;
              if(!meta.description&&extra.description)meta.description=extra.description;
            }catch(_){/* Leave missing information for manual metadata repair. */}
          }
          let seriesId:string;
          let q=db.from("series").select("id,source_page_url").ilike("title",meta.title);
          q=meta.release_year==null?q.is("release_year",null):q.eq("release_year",meta.release_year);
          const {data:old,error:dupError}=await q.limit(1).maybeSingle();if(dupError)throw dupError;
          if(old?.id){
            seriesId=old.id;
            if(!old.source_page_url){const {error:u}=await db.from("series").update({source_page_url:card.url}).eq("id",seriesId).is("source_page_url",null);if(u)throw u;}
          }else{
            const {data:saved,error:ins}=await db.from("series").insert({
              title:meta.title,poster_url:meta.poster_url,description:meta.description,category:meta.category,
              release_year:meta.release_year,is_published:true,source_page_url:card.url,
              source_monitor_enabled:true,source_monitor_interval_minutes:monitor.check_interval_minutes,
            }).select("id").single();if(ins)throw ins;seriesId=saved.id;
          }
          const seasonNumber=parseSeason(meta.title,1);
          if(old?.id){
            const {error:u}=await db.from("series").update({source_monitor_enabled:true}).eq("id",seriesId);
            if(u)throw u;
          }
          const {error:sourceMonitorError}=await db.from("series_source_monitors").upsert({
            series_id:seriesId,source_url:card.url,source_host:source.hostname,
            season_number:seasonNumber,check_interval_minutes:monitor.check_interval_minutes,is_active:true,
          },{onConflict:"series_id,source_url"});
          if(sourceMonitorError)throw sourceMonitorError;
          const packageLinks=monitor.package_ids.map((packageId:string)=>({
            package_id:packageId,content_type:"series",content_id:seriesId
          }));
          if(packageLinks.length){
            const {error:pkg}=await db.from("content_package_items").upsert(
              packageLinks,{onConflict:"package_id,content_type,content_id",ignoreDuplicates:true});
            if(pkg)throw pkg;
          }
          const links=await collectEpisodeLinks(page.html,page.url,source.hostname);
           for(const link of links.slice(0,5)){
            if (Date.now()>deadline) break;
            try{
              const episode=await inspectEpisode(link,source.hostname,parseSeason(meta.title+" "+page.html,1));
              // Keep all discovered episodes even if their stream URL is not exposed yet.
              const {data:oldSeason,error:sr}=await db.from("seasons").select("id").eq("series_id",seriesId).eq("season_number",episode.seasonNumber).maybeSingle();if(sr)throw sr;
              let seasonId=oldSeason?.id;
              if(!seasonId){const {data:s,error:si}=await db.from("seasons").insert({series_id:seriesId,season_number:episode.seasonNumber,name:"الموسم "+episode.seasonNumber}).select("id").single();if(si)throw si;seasonId=s.id;}
              const {data:oldEpisode,error:de}=await db.from("episodes").select("id").eq("season_id",seasonId).eq("episode_number",episode.number).maybeSingle();if(de)throw de;
              if(oldEpisode){summary.skipped++;continue;}
              const {data:savedEpisode,error:ei}=await db.from("episodes").insert({
                season_id:seasonId,episode_number:episode.number,title:"الحلقة "+episode.number,
                 stream_url:episode.streamUrl||null,is_published:true,source_page_url:episode.sourcePageUrl,
                source_monitor_enabled:true,source_monitor_interval_minutes:monitor.check_interval_minutes,
                source_page_checked_at:new Date().toISOString(),
              }).select("id").single();if(ei)throw ei;
              if(episode.sources.length){const rows=episode.sources.map((server,index)=>({
                episode_id:savedEpisode.id,source_page_url:episode.sourcePageUrl,
                server_name:("S"+(index+1)),stream_url:server.url,sort_order:index+1,is_active:true
              }));const {error:se}=await db.from("playback_servers").insert(rows);if(se)throw se;}
              added++;summary.added++;
            }catch(e){summary.failed++;errorMessage=e instanceof Error?e.message:"تعذر استيراد حلقة";}
          }
        }catch(e){summary.failed++;errorMessage=e instanceof Error?e.message:"تعذر استيراد مسلسل";}
      }
    }catch(e){errorMessage=e instanceof Error?e.message:"تعذر فحص قسم المسلسلات";summary.failed++;}
    const finishedAt = new Date().toISOString();
    await db.from("series_section_monitors").update({
      last_checked_at:finishedAt,last_error:errorMessage,last_added_count:added,
      last_status:errorMessage ? (added > 0 ? "partial" : "failed") : (added > 0 ? "updated" : "no_new"),
      last_run_id:runId || monitor.last_run_id,last_finished_at:finishedAt,updated_at:finishedAt,
    }).in("id",monitor.association_ids);
    summary.checked++;summary.results.push({monitor_id:monitor.id,added,error:errorMessage,mode:"section"});
  }

  // Recheck due saved episode pages during scheduled and manual scans.
  // Each episode follows the interval inherited from its configured series section.
  // Independently recheck saved episode pages, even if a provider removes
  // an episode from the current series listing.
  const enabledSeasons: any[] = [];
  for (const ids of chunks(enabledSeriesIds, 100)) {
    const {data,error} = await db.from("seasons").select("id,series_id,season_number").in("series_id",ids);
    if (error) return json({error:error.message,stage:"enabled_seasons"},500);
    enabledSeasons.push(...(data || []));
  }
  const enabledSeasonIds=enabledSeasons.map((row:any)=>row.id);
  const episodePages: any[] = [];
  for (const ids of chunks(enabledSeasonIds, 100)) {
    const {data,error} = await db.from("episodes")
      .select("id,episode_number,title,source_page_url,source_page_checked_at,source_monitor_interval_minutes,season_id")
      .eq("source_monitor_enabled",true).in("season_id",ids)
      .not("source_page_url","is",null)
      .order("source_page_checked_at",{ascending:true,nullsFirst:true}).limit(200);
    if (error) return json({error:error.message,stage:"episode_pages"},500);
    episodePages.push(...(data || []));
  }
  episodePages.sort((a,b) => (a.source_page_checked_at ? Date.parse(a.source_page_checked_at) : 0) -
    (b.source_page_checked_at ? Date.parse(b.source_page_checked_at) : 0));
  const dueEpisodes=(episodePages||[]).filter((row:any)=>{
    const last=row.source_page_checked_at?new Date(row.source_page_checked_at).getTime():0;
    const interval=Math.max(15,Number(row.source_monitor_interval_minutes)||60)*60000;
    return !last||now-last>=interval;
  }).slice(0,20);
  for(let start=0;start<dueEpisodes.length;start+=10){
    await Promise.all(dueEpisodes.slice(start,start+10).map(async (row:any)=>{
    let pageError:string|null=null;
    try{
      const source=validateUrl(row.source_page_url);
      const season=(enabledSeasons||[]).find((item:any)=>item.id===row.season_id);
      const link={url:source.toString(),title:row.title||("الحلقة "+row.episode_number),number:Number(row.episode_number)};
      const episode=await inspectEpisode(link,source.hostname,Number(season?.season_number)||1);
      let primaryUrl:string|null=null;
      if(episode.sources.length)primaryUrl=await replaceEpisodePageServers(db,row.id,source.toString(),episode.sources);
      const updates:Record<string,unknown>={
        source_page_checked_at:new Date().toISOString(),source_page_last_error:null,
      };
      if(primaryUrl)updates.stream_url=primaryUrl;
      const {error:updateError}=await db.from("episodes").update(updates).eq("id",row.id);
      if(updateError)throw updateError;
      summary.checked++;
    }catch(error){
      pageError=error instanceof Error?error.message:"تعذر تحديث صفحة الحلقة";
      await db.from("episodes").update({
        source_page_checked_at:new Date().toISOString(),source_page_last_error:pageError,
      }).eq("id",row.id);
      summary.failed++;
    }
    summary.results.push({episode_id:row.id,mode:"individual_episode_page",error:pageError});
    }));
  }

  let hasMore = false;
  if (runId) {
    let remainingSeriesExists = false;
    for (const ids of chunks(enabledSeriesIds, 100)) {
      const {data,error} = await db.from("series_source_monitors").select("id").eq("is_active",true)
        .in("series_id",ids).neq("last_run_id",runId).limit(1);
      if (error) return json({error:error.message},500);
      if ((data || []).length) { remainingSeriesExists = true; break; }
    }
    const {data:remainingSections,error:remainingSectionsError} = await db.from("series_section_monitors")
      .select("id").eq("is_active",true).neq("last_run_id",runId).limit(1);
    if (remainingSectionsError) return json({error:remainingSectionsError.message},500);
    const remainingEpisodePages: any[] = [];
    for (const ids of chunks(enabledSeasonIds, 100)) {
      const {data,error} = await db.from("episodes")
        .select("id,source_page_checked_at,source_monitor_interval_minutes")
        .eq("source_monitor_enabled",true).in("season_id",ids)
        .not("source_page_url","is",null)
        .order("source_page_checked_at",{ascending:true,nullsFirst:true}).limit(200);
      if (error) return json({error:error.message},500);
      remainingEpisodePages.push(...(data || []));
    }
    const hasDueEpisodes=remainingEpisodePages.some((row:any)=>{
      const last=row.source_page_checked_at?new Date(row.source_page_checked_at).getTime():0;
      const interval=Math.max(15,Number(row.source_monitor_interval_minutes)||60)*60000;
      return !last||now-last>=interval;
    });
    hasMore = remainingSeriesExists ||
      (remainingSections || []).length > 0 || hasDueEpisodes;
    if (hasMore) {
      const headers = new Headers({"Content-Type":"application/json"});
      const authorization = req.headers.get("authorization");
      const apiKey = Deno.env.get("SUPABASE_ANON_KEY") || Deno.env.get("SUPABASE_PUBLISHABLE_KEY");
      if (authorization) headers.set("Authorization",authorization);
      if (apiKey) headers.set("apikey",apiKey);
      EdgeRuntime.waitUntil(fetch(req.url,{
        method:"POST",headers,body:JSON.stringify({force:true,run_id:runId}),
      }).then(async response => {
        if (!response.ok) throw new Error("Series monitor continuation HTTP " + response.status);
      }).catch(async error => {
        const message = error instanceof Error ? error.message : "تعذر متابعة فحص المسلسلات";
        const finishedAt = new Date().toISOString();
        await Promise.all([
          db.from("series_source_monitors").update({last_status:"failed",last_error:message,last_finished_at:finishedAt})
            .eq("last_run_id",runId).eq("last_status","running"),
          db.from("series_section_monitors").update({last_status:"failed",last_error:message,last_finished_at:finishedAt})
            .eq("last_run_id",runId).eq("last_status","running"),
        ]);
        await db.from("content_monitor_runs").update({series_done:true,series_error:message}).eq("id",runId);
      }));
    } else {
      await db.from("content_monitor_runs").update({
        series_done:true,series_error:summary.failed > 0 ? "يوجد مصدر أو أكثر تعذر فحصه؛ راجع حالة كل مصدر" : null,
      }).eq("id",runId);
    }
  }
  return json({success:true,...summary,has_more:hasMore,run_id:runId});
});

