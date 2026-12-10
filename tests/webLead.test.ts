// 0364: a seller who fills the form on the seller site (wicashhomebuyers.com) becomes a card and dings whoever is
// working every two minutes until they dial. On the real migrations, like callNow.test.ts.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, beforeEach, describe, expect, it, vi } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'
import { callNowMessage, type CallNowDing } from '../supabase/functions/_shared/callNow'
import { handleWebLead, MIN_FILL_MS } from '../supabase/functions/_shared/webLead'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')
const T = (hhmm: string, day = '2026-11-24') => `${day}T${hhmm}:00-06:00`       // Central, Tuesday Nov 24
const plus = (iso: string, min: number) => new Date(new Date(iso).getTime() + min * 60_000).toISOString()

let db: PGlite
const rows = async <R>(sql: string, params: unknown[] = []) => (await db.query<R>(sql, params)).rows
const rpc = async (fn: string, args: Record<string, unknown>) => {
  const names = Object.keys(args)
  try {
    const r = await db.query<{ r: unknown }>(`select public.${fn}(${names.map((n, i) => `${n} => $${i + 1}`).join(', ')}) as r`, names.map((n) => args[n]))
    return { data: r.rows[0]?.r ?? null, error: null }
  } catch (e) { return { data: null, error: { message: String(e) } } }
}
const claim = async (at: string) => ((await rpc('call_now_claim', { p_now: at })).data ?? []) as CallNowDing[]
const take = async (p: Record<string, unknown>) => (await rpc('web_lead_take', { p: JSON.stringify({ consent: true, ...p }) })).data as
  { ok: boolean; error?: string; lead_id?: string; match?: string; caller?: string; id?: string }
// the form came in at this time (web_lead_take stamps now(); the tests run on a fixed day)
const sentAt = (id: string, at: string) => db.query(`update public.web_leads set at = $2::timestamptz where id = $1`, [id, at])
let n = 400
const form = (extra: Record<string, unknown> = {}) => {
  n += 1
  return { name: `Pat Seller ${n}`, phone: `(262) 555-${String(1000 + n).slice(-4)}`, address: `${n} Website Way`, city: 'Racine', zip: '53403',
    situation: 'Behind on payments', message: 'Need to sell before spring', site: 'wicashhomebuyers.com', ip_key: `ip${n}`, ...extra }
}

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATION)
  await db.exec(`insert into public.team_members (email, role, person, display_name, alert_email) values
    ('colin@example.com', 'owner', 'colin', 'Colin', null), ('thalia@example.com', 'caller', 'thalia', 'Thalia', 'thalia.alerts@example.com'),
    ('adil@example.com', 'caller', 'adil', 'Tyler', 'tyler.alerts@example.com') on conflict (email) do update set alert_email = excluded.alert_email`)
  await db.exec(`delete from public.caller_off_weekly; delete from public.caller_off`)
  await db.exec(`delete from public.caller_call_hours;
    insert into public.caller_call_hours (person, days, t_from, t_to, updated_by) values ('thalia', '{1,2,3,4,5,6,7}', '14:00', '19:00', 'test'), ('adil', '{1,2,3,4,5,6,7}', '14:00', '19:00', 'test')`)
}, 120_000)
beforeEach(async () => {
  await db.exec(`delete from public.call_now_dings; delete from public.reply_drafts; delete from public.inbound_calls; delete from public.messages; delete from public.tasks;
    update public.campaign_control set call_now_dings = true, booked_call_dings = true, missed_call_dings = true, web_lead_dings = true where id = 1;
    delete from public.softphone_seen; insert into public.softphone_seen (person, first_at, last_at) values ('thalia', now(), '2027-01-01'), ('adil', now(), '2027-01-01')`)
})

