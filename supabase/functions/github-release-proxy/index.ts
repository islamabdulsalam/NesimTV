import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import "jsr:@supabase/functions-js/edge-runtime.d.ts";

const REPO = "islamabdulsalam/NesimTV";
const OWNER_USER_ID = "dda16adb-3b6e-4244-a028-83df88b7801d";
const APPS = {
  regular: { settingKey: "app_update_regular", tagPrefix: "v", assetName: "SHAM-TV.apk" },
  plus: { settingKey: "app_update_plus", tagPrefix: "sham-tv-plus-v", assetName: "SHAM-TV-Plus.apk" },
} as const;

type AppName = keyof typeof APPS;
const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
};

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

function validApp(value: string | null): value is AppName {
  return value === "regular" || value === "plus";
}

function proxyDownloadUrl(app: AppName, tag: string, supabaseUrl: string) {
  const url = new URL("/functions/v1/github-release-proxy", supabaseUrl);
  url.searchParams.set("action", "download");
  url.searchParams.set("app", app);
  url.searchParams.set("tag", tag);
  return url.toString();
}

async function isAdmin(req: Request, supabaseUrl: string, anonKey: string): Promise<boolean> {
  const authorization = req.headers.get("Authorization") || "";
  const match = authorization.match(/^Bearer\s+(.+)$/i);
  if (!match) return false;
  const userClient = createClient(supabaseUrl, anonKey, {
    auth: { autoRefreshToken: false, persistSession: false },
    global: { headers: { Authorization: authorization } },
  });
  const { data, error } = await userClient.auth.getUser(match[1]);
  if (error || !data.user) return false;
  const user = data.user as any;
  return user.id === OWNER_USER_ID ||
    ["admin", "manager"].includes(String(user.app_metadata?.role || ""));
}

async function githubRequest(path: string, token: string): Promise<any> {
  const response = await fetch("https://api.github.com/repos/" + REPO + "/" + path, {
    headers: {
      Authorization: "Bearer " + token,
      Accept: "application/vnd.github+json",
      "X-GitHub-Api-Version": "2022-11-28",
      "User-Agent": "SHAM-TV-Release-Proxy",
    },
  });
  const data = await response.json().catch(() => ({}));
  if (!response.ok) {
    throw new Error("GitHub API returned " + response.status + ": " +
      String((data as any)?.message || "request failed"));
  }
  return data;
}

async function findRelease(app: AppName, tag: string | null, token: string, supabaseUrl: string) {
  const config = APPS[app];
  let release: any;
  if (tag) {
    if (!tag.startsWith(config.tagPrefix) ||
        (app === "regular" && tag.startsWith("sham-tv-plus-"))) {
      throw new Error("Release tag does not belong to this app");
    }
    release = await githubRequest("releases/tags/" + encodeURIComponent(tag), token);
  } else {
    const releases = await githubRequest("releases?per_page=100", token);
    if (!Array.isArray(releases)) throw new Error("GitHub releases response is invalid");
    const candidates = releases.filter((item: any) =>
      item && item.draft !== true && item.prerelease !== true &&
      typeof item.tag_name === "string" &&
      item.tag_name.startsWith(config.tagPrefix) &&
      !(app === "regular" && item.tag_name.startsWith("sham-tv-plus-")) &&
      Array.isArray(item.assets) &&
      item.assets.some((asset: any) => asset?.name === config.assetName)
    );
    candidates.sort((a: any, b: any) => {
      const aTime = Date.parse(String(a.published_at || a.created_at || "")) || 0;
      const bTime = Date.parse(String(b.published_at || b.created_at || "")) || 0;
      return bTime - aTime;
    });
    release = candidates[0];
  }
  if (!release || release.draft === true || release.prerelease === true) {
    throw new Error("No published release found for " + app);
  }
  const asset = (Array.isArray(release.assets) ? release.assets : [])
    .find((item: any) => item?.name === config.assetName);
  if (!asset?.url || !asset?.name) throw new Error("Expected APK asset is missing");
  const downloadUrl = proxyDownloadUrl(app, String(release.tag_name), supabaseUrl);
  return {
    tag_name: String(release.tag_name),
    name: String(release.name || release.tag_name),
    body: String(release.body || ""),
    published_at: release.published_at || null,
    version: app === "plus"
      ? String(release.tag_name).replace(/^sham-tv-plus-v/, "").split("+")[0]
      : String(release.tag_name).replace(/^v/, "").split("+")[0],
    buildNumber: Number(String(release.tag_name).split("+").pop()) || 0,
    apk_asset: {
      name: String(asset.name),
      size: Number(asset.size) || 0,
      browser_download_url: downloadUrl,
    },
    download_url: downloadUrl,
  };
}

