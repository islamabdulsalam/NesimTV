import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import "jsr:@supabase/functions-js/edge-runtime.d.ts";

declare const EdgeRuntime: { waitUntil(promise: Promise<unknown>): void };

type PlaylistSource = {
  id: string; name: string; url: string; dbId: string;
  sourceType: string; isBuiltin: boolean; storagePath?: string;
  websiteAdapter?: string; targetPackageId?: string;
};

// Sources are managed in public.tv_channel_sources so every built-in and custom
// playlist can be enabled or paused independently from the admin panel.
const MAX_CUSTOM_SOURCES = 20;
const ARABIC_LANGUAGE_SOURCE = "builtin:hacks-tools:ara";
function isArabicLanguageSource(sourceId:string):boolean {
  return sourceId===ARABIC_LANGUAGE_SOURCE || sourceId==="builtin:dearbulut:ara";
}
function numberedLanguagePrefix(sourceId: string): string | null {
  switch (sourceId) {
    case "builtin:hacks-tools:ara": return "AR";
    case "builtin:hacks-tools:tur": return "TR";
    case "builtin:hacks-tools:sports": return "SP";
    case "builtin:dearbulut:ara": return "N";
    case "builtin:dearbulut:tur": return "N";
    case "builtin:dearbulut:sports": return "N";
    case "builtin:free-tv": return "F";
    case "builtin:famelack": return "FA";
    case "builtin:freecasthub": return "FC";
    case "builtin:iptv-org": return "I";
    case "builtin:tvatlas-upstream": return "T";
    default: return null;
  }
}

// Owner-approved language playlists go into one named package.
const dedicatedBuiltinPackages = new Map<string, string>([
  ["builtin:hacks-tools:tur", "قنوات تركية"],
  ["builtin:hacks-tools:sports", "قنوات رياضية عالمية"],
  ["builtin:dearbulut:tur", "قنوات تركية"],
  ["builtin:dearbulut:sports", "قنوات رياضية عالمية"],
]);

const MAX_PLAYLIST_BYTES = 24 * 1024 * 1024;
const MAX_CHANNELS_PER_RUN = 6000;
const MAX_ENTRIES_PER_SOURCE = 2000;

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "content-type, x-shamflix-tv-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function clean(value: unknown): string {
  return String(value ?? "")
    .replace(/&amp;/gi, "&").replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'").replace(/&nbsp;/gi, " ")
    .replace(/&#x([0-9a-f]+);/gi, (_, h) => String.fromCodePoint(parseInt(h, 16)))
    .replace(/&#([0-9]+);/g, (_, n) => String.fromCodePoint(Number(n)))
    .replace(/[\u200B-\u200F\uFEFF]/g, "")
    .replace(/\s+/g, " ").trim();
}

function parseAttrs(line: string): Record<string, string> {
  const out: Record<string, string> = {};
  const re = /([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^,\s]+))/g;
  for (const m of line.matchAll(re)) out[m[1].toLowerCase()] = clean(m[2] ?? m[3] ?? m[4] ?? "");
  return out;
}

function normalizeName(value: string): string {
  return clean(value).toLowerCase()
    .replace(/[\u064B-\u065F\u0670]/g, "")
    .replace(/[أإآ]/g, "ا").replace(/ى/g, "ي").replace(/ة/g, "ه")
    // Ignore spaces and separators such as hyphens, but preserve meaningful + and &.
    .replace(/[^\p{L}\p{N}+&]+/gu, "");
}

