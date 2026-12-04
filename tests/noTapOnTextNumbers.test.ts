// 0353 (Colin 2026-12-04: "sure send but make sure to say it'll depend on condition or some shit, also remove the
// blocker for sending offers, a written text means fuck all"). With the tap off, a card the Deal sheet would send to
// Colin is Grok's to approve like any other; his pass is still his; his own number on the sheet is the most a text may
// say. With say_depends on, the first text that puts a figure to a seller must say it depends on the condition.
// On the real migrations.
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

type Next = { step: string; who: string; say: string; gate?: string }
type Row = { offer_id: string; next: Next }
type Res = { ok: boolean; reason?: string; offer?: Row; sent_to?: string; approved?: number }
const open = (lead: string, words: string) => one<Res>(`public.agent_offer_open($1, 'asked_number', $2, '4145550001', 'Muse')`, [lead, words])
const update = (p: object, who = 'Grok') => one<Res>(`public.agent_offer_update($1::jsonb, $2)`, [JSON.stringify(p), who])
const approve = (p: object) => one<Res>(`public.agent_offer_approve($1::jsonb, 'Grok')`, [JSON.stringify(p)])
const problem = (lead: string, body: string) => one<string | null>(`public.text_rule_problem($1, $2, 0, now())`, [lead, body])
const next = async (lead: string) => one<Next>(`(select public.text_offer_view(o, now()) from public.text_offers o where o.lead_id = $1 and o.status = 'open')`, [lead])
const okBy = async (lead: string) => (await rows<{ ok_by: string | null }>(`select ok_by from public.text_offers where lead_id = $1 and status = 'open'`, [lead]))[0].ok_by
const tap = (on: boolean, depends: boolean, by = 'desk', why = 'Colin 2026-12-04: remove the blocker for sending offers') =>
  one<{ ok: boolean; reason?: string }>(`public.text_offer_tap_set($1, $2, $3, $4)`, [on, depends, by, why])

const comps = [200000, 205000, 210000].map((p, i) => ({ address: `${10 + i} Near St`, sold_price: p, sold_date: `2026-0${i + 6}-15`, sqft: 1400 }))
const COMP = { arv: 210000, arv_basis: 'three sold on the next streets', comps, sqft: 1400 }
const STREET = { image_date: 'June 2026', seen: [{ item: 'roof', cost: 12000, note: 'shingles curling' }] }
const PRICES = [{ inside: 'Inside light', repairs: 33000, repairs_basis: 'roof + paint and floors', open: 103500, top: 114000 },
  { inside: 'Inside heavy', repairs: 96000, repairs_basis: 'roof + a full gut', open: 40500, top: 51000 }]
const BASIS = 'Three sold within two blocks carry the value; they have said nothing about the inside, so the light row.'

const C: Record<string, string> = {}
let n = 700
const card = async (owner: string) => {
  n += 1
  return (await rows<{ id: string }>(
    `insert into public.leads (wpie_owner_id, owner_name, lane, stage, property_address, locked_to, mailing_state)
     values ($1, $2, 'flip', 'ai_qualifying', $3, 'thalia', 'WI') returning id`, [-n, owner, `${n} Tap St`]))[0].id
}
const valued = async (lead: string, kind = 'manufactured') => {
  const o = (await open(lead, 'what would you pay')).offer!
  const r = await update({ offer_id: o.offer_id, ...COMP, property_kind: kind, street: STREET, call_prices: PRICES })
  expect(r.ok, r.reason).toBe(true)
  return r.offer!
}

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATION)
  await db.exec(`insert into public.team_members (email, role, person, display_name) values
    ('colin@example.com', 'owner', 'colin', 'Colin'), ('thalia@example.com', 'caller', 'thalia', 'Thalia') on conflict do nothing`)
  await db.exec(`update public.campaign_control set day_rules_on = false where id = 1`)
  await one(`public.text_offer_grok_set(true, 'desk', 'Colin 2026-12-01: Grok approves, Muse sends')`)
  for (const k of ['before', 'trailer', 'pass', 'his', 'words']) C[k] = await card(k.toUpperCase() + ' OWNER')
}, 120_000)