async function readPublishedSetting(admin: any, app: AppName) {
  const { data, error } = await admin.from("app_settings")
    .select("setting_value")
    .eq("setting_key", APPS[app].settingKey)
    .maybeSingle();
  if (error) throw error;
  const value = data?.setting_value;
  if (!value || typeof value !== "object" || value.published !== true ||
      typeof value.release_tag !== "string" || !value.release_tag.trim()) {
    return null;
  }
  return value as Record<string, unknown>;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "GET" && req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") || "";
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  const githubToken = Deno.env.get("GITHUB_RELEASE_TOKEN") || "";
  if (!supabaseUrl || !anonKey || !serviceRoleKey) return json({ error: "Server configuration is incomplete" }, 500);
  if (!githubToken) return json({ error: "GITHUB_RELEASE_TOKEN is not configured in Supabase Edge Function secrets" }, 503);

  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  const url = new URL(req.url);
  let body: Record<string, unknown> = {};
  if (req.method === "POST") {
    try { body = await req.json(); } catch { return json({ error: "Invalid JSON body" }, 400); }
  }
  const action = String(body.action || url.searchParams.get("action") || "");
  const appValue = String(body.app || url.searchParams.get("app") || "");
  if (!validApp(appValue)) return json({ error: "app must be regular or plus" }, 400);
  const app: AppName = appValue;

  try {
    if (action === "latest") {
      if (!(await isAdmin(req, supabaseUrl, anonKey))) return json({ error: "Admin access required" }, 403);
      return json(await findRelease(app, null, githubToken, supabaseUrl));
    }

    if (action === "published") {
      const setting = await readPublishedSetting(admin, app);
      if (!setting) return json({ published: false });
      const release = await findRelease(app, String(setting.release_tag), githubToken, supabaseUrl);
      return json({
        ...release,
        published: true,
        force_update: setting.force_update === true,
        release_notes: String(setting.release_notes || ""),
      });
    }

    if (action === "download") {
      const requestedTag = url.searchParams.get("tag") || "";
      const setting = await readPublishedSetting(admin, app);
      if (!setting || String(setting.release_tag) !== requestedTag) {
        return json({ error: "This release is not currently published" }, 404);
      }
      const release = await githubRequest("releases/tags/" + encodeURIComponent(requestedTag), githubToken);
      const asset = (Array.isArray(release.assets) ? release.assets : [])
        .find((item: any) => item?.name === APPS[app].assetName);
      if (!asset?.url) return json({ error: "APK asset not found" }, 404);
      const response = await fetch(String(asset.url), {
        headers: {
          Authorization: "Bearer " + githubToken,
          Accept: "application/octet-stream",
          "X-GitHub-Api-Version": "2022-11-28",
          "User-Agent": "SHAM-TV-Release-Proxy",
        },
      });
      if (!response.ok || !response.body) {
        return json({ error: "GitHub APK download failed (" + response.status + ")" }, 502);
      }
      return new Response(response.body, {
        status: 200,
        headers: {
          ...corsHeaders,
          "Content-Type": "application/vnd.android.package-archive",
          "Content-Disposition": 'attachment; filename="' + APPS[app].assetName + '"',
          "Cache-Control": "private, no-store",
        },
      });
    }

    return json({ error: "Unsupported action" }, 400);
  } catch (error) {
    return json({ error: error instanceof Error ? error.message : "Release proxy failed" }, 502);
  }
});