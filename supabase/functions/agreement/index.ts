// agreement: a work agreement (0341), a contract with no card. Colin 2026-11-30: "Write a contract for installing lvp
// and quarter round ... Sign for me company name welivewi llc ... and send email to esign".
// The company signs with the name and signature it keeps for offers (offer_standards); the other party gets the same
// private link, consent, signature, sealed PDF and certificate a seller gets (the page is /sign/<token>, the function
// behind it is contract-sign). Nothing here touches a card, a deal, the callers or a seller.
// Who may ask: an owner login, or the desk through public.agreement_send, which calls here with the cron secret.
// The actions are in _shared/contractApi.ts (handleAgreement).
import { createClient } from 'npm:@supabase/supabase-js@2.56.1'
import { handleAgreement } from '../_shared/contractApi.ts'
import { contractPorts, who } from '../_shared/contractDeno.ts'

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-wpie-cron-secret',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS })
  const json = (body: unknown, status = 200) => Response.json(body, { status, headers: CORS })
  if (req.method !== 'POST') return json({ ok: false, reason: 'POST only' }, 405)
  const ports = contractPorts()
  const body = await req.json().catch(() => ({})) as Record<string, unknown>

  let actor = ''
  let actorId: string | null = null
  const cron = req.headers.get('x-wpie-cron-secret')
  if (cron) {
    const ok = await ports.rpc('cron_secret_ok', { p_secret: cron })
    if (ok.error || ok.data !== true) return json({ ok: false, reason: 'forbidden' }, 403)
    actor = 'WPIE desk, for Colin'
  } else {
    const asUser = createClient(Deno.env.get('SUPABASE_URL') ?? '', Deno.env.get('SUPABASE_ANON_KEY') ?? '', {
      global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } }, auth: { persistSession: false } })
    const u = await asUser.auth.getUser()
    const email = (u.data.user?.email ?? '').toLowerCase()
    const me = email ? await asUser.from('team_members').select('person, role, display_name').eq('email', email).maybeSingle() : { data: null }
    if (!me.data || me.data.role !== 'owner' || me.data.person === 'muse') return json({ ok: false, reason: 'Only Colin sends an agreement.' }, 403)
    actor = String(me.data.display_name || 'Colin')
    actorId = u.data.user?.id ?? null
  }
  const r = await handleAgreement(ports, body, { actor, actorId, ...who(req) })
  return json(r.body, r.status)
})