describe('until it is said, nothing changes', () => {
  it('a card the Deal sheet sends to Colin still goes to his phone', async () => {
    expect(await one<boolean>(`(select colin_tap from public.text_offer_rules where id = 1)`)).toBe(true)
    expect((await valued(C.before)).next).toMatchObject({ step: 'propose', who: 'grok' })
  })
  it('the switch wants a name and a reason', async () => {
    expect((await tap(false, true, '', '')).ok).toBe(false)
    expect((await tap(false, true)).ok).toBe(true)
  })
})

describe('with the tap off', () => {
  it('the same kind of card is Grok\'s to approve, inside the same bounds', async () => {
    expect(await next(C.before)).toMatchObject({ step: 'approve', who: 'grok' })
    const o = await valued(C.trailer)
    expect(o.next).toMatchObject({ step: 'approve', who: 'grok' })
    expect((await approve({ offer_id: o.offer_id, number: 120000, inside: 'Inside light', basis: BASIS })).reason).toContain('is above')
    const r = await approve({ offer_id: o.offer_id, number: 103500, inside: 'Inside light', basis: BASIS })
    expect(r).toMatchObject({ ok: true, approved: 103500 })
    expect(r.offer!.next).toMatchObject({ step: 'send_number', who: 'muse' })
    expect(await okBy(C.trailer)).toBe('grok')
  })
  it('a card Colin passed on is still his', async () => {
    await db.query(`insert into public.deal_sheets (lead_id, colin_pass) values ($1, true)`, [C.pass])
    const o = await valued(C.pass, 'site_built')
    expect(o.next).toMatchObject({ step: 'propose', who: 'grok' })
    expect(o.next.say).toContain('Colin passed on the Deal sheet')
  })
  it('his own number on the Deal sheet is the most a text may say', async () => {
    await db.query(`insert into public.deal_sheets (lead_id, colin_open, colin_top) values ($1, 80000, 90000)`, [C.his])
    const o = await valued(C.his, 'site_built')
    expect(o.next).toMatchObject({ step: 'approve', who: 'grok' })
    const no = await approve({ offer_id: o.offer_id, number: 103500, inside: 'Inside light', basis: BASIS })
    expect(no.ok).toBe(false)
    expect(no.reason).toContain('Colin\'s own number on the Deal sheet ($80,000)')
    expect(await approve({ offer_id: o.offer_id, number: 80000, inside: 'Inside light', basis: BASIS })).toMatchObject({ ok: true, approved: 80000 })
  })
})

describe('the first text with a figure says it depends on the condition', () => {
  it('refused without it, taken with it', async () => {
    expect(await problem(C.trailer, 'I could do $103,500')).toContain('depends on the condition')
    expect(await problem(C.trailer, 'I would be around $103,500, and that depends on the condition inside')).toBeNull()
    expect(await problem(C.trailer, 'Going by the outside I would be around $103,500, depending on the inside')).toBeNull()
    expect(await problem(C.trailer, 'Roughly $103,500 depending on what shape it is in')).toBeNull()
  })
  it('a figure they were already texted can be repeated plainly', async () => {
    await db.query(`insert into public.messages (lead_id, direction, channel, body, status, sent_at)
      values ($1, 'out', 'sms', 'I would be around $103,500, and that depends on the condition inside', 'delivered', now())`, [C.trailer])
    expect(await problem(C.trailer, 'So does $103,500 work for you?')).toBeNull()
  })
  it('a figure nobody approved is still refused first', async () => {
    expect(await problem(C.trailer, 'I could do $110,000, depending on the condition')).toContain('not a figure')
  })
  it('the step that says to text the number says so, also for a figure from the seller\'s own words', async () => {
    const o = (await open(C.words, 'what is your number')).offer!
    await update({ offer_id: o.offer_id, condition_words: 'needs a lot, kitchen is original', repair_level: 'medium', sqft: 1271, arv: 230000, arv_basis: 'three sold nearby',
      comps: [225000, 230000, 235000].map((p, i) => ({ address: `${i + 1} Comp St`, sold_price: p, sold_date: '2026-09-01', sqft: 1250 })) }, 'Muse')
    const ok = await approve({ offer_id: o.offer_id, number: 111400, basis: 'The rule figure from her own words: kitchen original, medium work.' })
    expect(ok.offer!.next).toMatchObject({ step: 'send_number', who: 'muse' })
    expect(ok.offer!.next.say).toContain('depends on the condition inside')
  })
})
