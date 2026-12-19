// Vercel serverless function: anropar Claude med Nicklas egen API-nyckel.
// Bara inloggade som finns i recipe_users (lägst "Lägga till och ändra") får använda den.

const MODEL = process.env.CLAUDE_MODEL || "claude-sonnet-5-5";
// Billigare modell för enkla uppgifter (sortering, sökord, namn, utläsning av recept från text)
const FAST_MODEL = process.env.CLAUDE_FAST_MODEL || "claude-haiku-5-5";
const MAX_IMAGES = 6;
const MAX_IMAGE_B64 = 1_500_000; // ca 1,1 MB per bild efter base64

module.exports = async (req, res) => {
  if (req.method !== "POST") return res.status(405).json({ error: "Endast POST" });

  const { SUPABASE_URL, SUPABASE_ANON_KEY, ANTHROPIC_API_KEY } = process.env;
  if (!SUPABASE_URL || !SUPABASE_ANON_KEY || !ANTHROPIC_API_KEY) {
    return res.status(500).json({ error: "Servern saknar inställningar (miljövariabler i Vercel)." });
  }

  // 1. Vem frågar? Kontrollera inloggningen mot Supabase.
  const token = String(req.headers.authorization || "").replace(/^Bearer\s+/i, "");
  if (!token) return res.status(401).json({ error: "Inte inloggad" });
  // AI-nivå per användare (supabase/ai-level.sql): none / haiku / sonnet. Saknas funktionen gäller rollen som förut.
  let level = "sonnet";
  try {
    const rpc = (fn) => fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
      method: "POST",
      headers: { apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: "{}",
    });
    const lv = await rpc("recipe_my_ai");
    if (lv.ok) {
      level = await lv.json();
      if (!level) return res.status(403).json({ error: "Du har inte behörighet" });
    } else if (lv.status === 401 || lv.status === 403) {
      return res.status(401).json({ error: "Inloggningen gick inte att verifiera" });
    } else {
      const check = await rpc("recipe_my_role");
      if (!check.ok) return res.status(401).json({ error: "Inloggningen gick inte att verifiera" });
      const role = await check.json();
      if (!["contributor", "editor", "admin"].includes(role)) {
        return res.status(403).json({ error: role === "viewer" ? "Läsbehörighet kan inte använda AI" : "Du har inte behörighet" });
      }
    }
    if (level === "none") return res.status(403).json({ error: "Du har inte behörighet att använda Pappa (AI). Fråga Nicklas." });
  } catch {
    return res.status(502).json({ error: "Kunde inte nå Supabase" });
  }

  let body = req.body;
  if (typeof body === "string") { try { body = JSON.parse(body); } catch { body = {}; } }
  body = body || {};

  // Dagsgräns per användare (supabase/sakerhet.sql). Saknas funktionen släpps anropet igenom som förut.
  try {
    const t = await fetch(`${SUPABASE_URL}/rest/v1/rpc/recipe_ai_tick`, {
      method: "POST",
      headers: { apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: JSON.stringify({ p_web: !!(body.web || body.fetchUrl) }),
    });
    if (t.ok) {
      const u = await t.json();
      if (u && u.ok === false) {
        return res.status(429).json({ error: u.why === "web"
          ? "Pappa har sökt på nätet många gånger i dag. Försök igen i morgon."
          : "Pappa har svarat på väldigt många frågor i dag. Försök igen i morgon." });
      }
    }
  } catch {}

  // 2. Bygg frågan: en konversation, eventuellt med bilder i första meddelandet.

  let messages = Array.isArray(body.messages) ? body.messages : [];
  messages = messages
    .filter((m) => m && (m.role === "user" || m.role === "assistant") && typeof m.content === "string" && m.content.trim())
    .slice(-12)
    .map((m) => ({ role: m.role, content: m.content.slice(0, 30000) }));
  if (!messages.length || messages[messages.length - 1].role !== "user") {
    return res.status(400).json({ error: "Tom fråga" });
  }

  const images = (Array.isArray(body.images) ? body.images : [])
    .filter((i) => i && /^image\/(jpeg|png|webp|gif)$/.test(i.media_type) && typeof i.data === "string" && i.data.length <= MAX_IMAGE_B64)
    .slice(0, MAX_IMAGES);
  if (images.length) {
    const first = messages.findIndex((m) => m.role === "user");
    messages[first] = {
      role: "user",
      content: [
        ...images.map((i) => ({ type: "image", source: { type: "base64", media_type: i.media_type, data: i.data } })),
        { type: "text", text: messages[first].content },
      ],
    };
  }
  const maxTokens = body.mode === "json" ? 8000 : 2000;

  // 3. Fråga Claude.
  try {
    const r = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: {
        "x-api-key": ANTHROPIC_API_KEY,
        "anthropic-version": "2023-06-01",
        "content-type": "application/json",
        ...(body.fetchUrl ? { "anthropic-beta": "web-fetch-2025-09-10" } : {}),
      },
      body: JSON.stringify({
        model: level === "haiku" || (body.fast && !body.web && !body.fetchUrl) ? FAST_MODEL : MODEL, max_tokens: body.web || body.fetchUrl ? 6000 : maxTokens, messages,
        // Webbsökning (Claudes egen sökfunktion) – används när receptboken inte har något som passar
        ...(body.web ? { tools: [{ type: "web_search_20250305", name: "web_search", max_uses: 3, user_location: { type: "approximate", country: "SE" } }] } : {}),
        // Claude hämtar en sida själv – reserv när vår server blockeras av sajten
        ...(body.fetchUrl ? { tools: [{ type: "web_fetch_20250910", name: "web_fetch", max_uses: 2, max_content_tokens: 30000 }] } : {}),
      }),
    });
    const j = await r.json().catch(() => ({}));
    if (!r.ok) {
      const msg = (j.error && j.error.message) || `Claude svarade ${r.status}`;
      return res.status(r.status === 429 ? 429 : 502).json({ error: msg });
    }
    const text = (j.content || []).filter((c) => c.type === "text").map((c) => c.text).join("").trim();
    if (!text) return res.status(502).json({ error: "Tomt svar från Claude" });
    return res.status(200).json({ text, truncated: j.stop_reason === "max_tokens" });
  } catch {
    return res.status(502).json({ error: "Kunde inte nå Claude" });
  }
};
