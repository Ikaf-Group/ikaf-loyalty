// Sends an offer as a web push notification to every device of customers who agreed to receive offers.
// The caller must be the company admin: admin_push_targets runs with the caller's own token and checks that.
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2";

const VAPID_PUBLIC = "BI3C2dlVUoyGw5UuBsJvmJn7wt7DICVLEMMlpPjdnj8wkM45BJj12esTHdqfOLl5L8THB1KOgBrwP80E-WDEU_k";
const APP_URL = "https://ikaf-group.github.io/ikaf-loyalty/";
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  try {
    const { company_code, offer_id } = await req.json();
    const url = Deno.env.get("SUPABASE_URL")!;
    const asUser = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, {
      global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
    });
    const { data, error } = await asUser.rpc("admin_push_targets", { p_company_code: company_code, p_offer: offer_id });
    if (error) return json({ error: error.message }, 400);

    const service = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
    const { data: priv, error: e2 } = await service.rpc("push_vapid_private");
    if (e2 || !priv) return json({ error: "push key missing" }, 500);
    webpush.setVapidDetails("mailto:info@ikaf.net", VAPID_PUBLIC, priv as string);

    const o = data.offer;
    const payload = JSON.stringify({
      tag: "offer-" + o.id,
      url: APP_URL + "?view=offers",
      image: o.image || null,
      ar: { title: o.title, body: o.body },
      en: { title: o.title_en, body: o.body_en },
    });

    const targets = data.targets as { id: number; endpoint: string; p256dh: string; auth: string }[];
    const ok: number[] = [], gone: number[] = [];
    let failed = 0;
    for (let i = 0; i < targets.length; i += 25) {
      await Promise.all(targets.slice(i, i + 25).map(async (t) => {
        try {
          await webpush.sendNotification({ endpoint: t.endpoint, keys: { p256dh: t.p256dh, auth: t.auth } }, payload, { TTL: 86400 });
          ok.push(t.id);
        } catch (err) {
          const code = (err as { statusCode?: number }).statusCode;
          if (code === 404 || code === 410) gone.push(t.id); else failed++;
        }
      }));
    }
    await asUser.rpc("admin_push_report", { p_company_code: company_code, p_offer: offer_id, p_ok: ok, p_gone: gone });
    return json({ devices: targets.length, sent: ok.length, removed: gone.length, failed });
  } catch (err) {
    return json({ error: String((err as Error).message || err) }, 500);
  }
});