function baseChannelName(value: string): string {
  let name = clean(value).normalize("NFKC");
  for (let i = 0; i < 5; i++) {
    const next = name.replace(/\s+[([\[]?\s*(?:NOT\s+)?(?:24\s*[/x-]\s*7|7\s*[/x-]\s*24|24H|24HR|Q|VIP|LQ)\s*[)\]]?\s*$/iu, "").trim()
      .replace(/\s*[([]?\s*(?:SD|HD|FHD|UHD|4K|8K)\s*[)\]]?\s*$/i, "").trim();
    if (!next || next === name) break;
    name = next;
  }
  if (/^(?:AL\s*MANA|AL\s*MANAR)$/i.test(name)) name = "AL MANAR";
  return name
    // Remove codec / quality markers that identify a stream variant, not a channel.
    .replace(/\s*[([]?\s*(?:SD|HD|FHD|UHD|4K|8K|H\.?265|HEVC|AVC|X\.?265|HDR|[0-9]{3,4}\s*[pPiI])\s*[)\]]?\s*$/i, "")
    .replace(/\s+(?:FULL\s*HD|ULTRA\s*HD|FHD|UHD|HD|SD)\s*(?=\d+\b)/gi, " ")
    .replace(/\b(?:H\.?265|HEVC|AVC|X\.?265)\b/gi, " ")
    .replace(/\s*[ⓈⒼⓅⒽⓊ]+\s*$/u, "")
    .replace(/\s+/g, " ").trim();
}

function qualityLabel(name: string, url: string): string {
  const value = name + " " + url;
  if (/\b8k\b|7680\s*[xX]\s*4320|4320\s*[pPiI]/i.test(value)) return "8K";
  if (/\b4k\b|2160\s*[pPiI]|3840\s*[xX]\s*2160/i.test(value)) return "4K";
  if (/\bqhd\b|1440\s*[pPiI]|2560\s*[xX]\s*1440/i.test(value)) return "QHD";
  if (/\b(?:uhd|fhd)\b|1080\s*[pPiI]|1920\s*[xX]\s*1080/i.test(value)) return "FHD";
  if (/\bhd\b|720\s*[pPiI]|1280\s*[xX]\s*720/i.test(value)) return "HD";
  if (/\bsd\b|480\s*[pPiI]|576\s*[pPiI]/i.test(value)) return "SD";
  return "غير محددة";
}

function canonicalChannelName(name: string): string {
  let value = clean(name).normalize("NFKC");

  // Strip common country/region suffixes (for example HD IL, FHD FR, QA)
  // before stripping quality labels. Keep the channel brand and channel number.
  const regionCodes = new Set([
    "IL","FR","QA","TR","PL","HR","RS","PT","ES","IT","DE","UK","US","CA","AU",
    "NL","BE","CH","AT","GR","CY","RO","BG","HU","CZ","SK","SI","BA","ME","MK",
    "AL","XK","RU","UA","AZ","AM","GE","IN","PK","BD","ID","MY","SG","TH","VN",
    "PH","JP","KR","CN","HK","TW","ZA","NG","GH","KE","TZ","EG","SA","AE","KW",
    "BH","OM","JO","LB","SY","IQ","MA","DZ","TN","LY","SD","YE","PS"
  ]);
  for (let i = 0; i < 3; i++) {
    const suffix = value.match(/(?:\s+|[([\]])([A-Z]{2})[)\]]?\s*$/i);
    if (suffix && regionCodes.has(suffix[1].toUpperCase())) {
      value = value.slice(0, suffix.index).trim().replace(/[([\s|_./-]+$/, "");
      continue;
    }
    const cleaned = baseChannelName(value);
    if (cleaned === value) break;
    value = cleaned;
  }

  // Normalize singular/plural spelling and Arabic transliteration only when
  // "sport(s)" is immediately followed by a channel number. This deliberately
  // leaves Sport TV, Sport Klub, and other distinct brands untouched.
  let normalized = normalizeName(value);
  normalized = normalized
    .replace(/sports(?=\d)/g, "sport")
    .replace(/سبورت(?=\d)/g, "sport");

  // beIN channel aliases are commonly published as "beIN 1", "beIN1",
  // "beIN Sport 1", or "beIN Sports 1". They represent the same numbered feed.
  const beinNumber = normalized.match(/^(?:bein(?:sport)?|بينسبورت|بيانسبورت|بينسبورتس|بيانسبورتس)(\d+)$/);
  if (beinNumber) return "beinsports" + beinNumber[1];

  return normalized;
}

function canonicalKey(_tvgId: string, name: string, _sourceId: string): string {
  const baseName = baseChannelName(name);
  const alias = arabicAlias(baseName);
  // Channel identity ignores source, quality and common region suffixes, while
  // preserving the actual channel brand and number.
  return "name:" + canonicalChannelName(alias || baseName);
}

function websiteSourceConfig(sourceKey: string): { adapter: string; targetPackageId?: string } | null {
  const parts = sourceKey.split(":");
  if (parts.length !== 4 || parts[0] !== "website") return null;
  const adapter = ["aloula", "gist", "rimu", "teleonline", "nexus", "iptvorg"].includes(parts[1]) ? parts[1] : "auto";
  const targetPackageId = parts[2] && parts[2] !== "auto" ? parts[2] : undefined;
  return { adapter, targetPackageId };
}

function sourceIdForRow(row: any): string {
  const sourceKey = row.source_key ? String(row.source_key) : "";
  const parts = sourceKey.split(":");
  if (parts.length === 4 && parts[0] === "website") return "website:" + parts[1] + ":" + parts[3];
  return sourceKey || (String(row.source_type || "m3u_url") === "xtream" ? "xtream:" : "custom:") + String(row.id);
}

// Website adapter settings are encoded in source_key to remain backward-compatible
// with existing installations; the source UUID remains the final component.
function safeStreamUrl(raw: string, allowExtensionless = false): string | null {
  try {
    const u = new URL(raw.trim());
    if (!["http:", "https:"].includes(u.protocol) || u.username || u.password) return null;
    const host = u.hostname.toLowerCase();
    const ipHost = host.replace(/^\[|\]$/g, "");
    if (host === "localhost" || host.endsWith(".localhost") || ipHost === "0.0.0.0" ||
        ipHost === "::" || ipHost === "::1" || /^127\./.test(ipHost) ||
        /^10\./.test(ipHost) || /^192\.168\./.test(ipHost) ||
        /^169\.254\./.test(ipHost) || /^172\.(1[6-9]|2\d|3[01])\./.test(ipHost) ||
        /^f[cd][0-9a-f]{2}:/i.test(ipHost) || /^fe80:/i.test(ipHost) ||
        /^::ffff:(127|10|192\.168|169\.254)\./i.test(ipHost)) return null;
    if (/youtube\.com|youtu\.be|twitch\.tv|facebook\.com|instagram\.com/i.test(host)) return null;
    if (!allowExtensionless && !/\.m3u8?(?:$|\?)|\.mpd(?:$|\?)|\.ts(?:$|\?)/i.test(u.pathname + u.search)) return null;
    if (allowExtensionless && /\.(?:html?|json|xml|jpe?g|png|webp|gif|svg|css|js)$/i.test(u.pathname)) return null;
    u.hash = "";
    return u.toString();
  } catch { return null; }
}

function categoryOf(raw: string, name: string): string {
  const v = (raw + " " + name).toLowerCase();
  if (/\bmbc\b|ام بي سي|إم بي سي/.test(v)) return "MBC";
  if (/\bbein(?:\s*[- ]?\s*sports?)?\b|بي ?إن ?سبورت/.test(v)) return "beIN SPORTS";
  if (/sport|رياض|football|soccer|كرة|الكأس|ssc|sportklub/.test(v)) return "رياضية";
  if (/news|اخبار|إخبار|خبر|العربية|الجزيرة|سكاي نيوز|bbc news|cnn|france 24|euronews/.test(v)) return "إخبارية";
  if (/movie|film|cinema|سينما|أفلام|افلام|قناة فيلم/.test(v)) return "أفلام";
  if (/kids|children|cartoon|animation|طفل|أطفال|اطفال|كرتون|براعم|طيور الجنة/.test(v)) return "أطفال";
  if (/documentary|document|وثائقي|ناشيونال|discovery|history channel|animal planet/.test(v)) return "وثائقية";
  if (/music|موسيقى|اغاني|أغاني|melody|rotana music|mtv music/.test(v)) return "موسيقى";
  if (/relig|islam|quran|قرآن|قران|ديني|كنيسة|church/.test(v)) return "دينية";
  if (/series|drama|مسلسل|دراما|ترفيه|entertainment|comedy/.test(v)) return "ترفيهية";
  return "عامة";
}

function isArabicOrTurkishChannel(entry: {name:string; tvgLanguage:string; tvgCountry:string; groupTitle:string}): boolean {
  const language = normalizeName(entry.tvgLanguage);
  const country = normalizeName(entry.tvgCountry);
  const group = normalizeName(entry.groupTitle);
  const name = normalizeName(entry.name);
  const arabicCountries = new Set(["dz","alg","algeria","bh","bhr","bahrain","km","comoros","dj","djibouti","eg","egy","egypt","iq","irq","iraq","jo","jor","jordan","kw","kwt","kuwait","lb","lbn","lebanon","ly","lby","libya","mr","mauritania","ma","mar","morocco","om","omn","oman","ps","pse","palestine","qa","qat","qatar","sa","sau","saudiarabia","so","somalia","sd","sdn","sudan","sy","syr","syria","tn","tun","tunisia","ye","yem","yemen","ae","are","uae","unitedarabemirates"]);
  const turkishCountries = new Set(["tr","tur","turkey","turkiye","تركيا"]);
  if (/(^|[^a-z])(?:ar|ara|arabic)([^a-z]|$)/i.test(entry.tvgLanguage) ||
      /عربي|العربية|arabic/i.test(entry.tvgLanguage + " " + entry.groupTitle + " " + entry.name) ||
      /[\u0600-\u06FF]/.test(entry.name) || arabicCountries.has(country)) return true;
  if (/(^|[^a-z])(?:tr|tur|turkish)([^a-z]|$)/i.test(entry.tvgLanguage) ||
      /turkce|turkish|turkiye|تركي|تركية/.test(language + " " + group + " " + name) ||
      turkishCountries.has(country)) return true;
  if (/\b(?:trt ?[1-9]|trt ?haber|atv|kanal ?d|show ?tv|star ?tv|tv8|now ?tv|beyaz ?tv|a ?haber|a ?spor|teve ?2|kanal ?7|fox ?turkey)\b/i.test(entry.name) ||
      /[ğüşöçıİ]/.test(entry.name)) return true;
  return false;
}


function isWantedChannel(entry: {name:string; tvgLanguage:string; tvgCountry:string; groupTitle:string}): boolean {
  // Keep Arabic-language/country channels and all sports channels worldwide.
  // Turkish channels are retained as the requested additional language.
  return isArabicOrTurkishChannel(entry) ||
    categoryOf(entry.groupTitle, entry.name) === "رياضية" ||
    categoryOf(entry.groupTitle, entry.name) === "beIN SPORTS";
}

function countryPackageLabel(entry: {name:string; tvgLanguage:string; tvgCountry:string; groupTitle:string}): string {
  const raw = normalizeName(entry.tvgCountry);
  const countries: Record<string,string> = {
    dz:"الجزائر", alg:"الجزائر", algeria:"الجزائر", bh:"البحرين", bhr:"البحرين", bahrain:"البحرين",
    km:"جزر القمر", comoros:"جزر القمر", dj:"جيبوتي", djibouti:"جيبوتي", eg:"مصر", egy:"مصر", egypt:"مصر",
    iq:"العراق", irq:"العراق", iraq:"العراق", jo:"الأردن", jor:"الأردن", jordan:"الأردن", kw:"الكويت", kwt:"الكويت", kuwait:"الكويت",
    lb:"لبنان", lbn:"لبنان", lebanon:"لبنان", ly:"ليبيا", lby:"ليبيا", libya:"ليبيا", mr:"موريتانيا", mauritania:"موريتانيا",
    ma:"المغرب", mar:"المغرب", morocco:"المغرب", om:"عُمان", omn:"عُمان", oman:"عُمان", ps:"فلسطين", pse:"فلسطين", palestine:"فلسطين",
    qa:"قطر", qat:"قطر", qatar:"قطر", sa:"السعودية", sau:"السعودية", saudiarabia:"السعودية", so:"الصومال", somalia:"الصومال",
    sd:"السودان", sdn:"السودان", sudan:"السودان", sy:"سوريا", syr:"سوريا", syria:"سوريا", tn:"تونس", tun:"تونس", tunisia:"تونس",
    ye:"اليمن", yem:"اليمن", yemen:"اليمن", ae:"الإمارات", are:"الإمارات", uae:"الإمارات", unitedarabemirates:"الإمارات",
    tr:"تركيا", tur:"تركيا", turkey:"تركيا", turkiye:"تركيا",
  };
  if (countries[raw]) return countries[raw];
  if (/[\u0600-\u06FF]/.test(entry.name) || /arabic|عربي|العربية/i.test(entry.tvgLanguage + " " + entry.groupTitle)) return "قنوات عربية متنوعة";
  if (/turkish|turkce|تركي|تركية/i.test(entry.tvgLanguage + " " + entry.groupTitle) ||
      /\b(?:trt ?[1-9]|trt ?haber|atv|kanal ?d|show ?tv|star ?tv|tv8|now ?tv|beyaz ?tv|a ?haber|a ?spor|teve ?2|kanal ?7|fox ?turkey)\b/i.test(entry.name) ||
      /[ğüşöçıİ]/.test(entry.name)) return "تركيا";
  return "قنوات عربية متنوعة";
}

function extinfNameSeparator(line: string): number {
  // EXTINF attributes may contain commas inside quoted values (notably User-Agent).
  // Only the first comma outside quotes separates attributes from the channel name.
  let quote = "";
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (quote) {
      if (ch === quote && line[i - 1] !== "\\") quote = "";
      continue;
    }
    if (ch === '"' || ch === "'") {
      quote = ch;
      continue;
    }
    if (ch === ",") return i;
  }
  return -1;
}

function parseM3u(text: string, sourceId: string, sourceName: string) {
  const result: Array<{sourceId:string;sourceName:string;key:string;name:string;nameEn:string;tvgId:string;logo:string;category:string;url:string;position:number;tvgLanguage:string;tvgCountry:string;groupTitle:string;pageUrl?:string;referer?:string;origin?:string}> = [];
  let pending: Record<string,string> | null = null;
  let displayName = "";
  let position = 0;
  for (const raw of text.replace(/^\uFEFF/, "").split(/\r?\n/)) {
    const line = raw.trim();
    if (!line) continue;
    if (line.startsWith("#EXTINF")) {
      const comma = extinfNameSeparator(line);
      const attributes = comma >= 0 ? line.slice(0, comma) : line;
      pending = parseAttrs(attributes);
      displayName = comma >= 0 ? clean(line.slice(comma + 1)) : "";
      continue;
    }
    if (line.startsWith("#")) continue;
    if (!pending) continue;
    const url = safeStreamUrl(line);
    const name = clean(displayName || pending["tvg-name"] || pending["tvg-id"]);
    if (url && name) {
      const tvgId = pending["tvg-id"] || "";
      result.push({
        sourceId,
        sourceName,
        key: canonicalKey(tvgId, name, sourceId),
        name,
        nameEn: name,
        tvgId,
        logo: pending["tvg-logo"] || "",
        category: categoryOf(pending["group-title"] || "", name),
        url,
        position: position++,
        tvgLanguage: pending["tvg-language"] || pending["tvg-language-code"] || "",
        tvgCountry: pending["tvg-country"] || pending["country"] || tvgId.match(/\.([a-z]{2})(?:@[^ ]+)?$/i)?.[1] || (sourceId.startsWith("iptv-org-country-") ? sourceId.slice("iptv-org-country-".length) : ""),
        groupTitle: pending["group-title"] || "",
      });
    }
    pending = null;
    displayName = "";
    if (result.length >= MAX_ENTRIES_PER_SOURCE && !sourceId.startsWith("builtin:")) break;
  }
  // The dedicated worldwide sports list must not silently truncate its channels.
  if (sourceId === "builtin:hacks-tools:sports" || sourceId.startsWith("builtin:dearbulut:")) return result;
  return sourceId === "builtin:free-tv"
    ? result.filter(isWantedChannel).slice(0,MAX_ENTRIES_PER_SOURCE)
    : result.slice(0,MAX_ENTRIES_PER_SOURCE);
}
function isPublicIpAddress(address: string): boolean {
  const value = address.toLowerCase().split("%")[0];
  if (value.includes(":")) {
    // Only globally routable IPv6 unicast addresses are accepted.
    if (value.startsWith("2001:db8:")) return false;
    const first = parseInt(value.split(":")[0] || "0", 16);
    return first >= 0x2000 && first <= 0x3fff;
  }
  const parts = value.split(".").map(Number);
  if (parts.length !== 4 || parts.some(x => !Number.isInteger(x) || x < 0 || x > 255)) return false;
  const [a,b] = parts;
  if (a === 0 || a === 10 || a === 127 || a >= 224) return false;
  if (a === 169 && b === 254) return false;
  if (a === 172 && b >= 16 && b <= 31) return false;
  if (a === 192 && (b === 168 || b === 0)) return false;
  if (a === 100 && b >= 64 && b <= 127) return false;
  if (a === 198 && (b === 18 || b === 19 || b === 51)) return false;
  if (a === 203 && b === 0) return false;
  return true;
}

async function validatePublicPlaylistUrl(url: URL, allowNonStandardPort = false) {
  const host = url.hostname.toLowerCase();
  if (url.protocol !== "https:" || url.username || url.password ||
      (url.port && url.port !== "443" && !allowNonStandardPort) || !host || host === "localhost" ||
      host.endsWith(".localhost") || host.endsWith(".local") ||
      host.endsWith(".internal") || host.endsWith(".test") ||
      host.includes(":") || /^\d{1,3}(?:\.\d{1,3}){3}$/.test(host)) {
    throw new Error("Only public HTTPS playlist URLs are allowed");
  }
  const records: string[] = [];
  try { records.push(...await Deno.resolveDns(host, "A")); } catch {}
  try { records.push(...await Deno.resolveDns(host, "AAAA")); } catch {}
  if (!records.length || records.some(address => !isPublicIpAddress(address))) {
    throw new Error("Playlist host did not resolve exclusively to public IP addresses");
  }
}

async function fetchNumberedHlsChannels(source: PlaylistSource) {
  const template = new URL(source.url);
  const match = template.pathname.match(/^(.*\/UMStream\/)(\d+)(\/index\.m3u8?)$/i);
  if (!match) throw new Error("Numbered HLS URL must use /UMStream/{number}/index.m3u8");
  await validatePublicPlaylistUrl(template);

  const found: Array<{
    sourceId:string;sourceName:string;key:string;name:string;nameEn:string;tvgId:string;
    logo:string;category:string;url:string;position:number;tvgLanguage:string;
    tvgCountry:string;groupTitle:string;
  }> = [];
  const MAX_NUMBER = 100;
  const BATCH_SIZE = 8;
  for (let start = 1; start <= MAX_NUMBER; start += BATCH_SIZE) {
    const numbers = Array.from(
      { length: Math.min(BATCH_SIZE, MAX_NUMBER - start + 1) },
      (_, offset) => start + offset,
    );
    const results = await Promise.all(numbers.map(async (number) => {
      const target = new URL(template.toString());
      target.pathname = match[1] + number + match[3];
      let current = target;
      try {
        let response: Response | null = null;
        for (let hop = 0; hop <= 3; hop++) {
          await validatePublicPlaylistUrl(current);
          response = await fetch(current.toString(), {
            redirect: "manual",
            signal: AbortSignal.timeout(10000),
            headers: {
              "User-Agent": "ShamFlix-TV-Aggregator/1.0",
              "Accept": "application/vnd.apple.mpegurl,application/x-mpegURL,text/plain,*/*",
            },
          });
          if (response.status < 300 || response.status >= 400) break;
          const location = response.headers.get("location");
          if (!location || hop === 3) return null;
          current = new URL(location, current);
        }
        if (!response?.ok) return null;
        const body = await response.text();
        if (new TextEncoder().encode(body).length > 512 * 1024) return null;
        if (!/^\s*#EXTM3U\b/m.test(body) ||
            !/#EXT-X-(?:STREAM-INF|TARGETDURATION|MEDIA-SEQUENCE|PLAYLIST-TYPE)\b/i.test(body)) {
          return null;
        }
        const safeUrl = safeStreamUrl(current.toString());
        if (!safeUrl) return null;
        const name = source.name + " " + number;
        return {
          sourceId: source.id,
          sourceName: source.name,
          key: canonicalKey("", name, source.id),
          name,
          nameEn: name,
          tvgId: "umstream-" + number,
          logo: "",
          category: categoryOf("", name),
          url: safeUrl,
          position: number,
          tvgLanguage: "",
          tvgCountry: "",
          groupTitle: "",
        };
      } catch {
        return null;
      }
    }));
    for (const entry of results) if (entry) found.push(entry);
  }
  if (!found.length) {
    throw new Error("No numbered HLS channels were found in the first 100 numbers");
  }
  return found;
}

async function fetchGistJson(source: PlaylistSource): Promise<ReturnType<typeof parseM3u>> {
  let current = new URL(source.url);
  let response: Response | null = null;
  for (let hop = 0; hop <= 3; hop++) {
    await validatePublicPlaylistUrl(current);
    response = await fetch(current.toString(), {
      redirect: "manual",
      signal: AbortSignal.timeout(45000),
      headers: {
        "User-Agent": "ShamFlix-TV-Aggregator/1.0",
        "Accept": "application/json,text/plain,*/*",
      },
    });
    if (response.status < 300 || response.status >= 400) break;
    const location = response.headers.get("location");
    if (!location || hop === 3) throw new Error(source.id + " returned an invalid or excessive Gist redirect");
    current = new URL(location, current);
  }
  if (!response) throw new Error(source.id + " did not return a Gist response");
  if (!response.ok) throw new Error(source.id + " returned HTTP " + response.status);
  const body = await response.text();
  if (new TextEncoder().encode(body).length > MAX_PLAYLIST_BYTES) {
    throw new Error(source.id + " channel JSON exceeds size limit");
  }
  let parsed: any;
  try { parsed = JSON.parse(body); }
  catch { throw new Error(source.id + " did not return valid channel JSON"); }
  const channels = Array.isArray(parsed) ? parsed :
    Array.isArray(parsed?.channels) ? parsed.channels :
    Array.isArray(parsed?.data) ? parsed.data : [];
  if (!channels.length) throw new Error(source.id + " JSON contains no channel entries");

  const entries: ReturnType<typeof parseM3u> = [];
  for (let position = 0; position < Math.min(channels.length, MAX_ENTRIES_PER_SOURCE); position++) {
    const item = channels[position];
    if (!item || typeof item !== "object") continue;
    const name = clean(item.name || item.title || item["tvg-name"]);
    const rawUrl = clean(item.url || item.stream_url || item.streamUrl || item.link);
    const url = safeStreamUrl(rawUrl, true);
    if (!name || !url) continue;
    const groupTitle = clean(item.category || item.group || item.group_title || item.groupTitle);
    const logo = clean(item.logo || item.logo_url || item.thumbnail || item.image);
    const tvgId = clean(item.id || item.tvg_id || item.tvgId);
    const tvgLanguage = clean(item.language || item.tvg_language || "");
    const tvgCountry = clean(item.country || item.tvg_country || "");
    entries.push({
      sourceId: source.id,
      sourceName: source.name,
      key: canonicalKey(tvgId, name, source.id),
      name,
      nameEn: name,
      tvgId,
      logo,
      category: categoryOf(groupTitle, name),
      url,
      position,
      tvgLanguage,
      tvgCountry,
      groupTitle,
    });
  }
  if (!entries.length) throw new Error(source.id + " contained no supported direct HLS/DASH stream URLs");
  return entries;
}


async function fetchJsonDocument(url: string, sourceId: string): Promise<any> {
  let current = new URL(url);
  let response: Response | null = null;
  for (let hop = 0; hop <= 3; hop++) {
    await validatePublicPlaylistUrl(current);
    response = await fetch(current.toString(), {
      redirect: "manual",
      signal: AbortSignal.timeout(45000),
      headers: { "User-Agent": "ShamFlix-TV-Aggregator/1.0", "Accept": "application/json,*/*" },
    });
    if (response.status < 300 || response.status >= 400) break;
    const location = response.headers.get("location");
    if (!location || hop === 3) throw new Error(sourceId + " returned an invalid or excessive JSON redirect");
    current = new URL(location, current);
  }
  if (!response) throw new Error(sourceId + " did not return a response");
  if (!response.ok) throw new Error(sourceId + " returned HTTP " + response.status);
  const body = await response.text();
  if (new TextEncoder().encode(body).length > MAX_PLAYLIST_BYTES) {
    throw new Error(sourceId + " JSON exceeds size limit");
  }
  try { return JSON.parse(body); }
  catch { throw new Error(sourceId + " did not return valid JSON"); }
}

function makeJsonEntry(source: PlaylistSource, item: any, position: number, country = "", group = ""): ReturnType<typeof parseM3u>[number] | null {
  const name = clean(item?.name || item?.title || item?.["tvg-name"] || item?.channel_name);
  const rawUrl = clean(item?.url || item?.stream_url || item?.streamUrl || item?.link);
  const url = safeStreamUrl(rawUrl, true);
  if (!name || !url) return null;
  const logo = clean(item?.logo || item?.logo_url || item?.thumbnail || item?.image || item?.icon);
  const tvgId = clean(item?.id || item?.epg_id || item?.tvg_id || item?.tvgId);
  const tvgCountry = clean(item?.country || item?.tvg_country || country);
  const groupTitle = clean(item?.group || item?.category || item?.group_title || item?.groupTitle || group);
  const language = clean(item?.language || item?.tvg_language || "");
  return {
    sourceId: source.id, sourceName: source.name,
    key: canonicalKey(tvgId, name, source.id),
    name, nameEn: name, tvgId, logo,
    category: categoryOf(groupTitle, name), url, position,
    tvgLanguage: language, tvgCountry, groupTitle,
  };
}

async function fetchRimuJson(source: PlaylistSource) {
  const parsed = await fetchJsonDocument(source.url, source.id);
  const channels = Array.isArray(parsed) ? parsed :
    Array.isArray(parsed?.channels) ? parsed.channels :
    Array.isArray(parsed?.data) ? parsed.data : [];
  if (!channels.length) throw new Error(source.id + " JSON contains no channel entries");
  const entries: ReturnType<typeof parseM3u> = [];
  for (let i = 0; i < Math.min(channels.length, MAX_ENTRIES_PER_SOURCE); i++) {
    const item = channels[i];
    if (!item || typeof item !== "object") continue;
    const entry = makeJsonEntry(source, {
      ...item,
      group: item.group || item.category || item.group_title,
      url: item.url || item.stream_url || item.streamUrl || item.link,
    }, i);
    if (entry) entries.push(entry);
  }
  if (!entries.length) throw new Error(source.id + " contains no supported direct stream URLs");
  return entries;
}

async function fetchTeleonlineJson(source: PlaylistSource) {
  const parsed = await fetchJsonDocument(source.url, source.id);
  if (!Array.isArray(parsed?.countries)) throw new Error(source.id + " JSON has no countries collection");
  const entries: ReturnType<typeof parseM3u> = [];
  let position = 0;
  for (const country of parsed.countries) {
    const countryName = clean(country?.name || "");
    for (const ambit of Array.isArray(country?.ambits) ? country.ambits : []) {
      const groupName = clean(ambit?.name || "");
      for (const channel of Array.isArray(ambit?.channels) ? ambit.channels : []) {
        const options = Array.isArray(channel?.options) ? channel.options : [];
        for (const option of options) {
          const format = clean(option?.format || "").toLowerCase();
          if (format && !["hls", "dash", "m3u8", "mpd"].includes(format)) continue;
          const entry = makeJsonEntry(source, {
            name: channel?.name,
            url: option?.url,
            logo: channel?.logo,
            id: channel?.epg_id,
            country: countryName,
            group: groupName,
          }, position++, countryName, groupName);
          if (entry) entries.push(entry);
          if (entries.length >= MAX_ENTRIES_PER_SOURCE) break;
        }
        if (entries.length >= MAX_ENTRIES_PER_SOURCE) break;
      }
      if (entries.length >= MAX_ENTRIES_PER_SOURCE) break;
    }
    if (entries.length >= MAX_ENTRIES_PER_SOURCE) break;
  }
  if (!entries.length) throw new Error(source.id + " contains no supported HLS/DASH stream options");
  return entries;
}


async function fetchNexusJson(source: PlaylistSource) {
  const base = new URL(source.url);
  const countryCodes = ["ae","bh","dz","eg","iq","jo","kw","lb","ly","ma","om","ps","qa","sa","sd","sy","tn","tr","ye","so","km","dj","mr"];
  const entries: ReturnType<typeof parseM3u> = [];
  let position = 0;
  for (let i = 0; i < countryCodes.length; i += 4) {
    const batch = countryCodes.slice(i, i + 4);
    const documents = await Promise.all(batch.map(async code => {
      const shard = new URL("/api/v1/by-country/" + code + ".json", base);
      try {
        const data = await fetchJsonDocument(shard.toString(), source.id + ":" + code);
        return Array.isArray(data) ? data : [];
      } catch { return []; }
    }));
    for (let j = 0; j < documents.length; j++) {
      const countryCode = batch[j].toUpperCase();
      for (const channel of documents[j]) {
        const streams = Array.isArray(channel?.streams) ? channel.streams : [];
        for (const stream of streams) {
          const health = clean(stream?.health?.status || stream?.status || "").toLowerCase();
          if (health && !["online","working","healthy"].includes(health)) continue;
          const entry = makeJsonEntry(source, {
            name: channel?.name || channel?.title,
            url: stream?.url || stream?.stream_url,
            logo: channel?.logo,
            id: channel?.id,
            country: channel?.country || countryCode,
            group: Array.isArray(channel?.categories) ? channel.categories.join(" ") : channel?.category,
            language: Array.isArray(channel?.languages) ? channel.languages.join(" ") : channel?.language,
          }, position++, countryCode);
          if (entry) entries.push(entry);
          if (entries.length >= MAX_ENTRIES_PER_SOURCE) break;
        }
        if (entries.length >= MAX_ENTRIES_PER_SOURCE) break;
      }
      if (entries.length >= MAX_ENTRIES_PER_SOURCE) break;
    }
    if (entries.length >= MAX_ENTRIES_PER_SOURCE) break;
  }
  if (!entries.length) throw new Error(source.id + " returned no usable streams from Arabic/Turkish country shards");
  return entries;
}

async function fetchIptvOrgJson(source: PlaylistSource) {
  const streamsUrl = new URL(source.url);
  const channelsUrl = new URL("channels.json", streamsUrl);
  const [channelsData, streamsData] = await Promise.all([
    fetchJsonDocument(channelsUrl.toString(), source.id + ":channels"),
    fetchJsonDocument(streamsUrl.toString(), source.id + ":streams"),
  ]);
  if (!Array.isArray(channelsData) || !Array.isArray(streamsData)) {
    throw new Error(source.id + " expected channels.json and streams.json arrays");
  }
  const channelMap = new Map<string, any>();
  for (const channel of channelsData) if (channel?.id) channelMap.set(String(channel.id), channel);
  const arabicCountryCodes = new Set(["AE","BH","DZ","EG","IQ","JO","KM","KW","LB","LY","MA","MR","OM","PS","QA","SA","SD","SO","SY","TN","YE","TR"]);
  const entries: ReturnType<typeof parseM3u> = [];
  for (const stream of streamsData) {
    const channel = stream?.channel ? channelMap.get(String(stream.channel)) : null;
    if (!channel) continue;
    const country = clean(channel.country || "");
    const name = clean(stream.title || channel.name || "");
    if (!arabicCountryCodes.has(country.toUpperCase()) && !/[\u0600-\u06FF]/.test(name) && !/sport|football|soccer/i.test((Array.isArray(channel.categories)?channel.categories:[]).join(" ") + " " + name)) continue;
    const entry = makeJsonEntry(source, {
      name,
      url: stream.url,
      id: stream.channel,
      logo: "",
      country,
      group: Array.isArray(channel.categories) ? channel.categories.join(" ") : "",
    }, entries.length, country);
    if (!entry) continue;
    if (stream.referrer) entry.referer = clean(stream.referrer);
    if (stream.referrer) {
      try { entry.origin = new URL(stream.referrer).origin; } catch {}
    }
    entries.push(entry);
    if (entries.length >= MAX_ENTRIES_PER_SOURCE) break;
  }
  if (!entries.length) throw new Error(source.id + " returned no Arabic/Turkish streams");
  return entries;
}

async function fetchFamelackJson(source: PlaylistSource) {
  const raw = await fetchJsonDocument(source.url,source.id);
  if (!Array.isArray(raw)) throw new Error("Famelack public dataset is not an array");
  const entries: ReturnType<typeof parseM3u> = [];
  for (const channel of raw) {
    if (!channel || !Array.isArray(channel.sources?.streams)) continue;
    for (const url of channel.sources.streams) {
      if (typeof url !== "string") continue;
      const entry = makeJsonEntry(source, {
        name:channel.name, url, id:channel.nanoid, country:channel.country,
        language:Array.isArray(channel.languages)?channel.languages.join(" "):channel.language,
        group:Array.isArray(channel.categories)?channel.categories.join(" "):channel.category,
        logo:channel.logo,
      },entries.length);
      if (entry && isWantedChannel(entry)) entries.push(entry);
      if (entries.length >= MAX_ENTRIES_PER_SOURCE) return entries;
    }
  }
  if (!entries.length) throw new Error("Famelack has no matching direct streams");
  return entries;
}

async function fetchPlaylist(source: PlaylistSource, db: any, bundleMember = false): Promise<ReturnType<typeof parseM3u>> {
  if (!bundleMember && source.id === "builtin:famelack") return fetchFamelackJson(source);
  if (!bundleMember && source.id === "builtin:iptv-org") return fetchIptvOrgJson(source);
  if (!bundleMember && source.id === "builtin:freecasthub") {
    const files = ["news.m3u","sports.m3u","weather.m3u","education.m3u"];
    const parts = await Promise.all(files.map(file=>fetchPlaylist({...source,url:new URL(file,source.url).toString()},db,true)));
    return parts.flat().filter(isWantedChannel).map((entry,position)=>({...entry,position})).slice(0,MAX_ENTRIES_PER_SOURCE);
  }
  if (!bundleMember && source.id === "builtin:tvatlas-upstream") {
    // TVAtlas explicitly uses these two upstream projects; not a separate feed.
    const parts = await Promise.all([
      fetchFamelackJson({...source,url:"https://raw.githubusercontent.com/famelack/famelack-data/main/tv/categories/all.json"}),
      fetchIptvOrgJson({...source,url:"https://iptv-org.github.io/api/streams.json"}),
    ]);
    return [...new Map(parts.flat().map(entry=>[entry.key+"|"+entry.url,entry])).values()].slice(0,MAX_ENTRIES_PER_SOURCE);
  }
  if (/\/UMStream\/\d+\/index\.m3u8?$/i.test(new URL(source.url).pathname)) {
    return await fetchNumberedHlsChannels(source);
  }
  if (source.sourceType === "website") {
    if (source.websiteAdapter === "gist") return await fetchGistJson(source);
    if (source.websiteAdapter === "rimu") return await fetchRimuJson(source);
    if (source.websiteAdapter === "teleonline") return await fetchTeleonlineJson(source);
    if (source.websiteAdapter === "nexus") return await fetchNexusJson(source);
    if (source.websiteAdapter === "iptvorg") return await fetchIptvOrgJson(source);
    return source.websiteAdapter === "aloula"
      ? await fetchAloulaWebsite(source)
      : await fetchGenericWebsite(source);
  }
  if (source.sourceType === "m3u_file") {
    if (!source.storagePath) throw new Error(source.id + " has no uploaded playlist file");
    const { data, error } = await db.storage.from("tv-source-playlists").download(source.storagePath);
    if (error || !data) throw new Error(source.id + " playlist file could not be read");
    if (data.size > MAX_PLAYLIST_BYTES) throw new Error(source.id + " playlist exceeds size limit");
    const body = await data.text();
    if (!body.trimStart().startsWith("#EXTM3U")) throw new Error(source.id + " uploaded file is not a valid M3U playlist");
    const entries = parseM3u(body, source.id, source.name);
    if (!entries.length) throw new Error(source.id + " contained no supported direct HLS/DASH streams");
    return entries;
  }
  let current = new URL(source.url);
  let response: Response | null = null;
  for (let hop = 0; hop <= 3; hop++) {
    await validatePublicPlaylistUrl(current, source.sourceType === "xtream");
    response = await fetch(current.toString(), {
      redirect: "manual",
      signal: AbortSignal.timeout(45000),
      headers: { "User-Agent": "ShamFlix-TV-Aggregator/1.0", "Accept": "text/plain,*/*" },
    });
    if (response.status < 300 || response.status >= 400) break;
    const location = response.headers.get("location");
    if (!location || hop === 3) throw new Error(source.id + " returned an invalid or excessive redirect");
    current = new URL(location, current);
  }
  if (!response) throw new Error(source.id + " did not return a response");
  if (!response.ok) throw new Error(source.id + " returned HTTP " + response.status);
  const body = await response.text();
  if (new TextEncoder().encode(body).length > MAX_PLAYLIST_BYTES) throw new Error(source.id + " playlist exceeds size limit");
  if (!body.trimStart().startsWith("#EXTM3U")) throw new Error(source.id + " returned an invalid M3U playlist");
  const entries = parseM3u(body, source.id, source.name);
  if (!entries.length) throw new Error(source.id + " contained no supported direct HLS/DASH streams");
  return entries;
}

function collectAloulaImageUrls(...roots: any[]): string[] {
  const found: string[] = [];
  const seen = new Set<any>();
  const imageKey = /logo|image|thumbnail|poster|icon|picture|artwork|avatar|cover/i;
  const visit = (value: any, key = "", depth = 0, inheritedImageContext = false) => {
    if (value == null || depth > 7) return;
    const isImageContext = inheritedImageContext || imageKey.test(key);
    if (typeof value === "string") {
      const raw = value.trim();
      if (isImageContext && (/^https?:\/\//i.test(raw) || /^\/(?!\/)/.test(raw) || /^\.\.?\//.test(raw))) found.push(raw);
      return;
    }
    if (typeof value !== "object" || seen.has(value)) return;
    seen.add(value);
    if (Array.isArray(value)) {
      for (const item of value) visit(item, key, depth + 1, isImageContext);
      return;
    }
    for (const [childKey, childValue] of Object.entries(value)) {
      visit(childValue, childKey, depth + 1, isImageContext);
    }
  };
  for (const root of roots) visit(root);
  return [...new Set(found)];
}

async function fetchAloulaChannelLogo(channel: any, channelId: unknown): Promise<string> {
  const slug = clean(channel?.url || "").replace(/^\/+|\/+$/g, "");
  if (!slug || !/^[a-z0-9-]+$/i.test(slug)) return "";
  try {
    // The public Aloula channel API exposes stream metadata but not channel artwork.
    // Its official channel page contains the image metadata used by the website.
    const pageUrl = new URL(
      "/en/channel/" + encodeURIComponent(String(channelId)) + "/" + encodeURIComponent(slug),
      "https://aloula.sba.sa",
    );
    const { finalUrl, body } = await fetchWebsitePage(pageUrl.toString());
    const candidates: string[] = [];
    for (const match of body.matchAll(/<meta\b[^>]*>/gi)) {
      const attrs = parseAttrs(match[0]);
      const key = String(attrs.property || attrs.name || "").toLowerCase();
      if (["og:image", "og:image:url", "twitter:image", "twitter:image:src"].includes(key) && attrs.content) {
        candidates.push(attrs.content);
      }
    }
    for (const match of body.matchAll(/<link\b[^>]*>/gi)) {
      const attrs = parseAttrs(match[0]);
      if (String(attrs.rel || "").toLowerCase().split(/\s+/).includes("image_src") && attrs.href) {
        candidates.push(attrs.href);
      }
    }
    for (const match of body.matchAll(/<img\b[^>]*>/gi)) {
      const attrs = parseAttrs(match[0]);
      const hint = (attrs.alt || "") + " " + (attrs.class || "") + " " + (attrs.id || "");
      if (/logo|channel|قناة|sbc|saudia|sports|quran|radio/i.test(hint)) {
        candidates.push(attrs.src || attrs["data-src"] || attrs["data-original"] || attrs["data-lazy-src"] || "");
        const srcset = attrs.srcset || attrs["data-srcset"] || "";
        if (srcset) candidates.push(srcset.split(",")[0].trim().split(/\s+/)[0]);
      }
    }
    // Also inspect image URLs embedded in the page's hydration JSON.
    for (const match of body.matchAll(/["'](?:logo|logo_url|image|image_url|thumbnail|thumbnail_url|channel_logo)["']\s*:\s*["']([^"']+)["']/gi)) {
      candidates.push(match[1]);
    }
    for (const rawValue of candidates) {
      const raw = decodeWebsiteText(rawValue);
      if (!raw || raw.startsWith("data:")) continue;
      try {
        const imageUrl = new URL(raw, finalUrl);
        if (imageUrl.protocol === "https:" && !imageUrl.username && !imageUrl.password) {
          await validatePublicPlaylistUrl(imageUrl);
          return imageUrl.toString();
        }
      } catch {}
    }
  } catch {
    // Missing artwork must not prevent an otherwise valid live channel from syncing.
  }
  return "";
}

async function fetchWebsitePage(url: string): Promise<{ finalUrl: URL; body: string }> {
  let current = new URL(url);
  let response: Response | null = null;
  for (let hop = 0; hop <= 3; hop++) {
    await validatePublicPlaylistUrl(current);
    response = await fetch(current.toString(), {
      redirect: "manual",
      signal: AbortSignal.timeout(20000),
      headers: {
        "User-Agent": "Mozilla/5.0 (compatible; ShamFlix-TV-Sync/1.0)",
        "Accept": "text/html,application/xhtml+xml,application/json,*/*",
      },
    });
    if (response.status < 300 || response.status >= 400) break;
    const location = response.headers.get("location");
    if (!location || hop === 3) throw new Error("Website returned an invalid or excessive redirect");
    current = new URL(location, current);
  }
  if (!response) throw new Error("Website did not return a response");
  if (!response.ok) throw new Error("Website returned HTTP " + response.status);
  const body = await response.text();
  if (new TextEncoder().encode(body).length > 4 * 1024 * 1024) {
    throw new Error("Website page exceeds the 4 MB safety limit");
  }
  return { finalUrl: current, body };
}

function decodeWebsiteText(value: string): string {
  return clean(value)
    .replace(/\\\//g, "/")
    .replace(/\\u0026/gi, "&")
    .replace(/\\u003d/gi, "=")
    .replace(/&amp;/gi, "&");
}

async function fetchGenericWebsite(source: PlaylistSource) {
  const sourceUri = new URL(source.url);
  if (/\.(?:m3u8?|mpd)$/i.test(sourceUri.pathname)) {
    throw new Error("This is a playlist URL, not a website page; add it as an M3U source");
  }

  // Crawl only public pages on the exact source host. This discovers channel
  // landing pages automatically without asking an admin to open them one by one.
  const visited = new Set<string>();
  const queue: Array<{url:string; hintedName:string; hintedLogo:string}> = [
    {url: source.url, hintedName: "", hintedLogo: ""},
  ];
  const channelStreams = new Map<string, {
    pageUrl:string; name:string; logo:string; streams:Set<string>;
  }>();
  const MAX_PAGES = 30;
  const MAX_LINKS_PER_PAGE = 80;
  const MAX_STREAMS_PER_CHANNEL = 12;

  const safePageUrl = (raw: string, base: URL): string | null => {
    try {
      const u = new URL(raw, base);
      if (u.protocol !== "https:" || u.hostname.toLowerCase() !== sourceUri.hostname.toLowerCase() ||
          u.username || u.password || /\.(?:m3u8?|mpd|mp4|ts)$/i.test(u.pathname)) return null;
      u.hash = "";
      // Avoid crawling logout, account, search and unbounded query variants.
      if (/(?:logout|log-out|signout|login|signin|register|account|profile|search|api|wp-admin)/i.test(u.pathname)) return null;
      u.search = "";
      return u.toString();
    } catch { return null; }
  };

  const stripHtml = (value: string) => decodeWebsiteText(value.replace(/<[^>]*>/g, " "))
    .replace(/[\u0000-\u001f]/g, " ").slice(0, 100);

  while (queue.length && visited.size < MAX_PAGES) {
    const item = queue.shift()!;
    const normalized = safePageUrl(item.url, sourceUri);
    if (!normalized || visited.has(normalized)) continue;
    visited.add(normalized);

    let page: {finalUrl:URL;body:string};
    try { page = await fetchWebsitePage(normalized); } catch { continue; }
    const body = page.body;
    const titleMatch = body.match(/<title[^>]*>([\s\S]*?)<\/title>/i) ||
      body.match(/property=["']og:title["'][^>]*content=["']([^"']+)/i);
    const title = item.hintedName || (titleMatch ? stripHtml(titleMatch[1]) : source.name);
    const logoMatch = body.match(/<meta[^>]+(?:property|name)=["'](?:og:image|twitter:image)["'][^>]+content=["']([^"']+)["']/i) ||
      body.match(/<meta[^>]+content=["']([^"']+)["'][^>]+(?:property|name)=["'](?:og:image|twitter:image)["']/i);
    let logo = item.hintedLogo || "";
    if (!logo && logoMatch) {
      try {
        const candidate = new URL(decodeWebsiteText(logoMatch[1]), page.finalUrl);
        if (candidate.protocol === "https:" && candidate.hostname.toLowerCase() === sourceUri.hostname.toLowerCase()) logo = candidate.toString();
      } catch {}
    }

    const candidates = new Set<string>();
    const patterns = [
      /(?:href|src|data-src|data-hls|data-stream|content)=["']([^"']+)["']/gi,
      /https?:\/\/[^"'\s<>\\]+/gi,
    ];
    for (const pattern of patterns) {
      for (const match of body.matchAll(pattern)) {
        const raw = decodeWebsiteText(match[1] ?? match[0]).replace(/[),;\]}]+$/g, "");
        try {
          const resolved = new URL(raw, page.finalUrl);
          const safe = safeStreamUrl(resolved.toString());
          if (safe && /\.(?:m3u8|mpd)$/i.test(new URL(safe).pathname)) candidates.add(safe);
        } catch {}
        if (candidates.size >= MAX_STREAMS_PER_CHANNEL) break;
      }
      if (candidates.size >= MAX_STREAMS_PER_CHANNEL) break;
    }

    if (candidates.size) {
      const channelName = stripHtml(title).replace(/\s*[|•-]\s*.+$/, "").trim() || source.name;
      const key = canonicalKey("", channelName, source.id);
      const current = channelStreams.get(key) || {
        pageUrl: page.finalUrl.toString(), name: channelName, logo, streams: new Set<string>(),
      };
      if (!current.logo && logo) current.logo = logo;
      for (const stream of candidates) {
        try {
          await validatePublicPlaylistUrl(new URL(stream));
          current.streams.add(stream);
        } catch {}
      }
      channelStreams.set(key, current);
    }

    // Discover linked channel pages from semantic navigation/card links.
    // Only same-host HTML pages are queued; arbitrary third-party URLs are ignored.
    const linkPattern = /<a\b([^>]*?)href=["']([^"']+)["']([^>]*)>([\s\S]*?)<\/a>/gi;
    let links = 0;
    for (const match of body.matchAll(linkPattern)) {
      if (links >= MAX_LINKS_PER_PAGE || queue.length + visited.size >= MAX_PAGES * 3) break;
      const href = match[2];
      const attrs = match[1] + " " + match[3];
      const linkText = stripHtml(match[4] || attrs.match(/(?:title|aria-label)=["']([^"']+)/i)?.[1] || "");
      const image = match[4].match(/<img\b[^>]*(?:src|data-src)=["']([^"']+)["']/i)?.[1] || "";
      const resolved = safePageUrl(href, page.finalUrl);
      if (!resolved || visited.has(resolved) || queue.some(x => x.url === resolved)) continue;
      // Favor links that look like channel/live pages and avoid generic site chrome.
      const signal = /live|channel|tv|watch|قناة|مباشر|البث|القنوات/i.test(href + " " + linkText + " " + attrs);
      if (!signal && links > 12) continue;
      let hintedLogo = "";
      if (image) {
        try {
          const imageUrl = new URL(decodeWebsiteText(image), page.finalUrl);
          if (imageUrl.protocol === "https:" && imageUrl.hostname.toLowerCase() === sourceUri.hostname.toLowerCase()) hintedLogo = imageUrl.toString();
        } catch {}
      }
      queue.push({url:resolved, hintedName:linkText, hintedLogo});
      links++;
    }
  }

  const entries: ReturnType<typeof parseM3u> = [];
  let position = 0;
  for (const channel of channelStreams.values()) {
    for (const streamUrl of channel.streams) {
      entries.push({
        sourceId: source.id,
        sourceName: source.name,
        key: canonicalKey("", channel.name, source.id),
        name: channel.name,
        nameEn: channel.name,
        tvgId: "",
        logo: channel.logo,
        category: categoryOf("", channel.name),
        url: streamUrl,
        position: position++,
        tvgLanguage: "",
        tvgCountry: "",
        groupTitle: "",
        pageUrl: channel.pageUrl,
        referer: channel.pageUrl,
        origin: new URL(channel.pageUrl).origin,
      });
    }
  }
  if (!entries.length) {
    throw new Error("No public channel pages with direct HLS/DASH streams were discovered on this website");
  }
  return entries;
}

async function fetchAloulaWebsite(source: PlaylistSource) {
  const pageUrl = new URL(source.url);
  if (!/(^|\.)aloula\.(?:sba\.sa|sa)$/i.test(pageUrl.hostname) ||
      !(pageUrl.pathname === "/" || pageUrl.pathname === "" ||
        /^\/(?:[a-z]{2}\/)?live\/?$/i.test(pageUrl.pathname) ||
        /^\/(?:[a-z]{2}\/)?live\/[^/]+\/?$/i.test(pageUrl.pathname))) {
    throw new Error("Aloula adapter accepts the official website root or official live-channel pages");
  }
  const slugMatch = pageUrl.pathname.match(/\/(?:[a-z]{2}\/)?live\/([^/]+)\/?$/i);
  const requestedSlug = slugMatch?.[1] || "";
  const apiUrl = new URL("https://aloula.faulio.com/api/v1/channels");
  await validatePublicPlaylistUrl(apiUrl);
  const headers = {
    "User-Agent": "Mozilla/5.0 (compatible; ShamFlix-TV-Sync/1.0)",
    "Origin": "https://www.aloula.sa",
    "Referer": "https://www.aloula.sa/",
    "Accept": "application/json",
  };
  const channelResponse = await fetch(apiUrl, { headers, signal: AbortSignal.timeout(20000) });
  if (!channelResponse.ok) throw new Error("Aloula channel API returned HTTP " + channelResponse.status);
  const channelPayload = await channelResponse.json();
  const channelRows = Array.isArray(channelPayload) ? channelPayload
    : Array.isArray(channelPayload?.channels) ? channelPayload.channels
    : Array.isArray(channelPayload?.data) ? channelPayload.data : [];
  if (!channelRows.length) throw new Error("Aloula channel API response format changed");
  const liveChannels = channelRows.filter((row: any) =>
    [true, 1, "1", "true"].includes(row?.has_live) &&
    (!requestedSlug || String(row?.url || "").replace(/\/+$/, "") === requestedSlug));
  if (!liveChannels.length) {
    throw new Error(requestedSlug
      ? "Aloula channel was not found or is not currently live"
      : "Aloula API returned no currently live channels");
  }

  const entries = await Promise.all(liveChannels.map(async (channel: any, position: number) => {
    try {
      // Always ask the official player endpoint for a current signed URL.
      // The catalogue's embedded streams.hls value can be stale by playback time.
      const channelId = channel?.id ?? channel?.channel_id;
      if (channelId == null || String(channelId).trim().length === 0) return null;
      const playerUrl = new URL(
        "https://aloula.faulio.com/api/v1.1/channels/" + encodeURIComponent(String(channelId)) + "/player",
      );
      await validatePublicPlaylistUrl(playerUrl);
      const playerResponse = await fetch(playerUrl, { headers, signal: AbortSignal.timeout(20000) });
      if (!playerResponse.ok) return null;
      const playerData = await playerResponse.json();
      const streamUrl = typeof playerData?.streams?.hls === "string" ? playerData.streams.hls
        : typeof playerData?.data?.streams?.hls === "string" ? playerData.data.streams.hls
        : typeof playerData?.settings?.protocols?.hls === "string" ? playerData.settings.protocols.hls : "";
      const safeUrl = safeStreamUrl(streamUrl);
      if (!safeUrl) return null;
      await validatePublicPlaylistUrl(new URL(safeUrl));
      const title = clean(channel.title || channel.name || source.name).slice(0, 100);
      if (!title) return null;
      // Walk nested channel/player payloads because Aloula's image fields vary by channel.
      const imageCandidates = collectAloulaImageUrls(channel, playerData);
      let logoFromApi = "";
      for (const raw of imageCandidates) {
        try {
          const imageUrl = new URL(raw, "https://www.aloula.sa/");
          if (imageUrl.protocol !== "https:" || imageUrl.username || imageUrl.password) continue;
          await validatePublicPlaylistUrl(imageUrl);
          logoFromApi = imageUrl.toString();
          break;
        } catch {}
      }
      const logo = logoFromApi || await fetchAloulaChannelLogo(channel, channelId);
      return {
        sourceId: source.id,
        sourceName: source.name,
        key: canonicalKey("", title, source.id),
        name: title,
        nameEn: title,
        tvgId: String(channel.id || ""),
        logo,
        category: categoryOf("قنوات سعودية", title),
        url: safeUrl,
        position,
        tvgLanguage: "Arabic",
        tvgCountry: "sa",
        groupTitle: "قنوات سعودية",
      };
    } catch {
      // A single unavailable channel must not fail the entire Aloula catalogue.
      return null;
    }
  }));
  const supportedEntries = entries.filter((entry): entry is NonNullable<typeof entry> => entry !== null);
  if (!supportedEntries.length) {
    throw new Error("Aloula returned no supported public HLS streams for its live channels");
  }
  return supportedEntries.slice(0, MAX_ENTRIES_PER_SOURCE);
}
async function hash(value: string): Promise<string> {
  const bytes = new TextEncoder().encode(value);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(digest)].map(x => x.toString(16).padStart(2, "0")).join("").slice(0, 24);
}

function arabicAlias(name: string): string | null {
  const n = normalizeName(name);
  const beinNumber = n.match(/^(?:بينسبورت|بيانسبورت|بينسبورتس|بيانسبورتس)(\d+)$/);
  if (beinNumber) return "beIN SPORTS " + beinNumber[1];
  const known: Record<string,string> = {
    aljazeera: "الجزيرة الإخبارية", aljazeeraenglish: "الجزيرة الإنجليزية",
    aljazeeraarabic: "الجزيرة الإخبارية", "الجزيرهالاخباريه": "الجزيرة الإخبارية",
    "قناهالجزيره": "الجزيرة الإخبارية", "الجزيره": "الجزيرة الإخبارية",
    alarabiya: "العربية", alhadath: "الحدث",
    skynewsarabia: "سكاي نيوز عربية", bbcnewsarabic: "بي بي سي عربي",
    alhurra: "الحرة", almayadeen: "الميادين",
    rtarabic: "روسيا اليوم عربي", france24arabic: "فرانس 24 عربي",
    euronewsarabic: "يورونيوز عربي", trtarabi: "تي آر تي عربي",
    alikhbaria: "الإخبارية السورية", syria: "سوريا",
  };
  return known[n] || null;
}

async function verifySecret(db: any, token: string) {
  const { data, error } = await db.rpc("verify_tv_channels_cron_secret", { candidate_secret: token });
  return !error && data === true;
}


// Resolve all source labels against the owner's packages before creating automatic packages.
const builtinPackageAliases: Record<string,string[]> = {
  "beIN SPORTS": [
    "BEIN SPORTS"
  ],
  "MBC": [
    "MBC"
  ],
  "رياضية": [
    "ARABIC SPORTS",
    "رياضة عربية"
  ],
  "قنوات رياضية عالمية": [
    "WORLDWIDE SPORTS",
    "GLOBAL SPORTS"
  ],
  "إخبارية": [
    "NEWS",
    "الاخبارية",
    "إخبارية"
  ],
  "أطفال": [
    "اطفال",
    "أطفال",
    "KIDS"
  ],
  "وثائقية": [
    "DOCUMENTARY",
    "وثائقية"
  ],
  "دينية": [
    "ISLAMIC",
    "اسلامية",
    "دينية"
  ],
  "سوريا": [
    "SYRIA"
  ],
  "لبنان": [
    "LEBANON"
  ],
  "مصر": [
    "EGYPT"
  ],
  "الأردن": [
    "JORDAN"
  ],
  "فلسطين": [
    "PALESTINE"
  ],
  "الكويت": [
    "AL KUWAIT",
    "KUWAIT"
  ],
  "البحرين": [
    "AL BAHRAIN",
    "BAHRAIN"
  ],
  "قطر": [
    "QATAR"
  ],
  "السعودية": [
    "SAUDI ARABIA"
  ],
  "الإمارات": [
    "AL EMIRATES",
    "UAE",
    "UNITED ARAB EMIRATES"
  ],
  "عُمان": [
    "OMAN"
  ],
  "العراق": [
    "IRAQ"
  ],
  "المغرب": [
    "MOROCCO"
  ],
  "الجزائر": [
    "ALGERIA"
  ],
  "تونس": [
    "TUNISIA"
  ],
  "ليبيا": [
    "LIBYA"
  ],
  "اليمن": [
    "YEMEN"
  ],
  "السودان": [
    "SUDAN"
  ],
  "الصومال": [
    "SOMALIA"
  ],
  "موريتانيا": [
    "MAURITANIA"
  ],
  "قنوات عربية متنوعة": [
    "ARABIC CHANNELS"
  ],
  "قنوات تركية": [
    "تركيا",
    "TURKEY",
    "TURKISH CHANNELS"
  ],
  "أفلام": [
    "MOVIES",
    "أفلام"
  ],
  "موسيقى": [
    "MUSIC"
  ],
  "ترفيهية": [
    "ENTERTAINMENT"
  ],
  "عامة": [
    "GENERAL"
  ]
};
function packageLabelName(label: string): string {
  if (label === "تركيا") return "قنوات تركية";
  return label;
}
function resolveExistingChannelPackage(label: string, packages: any[]): any | undefined {
  label = packageLabelName(label);
  const direct = new Set([label,...(builtinPackageAliases[label] || [])].map(normalizeName));
  const automatic = new Set([label,...(builtinPackageAliases[label] || [])].map(n=>normalizeName("قنوات تلقائية — " + n)));
  return packages.find(p=>!p.tv_source_managed && direct.has(normalizeName(p.name))) ||
    packages.find(p=>direct.has(normalizeName(p.name))) ||
    packages.find(p=>p.tv_source_managed && automatic.has(normalizeName(p.name)));
}

function countriesOrder(label: string): number {
  const order = ["السعودية","الإمارات","مصر","قطر","الكويت","البحرين","عُمان","اليمن","العراق","سوريا","لبنان","الأردن","فلسطين","المغرب","الجزائر","تونس","ليبيا","السودان","موريتانيا","الصومال","جيبوتي","جزر القمر","تركيا","قنوات عربية متنوعة"];
  const index = order.indexOf(label);
  return index < 0 ? 100 : 40 + index;
}


async function verifyAdminBearer(db: any, req: Request): Promise<boolean> {
  const authorization = req.headers.get("authorization") || "";
  const match = authorization.match(/^Bearer\s+(.+)$/i);
  if (!match) return false;
  const { data, error } = await db.auth.getUser(match[1]);
  if (error || !data?.user) return false;
  const user = data.user as any;
  return user.id === "dda16adb-3b6e-4244-a028-83df88b7801d" ||
    ["admin","manager"].includes(String(user.app_metadata?.role || ""));
}


async function getBuiltinImportEnabled(db: any): Promise<boolean> {
  const { data, error } = await db.from("tv_source_global_settings")
    .select("built_in_import_enabled").eq("id", "global").maybeSingle();
  if (error) throw new Error("Built-in TV setting lookup: " + JSON.stringify(error));
  return data?.built_in_import_enabled !== false;
}

async function cleanupPausedBuiltinSources(db: any) {
  const {data,error} = await db.rpc("sham_cleanup_paused_builtin_tv_sources");
  if (error) throw new Error("Paused built-in source cleanup: " + JSON.stringify(error));
  return data || {deleted_servers:0,deleted_channels:0,deleted_packages:0};
}

async function deleteEmptyAutomaticChannelPackages(db: any) {
  const { data: packages, error: packageError } = await db.from("content_packages")
    .select("id").eq("content_type", "channel").eq("tv_source_managed", true);
  if (packageError) throw new Error("automatic package cleanup lookup: " + JSON.stringify(packageError));

  const packageIds = (packages || []).map((row: any) => String(row.id));
  if (!packageIds.length) return { checked: 0, deleted: 0 };

  // Consider every membership type before deleting a package. This protects any
  // package that still contains content, even if its type metadata is unexpected.
  const nonEmptyPackageIds = new Set<string>();
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await db.from("content_package_items")
      .select("package_id").in("package_id", packageIds)
      .order("package_id").range(offset, offset + 999);
    if (error) throw new Error("automatic package contents lookup: " + JSON.stringify(error));
    for (const item of data || []) nonEmptyPackageIds.add(String(item.package_id));
    if (!data || data.length < 1000) break;
  }

  const emptyPackageIds = packageIds.filter((id: string) => !nonEmptyPackageIds.has(id));
  for (let i = 0; i < emptyPackageIds.length; i += 500) {
    const { error } = await db.from("content_packages").delete().in("id", emptyPackageIds.slice(i, i + 500));
    if (error) throw new Error("empty automatic package deletion: " + JSON.stringify(error));
  }
  return { checked: packageIds.length, deleted: emptyPackageIds.length };
}

async function mergeDuplicateImportedChannels(db: any, rows: any[]) {
  const groups = new Map<string, any[]>();
  for (const row of rows) {
    const key = canonicalKey("", String(row.name_en || row.name || ""), "");
    if (!key || key === "name:") continue;
    const group = groups.get(key) || [];
    group.push(row);
    groups.set(key, group);
  }

  const mergedIds = new Set<string>();
  let mergedChannels = 0;
  for (const group of groups.values()) {
    if (group.length < 2) continue;
    group.sort((a, b) =>
      Number(b.is_published === true) - Number(a.is_published === true) ||
      String(a.id).localeCompare(String(b.id))
    );
    const survivor = group[0];
    const aliases = new Set<string>(Array.isArray(survivor.aliases) ? survivor.aliases.map(String) : []);
    for (const duplicate of group.slice(1)) {
      if (String(duplicate.id) === String(survivor.id)) continue;

      const duplicateNames = [duplicate.name, duplicate.name_en]
        .map((x: unknown) => clean(x))
        .filter((x: string) => x && x !== survivor.name && x !== survivor.name_en);
      for (const name of duplicateNames) aliases.add(name);
      if (Array.isArray(duplicate.aliases)) {
        for (const alias of duplicate.aliases) {
          const value = clean(alias);
          if (value) aliases.add(value);
        }
      }

      const { error: serverError } = await db.from("playback_servers")
        .update({ channel_id: survivor.id }).eq("channel_id", duplicate.id);
      if (serverError) throw new Error("duplicate channel server merge: " + JSON.stringify(serverError));

      const { data: memberships, error: membershipError } = await db.from("content_package_items")
        .select("id,package_id")
        .eq("content_type", "channel")
        .eq("content_id", duplicate.id);
      if (membershipError) throw new Error("duplicate channel package lookup: " + JSON.stringify(membershipError));
      if (memberships?.length) {
        const moved = memberships.map((item: any) => ({
          package_id: item.package_id,
          content_type: "channel",
          content_id: survivor.id,
        }));
        const { error: moveError } = await db.from("content_package_items")
          .upsert(moved, { onConflict: "package_id,content_type,content_id", ignoreDuplicates: true });
        if (moveError) throw new Error("duplicate channel package merge: " + JSON.stringify(moveError));
        const { error: deleteMembershipError } = await db.from("content_package_items")
          .delete().in("id", memberships.map((item: any) => item.id));
        if (deleteMembershipError) throw new Error("duplicate channel old package cleanup: " + JSON.stringify(deleteMembershipError));
      }

      // Release the old non-canonical unique key so the next sync can upsert
      // the canonical channel key without colliding with the hidden duplicate.
      const { error: hideError } = await db.from("channels")
        .update({ is_published: false, external_source_key: null }).eq("id", duplicate.id);
      if (hideError) throw new Error("duplicate channel hide: " + JSON.stringify(hideError));
      mergedIds.add(String(duplicate.id));
      mergedChannels++;
    }

    // All duplicate rows have released their legacy keys; now assign the
    // canonical key to the surviving channel without violating the unique index.
    const canonicalExternalKey = canonicalKey("", String(survivor.name_en || survivor.name || ""), "");
    if (survivor.external_source_key !== canonicalExternalKey) {
      const { error: survivorKeyError } = await db.from("channels")
        .update({ external_source_key: canonicalExternalKey }).eq("id", survivor.id);
      if (survivorKeyError) throw new Error("duplicate channel canonical key update: " + JSON.stringify(survivorKeyError));
      survivor.external_source_key = canonicalExternalKey;
    }
    const { error: aliasError } = await db.from("channels")
      .update({ aliases: [...aliases] }).eq("id", survivor.id);
    if (aliasError) throw new Error("merged channel aliases update: " + JSON.stringify(aliasError));
  }
  return { rows: rows.filter(row => !mergedIds.has(String(row.id))), mergedChannels };
}

async function disableInactiveSourceServers(db: any, activeSourceIds: Set<string>) {
  const staleServerIds: string[] = [];
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await db.from("playback_servers")
      .select("id,source_id")
      .not("channel_id", "is", null)
      .not("source_id", "is", null)
      .eq("is_active", true)
      .order("id")
      .range(offset, offset + 999);
    if (error) throw new Error("active imported server lookup: " + JSON.stringify(error));
    for (const row of data || []) {
      const sourceId=String(row.source_id);
      // Only custom TV playlist IDs are owned by this sync. Xtream catalogue
      // servers (shamx:), movies and episodes must never be disabled here.
      if (/^(custom:|website:|xtream:)/.test(sourceId) && !activeSourceIds.has(sourceId)) staleServerIds.push(String(row.id));
    }
    if (!data || data.length < 1000) break;
  }
  for (let i = 0; i < staleServerIds.length; i += 500) {
    const { error } = await db.from("playback_servers")
      .update({ is_active: false }).in("id", staleServerIds.slice(i, i + 500));
    if (error) throw new Error("inactive/orphan source server pause: " + JSON.stringify(error));
  }
  return staleServerIds.length;
}

async function deleteInactiveImportedChannels(db: any, knownActiveChannelIds?: Set<string>) {
  const activeChannelIds = knownActiveChannelIds || new Set<string>();
  if (!knownActiveChannelIds) {
    for (let offset = 0; ; offset += 1000) {
      // Any active playback link keeps the channel, including manually added links
      // and links supplied by another still-active source.
      const { data, error } = await db.from("playback_servers")
        .select("channel_id")
        .not("channel_id", "is", null)
        .or("is_active.eq.true,source_id.is.null")
        .order("channel_id").range(offset, offset + 999);
      if (error) throw new Error("active channel lookup: " + JSON.stringify(error));
      for (const row of data || []) if (row.channel_id) activeChannelIds.add(String(row.channel_id));
      if (!data || data.length < 1000) break;
    }
  }

  const importedIds: string[] = [];
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await db.from("channels").select("id")
      .not("external_source_key", "is", null).order("id").range(offset, offset + 999);
    if (error) throw new Error("imported channel lookup: " + JSON.stringify(error));
    for (const row of data || []) importedIds.push(String(row.id));
    if (!data || data.length < 1000) break;
  }

  const inactiveIds = importedIds.filter(id => !activeChannelIds.has(id));
  // Package items do not have a channel foreign key, so remove memberships
  // explicitly before deleting the imported channel rows.
  for (let i = 0; i < inactiveIds.length; i += 500) {
    const batch = inactiveIds.slice(i, i + 500);
    const { error: membershipError } = await db.from("content_package_items")
      .delete().eq("content_type", "channel").in("content_id", batch);
    if (membershipError) throw new Error("inactive channel package cleanup: " + JSON.stringify(membershipError));
    const { error: channelError } = await db.from("channels").delete().in("id", batch);
    if (channelError) throw new Error("inactive imported channel deletion: " + JSON.stringify(channelError));
  }

  await deleteEmptyAutomaticChannelPackages(db);
  return { deleted: inactiveIds.length, preserved: importedIds.length - inactiveIds.length };
}

async function setBuiltinImportEnabled(db: any, enabled: boolean) {
  const { error: settingError } = await db.from("tv_source_global_settings").upsert({
    id: "global", built_in_import_enabled: enabled, updated_at: new Date().toISOString(),
  }, { onConflict: "id" });
  if (settingError) throw new Error("Built-in TV setting update: " + JSON.stringify(settingError));

  if (!enabled) {
    const cleanup = await cleanupPausedBuiltinSources(db);
    return { enabled: false, hiddenImmediately: true, cleanup };
  }

  const sync = await syncChannels(db);
  return { enabled: true, sync };
}

async function playlistFingerprint(entries: Array<{name:string;url:string;category:string;tvgId:string;groupTitle:string;logo:string}>): Promise<string> {
  const canonical = entries
    .map(entry => JSON.stringify([
      clean(entry.name), entry.url, clean(entry.category), clean(entry.tvgId),
      clean(entry.groupTitle), entry.logo,
    ]))
    .sort()
    .join("\n");
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(canonical));
  return Array.from(new Uint8Array(digest))
    .map(byte => byte.toString(16).padStart(2, "0"))
    .join("");
}

async function syncChannels(db: any, runId?: string) {
  const { data: allSourceRows, error: sourceLookupError } = await db.from("tv_channel_sources")
    .select("id,name,playlist_url,source_key,is_builtin,is_active,source_type,xtream_server_url,xtream_username,xtream_password,playlist_storage_path,last_content_hash")
    .order("created_at", { ascending: true });
  if (sourceLookupError) throw new Error("TV source lookup: " + JSON.stringify(sourceLookupError));
  const builtinEnabled = await getBuiltinImportEnabled(db);
  const customRows = (allSourceRows || []).filter((row: any) => row.is_builtin !== true);
  if (customRows.length > MAX_CUSTOM_SOURCES) {
    throw new Error("Too many custom TV sources; maximum is " + MAX_CUSTOM_SOURCES);
  }
  const sources: PlaylistSource[] = (allSourceRows || [])
    .filter((row: any) => row.is_active === true && (row.is_builtin !== true || builtinEnabled))
    .map((row: any) => {
      const storedSourceKey = row.source_key ? String(row.source_key) : "";
      const websiteConfig = websiteSourceConfig(storedSourceKey);
      const sourceType = websiteConfig ? "website" : String(row.source_type || "m3u_url");
      let sourceUrl = String(row.playlist_url || "");
      if (sourceType === "xtream") {
        try {
          const base = new URL(String(row.xtream_server_url || ""));
          if (base.protocol !== "https:" || base.username || base.password) {
            throw new Error("invalid Xtream URL");
          }
          base.pathname = base.pathname.replace(/\/$/, "") + "/get.php";
          base.search = "";
          base.searchParams.set("username", String(row.xtream_username || ""));
          base.searchParams.set("password", String(row.xtream_password || ""));
          base.searchParams.set("type", "m3u_plus");
          base.searchParams.set("output", "m3u8");
          sourceUrl = base.toString();
        } catch {
          // Keep this source isolated; its failure is recorded without aborting other sources.
          sourceUrl = "invalid://xtream-source";
        }
      }
      return {
        id: sourceIdForRow(row),
        dbId: String(row.id),
        name: clean(row.name).slice(0, 80),
        url: sourceUrl,
        sourceType,
        isBuiltin: row.is_builtin === true,
        storagePath: row.playlist_storage_path ? String(row.playlist_storage_path) : undefined,
        websiteAdapter: websiteConfig?.adapter,
        targetPackageId: websiteConfig?.targetPackageId,
      };
    });

  // Pausing a source immediately disables its previously imported stream rows.
  // A channel remains visible if another active source still provides a stream for it.
  const pausedSourceIds = (allSourceRows || [])
    .filter((row: any) => row.is_active !== true || (row.is_builtin === true && !builtinEnabled))
    .map((row: any) => sourceIdForRow(row));
  const startedAt = new Date().toISOString();
  const activeDbIds = sources.map(source => source.dbId).filter(Boolean);
  if (activeDbIds.length) {
    const runningUpdate: Record<string,unknown> = {last_status:"running",last_started_at:startedAt};
    if (runId) runningUpdate.last_run_id = runId;
    const {error:runningError} = await db.from("tv_channel_sources").update(runningUpdate).in("id",activeDbIds);
    if (runningError) throw new Error("TV source start status update: " + JSON.stringify(runningError));
  }
  const builtinCleanup = await cleanupPausedBuiltinSources(db);
  const pausedCustomSourceIds = (allSourceRows || []).filter((row:any)=>!row.is_builtin && row.is_active !== true).map((row:any)=>sourceIdForRow(row));
  if (pausedCustomSourceIds.length) {
    const { error } = await db.from("playback_servers")
      .update({ is_active: false }).not("channel_id","is",null)
      .in("source_id", pausedCustomSourceIds);
    if (error) throw new Error("paused custom source stream update: " + JSON.stringify(error));
  }
  // Legacy custom TV playlists may be disabled; unrelated catalogue sources are untouched.
  const activeSourceIds = new Set(sources.map(source => source.id));
  const disabledStaleServers = await disableInactiveSourceServers(db, activeSourceIds);

  // Each source is reconciled independently. A failed source must never affect its saved servers.
  const settledSources = await Promise.all(sources.map(async source => {
    try {
      return { status: "fulfilled" as const, source, entries: await fetchPlaylist(source, db) };
    } catch (reason) {
      return { status: "rejected" as const, source, reason };
    }
  }));
  const sourceResults = settledSources
    .filter((x): x is {status:"fulfilled";source:PlaylistSource;entries:ReturnType<typeof parseM3u>} => x.status === "fulfilled")
    .map(x => ({
      source: x.source,
      // Apply the same catalogue policy to every source: Arabic, Turkish,
      // and sports channels from any country; exclude unrelated foreign channels.
      entries: x.entries.filter(entry => (x.source.isBuiltin && (dedicatedBuiltinPackages.has(x.source.id) || isArabicLanguageSource(x.source.id))) || isWantedChannel(entry)),
    }));
  const websitePlaybackHeaders = new Map<string, { user_agent?: string; referer: string; origin: string }>();
  for (const source of sources) {
    if (source.sourceType !== "website") continue;
    if (source.websiteAdapter === "aloula") {
      websitePlaybackHeaders.set(source.id, {
        user_agent: "Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 Chrome/120.0.0.0 Mobile Safari/537.36",
        referer: "https://www.aloula.sa/",
        origin: "https://www.aloula.sa",
      });
    } else if (source.websiteAdapter !== "gist") {
      try {
        const pageUrl = new URL(source.url);
        websitePlaybackHeaders.set(source.id, {
          referer: source.url,
          origin: pageUrl.origin,
        });
      } catch {}
    }
  }
  const sourceErrors = settledSources.filter((x): x is {status:"rejected";source:PlaylistSource;reason:unknown} => x.status === "rejected");

  const checkedAt = new Date().toISOString();
  for (const result of settledSources) {
    if (!result.source.dbId) continue;
    const effectiveEntries = result.status === "fulfilled"
      ? result.entries.filter(entry => (result.source.isBuiltin && (dedicatedBuiltinPackages.has(result.source.id) || isArabicLanguageSource(result.source.id))) || isWantedChannel(entry))
      : [];
    const entryCount = result.status === "fulfilled" ? effectiveEntries.length : null;
    const previousHash = String((allSourceRows || []).find((row: any) => String(row.id) === result.source.dbId)?.last_content_hash || "");
    const fingerprint = result.status === "fulfilled" ? await playlistFingerprint(effectiveEntries) : null;
    const contentChanged = fingerprint !== null &&
      (previousHash ? fingerprint !== previousHash : effectiveEntries.length > 0);
    const status: Record<string,unknown> = result.status === "fulfilled"
      ? { last_checked_at: checkedAt, last_error: null, last_entry_count: entryCount,
          last_content_hash: fingerprint, last_status: contentChanged ? "updated" : "no_new" }
      : { last_checked_at: checkedAt, last_error: String(result.reason instanceof Error ? result.reason.message : result.reason).slice(0, 1000),
          last_status: "failed" };
    if (runId) status.last_run_id = runId;
    status.last_finished_at = checkedAt;
    const { error } = await db.from("tv_channel_sources").update({ ...status, updated_at: checkedAt }).eq("id", result.source.dbId);
    if (error) throw new Error("TV source status update: " + JSON.stringify(error));
  }
  if (!sourceResults.length && !pausedSourceIds.length && activeSourceIds.size > 0) {
    throw new Error("All active playlist sources failed; existing catalogue was left untouched");
  }
  const grouped = new Map<string, typeof sourceResults[number]["entries"]>();
  const targetPackagesByChannelKey = new Map<string, Set<string>>();
  for (const result of sourceResults) {
    const targetPackageId = result.source.targetPackageId;
    if (targetPackageId) {
      for (const entry of result.entries) {
        const targets = targetPackagesByChannelKey.get(entry.key) || new Set<string>();
        targets.add(targetPackageId);
        targetPackagesByChannelKey.set(entry.key, targets);
      }
    }
  }
  for (const { entries } of sourceResults) {
    for (const entry of entries) {
      const group = grouped.get(entry.key) || [];
      if (!group.some(x => x.sourceId === entry.sourceId && x.url === entry.url)) group.push(entry);
      grouped.set(entry.key, group);
    }
  }
  if (!grouped.size && !pausedSourceIds.length && activeSourceIds.size > 0) {
    throw new Error("No channels were aggregated from active sources; existing catalogue was left untouched");
  }
  if (grouped.size > MAX_CHANNELS_PER_RUN) throw new Error("Playlist set exceeded the safe per-run channel limit; existing catalogue was left untouched");

  const oldChannels: any[] = [];
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await db.from("channels")
      .select("id,external_source_key,name,name_en,aliases,is_published").not("external_source_key","is",null)
      .order("id").range(offset, offset + 999);
    if (error) throw new Error("existing channel lookup: " + JSON.stringify(error));
    oldChannels.push(...(data || []));
    if (!data || data.length < 1000) break;
  }
  const dedupeResult = await mergeDuplicateImportedChannels(db, oldChannels);
  const canonicalChannels = dedupeResult.rows;
  const byExternalKey = new Map<string, any>();
  const byCanonicalName = new Map<string, any>();
  for (const row of canonicalChannels) {
    byExternalKey.set(row.external_source_key, row);
    for (const name of [row.name_en,row.name,...(Array.isArray(row.aliases)?row.aliases:[])]) {
      if (!name) continue;
      const canonical = canonicalKey("",String(name),"");
      if (!byCanonicalName.has(canonical)) byCanonicalName.set(canonical,row);
    }
  }

  // All built-in feeds attach to existing owner-created channels without changing metadata or ownership.
  const builtinIds = new Set(sources.filter(source=>source.isBuiltin).map(source=>source.id));
  const arabicKeys = new Set([...grouped].filter(([,entries]) => entries.some(e => builtinIds.has(e.sourceId))).map(([key]) => key));
  const manualByName = new Map<string, any>();
  if (arabicKeys.size) {
    for (let offset = 0; ; offset += 1000) {
      const {data,error} = await db.from("channels").select("id,name,name_en,aliases,is_published")
        .is("external_source_key",null).order("is_published",{ascending:false}).order("id").range(offset,offset+999);
      if (error) throw new Error("manual channel lookup: " + JSON.stringify(error));
      for (const row of data || []) {
        for (const name of [row.name,row.name_en,...(Array.isArray(row.aliases)?row.aliases:[])]) {
          if (!name) continue;
          const key = canonicalKey("",String(name),"");
          if (!manualByName.has(key)) manualByName.set(key,row);
        }
      }
      if (!data || data.length < 1000) break;
    }
  }
  const preservedArabicChannels = new Map<string,string>();
  const manualArabicKeys = new Set<string>();
  const channelRows: Record<string,unknown>[] = [];
  const streamRows: Record<string,unknown>[] = [];
  const categoryByKey = new Map<string,string>();
  const assignedChannelIds = new Set<string>();
  for (const [key, entries] of grouped) {
    // The same URL may legitimately belong to multiple sources; dedupe only within a source.
    const uniqueStreams = [...new Map(entries.map(e => [e.sourceId + "|" + e.url,e])).values()];
    const preferred = uniqueStreams.find(x => x.sourceId === "iptv-org") ||
      uniqueStreams.find(x => x.sourceId === "nexus") || uniqueStreams[0];
    const preferredLogo = uniqueStreams.find(x => typeof x.logo === "string" && x.logo.trim())?.logo || preferred.logo || "";
    const categoryCounts = new Map<string,number>();
    for (const e of uniqueStreams) categoryCounts.set(e.category,(categoryCounts.get(e.category)||0)+1);
    const category = [...categoryCounts.entries()].sort((a,b)=>b[1]-a[1])[0]?.[0] || "عامة";
    const aliases = [...new Set(uniqueStreams.map(x=>x.name).filter(x=>x !== preferred.name))];
    const arabic = uniqueStreams.map(x=>x.name).find(x=>/[\u0600-\u06FF]/.test(x)) || arabicAlias(preferred.name);
    const channelName = arabic || baseChannelName(preferred.name);
    const manualMatch = arabicKeys.has(key) ? manualByName.get(key) : null;
    const existing = manualMatch || byExternalKey.get(key) || byCanonicalName.get(key) || null;
    const preserveArabic = arabicKeys.has(key) && !!existing?.id;
    const assignedId = existing?.id && (preserveArabic || !assignedChannelIds.has(existing.id)) ? existing.id : crypto.randomUUID();
    if (preserveArabic) preservedArabicChannels.set(key,assignedId);
    if (manualMatch) manualArabicKeys.add(key);
    assignedChannelIds.add(assignedId);
    // Keep an admin-edited display name when it differs from the imported source name.
    // name_en remains the source-derived name, so the override survives future sync runs.
    const hasDisplayNameOverride = !!existing?.name && !!existing?.name_en &&
      String(existing.name).trim() !== String(existing.name_en).trim();
    const channelRow: Record<string,unknown> = {
      id: assignedId,
      name: hasDisplayNameOverride ? String(existing.name) : channelName,
      name_en: hasDisplayNameOverride ? String(existing.name_en) : baseChannelName(preferred.name),
      aliases,
      category,
      stream_url: preferred.url,
      logo_url: preferredLogo || null,
      is_live: true,
      is_published: true,
      external_source_key: key,
      updated_at: new Date().toISOString(),
    };
    if (!preserveArabic) channelRows.push(channelRow);
    categoryByKey.set(key,category);
    for (const stream of uniqueStreams) {
      streamRows.push({
        channel_id: null,
        channel_key: key,
        server_name: stream.sourceName + " • " + qualityLabel(stream.name, stream.url) + " • " + (stream.url.includes(".m3u8") ? "HLS" : stream.url.includes(".ts") ? "MPEG-TS" : "DASH"),
        stream_url: stream.url,
        source_key: stream.sourceId + ":" + await hash(key + "|" + stream.url),
        source_id: stream.sourceId,
        source_quality: numberedLanguagePrefix(stream.sourceId) ? qualityLabel(stream.name, stream.url) : null,
        source_seen_at: new Date().toISOString(),
        source_position: stream.position,
        source_failures: 0,
        is_active: true,
        ...(websitePlaybackHeaders.get(stream.sourceId) || {}),
        ...(stream.pageUrl ? { source_page_url: stream.pageUrl } : {}),
        ...(stream.referer ? { referer: stream.referer } : {}),
        ...(stream.origin ? { origin: stream.origin } : {}),
        sort_order: stream.sourceId === "iptv-org" ? 0 : stream.sourceId === "nexus" ? 1 : 2,
      });
    }
  }

  // Upsert channel rows in batches; stable source keys prevent duplicate channels on each run.
  for (let i=0; i<channelRows.length; i+=100) {
    const { error } = await db.from("channels").upsert(channelRows.slice(i,i+100), { onConflict:"id" });
    if (error) throw new Error("channels upsert: " + JSON.stringify(error));
  }
  const syncedChannels: any[] = [];
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await db.from("channels")
      .select("id,external_source_key").not("external_source_key","is",null)
      .eq("is_published", true)
      .order("id").range(offset, offset + 999);
    if (error) throw new Error("channel ID lookup: " + JSON.stringify(error));
    syncedChannels.push(...(data || []));
    if (!data || data.length < 1000) break;
  }
  const channelIds = new Map(syncedChannels.map((x:any)=>[x.external_source_key,x.id]));
  for (const [key,id] of preservedArabicChannels) channelIds.set(key,id);
  // Owner-excluded broken links stay excluded even when the next source sync sees them again.
  const ignoredSourceKeys = new Set<string>();
  const syncSourceIds = [...activeSourceIds];
  for(let offset=0;syncSourceIds.length;offset+=500){
    const {data,error}=await db.from("playback_servers").select("source_key")
      .in("source_id",syncSourceIds).eq("source_failures",999)
      .order("source_key").range(offset,offset+499);
    if(error) throw new Error("ignored source links lookup: "+JSON.stringify(error));
    for(const row of data||[]) if(row.source_key) ignoredSourceKeys.add(String(row.source_key));
    if(!data||data.length<500) break;
  }
  const provisionalLanguageCounters = new Map<string,number>();
  const serverRows = streamRows.map((row:any) => {
    const channelId = channelIds.get(row.channel_key);
    const { channel_key, ...server } = row;
    const ignored = ignoredSourceKeys.has(String(server.source_key));
    const prefix = numberedLanguagePrefix(String(server.source_id));
    if (prefix && channelId) {
      const counterKey = String(channelId) + "|" + prefix;
      const number = (provisionalLanguageCounters.get(counterKey) || 0) + 1;
      provisionalLanguageCounters.set(counterKey,number);
      server.server_name = prefix + number;
    }
    return { ...server, channel_id: channelId,
      ...(ignored ? {is_active:false,source_failures:999} : {}) };
  }).filter((row:any)=>row.channel_id);

  // Upsert only URLs observed in successfully parsed sources. source_seen_at is refreshed
  // for links still present, while older links that disappeared remain as fallbacks.
  for (let i=0; i<serverRows.length; i+=500) {
    const { error } = await db.from("playback_servers").upsert(serverRows.slice(i,i+500), { onConflict:"source_key" });
    if (error) throw new Error("playback server upsert: " + JSON.stringify(error));
  }

  // Keep all distinct built-in URLs; limit only legacy custom-source history.
  // This bounds history without allowing one source to delete another source's servers.
  const sourceServers: any[] = [];
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await db.from("playback_servers")
      .select("id,channel_id,source_id,source_seen_at,source_position,server_name,source_quality,sort_order,is_active")
      .not("source_id","is",null)
      .order("source_seen_at",{ascending:false,nullsFirst:false})
      .order("source_position",{ascending:false,nullsFirst:false})
      .order("id",{ascending:true})
      .range(offset, offset + 999);
    if (error) throw new Error("server retention lookup: " + JSON.stringify(error));
    sourceServers.push(...(data || []));
    if (!data || data.length < 1000) break;
  }
  const groupedServers = new Map<string, any[]>();
  const successfullySyncedSourceIds = new Set(sourceResults.map(x => x.source.id));
  for (const server of sourceServers || []) {
    // Never prune a source whose playlist failed to fetch or parse in this run.
    if (!successfullySyncedSourceIds.has(server.source_id) || builtinIds.has(server.source_id)) continue;
    const groupKey = server.channel_id + "|" + server.source_id + "|" + (String(server.source_quality || String(server.server_name || "").split(" • ")[1]?.trim() || "غير محددة"));
    const group = groupedServers.get(groupKey) || [];
    group.push(server);
    groupedServers.set(groupKey,group);
  }
  const deleteIds: string[] = [];
  for (const servers of groupedServers.values()) {
    for (const stale of servers.slice(2)) deleteIds.push(stale.id);
  }
  for (let i=0; i<deleteIds.length; i+=500) {
    const { error } = await db.from("playback_servers").delete().in("id",deleteIds.slice(i,i+500));
    if (error) throw error;
  }

  // Renumber retained built-in servers independently for each channel and source prefix.
  // Active servers appear first; quality remains separate for retention.
  const removedServerIds = new Set(deleteIds);
  const numberedGroups = new Map<string,any[]>();
  const syncedPrefixes = new Set([...successfullySyncedSourceIds].map(numberedLanguagePrefix).filter(Boolean));
  for (const row of sourceServers) {
    const prefix = numberedLanguagePrefix(row.source_id);
    if (!row.channel_id || !prefix || !syncedPrefixes.has(prefix) || removedServerIds.has(row.id)) continue;
    const key = row.channel_id + "|" + prefix;
    const group = numberedGroups.get(key) || [];
    group.push(row);
    numberedGroups.set(key,group);
  }
  const renameGroups = new Map<string,string[]>();
  for (const rows of numberedGroups.values()) {
    rows.sort((a,b) => Number(b.is_active === true) - Number(a.is_active === true) ||
      (a.sort_order ?? Number.MAX_SAFE_INTEGER) - (b.sort_order ?? Number.MAX_SAFE_INTEGER) ||
      String(a.id).localeCompare(String(b.id)));
    for (let index=0;index<rows.length;index++) {
      const row=rows[index];
      const prefix=numberedLanguagePrefix(row.source_id);
      if (!prefix) continue;
      const label=prefix + (index+1);
      if (row.server_name === label) continue;
      const ids=renameGroups.get(label) || [];
      ids.push(row.id);
      renameGroups.set(label,ids);
    }
  }
  for (const [server_name,ids] of renameGroups) {
    for (let i=0;i<ids.length;i+=200) {
      const {error}=await db.from("playback_servers").update({server_name}).in("id",ids.slice(i,i+200));
      if (error) throw new Error("built-in server numbering: " + JSON.stringify(error));
    }
  }

  const dedicatedSourceIds = new Map(sourceResults
    .filter(result => result.source.isBuiltin && dedicatedBuiltinPackages.has(result.source.id))
    .map(result => [result.source.id, dedicatedBuiltinPackages.get(result.source.id)!]));
  const dedicatedMemberships = new Map<string,Set<string>>();
  const arabicMemberships = new Map<string,string>();
  const existingArabicMembershipIds = new Set<string>();
  const existingArabicIds = [...new Set([...preservedArabicChannels].filter(([key])=>!manualArabicKeys.has(key)).map(([,id])=>id))];
  for (let offset=0;offset<existingArabicIds.length;offset+=200) {
    const {data,error} = await db.from("content_package_items").select("content_id").eq("content_type","channel")
      .in("content_id",existingArabicIds.slice(offset,offset+200));
    if (error) throw error;
    for (const row of data || []) existingArabicMembershipIds.add(String(row.content_id));
  }
  const packageDefinitions = new Map<string,number>();
  const memberships = new Map<string,Set<string>>();
  for (const [key, entries] of grouped) {
    if (preservedArabicChannels.has(key) && entries.every(e=>builtinIds.has(e.sourceId))) {
      memberships.set(key,new Set<string>());
      continue;
    }
    const explicitLabels = new Set(entries.map(entry => dedicatedSourceIds.get(entry.sourceId)).filter((label): label is string => Boolean(label)));
    if (explicitLabels.size) dedicatedMemberships.set(key,explicitLabels);
    // Assign only genuinely new Arabic channels; matched channels retain the owner's packages.
    const arabicEntries = entries.filter(entry => isArabicLanguageSource(entry.sourceId));
    if (arabicEntries.length && !manualArabicKeys.has(key) && !existingArabicMembershipIds.has(String(preservedArabicChannels.get(key)))) {
      const category = categoryByKey.get(key) || "عامة";
      const specific = ["beIN SPORTS","MBC","رياضية","إخبارية","أطفال","وثائقية","دينية"];
      const country = arabicEntries.map(e => countryPackageLabel({
        ...e, tvgCountry: e.tvgCountry || e.tvgId.match(/\.([a-z]{2})$/i)?.[1] || "",
      })).find(label => label !== "قنوات عربية متنوعة");
      arabicMemberships.set(key,specific.includes(category) ? category : country || "قنوات عربية متنوعة");
    }
    const remaining = entries.filter(entry => !dedicatedSourceIds.has(entry.sourceId) && !isArabicLanguageSource(entry.sourceId));
    const uniqueStreams = [...new Map(remaining.map(e => [e.sourceId + "|" + e.url,e])).values()];
    // Website-imported channels receive only the package selected by the owner
    // in the per-channel review dialog; do not auto-assign country/category packages.
    if (uniqueStreams.every(e => e.sourceId.startsWith("website:") && !e.sourceId.startsWith("website:gist:"))) {
      memberships.set(key, new Set<string>());
      continue;
    }
    const category = categoryByKey.get(key) || "عامة";
    const labels = new Set<string>();
    const country = uniqueStreams.map(countryPackageLabel).find(label => label !== "قنوات عربية متنوعة") || "قنوات عربية متنوعة";
    // A worldwide sports stream with no Arab/Turkish metadata is not an Arabic channel.
    const generalFallback = country === "قنوات عربية متنوعة";
    const regional = uniqueStreams.some(isArabicOrTurkishChannel);
    if (!generalFallback || regional) labels.add(packageLabelName(country));
    if (uniqueStreams.some(e => /\bmbc\b|ام بي سي|إم بي سي/i.test(e.name + " " + e.groupTitle))) labels.add("MBC");
    if (uniqueStreams.some(e => /\bbein(?:\s*[- ]?\s*sports?)?\b|بي ?إن ?سبورت/i.test(e.name + " " + e.groupTitle))) labels.add("beIN SPORTS");
    if (category === "رياضية" || category === "beIN SPORTS") labels.add("قنوات رياضية عالمية");
    if (category !== "رياضية" && category !== "beIN SPORTS" && category !== "MBC" && category !== "عامة") labels.add(category);
    memberships.set(key, labels);
    for (const label of labels) {
      const priority = label === "beIN SPORTS" ? 10 : label === "رياضية" ? 20 : label === "MBC" ? 30 : countriesOrder(label);
      packageDefinitions.set(label, priority);
    }
  }
  const {data: allPackages,error: allPackagesError} = await db.from("content_packages")
    .select("id,name,sort_order,tv_source_managed").eq("content_type","channel").order("sort_order",{ascending:true});
  if (allPackagesError) throw allPackagesError;
  const catalogPackages = allPackages || [];
  let lastOrder = Math.max(0,...catalogPackages.map((p:any)=>Number(p.sort_order)||0));
  const resolved = new Map<string,string>();
  let packagesCreated = 0;
  async function resolvePackage(label: string): Promise<string> {
    label = packageLabelName(label);
    const cached = resolved.get(label);
    if (cached) return cached;
    let selected = resolveExistingChannelPackage(label,catalogPackages);
    if (!selected) {
      const name = ["قنوات تركية","قنوات رياضية عالمية"].includes(label) ? label : "قنوات تلقائية — " + label;
      const {data: created,error} = await db.from("content_packages")
        .insert({name,content_type:"channel",sort_order:++lastOrder,tv_source_managed:true})
        .select("id,name,sort_order,tv_source_managed").single();
      if (error) throw error;
      selected = created;
      catalogPackages.push(selected);
      packagesCreated++;
    }
    const id = String(selected.id);
    resolved.set(label,id);
    return id;
  }
  const itemRows: Record<string,unknown>[] = [];
  const planned = new Set<string>();
  async function addMembership(key: string,label: string) {
    const channelId = channelIds.get(key);
    if (!channelId) return;
    const packageId = await resolvePackage(label);
    const membership = packageId + "|" + channelId;
    if (planned.has(membership)) return;
    planned.add(membership);
    itemRows.push({package_id:packageId,content_type:"channel",content_id:channelId});
  }
  for (const [key,labels] of dedicatedMemberships) {
    for (const label of labels) await addMembership(key,label);
  }
  for (const [key,label] of arabicMemberships) await addMembership(key,label);
  const requestedTargetPackageIds = [...new Set(
    [...targetPackagesByChannelKey.values()].flatMap(ids => [...ids]),
  )];
  const validTargetPackageIds = new Set<string>();
  for (let offset = 0; offset < requestedTargetPackageIds.length; offset += 500) {
    const batch = requestedTargetPackageIds.slice(offset, offset + 500);
    const { data, error } = await db.from("content_packages")
      .select("id").eq("content_type", "channel").in("id", batch);
    if (error) throw new Error("website target package validation: " + JSON.stringify(error));
    for (const row of data || []) validTargetPackageIds.add(String(row.id));
  }
  for (const [key,labels] of memberships) {
    const channelId = channelIds.get(key);
    if (!channelId) continue;
    for (const label of labels) await addMembership(key,label);
    for (const targetPackageId of targetPackagesByChannelKey.get(key) || []) {
      if (validTargetPackageIds.has(targetPackageId)) {
        itemRows.push({ package_id:targetPackageId, content_type:"channel", content_id:channelId });
      }
    }
  }
  // Add/update automatic package memberships for channels supplied by active sources.
  for (let i=0; i<itemRows.length; i+=500) {
    const { error } = await db.from("content_package_items")
      .upsert(itemRows.slice(i,i+500), { onConflict:"package_id,content_type,content_id", ignoreDuplicates:true });
    if (error) throw error;
  }

  // Permanently remove imported channel rows that no longer have any active
  // playback link. A channel with another active source (or a manual active link)
  // remains untouched. Package memberships are removed before the channel row.
  const finalBuiltinCleanup = await cleanupPausedBuiltinSources(db);
  const activeSourceChannelIds = new Set<string>();
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await db.from("playback_servers")
      .select("channel_id")
      .not("channel_id", "is", null)
      .or("is_active.eq.true,source_id.is.null")
      .order("channel_id")
      .range(offset, offset + 999);
    if (error) throw new Error("active source channel lookup: " + JSON.stringify(error));
    for (const row of data || []) if (row.channel_id) activeSourceChannelIds.add(String(row.channel_id));
    if (!data || data.length < 1000) break;
  }
  const inactiveChannelCleanup = await deleteInactiveImportedChannels(db, activeSourceChannelIds);

  return {
    channels: channelRows.length,
    servers: serverRows.length,
    packages: packagesCreated,
    sources: [
      ...sourceResults.map(x => ({ id:x.source.id, entries:x.entries.length, status:"synced" })),
      ...sourceErrors.map(x => ({ id:x.source.id, status:"failed", error:String(x.reason instanceof Error ? x.reason.message : x.reason || "fetch failed") })),
    ],
    retainedServerLimit: 2,
    retentionScope: "all distinct built-in URLs; two latest per channel, custom source, and quality",
    languageFilter: { allSources: ["Arabic", "Turkish", "Sports worldwide"] },
    filteredEntries: sourceResults.reduce((n,x)=>n+x.entries.length,0),
    customSources: customRows.length,
    disabledStaleServers,
    builtinCleanup,
    finalBuiltinCleanup,
    mergedDuplicateChannels: dedupeResult.mergedChannels,
    deletedInactiveChannels: inactiveChannelCleanup.deleted,
    preservedChannelsWithActiveLinks: inactiveChannelCleanup.preserved,
  };
}

async function probeStreamUrl(rawUrl: string, headers: Record<string,string>) {
  let initial: URL;
  try { initial = new URL(rawUrl); } catch { return { state:"failed", reason:"رابط غير صالح" }; }
  if (initial.protocol !== "https:" || initial.username || initial.password) {
    return { state:"unknown", reason:"يتطلب فحصاً آمناً لرابط HTTPS عام" };
  }
  for (let attempt = 0; attempt < 2; attempt++) {
    try {
      let current = new URL(initial.toString());
      let response: Response | null = null;
      for (let hop = 0; hop <= 3; hop++) {
        await validatePublicPlaylistUrl(current);
        response = await fetch(current.toString(), {
          method: "GET", redirect: "manual", signal: AbortSignal.timeout(2500),
          headers: { "User-Agent":"ShamFlix-HealthCheck/1.0", "Range":"bytes=0-4095",
            "Accept":"application/vnd.apple.mpegurl,application/dash+xml,video/*,*/*", ...headers },
        });
        if (response.status >= 300 && response.status < 400) {
          const location = response.headers.get("location");
          if (!location || hop === 3) throw new Error("توجيه غير صالح");
          current = new URL(location, current);
          continue;
        }
        break;
      }
      if (!response) throw new Error("لم يصل رد من السيرفر");
      if (response.status === 401 || response.status === 403) return { state:"failed", reason:"السيرفر رفض الوصول" };
      if (response.status === 404 || response.status === 410) return { state:"failed", reason:"الرابط غير موجود أو محذوف" };
      if (response.status >= 500) throw new Error("خطأ مؤقت من السيرفر " + response.status);
      if (!response.ok && response.status !== 206) return { state:"failed", reason:"HTTP " + response.status };
      const body = await response.text();
      const path = current.pathname.toLowerCase();
      if (path.endsWith(".m3u8") && !/^\s*#EXTM3U\b/m.test(body)) {
        return { state:"failed", reason:"الرد ليس قائمة HLS صالحة" };
      }
      if (path.endsWith(".mpd") && !/<MPD\b/i.test(body)) {
        return { state:"failed", reason:"الرد ليس ملف DASH صالحاً" };
      }
      return { state:"working", reason:"استجاب الرابط" };
    } catch (error) {
      if (attempt === 1) return { state:"failed", reason:error instanceof Error ? error.message.slice(0,160) : "تعذر الاتصال" };
    }
  }
  return { state:"unknown", reason:"تعذر تحديد الحالة" };
}

async function scanSourceHealth(db: any, sourceId: string, offset = 0) {
  if (!/^[0-9a-f-]{36}$/i.test(sourceId)) throw new Error("Invalid source id");
  const { data: source, error: sourceError } = await db.from("tv_channel_sources")
    .select("id,name,is_active,source_key,source_type").eq("id",sourceId).maybeSingle();
  if (sourceError) throw sourceError;
  if (!source) throw new Error("Source not found");
  const sourceKey=String(source.source_key||"");
  const sourceParts=sourceKey.split(":");
  const playbackSourceId=sourceParts.length===4&&sourceParts[0]==="website"
    ? "website:"+sourceParts[1]+":"+sourceParts[3]
    : sourceKey || (String(source.source_type||"m3u_url")==="xtream"?"xtream:":"custom:")+String(source.id);
  const rows:any[]=[];
  for(let page=0;;page++){
    const {data,error}=await db.from("playback_servers")
      .select("id,channel_id,server_name,stream_url,user_agent,referer,origin")
      .eq("source_id",playbackSourceId).eq("is_active",true).order("id")
      .range(page*1000,page*1000+999);
    if(error) throw error;
    rows.push(...(data||[]));
    if(!data||data.length<1000) break;
    if(rows.length>=10000) throw new Error("Source health scan limit exceeded");
  }
  const channelIds=[...new Set(rows.map((row:any)=>String(row.channel_id)).filter(Boolean))];
  const pageChannelIds=channelIds.slice(offset,offset+10);
  const pageRows=rows.filter((row:any)=>pageChannelIds.includes(String(row.channel_id)));
  const names=new Map<string,string>();
  for(let i=0;i<pageChannelIds.length;i+=500){
    const {data,error}=await db.from("channels").select("id,name").in("id",pageChannelIds.slice(i,i+500));
    if(error) throw error;
    for(const channel of data||[]) names.set(String(channel.id),String(channel.name||"قناة"));
  }
  const results:any[]=new Array(pageRows.length);
  let cursor=0;
  const worker=async()=>{
    while(true){
      const index=cursor++;
      if(index>=pageRows.length) return;
      const row=pageRows[index];
      const headers:Record<string,string>={};
      if(row.user_agent) headers["User-Agent"]=String(row.user_agent);
      if(row.referer) headers["Referer"]=String(row.referer);
      if(row.origin) headers["Origin"]=String(row.origin);
      const probe=await probeStreamUrl(String(row.stream_url||""),headers);
      results[index]={server_id:row.id,channel_id:row.channel_id,channel_name:names.get(String(row.channel_id))||"قناة",
        server_name:row.server_name||"سيرفر",state:probe.state,reason:probe.reason};
    }
  };
  await Promise.all(Array.from({length:Math.min(8,pageRows.length)},()=>worker()));
  const byChannel=new Map<string,any[]>();
  for(const row of results){const key=String(row.channel_id||"");const group=byChannel.get(key)||[];group.push(row);byChannel.set(key,group);}
  const failedChannels:any[]=[];
  for(const group of byChannel.values()){
    // A channel is failed only when every active link from this source failed.
    if(group.length && group.every(row=>row.state==="failed")) failedChannels.push(...group);
  }
  const nextOffset=offset+pageChannelIds.length;
  return {source_id:sourceId,source_name:source.name,checked:results.length,total_channels:channelIds.length,
    offset,next_offset:nextOffset<channelIds.length?nextOffset:null,
    working:results.filter(row=>row.state==="working").length,
    failed_links:results.filter(row=>row.state==="failed").length,
    failed:new Set(failedChannels.map(row=>String(row.channel_id))).size,unknown:results.filter(row=>row.state==="unknown").length,
    failed_channels:failedChannels};
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const token = req.headers.get("x-shamflix-tv-secret") || "";
  const url = Deno.env.get("SUPABASE_URL");
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) return json({ error: "Server configuration missing" }, 500);

  const db: any = createClient(url, key, { auth: { autoRefreshToken: false, persistSession: false } });
  const cronAuthorized = token ? await verifySecret(db, token) : false;
  const adminAuthorized = cronAuthorized ? false : await verifyAdminBearer(db, req);
  if (!cronAuthorized && !adminAuthorized) return json({ error: "Unauthorized" }, 401);

  let body: Record<string,unknown> = {};
  try { body = await req.json(); } catch {}
  try {
    if (body.mode === "scan-source-health") {
      if (!adminAuthorized || typeof body.source_id !== "string") return json({error:"Admin authorization and source_id are required"},403);
      return json({ok:true,mode:"scan-source-health",result:await scanSourceHealth(db,body.source_id,typeof body.offset==="number"&&Number.isInteger(body.offset)&&body.offset>=0?body.offset:0)});
    }
    if (body.mode === "disable-failed-links") {
      if (!adminAuthorized || typeof body.source_id !== "string" || !/^[0-9a-f-]{36}$/i.test(body.source_id) || !Array.isArray(body.server_ids) || body.server_ids.length>500) return json({error:"Admin authorization, source_id and up to 500 server_ids are required"},403);
      const ids=body.server_ids.filter((id:any)=>typeof id==="string" && /^[0-9a-f-]{36}$/i.test(id));
      if(ids.length!==body.server_ids.length) return json({error:"Invalid server id"},400);
      const {data:source,error:sourceError}=await db.from("tv_channel_sources")
        .select("id,source_key,source_type").eq("id",body.source_id).maybeSingle();
      if(sourceError) throw sourceError;
      if(!source) return json({error:"Source not found"},404);
      const sourceKey=String(source.source_key||"");
      const parts=sourceKey.split(":");
      const playbackSourceId=parts.length===4&&parts[0]==="website"
        ? "website:"+parts[1]+":"+parts[3]
        : sourceKey || (String(source.source_type||"m3u_url")==="xtream"?"xtream:":"custom:")+String(source.id);
      const {error}=await db.from("playback_servers").update({is_active:false,source_failures:999}).eq("source_id",playbackSourceId).in("id",ids);
      if(error) throw error;
      return json({ok:true,mode:"disable-failed-links",disabled:ids.length});
    }
    if (body.mode === "health") return json({ ok: true, mode: "health", result: { checked:0, reason:"Use scan-source-health with a source_id" } });
    if (body.mode === "builtin-status") {
      if (!adminAuthorized) return json({ error: "Admin authorization required" }, 403);
      return json({ ok: true, mode: "builtin-status", enabled: await getBuiltinImportEnabled(db) });
    }
    if (body.mode === "set-builtin-import") {
      if (!adminAuthorized || typeof body.enabled !== "boolean") {
        return json({ error: "Admin authorization and a boolean enabled value are required" }, 403);
      }
      return json({ ok: true, mode: "set-builtin-import", result: await setBuiltinImportEnabled(db, body.enabled) });
    }
    if (body.mode === "sync-background") {
      if (!adminAuthorized || typeof body.run_id !== "string" || !/^[0-9a-f-]{36}$/i.test(body.run_id)) {
        return json({ error: "Admin authorization and a valid run_id are required" }, 403);
      }
      const runId = body.run_id;
      EdgeRuntime.waitUntil((async () => {
        try {
          await syncChannels(db, runId);
          const {data:failedSources,error:statusError} = await db.from("tv_channel_sources")
            .select("id").eq("last_run_id",runId).eq("last_status","failed").limit(1);
          await db.from("content_monitor_runs").update({
            channels_done:true,
            channels_error:statusError ? statusError.message : ((failedSources || []).length ? "بعض مصادر القنوات لم تنجح في المزامنة؛ راجع حالة كل مصدر" : null),
          }).eq("id",runId);
        } catch (error) {
          const message = error instanceof Error ? error.message : "تعذرت مزامنة مصادر القنوات";
          const finishedAt = new Date().toISOString();
          await db.from("tv_channel_sources").update({
            last_status:"failed",last_error:message,last_finished_at:finishedAt,
          }).eq("last_run_id",runId).eq("last_status","running");
          await db.from("content_monitor_runs").update({
            channels_done:true,channels_error:message,
          }).eq("id",runId);
        }
      })());
      return json({ ok: true, mode: "sync-background", run_id: runId, status: "running" }, 202);
    }
    return json({ ok: true, mode: "sync", result: await syncChannels(db) });
  } catch (error) {
    return json({ ok: false, error: error instanceof Error ? error.message : JSON.stringify(error) }, 500);
  }
});
