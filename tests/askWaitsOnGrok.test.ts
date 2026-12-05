// 0354: a figure waiting on Grok's approval stays asked. 407 N Stone Street, Augusta: the clock asked for the rule's
// figure, took the ask back on its next pass (the step "approve" was not in its list of steps that wait on a yes) and
// asked again on the one after, 59 times in 29 hours. On the real migrations.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')

let db: PGlite
const rows = async <T>(sql: string, params: unknown[] = []) => (await db.query<T>(sql, params)).rows
const one = async <T>(sql: string, params: unknown[] = []) => (await rows<{ r: T }>(`select ${sql} as r`, params))[0].r

type Next = { step: string; who: string; say: string }
type Res = { ok: boolean; reason?: string; offer?: { offer_id: string; next: Next }; approved?: number }
const next = (lead: string) => one<Next>(`(select public.text_offer_view(o, now()) from public.text_offers o where o.lead_id = $1 and o.status = 'open')`, [lead])
const state = async (lead: string) => (await rows<{ asked: boolean; ask_number: string | null; n: number }>(
  `select asked_at is not null as asked, ask_number::text,
          (select count(*)::int from jsonb_array_elements(rounds) x where x->>'what' = 'asked') as n
     from public.text_offers where lead_id = $1 and status = 'open'`, [lead]))[0]
const tick = () => one(`public.text_offer_tick(now())`)

let lead: string
let offer: string

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATION)
  await db.exec(`insert into public.team_members (email, role, person, display_name) values
    ('colin@example.com', 'owner', 'colin', 'Colin'), ('thalia@example.com', 'caller', 'thalia', 'Thalia') on conflict do nothing`)
  await db.exec(`update public.campaign_control set day_rules_on = false where id = 1`)
  await one(`public.text_offer_grok_set(true, 'desk', 'Colin 2026-12-01: Grok approves, Muse sends')`)
  lead = (await rows<{ id: string }>(
    `insert into public.leads (wpie_owner_id, owner_name, lane, stage, property_address, locked_to, mailing_state)
     values (-901, 'STONE OWNER', 'flip', 'ai_qualifying', '407 Ask St', 'thalia', 'WI') returning id`))[0].id
  const o = await one<Res>(`public.agent_offer_open($1, 'asked_number', 'what would you pay', '4145550001', 'Muse')`, [lead])
  offer = o.offer!.offer_id
  const u = await one<Res>(`public.agent_offer_update($1::jsonb, 'Muse')`, [JSON.stringify({
    offer_id: offer, condition_words: 'It needs work, a lot of updating', repair_level: 'medium', sqft: 1271, arv: 230000, arv_basis: 'three sold nearby',
    comps: [225000, 230000, 235000].map((p, i) => ({ address: `${i + 1} Comp St`, sold_price: p, sold_date: '2026-09-01', sqft: 1250 })) })])
  expect(u.ok, u.reason).toBe(true)
}, 120_000)

describe('a figure from the seller\'s own words waits on Grok', () => {
  it('is asked once and stays asked, pass after pass of the clock', async () => {
    await tick()
    const first = await state(lead)
    expect(first.asked).toBe(true)
    expect(first.n).toBe(1)
    expect(await next(lead)).toMatchObject({ step: 'approve', who: 'grok' })
    for (let i = 0; i < 4; i += 1) await tick()
    const later = await state(lead)
    expect(later).toMatchObject({ asked: true, n: 1, ask_number: first.ask_number })
    expect(await next(lead)).toMatchObject({ step: 'approve', who: 'grok' })
  })
  it('a figure that changes while it waits is asked again, once', async () => {
    const before = await state(lead)
    const u = await one<Res>(`public.agent_offer_update($1::jsonb, 'Muse')`, [JSON.stringify({ offer_id: offer, repair_level: 'heavy' })])
    expect(u.ok, u.reason).toBe(true)
    for (let i = 0; i < 3; i += 1) await tick()
    const after = await state(lead)
    expect(after.asked).toBe(true)
    expect(after.ask_number).not.toBe(before.ask_number)
    expect(after.n).toBe(before.n + 1)
    expect(await next(lead)).toMatchObject({ step: 'approve', who: 'grok' })
  })
  it('and Grok can approve it', async () => {
    const s = await state(lead)
    const r = await one<Res>(`public.agent_offer_approve($1::jsonb, 'Grok')`, [JSON.stringify({ offer_id: offer, number: Number(s.ask_number), basis: 'The rule figure from her own words: a lot of updating, heavy work.' })])
    expect(r.ok, r.reason).toBe(true)
    expect(r.offer!.next).toMatchObject({ step: 'send_number', who: 'muse' })
    await tick()
    expect(await next(lead)).toMatchObject({ step: 'send_number', who: 'muse' })
  })
})