describe('a form makes the card', () => {
  it('makes a new card for whoever is working, with their number, a call task first on the list, and no cold stage', async () => {
    const f = form()
    const r = await take(f)
    expect(r).toMatchObject({ ok: true, match: 'new_card' })
    expect(['thalia', 'adil']).toContain(r.caller)
    const [l] = await rows<{ owner_name: string; stage: string; source: string; locked_to: string; reasons_to_sell: string[]; notes: string }>(
      `select owner_name, stage::text, source, locked_to::text, reasons_to_sell, notes from public.leads where id = $1`, [r.lead_id])
    expect(l).toMatchObject({ owner_name: f.name, stage: 'reply_received', source: 'web', locked_to: r.caller, reasons_to_sell: ['Filled the website form'] })
    expect(l.notes).toContain('Behind on payments')
    const phones = await rows<{ v: string; source: string }>(`select value_normalized as v, source from public.contacts where lead_id = $1`, [r.lead_id])
    expect(phones).toEqual([{ v: `262555${String(1000 + n).slice(-4)}`, source: 'web' }])
    const tasks = await rows<{ owner: string; source: string; title: string }>(`select owner::text, source, title from public.tasks where lead_id = $1`, [r.lead_id])
    expect(tasks).toEqual([{ owner: r.caller, source: 'call_next', title: 'Filled the website form: call now' }])
  })

  it('a second form for the same house goes on the same card, with one task', async () => {
    const f = form()
    const a = await take(f)
    const b = await take({ ...f, phone: '414-555-0001', message: 'Also my brother owns half' })
    expect(b).toMatchObject({ ok: true, match: 'same_address', lead_id: a.lead_id })
    expect((await rows(`select 1 from public.tasks where lead_id = $1`, [a.lead_id])).length).toBe(1)
    expect((await rows(`select 1 from public.contacts where lead_id = $1`, [a.lead_id])).length).toBe(2)
  })

  it('puts a dead card back in play, and leaves a do-not-contact card to Colin with no ding', async () => {
    const dead = await take(form())
    await db.query(`update public.leads set stage = 'dead' where id = $1`, [dead.lead_id])
    const f = form()
    const dnc = await take(f)
    await db.query(`update public.leads set stage = 'dnc' where id = $1`, [dnc.lead_id])
    await db.exec(`delete from public.tasks`)
    const deadAddr = (await rows<{ a: string }>(`select property_address as a from public.leads where id = $1`, [dead.lead_id]))[0].a
    const again = await take(form({ address: deadAddr }))
    expect(again).toMatchObject({ ok: true, lead_id: dead.lead_id })
    expect((await rows<{ stage: string }>(`select stage::text from public.leads where id = $1`, [dead.lead_id]))[0].stage).toBe('reply_received')
    expect((await rows<{ event: string }>(`select event from public.belt_events where lead_id = $1`, [dead.lead_id])).map((x) => x.event)).toContain('reopened')
    const d2 = await take({ ...f })
    expect(d2).toMatchObject({ ok: true, match: 'dnc_card', lead_id: dnc.lead_id })
    expect((await rows<{ stage: string }>(`select stage::text from public.leads where id = $1`, [dnc.lead_id]))[0].stage).toBe('dnc')
    expect(await rows<{ owner: string; title: string }>(`select owner::text, title from public.tasks where lead_id = $1`, [dnc.lead_id]))
      .toEqual([{ owner: 'colin', title: 'Website form from a do-not-contact card' }])
  })

  it('refuses a form with no name, a bad phone, no house number or no consent, and a sixth form an hour from one connection', async () => {
    expect(await take(form({ name: ' ' }))).toMatchObject({ ok: false, error: 'name' })
    expect(await take(form({ phone: '555-1234' }))).toMatchObject({ ok: false, error: 'phone' })
    expect(await take(form({ address: 'Main Street' }))).toMatchObject({ ok: false, error: 'address' })
    expect(await take(form({ consent: false }))).toMatchObject({ ok: false, error: 'consent' })
    for (let i = 0; i < 5; i++) expect(await take(form({ ip_key: 'busy' }))).toMatchObject({ ok: true })
    expect(await take(form({ ip_key: 'busy' }))).toMatchObject({ ok: false, error: 'too_many' })
  })
})

