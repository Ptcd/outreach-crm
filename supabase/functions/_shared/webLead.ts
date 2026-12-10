// The seller site's form (0364; wicashhomebuyers.com, Colin 2026-12-10). A seller fills it, the site posts here, and
// web_lead_take makes or finds the card, puts the call at the top of the caller's list and the Call now dings start on
// the next minute (why = 'web'). This only checks the post and passes it on. Nothing here texts or calls anyone.
//
// What is refused before the database: a post from a page that is not ours (by Origin), a body over 8 KB, no consent.
// What is dropped quietly (answered "ok" so a bot learns nothing): the hidden field filled, or a form sent faster
// than a person can type. The connection's address is never kept: only a hash of it, to count five forms an hour.

export type Rpc = (fn: string, args: Record<string, unknown>) => Promise<{ data: unknown; error: { message: string } | null }>

export const SITE_ORIGINS = [/^https:\/\/(www\.)?wicashhomebuyers\.com$/, /^https:\/\/wicashhomebuyers[a-z0-9-]*\.vercel\.app$/, /^http:\/\/localhost:\d+$/, /^http:\/\/127\.0\.0\.1:\d+$/]
export const MIN_FILL_MS = 3000
export const MAX_BODY = 8192

export function corsFor(origin: string | null): Record<string, string> {
  const ok = !!origin && SITE_ORIGINS.some((re) => re.test(origin))
  return {
    'Access-Control-Allow-Origin': ok ? (origin as string) : 'https://wicashhomebuyers.com',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Allow-Headers': 'content-type',
    'Access-Control-Max-Age': '86400',
    Vary: 'Origin',
  }
}

async function hashIp(ip: string): Promise<string> {
  const bytes = new TextEncoder().encode(`web-lead:${ip}`)
  const d = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))
  return Array.from(d.slice(0, 16)).map((b) => b.toString(16).padStart(2, '0')).join('')
}

const str = (v: unknown, n: number) => (typeof v === 'string' ? v.slice(0, n) : '')

export async function handleWebLead(req: Request, deps: { rpc: Rpc }): Promise<Response> {
  const origin = req.headers.get('origin')
  const cors = corsFor(origin)
  const json = (status: number, body: Record<string, unknown>) =>
    new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } })
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: cors })
  if (req.method !== 'POST') return json(405, { ok: false, error: 'method' })
  if (!origin || !SITE_ORIGINS.some((re) => re.test(origin))) return json(403, { ok: false, error: 'origin' })
  const raw = await req.text()
  if (raw.length > MAX_BODY) return json(413, { ok: false, error: 'too_big' })
  let b: Record<string, unknown>
  try { b = JSON.parse(raw) } catch { return json(400, { ok: false, error: 'json' }) }
  if (!b || typeof b !== 'object') return json(400, { ok: false, error: 'json' })
  // a bot: answer as if it worked, keep nothing
  if (str(b.hp, 200).trim() !== '' || (typeof b.t === 'number' && b.t < MIN_FILL_MS)) return json(200, { ok: true })
  if (b.consent !== true) return json(400, { ok: false, error: 'consent' })
  const ip = (req.headers.get('x-forwarded-for') ?? '').split(',')[0].trim() || req.headers.get('cf-connecting-ip') || ''
  const utm = b.utm && typeof b.utm === 'object' && !Array.isArray(b.utm)
    ? Object.fromEntries(Object.entries(b.utm as Record<string, unknown>).filter(([k, v]) => /^(utm_[a-z]+|gclid|gbraid|wbraid|ref)$/.test(k) && typeof v === 'string').map(([k, v]) => [k, (v as string).slice(0, 200)]))
    : {}
  const r = await deps.rpc('web_lead_take', { p: {
    name: str(b.name, 200), phone: str(b.phone, 40), email: str(b.email, 200), address: str(b.address, 250), city: str(b.city, 100),
    zip: str(b.zip, 12), situation: str(b.situation, 100), message: str(b.message, 2000), consent: true,
    consent_text: str(b.consent_text, 800), page: str(b.page, 300), site: origin.replace(/^https?:\/\//, ''), utm,
    ip_key: ip ? await hashIp(ip) : null, user_agent: (req.headers.get('user-agent') ?? '').slice(0, 300),
  } })
  if (r.error) return json(500, { ok: false, error: 'server' })
  const d = (r.data ?? {}) as { ok?: boolean; error?: string }
  if (!d.ok) return json(d.error === 'too_many' ? 429 : 400, { ok: false, error: d.error ?? 'refused' })
  return json(200, { ok: true })
}
