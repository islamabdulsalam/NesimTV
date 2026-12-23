import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

async function verifyAdmin(db: any, req: Request): Promise<boolean> {
  const authorization = req.headers.get("authorization") || "";
  const match = authorization.match(/^Bearer\s+(.+)$/i);
  if (!match) return false;
  const { data, error } = await db.auth.getUser(match[1]);
  if (error || !data?.user) return false;
  const user = data.user as any;
  return user.id === "dda16adb-3b6e-4244-a028-83df88b7801d" ||
    ["admin", "manager"].includes(String(user.app_metadata?.role || ""));
}

async function cleanupPausedBuiltinSources(db:any) {
  const {data,error}=await db.rpc("sham_cleanup_paused_builtin_tv_sources");
  if(error) throw new Error("Paused built-in source cleanup: " + JSON.stringify(error));
  return data;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const url = Deno.env.get("SUPABASE_URL");
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) return json({ error: "Server configuration missing" }, 500);
  const db: any = createClient(url, key, { auth: { autoRefreshToken: false, persistSession: false } });
  if (!await verifyAdmin(db, req)) return json({ error: "Unauthorized" }, 401);

  let body: Record<string, unknown> = {};
  try { body = await req.json(); } catch {}
  try {
    if (body.mode === "status") {
      const { data, error } = await db.from("tv_source_global_settings")
        .select("built_in_import_enabled").eq("id", "global").maybeSingle();
      if (error) throw error;
      return json({ ok: true, mode: "status", enabled: data?.built_in_import_enabled !== false });
    }

    if (body.mode !== "set" || typeof body.enabled !== "boolean") {
      return json({ error: "Expected mode=status or mode=set with a boolean enabled value" }, 400);
    }

    const enabled = body.enabled;
    const { error: settingError } = await db.from("tv_source_global_settings").upsert({
      id: "global",
      built_in_import_enabled: enabled,
      updated_at: new Date().toISOString(),
    }, { onConflict: "id" });
    if (settingError) throw settingError;

    const cleanup = !enabled ? await cleanupPausedBuiltinSources(db) : null;

    return json({ ok: true, mode: "set", enabled, hiddenImmediately: !enabled, cleanup });
  } catch (error) {
    return json({ ok: false, error: error instanceof Error ? error.message : JSON.stringify(error) }, 500);
  }
});
