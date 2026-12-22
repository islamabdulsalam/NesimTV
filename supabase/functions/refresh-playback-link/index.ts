import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info, x-supabase-api-version",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

type Source = { url: string; name: string; referer?: string };

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function clean(value: unknown): string {
  return String(value ?? "").replace(/<[^>]*>/g, " ").replace(/&amp;/g, "&").replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'").replace(/&nbsp;/g, " ").replace(/&lt;/g, "<").replace(/&gt;/g, ">")
    .replace(/\s+/g, " ").trim();
}

function attrs(tag: string): Record<string, string> {
  const result: Record<string, string> = {};
  const pattern = /([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/g;
  for (const m of tag.matchAll(pattern)) result[m[1].toLowerCase()] = m[2] ?? m[3] ?? m[4] ?? "";
  return result;
}

function cleanPlaybackUrl(raw: string): string {
  return String(raw || '').trim().replace(/\.mp4#$/i, '.mp4');
}

function validateUrl(raw: string): URL {
  const url = new URL(cleanPlaybackUrl(raw));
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

async function fetchHtml(raw: string, originalHost?: string): Promise<{html:string;url:URL}> {
  let url = validateUrl(raw);
  const allowedHost = originalHost ?? url.hostname;
  for (let redirect = 0; redirect <= 4; redirect++) {
    const response = await fetch(url, {
      redirect: "manual", signal: AbortSignal.timeout(18000),
      headers: {
        "User-Agent": "Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36",
        "Accept": "text/html,application/xhtml+xml;q=0.9,*/*;q=0.5",
        "Accept-Language": "ar,en-US;q=0.9,en;q=0.8",
        "Referer": `${url.protocol}//${url.host}/`,
        "Cache-Control": "no-cache",
      },
    });
    if ([301,302,303,307,308].includes(response.status)) {
      const location = response.headers.get("location");
      if (!location || redirect === 4) throw new Error("تجاوز الموقع عدد التحويلات المسموح");
      const next = validateUrl(new URL(location,url).toString());
      if (next.hostname !== allowedHost) throw new Error("تم رفض تحويل الصفحة إلى نطاق آخر");
      url = next; continue;
    }
    if (!response.ok) throw new Error("رفض الموقع قراءة الصفحة: HTTP " + response.status);
    const type = response.headers.get("content-type")?.toLowerCase() ?? "";
    if (type && !type.includes("text/html") && !type.includes("application/xhtml")) throw new Error("الرابط لا يشير إلى صفحة HTML");
    const html = await response.text();
    if (new TextEncoder().encode(html).length > 2 * 1024 * 1024) throw new Error("حجم الصفحة أكبر من الحد المسموح");
    return {html,url};
  }
  throw new Error("تعذر قراءة الصفحة");
}


function isDirectMediaUrl(url: URL): boolean {
  return /\.(?:m3u8|mp4|mkv|m4v|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|mpd)(?:$)/i.test(url.pathname);
}
function isGenericPageUrl(url: URL): boolean {
  return url.pathname === "/" ||
    /\.(?:jpe?g|png|gif|webp|svg|css|js|pdf|zip|woff2?|ico)$/i.test(url.pathname) ||
    /\/(?:movies?|films?|series|shows?|episodes?|episode|seasons?|profile|favorite|favorites|contactus|recent|category|categories|tag|genre|login|register|search|about)(?:\/|$)/i.test(url.pathname);
}
function isKnownPlayerHost(hostname: string): boolean {
  return /(?:^|\.)(?:voe\.sx|voe\.to|voe\.st|lulustream\.com|lulu\.st|mixdrop\.to|mixdrop\.co|doodstream\.com|dood\.re|streamtape\.com|streamsb\.net|streamwish\.to|filemoon\.sx|vidhide\.com|uqload\.com|dailymotion\.com)$/i.test(hostname);
}
function isPlayerEmbedUrl(raw: string, page: URL): boolean {
  try {
    const url = validateUrl(new URL(raw, page).toString());
    if (isDirectMediaUrl(url) || isGenericPageUrl(url)) return isDirectMediaUrl(url);
    if (/(?:facebook\.com|fbcdn\.net|instagram\.com|twitter\.com|x\.com|tiktok\.com|pinterest\.com)$/i.test(url.hostname)) return false;
    if (isKnownPlayerHost(url.hostname)) return true;
    const playerPath = /\/(?:embed|player|video|stream|e|d|v|f)\/(?:[^/]+)(?:\/|$)/i.test(url.pathname) ||
      /\/(?:embed|player)\.php$/i.test(url.pathname);
    if (!playerPath) return false;
    if (url.hostname === page.hostname && !/\/(?:embed|player|video|stream|e|d|v|f)\//i.test(url.pathname)) return false;
    return true;
  } catch { return false; }
}

function extractSources(html: string, page: URL) {
  const found = new Map<string,Source>();
  const qualityLabel = (value: string): string => {
    const match = /(2160p|4k|1440p|1080p|720p|480p|360p|240p)/i.exec(value);
    if (!match) return "";
    const quality = match[1].toLowerCase();
    return quality === "4k" ? "2160p" : quality;
  };
  const add = (raw: string | undefined, name: string, tag: "embed" | "media", qualityHint = "") => {
    if (!raw) return;
    try {
      const value = raw.replace(/&amp;/g,"&").replace(/\\\//g,"/").replace(/\\u0026/g,"&").trim();
      const url = validateUrl(new URL(value,page).toString());
      if (tag === "media" ? !isDirectMediaUrl(url) : !isPlayerEmbedUrl(url.toString(),page)) return;
      const quality = qualityLabel(qualityHint + " " + url.toString());
      const displayName = quality ? quality + " - " + name : name;
      found.set(url.toString(),{url:url.toString(),name:displayName,referer:page.toString()});
    } catch {}
  };
  for (const match of html.matchAll(/<(?:iframe|frame|embed)\b[^>]*>/gi)) {
    const a = attrs(match[0]);
    for (const key of ["src","data-src","data-lazy-src","data-url","data-embed","data-video","data-href","data-file"]) {
      add(a[key],"مشغل الفيديو","embed");
    }
  }
  for (const match of html.matchAll(/<(?:video|source)\b[^>]*>/gi)) {
    const a = attrs(match[0]);
    const qualityHint = ["label","title","data-title","data-quality","quality","data-res","res","aria-label"]
      .map(key => a[key] || "").join(" ");
    for (const key of ["src","data-src","data-lazy-src","data-url","data-file"]) {
      add(a[key],"رابط فيديو مباشر","media",qualityHint);
    }
  }
  const normalized = html.replace(/\\\//g,"/").replace(/\\u0026/g,"&").replace(/&amp;/g,"&");
  const directMedia = /https?:\/\/[^\s"'<>\\]+?\.(?:m3u8|mp4|mkv|m4v|mov|webm|avi|wmv|flv|mpg|mpeg|3gp|ts|mpd)(?:\?[^\s"'<>]*)?/gi;
  for (const match of normalized.matchAll(directMedia)) {
    const start = Math.max(0, (match.index ?? 0) - 140);
    const end = Math.min(normalized.length, (match.index ?? 0) + match[0].length + 140);
    add(match[0],"رابط تشغيل مباشر","media",normalized.slice(start,end));
  }
  return [...found.values()].slice(0,60);
}

function findPublicWatchUrls(html: string, page: URL, allowedHost: string): string[] {
  const normalized = html.replaceAll("\\/", "/").replaceAll("\\u0026", "&").replaceAll("&amp;", "&");
  const candidates = new Set<string>();
  const routePattern = new RegExp(String.raw`(?:https?:\/\/[^\s"'<>]+)?\/watch\/[^\s"'<>\\)]+`, "gi");
  const add = (raw: string) => {
    const value = raw.trim().replace(/^["']|["']$/g, "");
    if (!value || /^(javascript:|#|mailto:)/i.test(value)) return;
    try {
      const target = validateUrl(new URL(value, page).toString());
      if (target.hostname === allowedHost && target.pathname.toLowerCase().includes("/watch/")) {
        target.hash = "";
        candidates.add(target.toString());
      }
    } catch {}
  };
  // Akwam and similar sites may store the watch route in data-* attributes.
  for (const match of normalized.matchAll(/<(?:a|button|iframe|frame|div|span)[^>]*>/gi)) {
    const a = attrs(match[0]);
    for (const key of ["href", "data-href", "data-url", "data-link", "data-src", "data-embed", "onclick"]) {
      if (!a[key]) continue;
      const route = routePattern.exec(a[key]);
      routePattern.lastIndex = 0;
      if (route) add(route[0]);
    }
  }
  // Some versions expose the public /watch/ route only inside inline scripts.
  for (const match of normalized.matchAll(routePattern)) {
    add(match[0]);
    if (candidates.size >= 5) break;
  }
  return [...candidates].slice(0, 5);
}

function extractPublicServerPageLinks(html: string, page: URL): Array<{url:string;name:string}> {
  const found = new Map<string,{url:string;name:string}>();
  const normalized = html.replace(/\\\//g,"/").replace(/\\u0026/g,"&").replace(/&amp;/g,"&");
  const consider = (raw: string | undefined, label: string, hint: string) => {
    if (!raw) return;
    const match = /(?:https?:\/\/[^\s"'<>]+|\/[^\s"'<>]+|\.{1,2}\/[^\s"'<>]+)/i.exec(raw.trim());
    if (!match) return;
    try {
      const target = validateUrl(new URL(match[0], page).toString());
      if (target.toString() === page.toString()) return;
      const marker = (label + " " + hint + " " + target.hostname + " " + target.pathname).toLowerCase();
      const knownProvider = /(?:voe\.sx|voe\.to|voe\.st|lulustream|lulu\.st|mixdrop|doodstream|streamtape|streamsb|streamwish|filemoon|vidhide|uqload|dailymotion)/i.test(marker);
      const serverHint = /(?:server|stream|player|embed|watch|play|video|quality|مشاهدة|شاهد|سيرفر|جودة|تشغيل|مشغل|بث)/i.test(marker);
      if (!knownProvider && !serverHint) return;
      found.set(target.toString(), {url:target.toString(), name:clean(label) || target.hostname});
    } catch {}
  };
  for (const match of normalized.matchAll(/<a\b[^>]*>[\s\S]*?<\/a>/gi)) {
    const block = match[0];
    const opening = /<a\b[^>]*>/i.exec(block)?.[0] || "";
    const a = attrs(opening);
    const label = clean(a.title || a["aria-label"] || a["data-title"] || block.replace(/<[^>]*>/g," "));
    const hint = [a.class,a.id,a.rel].filter(Boolean).join(" ");
    for (const key of ["href","data-href","data-url","data-src","data-embed","data-video","data-link","data-server","data-server-url","onclick"]) {
      consider(a[key],label,hint);
    }
  }
  for (const match of normalized.matchAll(/<(?:button|div|li|span|iframe|frame)\b[^>]*>/gi)) {
    const a = attrs(match[0]);
    const label = clean(a.title || a["aria-label"] || a["data-title"] || a.alt || "");
    const hint = [a.class,a.id,a.name].filter(Boolean).join(" ");
    for (const key of ["href","data-href","data-url","data-src","data-embed","data-video","data-link","data-server","data-server-url","src","onclick"]) {
      consider(a[key],label,hint);
    }
  }
  return [...found.values()].slice(0,40);
}

async function inspectSourcePage(sourceUrl: string): Promise<{ pageUrl: string; sources: Source[] }> {
  const original = validateUrl(sourceUrl);
  const page = await fetchHtml(original.toString(), original.hostname);
  let sources = extractSources(page.html, page.url);
  const watchUrls = findPublicWatchUrls(page.html, page.url, original.hostname);
  const watchResults = await Promise.all(watchUrls.map(async watchUrl => {
    try {
      const watch = await fetchHtml(watchUrl, original.hostname);
      const foundOnWatch = extractSources(watch.html, watch.url);
      const providerPages = extractPublicServerPageLinks(watch.html, watch.url);
      const providerResults = await Promise.all(providerPages.slice(0,24).map(async provider => {
        try {
          const providerPage = await fetchHtml(provider.url);
          const embedded = extractSources(providerPage.html, providerPage.url);
          if (embedded.length) {
            return embedded.map(source => ({
              ...source,
              name: provider.name ? provider.name + " - " + source.name : source.name,
            }));
          }
          // Keep client-rendered provider pages for the app's embedded player.
          return [{
            url: providerPage.url.toString(),
            name: provider.name || providerPage.url.hostname,
            referer: watch.url.toString(),
          } as Source];
        } catch {
          return [] as Source[];
        }
      }));
      return [...foundOnWatch, ...providerResults.flat()];
    } catch {
      // Keep other public sources; never bypass a blocked page or protection.
      return [] as Source[];
    }
  }));
  sources = [...sources, ...watchResults.flat()];
  const unique = [...new Map(sources.map(source => [source.url, source])).values()].slice(0, 30);
  return { pageUrl: sourceUrl, sources: unique };
}


type PlaybackServerRow = {
  id: string;
  server_name?: string | null;
  stream_url: string;
  source_page_url?: string | null;
  user_agent?: string | null;
  referer?: string | null;
  origin?: string | null;
  cookie?: string | null;
  drm_key?: string | null;
  license_url?: string | null;
  source_id?: string | null;
  source_key?: string | null;
  sort_order?: number | null;
};

async function probePlaybackUrl(server: PlaybackServerRow): Promise<boolean> {
  try {
    const original = validateUrl(server.stream_url);
    if (isGenericPageUrl(original) || /\/(?:watch|episode|episodes)\//i.test(original.pathname)) return false;
    const headers: Record<string, string> = {
      "User-Agent": server.user_agent?.trim() || "Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36",
      "Range": "bytes=0-1023",
      "Accept": "*/*",
    };
    if (server.referer?.trim()) headers["Referer"] = server.referer.trim();
    if (server.origin?.trim()) headers["Origin"] = server.origin.trim();
    if (server.cookie?.trim()) headers["Cookie"] = server.cookie.trim();

    const request = async (method: "GET"): Promise<boolean> => {
      let url = original;
      for (let redirect = 0; redirect <= 4; redirect++) {
        const response = await fetch(url, {
          method,
          redirect: "manual",
          signal: AbortSignal.timeout(7000),
          headers,
        });
        if ([301, 302, 303, 307, 308].includes(response.status)) {
          const location = response.headers.get("location");
          if (!location || redirect === 4) return false;
          const nextUrl = validateUrl(new URL(location, url).toString());
          if (nextUrl.hostname !== url.hostname) {
            // Never forward a source-specific cookie to a different CDN host.
            delete headers["Cookie"];
          }
          url = nextUrl;
          continue;
        }
        if (response.status >= 200 && response.status < 300 && response.status !== 204) {
          const contentType = response.headers.get("content-type")?.toLowerCase() ?? "";
          const directMediaPath = /\.(?:m3u8|mp4|m4v|mov|webm|avi|mpd|ts)$/i.test(url.pathname);
          if (contentType.includes("text/html") && !isKnownPlayerHost(original.hostname) && !/\/(?:embed|player|video|stream|e|d|v|f)\//i.test(original.pathname)) return false;
          if (directMediaPath && contentType.includes("text/html")) return false;
          if (!response.body) return false;
          const reader = response.body.getReader();
          let hasBody = false;
          try {
            const chunk = await reader.read();
            hasBody = !chunk.done && Boolean(chunk.value?.byteLength);
          } finally {
            await reader.cancel().catch(() => {});
          }
          return hasBody;
        }
        return false;
      }
      return false;
    };

    // GET with a small byte range is more representative than HEAD:
    // many media hosts allow HEAD even when the actual stream is unavailable.
    return await request("GET");
  } catch {
    return false;
  }
}

// A successful HTML player page alone is not proof of a playable media stream.
async function probeMovieMedia(urlValue: string, referer?: string): Promise<boolean> {
  try {
    let url = validateUrl(urlValue);
    const signal = AbortSignal.timeout(5000);
    for (let i=0;i<4;i++) {
      const response = await fetch(url, {redirect:"manual",signal,headers:{
        "User-Agent":"Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36",
        "Range":"bytes=0-1023","Accept":"*/*", ...(referer ? {"Referer":referer} : {}),
      }});
      if ([301,302,303,307,308].includes(response.status)) {
        const next = response.headers.get("location");
        await response.body?.cancel().catch(()=>{});
        if (!next) return false;
        url = validateUrl(new URL(next,url).toString());
        continue;
      }
      const mime = (response.headers.get("content-type") || "").toLowerCase();
      if (!response.ok || !response.body || /^(text\/html|application\/json)/.test(mime)) {
        await response.body?.cancel().catch(()=>{});
        return false;
      }
      const reader = response.body.getReader();
      try {
        const chunk = await reader.read();
        const bytes = chunk.value;
        if (chunk.done || !bytes?.length) return false;
        const head = new TextDecoder().decode(bytes.slice(0,256)).trimStart();
        if (/^(?:<!doctype html|<html|<head|<body)/i.test(head)) return false;
        return /^(video\/|application\/(?:vnd\.apple\.mpegurl|x-mpegurl|dash\+xml))/.test(mime) ||
          (bytes.length>=8 && String.fromCharCode(...bytes.slice(4,8))==="ftyp") ||
          head.startsWith("#EXTM3U") || /^(?:<\?xml[^>]*>\s*)?<MPD\b/i.test(head) ||
          (bytes.length>=4 && bytes[0]===0x1a && bytes[1]===0x45 && bytes[2]===0xdf && bytes[3]===0xa3);
      }
      finally { await reader.cancel().catch(()=>{}); }
    }
  } catch {}
  return false;
}
async function pickVerifiedMovieSources<T extends {url:string;name:string;referer?:string}>(sources:T[], pageUrl:string):Promise<T[]> {
  const unique = [...new Map(sources.map(s=>[s.url,s])).values()];
  if (!unique.length) return [];
  const verified:T[]=[];
  for(let offset=0;offset<Math.min(unique.length,12) && verified.length<3;offset+=4) {
    const group=unique.slice(offset,offset+4);
    const results=await Promise.all(group.map(s=>probeMovieMedia(s.url,s.referer || pageUrl)));
    verified.push(...group.filter((_,index)=>results[index]));
  }
  return verified.slice(0,3);
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") || Deno.env.get("SUPABASE_PUBLISHABLE_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !anonKey || !serviceKey) return json({ error: "Server configuration missing" }, 500);

  // The app's publishable key is public by design. Writes remain restricted
  // to published, explicitly source-managed movies/episodes and their managed servers.
  const suppliedApiKey = req.headers.get("apikey") || "";
  if (!suppliedApiKey || suppliedApiKey !== anonKey) return json({ error: "Unauthorized" }, 401);

  let body: Record<string, unknown>;
  try { body = await req.json(); } catch { return json({ error: "Invalid JSON body" }, 400); }
  const contentType = String(body.contentType || "");
  const contentId = String(body.contentId || "");
  if (!["movie", "episode"].includes(contentType) ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(contentId)) {
    return json({ error: "Invalid content reference" }, 400);
  }

  const db = createClient(supabaseUrl, serviceKey, { auth: { autoRefreshToken: false, persistSession: false } });
  const table = contentType === "movie" ? "movies" : "episodes";
  const foreignKey = contentType === "movie" ? "movie_id" : "episode_id";
  const { data: content, error: contentError } = await db.from(table)
    .select("id,is_published,source_page_url,source_monitor_enabled,stream_url")
    .eq("id", contentId).maybeSingle();
  if (contentError) return json({ error: contentError.message }, 500);
  if (!content || content.is_published !== true) return json({ error: "Content not found" }, 404);
  const configuredSourcePageUrl = String(content.source_page_url || "").trim();
  let sourcePageUrl = configuredSourcePageUrl;

  // Fetch and validate new public candidates without deleting existing servers.
  // Old failed rows are removed only after a healthy replacement is confirmed.
  if (body.mode === "refresh_candidates") {
    try {
      const { data: allContentServers, error: allServersReadError } = await db.from("playback_servers")
        .select("id,server_name,stream_url,sort_order,user_agent,referer,origin,cookie,source_page_url,drm_key,license_url,source_id,source_key,is_active")
        .eq(foreignKey, contentId);
      if (allServersReadError) throw allServersReadError;

      let legacyPageUrl = "";
      try {
        const legacyUrl = validateUrl(String(content.stream_url || "").trim());
        if (!isDirectMediaUrl(legacyUrl)) legacyPageUrl = legacyUrl.toString();
      } catch {}
      sourcePageUrl = configuredSourcePageUrl ||
        String((allContentServers || []).find((row: any) => String(row.source_page_url || "").trim())?.source_page_url || "").trim() ||
        legacyPageUrl;

      // Use source metadata stored on either the content or its server rows.
      // This also supports older records created before source_page_url was added to content.
      if (!sourcePageUrl) {
        return json({
          success: false,
          refreshed: false,
          reason: "no_source_page",
          error: "لا يوجد رابط صفحة مصدر محفوظ لهذا المحتوى",
          servers: [],
          newServers: [],
        });
      }
      const knownByUrl = new Map((allContentServers || []).map((row: any) => [String(row.stream_url || ""), row]));
      const failedServerId = String(body.failedServerId || "").trim();
      const failedIds = new Set<string>([
        ...((Array.isArray(body.failedServerIds) ? body.failedServerIds : []) as unknown[])
          .map(value => String(value || "").trim()).filter(Boolean),
        failedServerId,
      ]);
      const failedUrls = new Set((allContentServers || [])
        .filter((row: any) => failedIds.has(String(row.id)))
        .map((row: any) => String(row.stream_url || "").trim())
        .filter(Boolean));

      const inspected = await inspectSourcePage(sourcePageUrl);
      const candidates = inspected.sources
        .filter(source => !failedUrls.has(source.url))
        .slice(0, 40);
      // Probe every discovered candidate, not just the first healthy one.
      // Akwam pages commonly expose several external player buttons; returning
      // the complete healthy set lets the app try another provider if one fails.
      const healthyCandidates: Array<{ candidate: Source; known: any }> = [];
      for (let index = 0; index < candidates.length; index += 6) {
        const batch = await Promise.all(candidates.slice(index, index + 6).map(async candidate => {
          const known = knownByUrl.get(candidate.url) as any;
          if (known && (known.is_active === false ||
              String(known.drm_key || "").trim() || String(known.license_url || "").trim())) {
            return { candidate, known, healthy: false };
          }
          const healthy = await probePlaybackUrl({
            id: known?.id || "",
            stream_url: candidate.url,
            referer: candidate.referer || sourcePageUrl,
          });
          return { candidate, known, healthy };
        }));
        healthyCandidates.push(...batch
          .filter(result => result.healthy)
          .map(result => ({ candidate: result.candidate, known: result.known || null })));
      }

      if (!healthyCandidates.length) {
        await db.from(table).update({
          source_page_last_error: "لم يتم العثور على سيرفر بديل يمكن الوصول إليه",
        }).eq("id", contentId);
        return json({ success: false, refreshed: false, reason: "no_healthy_new_sources", newServers: [], servers: [] });
      }

      // Cap films at up to three distinct independently verified media responses.
      const verifiedMovieSources = contentType === "movie"
        ? await pickVerifiedMovieSources(healthyCandidates.map(item=>item.candidate),sourcePageUrl) : [];
      if (contentType === "movie" && !verifiedMovieSources.length) {
        return json({success:false,refreshed:false,reason:"no_verified_movie_media",newServers:[],servers:[]});
      }
      const selectedCandidates = contentType === "movie"
        ? healthyCandidates.filter(item=>verifiedMovieSources.some(source=>source.url===item.candidate.url))
        : healthyCandidates;
      const rotateOnly = body.rotateOnly === true;
      const savedRows: any[] = [];
      let addedServers = 0;
      for (let index = 0; index < selectedCandidates.length; index++) {
        const { candidate, known } = selectedCandidates[index];
        let saved: any = known;
        if (!saved) {
          const { data: inserted, error: insertError } = await db.from("playback_servers")
            .insert({
              [foreignKey]: contentId,
              source_page_url: sourcePageUrl,
              server_name: contentType==="movie" ? "S"+(index+1) : candidate.name || "السيرفر الجديد",
              stream_url: candidate.url,
              user_agent: "Mozilla/5.0 (Linux; Android 10) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36",
              referer: candidate.referer || sourcePageUrl,
              sort_order: index + 1,
              is_active: true,
            })
            .select("id,server_name,stream_url,sort_order,user_agent,referer,origin,cookie,source_page_url")
            .single();
          if (insertError) throw insertError;
          if (!inserted?.id) throw new Error("لم يتم التحقق من حفظ السيرفر البديل");
          saved = inserted;
          addedServers++;
         } else if ((rotateOnly || contentType==="movie") && String(known.source_page_url || '').trim() === sourcePageUrl &&
            !String(known.source_id || '').trim() && !String(known.source_key || '').trim()) {
          const nextSortOrder = index + 1;
          const { error: rotateError } = await db.from("playback_servers").update({
            is_active: true,
            source_page_url: sourcePageUrl,
            referer: candidate.referer || sourcePageUrl,
            sort_order: nextSortOrder,
            ...(contentType==="movie"?{server_name:"S"+nextSortOrder}:{}),
          }).eq("id", known.id).eq(foreignKey, contentId);
          if (rotateError) throw rotateError;
          saved = {
            ...known,
            is_active: true,
            source_page_url: sourcePageUrl,
            referer: candidate.referer || sourcePageUrl,
            sort_order: nextSortOrder,
          };
        }
        savedRows.push(saved);
      }
      if (!savedRows.length) throw new Error("لم يتم حفظ أي سيرفر بديل صالح");

      const savedIds = savedRows.map(row => row.id).filter(Boolean);
      const { data: verified, error: verifyError } = await db.from("playback_servers")
        .select("id,server_name,stream_url,sort_order,user_agent,referer,origin,cookie,source_page_url")
        .in("id", savedIds)
        .eq(foreignKey, contentId)
        .eq("is_active", true);
      if (verifyError) throw verifyError;
      const verifiedIds = new Set((verified || []).map((row: any) => row.id));
      const finalRows = savedRows.filter(row => verifiedIds.has(row.id));
      if (!finalRows.length || finalRows.length !== savedRows.length) throw new Error("لم يتم التحقق من حفظ جميع السيرفرات البديلة");

      let removedOldServers = 0;
      if (contentType !== "movie" || verifiedMovieSources.length > 0) {
        // Delete the entire stale set owned by this exact source only after
        // every replacement has been saved and read back successfully.
        // Manual links and DRM/license-protected rows are preserved.
        const savedIdSet = new Set(finalRows.map(row => row.id));
        const staleManagedIds = (allContentServers || [])
          .filter((row: any) => {
            const rowSource = String(row.source_page_url || "").trim();
            const protectedByDrm = String(row.drm_key || "").trim() ||
              String(row.license_url || "").trim();
            // Keep manually-added servers and DRM/license servers. Replace only
            // stale links owned by the exact source page being refreshed.
            return !savedIdSet.has(row.id) &&
              !protectedByDrm &&
              !String(row.source_id || '').trim() && !String(row.source_key || '').trim() &&
              rowSource === sourcePageUrl;
          })
          .map((row: any) => row.id);
        if (staleManagedIds.length) {
          if (contentType === "movie" && !finalRows.some(row=>row.stream_url===content.stream_url)) {
            const {error:primaryError}=await db.from(table).update({stream_url:finalRows[0].stream_url}).eq("id",contentId);
            if(primaryError) throw primaryError;
          }
          for (let offset = 0; offset < staleManagedIds.length; offset += 100) {
            const ids = staleManagedIds.slice(offset, offset + 100);
            const { data: deleted, error: deleteError } = await db.from("playback_servers")
              .delete().in("id", ids).eq(foreignKey, contentId).eq("source_page_url", sourcePageUrl).select("id");
            if (deleteError) throw deleteError;
            removedOldServers += (deleted || []).length;
          }
        }
      }

      const { data: finalVerifiedRows, error: finalReadError } = await db.from("playback_servers")
        .select("id,server_name,stream_url,sort_order,user_agent,referer,origin,cookie,source_page_url")
        .in("id", finalRows.map(row => row.id))
        .eq(foreignKey, contentId)
        .eq("is_active", true);
      if (finalReadError) throw finalReadError;
      if (!finalVerifiedRows?.length) throw new Error("لم يتبق أي سيرفر بديل بعد التنظيف");
            return json({
        success: true,
        refreshed: true,
        addedServers,
        removedOldServers,
        newServers: finalVerifiedRows,
        servers: finalVerifiedRows,
      });
    } catch (error) {
      const message = error instanceof Error ? error.message : "تعذر جلب سيرفر بديل";
      await db.from(table).update({ source_page_last_error: message }).eq("id", contentId);
      return json({ success: false, refreshed: false, error: message, newServers: [], servers: [] }, 502);
    }
  }

  // Probe every saved server independently after playback starts.
  // Failed manual and source-managed rows may be removed only when another
  // saved server is confirmed healthy. DRM/license-configured rows are protected.
  if (body.mode === "health_check") {
    try {
      const { data: activeServers, error: activeReadError } = await db.from("playback_servers")
        .select("id,server_name,stream_url,source_page_url,user_agent,referer,origin,cookie,drm_key,license_url,source_id,source_key,sort_order")
        .eq(foreignKey, contentId).eq("is_active", true)
        .order("sort_order", { ascending: true }).limit(1000);
      if (activeReadError) throw activeReadError;

      const rows = (activeServers || []) as PlaybackServerRow[];
      const preserveServerId = String(body.preserveServerId || "");
      const checked: Array<{ row: PlaybackServerRow; healthy: boolean }> = [];
      for (let index = 0; index < rows.length; index += 6) {
        const batch = await Promise.all(rows.slice(index, index + 6).map(async row => ({
          row,
          healthy: !row.drm_key?.trim() && !row.license_url?.trim() &&
            (row.id === preserveServerId || await probePlaybackUrl(row)),
        })));
        checked.push(...batch);
      }

      // Only failed rows owned by the exact managed source are eligible.
      // Preserve manual, Xtream, other source and protected DRM/license rows.
      const failedEligible = checked
        .filter(item => {
          const rowSource = String(item.row.source_page_url || "").trim();
          return !item.healthy &&
            !item.row.drm_key?.trim() && !item.row.license_url?.trim() &&
            !item.row.source_id?.trim() && !item.row.source_key?.trim() &&
            !!rowSource && rowSource === sourcePageUrl;
        })
        .map(item => item.row);
      const healthyReplacements = checked
        .filter(item => item.healthy)
        .map(item => item.row);
      const healthyManaged = healthyReplacements.filter(row=>
        String(row.source_page_url || "").trim()===sourcePageUrl && !!sourcePageUrl &&
        !row.source_id?.trim() && !row.source_key?.trim());
      const orderedManaged = [...healthyManaged].sort((a,b)=>
        Number(b.id===preserveServerId)-Number(a.id===preserveServerId) ||
        (a.sort_order??0)-(b.sort_order??0));
      const selectedHealthy = contentType==="movie"
        ? await pickVerifiedMovieSources(orderedManaged.map(row=>({url:row.stream_url,name:row.server_name||"",referer:row.referer||undefined})),sourcePageUrl) : [];
      const keptHealthy = selectedHealthy.map(source=>orderedManaged.find(row=>row.stream_url===source.url)!).filter(Boolean);
      const current = orderedManaged.find(row=>row.id===preserveServerId);
      // Retain the current playback as a fallback, but never authorize deletion solely from a client claim.
      if (keptHealthy.length && current && !keptHealthy.some(row=>row.id===current.id)) {
        const sameUrl=keptHealthy.findIndex(row=>row.stream_url===current.stream_url);
        if(sameUrl>=0) keptHealthy.splice(sameUrl,1);
        else if (keptHealthy.length===3) keptHealthy.pop();
        keptHealthy.unshift(current);
      }
      const mayTrimHealthy = contentType==="movie" && selectedHealthy.length>0;
      const excessHealthy = mayTrimHealthy
        ? orderedManaged.filter(row=>!keptHealthy.some(keep=>keep.id===row.id)) : [];
      const staleIds = contentType==="movie"
        ? (mayTrimHealthy ? [...new Set([...failedEligible,...excessHealthy].map(row=>row.id))] : [])
        : failedEligible.filter(failed=>healthyReplacements.some(replacement=>
            replacement.id!==failed.id && replacement.stream_url!==failed.stream_url)).map(row=>row.id);
      if (staleIds.length) {
        const staleUrls = new Set([...failedEligible,...excessHealthy]
          .filter(server => staleIds.includes(server.id))
          .map(server => server.stream_url));
        const replacement = healthyReplacements
          .filter(server => !staleIds.includes(server.id))
          .sort((a, b) => (a.sort_order ?? 0) - (b.sort_order ?? 0))[0];

        if (replacement && staleUrls.has(String(content.stream_url || ""))) {
          const { error: contentUpdateError } = await db.from(table).update({
            stream_url: replacement.stream_url,
            source_page_checked_at: new Date().toISOString(),
            source_page_last_error: null,
          }).eq("id", contentId);
          if (contentUpdateError) throw contentUpdateError;
        }

        // Verify a healthy replacement still exists in the database before deletion.
        const { data: verified, error: verifyError } = await db.from("playback_servers")
          .select("id").eq(foreignKey, contentId).eq("is_active", true);
        if (verifyError) throw verifyError;
        const verifiedIds = new Set((verified || []).map((row: any) => row.id));
        if ((mayTrimHealthy && !keptHealthy.every(server=>verifiedIds.has(server.id))) || !healthyReplacements.some(server => !staleIds.includes(server.id) && verifiedIds.has(server.id))) {
          throw new Error("لم يتم التحقق من وجود سيرفر بديل محفوظ");
        }

        // Restrict deletion to the exact content and managed source.
        const { data: deleted, error: deleteError } = await db.from("playback_servers")
          .delete().in("id", staleIds).eq(foreignKey, contentId).eq("source_page_url", sourcePageUrl).select("id");
        if (deleteError) throw deleteError;
        if ((deleted || []).length !== staleIds.length) {
          throw new Error("لم يكتمل حذف السيرفرات المعطّلة");
        }
      }

      const { data: finalServers, error: finalReadError } = await db.from("playback_servers")
        .select("*")
        .eq(foreignKey, contentId).eq("is_active", true)
        .order("sort_order", { ascending: true });
      if (finalReadError) throw finalReadError;

      return json({
        success: true,
        checkedServers: checked.filter(item =>
          !item.row.drm_key?.trim() && !item.row.license_url?.trim()).length,
        failedServers: checked.filter(item => !item.healthy &&
          !item.row.drm_key?.trim() && !item.row.license_url?.trim()).length,
        removedOldServers: staleIds.length,
        servers: finalServers || [],
      });
    } catch (error) {
      const message = error instanceof Error ? error.message : "تعذر فحص سيرفرات التشغيل";
      return json({ success: false, refreshed: false, error: message, servers: [] }, 502);
    }
  }

  try {
    const inspected = await inspectSourcePage(sourcePageUrl);
    if (!inspected.sources.length) {
      await db.from(table).update({ source_page_last_error: "لم يتم العثور على روابط مشاهدة عامة جديدة" }).eq("id", contentId);
      return json({ success: false, refreshed: false, reason: "no_public_sources", servers: [] }, 200);
    }

    const { data: oldManaged, error: oldError } = await db.from("playback_servers")
      .select("id,stream_url,source_id,source_key,drm_key,license_url").eq(foreignKey, contentId).eq("source_page_url", sourcePageUrl);
    if (oldError) throw oldError;

    const oldUrls = new Set((oldManaged || []).map((row: any) => String(row.stream_url || "")));
    const verifiedMovieSources = contentType==="movie" ? await pickVerifiedMovieSources(inspected.sources,sourcePageUrl) : [];
    if (contentType==="movie" && !verifiedMovieSources.length) {
      return json({success:false,refreshed:false,reason:"no_verified_movie_media",servers:[]});
    }
    const sources = contentType==="movie" ? verifiedMovieSources : inspected.sources;
    const sourceUrls = new Set(sources.map(source => source.url));

    // Save newly discovered links first. If this fails, no old managed link is deleted.
    const inserts = sources.filter(source => !oldUrls.has(source.url)).map((source, index) => ({
      [foreignKey]: contentId,
      source_page_url: sourcePageUrl,
      server_name: contentType==="movie" ? "S"+(index+1) : source.name || ("السيرفر " + (index + 1)),
      stream_url: source.url,
      sort_order: contentType==="movie" ? index+1 : index,
      is_active: true,
    }));
    if (inserts.length) {
      const { error } = await db.from("playback_servers").insert(inserts);
      if (error) throw error;
    }

    // Reactivate/update only old managed links that still exist in the source.
    // Rows for manual servers are excluded by the exact source_page_url filter above.
    for (const old of oldManaged || []) {
      if (String(old.source_id || '').trim() || String(old.source_key || '').trim() ||
          String(old.drm_key || '').trim() || String(old.license_url || '').trim()) continue;
      const index = sources.findIndex(source => source.url === old.stream_url);
      if (index < 0) continue;
      const { error } = await db.from("playback_servers").update({
        is_active: true,
        source_page_url: sourcePageUrl,
        sort_order: contentType==="movie" ? index+1 : index,
        server_name: contentType==="movie" ? "S"+(index+1) : sources[index].name || ("السيرفر " + (index + 1)),
      }).eq("id", old.id);
      if (error) throw error;
    }

    const primaryUrl = sources[0].url;
    const { error: contentUpdateError } = await db.from(table).update({
      stream_url: primaryUrl,
      source_page_checked_at: new Date().toISOString(),
      source_page_last_error: null,
    }).eq("id", contentId);
    if (contentUpdateError) throw contentUpdateError;

    const { data: verifiedServers, error: serverReadError } = await db.from("playback_servers")
      .select("id,server_name,stream_url,sort_order,user_agent,referer,origin,cookie,source_page_url")
      .eq(foreignKey, contentId).eq("source_page_url", sourcePageUrl).eq("is_active", true)
      .order("sort_order", { ascending: true });
    if (serverReadError) throw serverReadError;
    if (!verifiedServers?.length || (contentType==="movie" && !sources.every(source=>verifiedServers.some(row=>row.stream_url===source.url)))) throw new Error("لم يتم حفظ جميع روابط المشاهدة الصالحة");

    // Delete only stale rows owned by this exact source page, and only after
    // the replacement links and the content's primary URL were saved/read back.
    const keepMovieIds = new Set(sources.map(source=>(verifiedServers || []).find(row=>row.stream_url===source.url)?.id).filter(Boolean));
    const staleIds = (contentType!=="movie" || verifiedMovieSources.length>0 ? (oldManaged || []) : [])
      .filter((row: any) => (!sourceUrls.has(String(row.stream_url || "")) || (contentType==="movie" && !keepMovieIds.has(row.id))) &&
        !String(row.source_id || '').trim() && !String(row.source_key || '').trim() &&
        !String(row.drm_key || '').trim() && !String(row.license_url || '').trim())
      .map((row: any) => row.id);
    if (staleIds.length) {
      const { data: deletedRows, error: deleteError } = await db.from("playback_servers")
        .delete().in("id", staleIds).select("id");
      if (deleteError) throw deleteError;
      if ((deletedRows || []).length !== staleIds.length) {
        throw new Error("لم يكتمل تنظيف روابط المشاهدة القديمة");
      }
    }

    // Read the final active list after cleanup so deleted links are never
    // returned to the player as if they were still available.
    const { data: finalServers, error: finalReadError } = await db.from("playback_servers")
      .select("id,server_name,stream_url,sort_order,user_agent,referer,origin,cookie,source_page_url")
      .eq(foreignKey, contentId).eq("source_page_url", sourcePageUrl).eq("is_active", true)
      .order("sort_order", { ascending: true });
    if (finalReadError) throw finalReadError;
    if (!finalServers?.length) throw new Error("لم يتبق أي رابط مشاهدة فعال بعد التنظيف");

    return json({
      success: true,
      refreshed: true,
      changed: sources.some(source => !oldUrls.has(source.url)) || staleIds.length > 0,
      removedOldServers: staleIds.length,
      servers: finalServers,
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : "تعذر تحديث روابط المصدر";
    await db.from(table).update({ source_page_last_error: message }).eq("id", contentId);
    return json({ success: false, refreshed: false, error: message, servers: [] }, 502);
  }
});