describe('Colin gets a text of every form (0365)', () => {
  it('texts every field to Colin once, never for a TEST form', async () => {
    await db.exec(`truncate public.ops_alerts`)
    const r = await take(form({ email: 'pat@example.com', utm: { utm_source: 'facebook' } }))
    await take(form({ name: 'TEST Nobody' }))
    const texts = await rows<{ text: string }>(`select text from public.ops_alerts`)
    expect(texts).toHaveLength(1)
    const t = texts[0].text
    expect(t).toMatch(/^Website form, /)
    expect(t).toContain(`Name: Pat Seller ${n - 1}`)
    expect(t).toMatch(/Phone: \(262\) 555-\d{4}/)
    expect(t).toContain('Email: pat@example.com')
    expect(t).toContain(`Address: ${n - 1} Website Way, Racine, 53403`)
    expect(t).toContain('Situation: Behind on payments')
    expect(t).toContain('They wrote: Need to sell before spring')
    expect(t).toContain('Page: ')
    expect(t).toMatch(/New card, (Thalia|Tyler)'s\. Dinging (Thalia|Tyler) now\./)
    expect(t).toContain(`/lead/${r.lead_id}`)
    expect(t.toLowerCase()).not.toContain('cash')
    // a second form for the same house is texted too, as already a card
    const again = await take(form({ address: `${n - 1} Website Way` }))
    expect(again.lead_id).toBe(r.lead_id)
    expect((await rows<{ text: string }>(`select text from public.ops_alerts order by id desc limit 1`))[0].text).toMatch(/Already a card/)
  })
})

describe('the dings for a form', () => {
  it('dings at once and every two minutes, fifteen in all, then tells Colin; a dial stops it', async () => {
    const r = await take(form())
    const t0 = T('15:00')
    await sentAt(r.id as string, plus(t0, -1))
    const first = (await claim(t0)).filter((d) => d.lead_id === r.lead_id)
    expect(first).toHaveLength(1)
    expect(first[0]).toMatchObject({ kind: 'ding', why: 'web', n: 1, of: 15, person: r.caller, said: 'Behind on payments. Need to sell before spring' })
    expect(first[0].email).toBeTruthy()
    expect((await claim(plus(t0, 1))).filter((d) => d.lead_id === r.lead_id)).toEqual([])
    expect((await claim(plus(t0, 2))).filter((d) => d.lead_id === r.lead_id)[0]).toMatchObject({ why: 'web', n: 2, email: null })
    // a logged dial ends it
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'call', 'out', 'no_answer', 'dial', $2::timestamptz)`, [r.lead_id, plus(t0, 3)])
    expect((await claim(plus(t0, 4))).filter((d) => d.lead_id === r.lead_id)).toEqual([])
  })

  it('never dings a TEST form, and stays quiet when switched off', async () => {
    const t = await take(form({ name: 'TEST Website Form' }))
    const r = await take(form())
    const t0 = T('15:00')
    await sentAt(t.id as string, plus(t0, -1)); await sentAt(r.id as string, plus(t0, -1))
    await db.exec(`update public.campaign_control set web_lead_dings = false where id = 1`)
    const mine = (ds: CallNowDing[]) => ds.filter((d) => d.why === 'web' && (d.lead_id === r.lead_id || d.lead_id === t.lead_id))
    expect(mine(await claim(t0))).toEqual([])
    await db.exec(`update public.campaign_control set web_lead_dings = true where id = 1`)
    expect(mine(await claim(t0)).map((d) => d.lead_id)).toEqual([r.lead_id])
    expect((await rows(`select 1 from public.tasks where lead_id = $1`, [t.lead_id])).length).toBe(0)
  })

  it('shows on the Call now screen and list', async () => {
    const r = await take(form())
    const t0 = new Date().toISOString()
    await db.query(`select set_config('request.jwt.claims', $1, false)`, [JSON.stringify({ email: 'colin@example.com' })])
    const card = (await rpc('call_now_card', { p_lead_id: r.lead_id, p_now: t0 })).data as Record<string, unknown>
    expect(card.web_at).toBeTruthy()
    expect(card.said).toBe('Behind on payments. Need to sell before spring')
    const list = (await rpc('call_now_list', { p_now: t0 })).data as Record<string, unknown>[]
    expect(list.find((x) => x.lead_id === r.lead_id)).toMatchObject({ web: true, said: 'Behind on payments. Need to sell before spring' })
    await db.query(`select set_config('request.jwt.claims', '', false)`)
  })
})

describe('the words', () => {
  it('names the form, what they wrote and dials from the ding', () => {
    const d: CallNowDing = { id: 'x', kind: 'ding', why: 'web', lead_id: '11111111-1111-1111-1111-111111111111', person: 'thalia', email: 'a@b.c', n: 1, of: 15,
      owner_name: 'PAT SELLER', address: '12 Website Way', municipality: 'Racine', said: 'Behind on payments', warm_at: '2026-11-24T21:00:00Z' }
    const m = callNowMessage(d, 'https://app.example')
    expect(m.title).toBe('Website form, call now: Pat, 12 Website Way')
    expect(m.body).toContain('They filled the form at 3:00 PM and asked for a call. "Behind on payments"')
    expect(m.url).toBe('https://app.example/call-now/11111111-1111-1111-1111-111111111111#callnow-11111111-1111-1111-1111-111111111111')
    expect(callNowMessage({ ...d, n: 2 }, 'https://app.example').title).toMatch(/^Still waiting, website form/)
    const g = callNowMessage({ ...d, kind: 'gave_up', person: 'colin', n: 15, card_caller_name: 'Thalia' }, 'https://app.example')
    expect(g.body).toBe('Thalia was alerted 15 times and has not dialed. They filled the website form at 3:00 PM: "Behind on payments"')
  })
})

describe('the endpoint', () => {
  const ok = { name: 'Pat', phone: '2625551234', address: '1 A St', consent: true, t: 20_000 }
  const post = (body: unknown, origin: string | null = 'https://wicashhomebuyers.com', ip = '203.0.113.7') =>
    new Request('https://x.supabase.co/functions/v1/web-lead', { method: 'POST', body: typeof body === 'string' ? body : JSON.stringify(body),
      headers: { 'content-type': 'application/json', ...(origin ? { origin } : {}), 'x-forwarded-for': `${ip}, 10.0.0.1` } })

  it('answers the browser check, and refuses a page that is not ours', async () => {
    const r = await handleWebLead(new Request('https://x/f', { method: 'OPTIONS', headers: { origin: 'https://www.wicashhomebuyers.com' } }), { rpc: vi.fn() })
    expect(r.status).toBe(204)
    expect(r.headers.get('access-control-allow-origin')).toBe('https://www.wicashhomebuyers.com')
    const spy = vi.fn()
    expect((await handleWebLead(post(ok, 'https://evil.example'), { rpc: spy })).status).toBe(403)
    expect((await handleWebLead(post(ok, null), { rpc: spy })).status).toBe(403)
    expect(spy).not.toHaveBeenCalled()
  })

  it('drops a bot quietly: the hidden field, or a form filled faster than a person types', async () => {
    const spy = vi.fn()
    const a = await handleWebLead(post({ ...ok, hp: 'http://spam' }), { rpc: spy })
    const b = await handleWebLead(post({ ...ok, t: MIN_FILL_MS - 1 }), { rpc: spy })
    expect([a.status, b.status]).toEqual([200, 200])
    expect(await a.json()).toEqual({ ok: true })
    expect(spy).not.toHaveBeenCalled()
  })

  it('passes a real form on with the connection hashed, never kept', async () => {
    const spy = vi.fn(async () => ({ data: { ok: true }, error: null }))
    const r = await handleWebLead(post({ ...ok, utm: { utm_source: 'google', gclid: 'abc', evil: 'x' } }), { rpc: spy })
    expect(r.status).toBe(200)
    const sent = (spy.mock.calls[0] as unknown as [string, { p: Record<string, unknown> }])[1].p
    expect(sent).toMatchObject({ name: 'Pat', phone: '2625551234', address: '1 A St', consent: true, site: 'wicashhomebuyers.com', utm: { utm_source: 'google', gclid: 'abc' } })
    expect(JSON.stringify(sent)).not.toContain('203.0.113.7')
    expect(sent.ip_key).toMatch(/^[0-9a-f]{32}$/)
  })

  it('says no consent, too many and a refused form plainly', async () => {
    expect((await handleWebLead(post({ ...ok, consent: false }), { rpc: vi.fn() })).status).toBe(400)
    expect((await handleWebLead(post(ok), { rpc: async () => ({ data: { ok: false, error: 'too_many' }, error: null }) })).status).toBe(429)
    const bad = await handleWebLead(post(ok), { rpc: async () => ({ data: { ok: false, error: 'phone' }, error: null }) })
    expect([bad.status, await bad.json()]).toEqual([400, { ok: false, error: 'phone' }])
    expect((await handleWebLead(post('x'.repeat(9000)), { rpc: vi.fn() })).status).toBe(413)
  })
})
