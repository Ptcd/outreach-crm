// 0345 (Colin 2026-12-01: "setup the system so grok is allowed to approve offers to muse to send out, muse has to get
// the offer from grok"). With the switch on: the rule no longer OKs a figure by itself; a seller who asked for a number
// gets one without the condition question first, from the row of the prices Grok names; the server holds Grok to that
// row; a card that is Colin's to price goes to him with Grok's number; Colin is told of each. On the real migrations.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'
import { offerPingMessage } from '../supabase/functions/_shared/textOffers'
import { TOOLS } from '../supabase/functions/_shared/agentDoor'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')
const COLIN = { email: 'colin@example.com', role: 'authenticated' }
const NOON = '2026-12-02 18:00:00+00'   // a Wednesday, noon Central: outside quiet hours

let db: PGlite
const rows = async <T>(sql: string, params: unknown[] = []) => (await db.query<T>(sql, params)).rows
const one = async <T>(sql: string, params: unknown[] = []) => (await rows<{ r: T }>(`select ${sql} as r`, params))[0].r
const as = (who: object | null) => db.query(`select set_config('request.jwt.claims', $1, false)`, [who ? JSON.stringify(who) : ''])

type Next = { step: string; who: string; say: string; gate?: string }
type Row = { offer_id: string; next: Next; numbers: Record<string, unknown> }
type Res = { ok: boolean; reason?: string; offer?: Row; sent_to?: string; approved?: number }
const open = (lead: string, words: string, trigger = 'asked_number') => one<Res>(`public.agent_offer_open($1, $2, $3, '4145550001', 'Muse')`, [lead, trigger, words])
const update = (p: object, who = 'Grok') => one<Res>(`public.agent_offer_update($1::jsonb, $2)`, [JSON.stringify(p), who])
const approve = (p: object, who = 'Grok') => one<Res>(`public.agent_offer_approve($1::jsonb, $2)`, [JSON.stringify(p), who])
const problem = (lead: string, body: string) => one<string | null>(`public.text_rule_problem($1, $2, 0, now())`, [lead, body])
const next = async (lead: string) => one<Next>(`(select public.text_offer_view(o, now()) from public.text_offers o where o.lead_id = $1 and o.status = 'open')`, [lead])
const offer = async (lead: string) => (await rows<{ id: string; ok_by: string | null; ok_number: string | null; number_inside: string | null; number_top: string | null; ask_kind: string | null }>(
  `select id, ok_by, ok_number, number_inside, number_top, ask_kind from public.text_offers where lead_id = $1 and status = 'open'`, [lead]))[0]
const said = (lead: string, body: string) => db.query(
  `insert into public.messages (lead_id, direction, channel, body, status, sent_at) values ($1, 'out', 'sms', $2, 'delivered', now())`, [lead, body])
const grok = (on: boolean) => one<{ ok: boolean; reason?: string }>(`public.text_offer_grok_set($1, 'desk', 'Colin 2026-12-01: Grok approves, Muse sends')`, [on])

// worth 210,000 fixed up from three sold close together; a roof shows from the street; light inside opens at 103,500
const comps = [200000, 205000, 210000].map((p, i) => ({ address: `${10 + i} Near St`, sold_price: p, sold_date: `2026-0${i + 6}-15`, sqft: 1400 }))
const COMP = { arv: 210000, arv_basis: 'three sold on the next streets', comps, sqft: 1400, property_kind: 'site_built' }
const STREET = { image_date: 'June 2026', seen: [{ item: 'roof', cost: 12000, note: 'shingles curling' }] }
const PRICES = [{ inside: 'Inside light', repairs: 33000, repairs_basis: 'roof + paint and floors', open: 103500, top: 114000 },
  { inside: 'Inside heavy', repairs: 96000, repairs_basis: 'roof + a full gut', open: 40500, top: 51000 }]
const BASIS = 'Three sold within two blocks carry the value; they have said nothing about the inside, so the light row.'
// the rule's own figure from the seller's words: 230,000 x 65% - 38,130 = 111,400; the most 122,900
const FULL = { condition_words: 'needs a lot, kitchen is original', repair_level: 'medium', sqft: 1271, arv: 230000, arv_basis: 'three sold nearby',
  comps: [225000, 230000, 235000].map((p, i) => ({ address: `${i + 1} Comp St`, sold_price: p, sold_date: '2026-09-01', sqft: 1250 })) }

const C: Record<string, string> = {}
let n = 900
const card = async (owner: string) => {
  n += 1
  return (await rows<{ id: string }>(
    `insert into public.leads (wpie_owner_id, owner_name, lane, stage, property_address, locked_to, mailing_state)
     values ($1, $2, 'flip', 'ai_qualifying', $3, 'thalia', 'WI') returning id`, [-n, owner, `${n} Grok St`]))[0].id
}
const valued = async (lead: string, words: string, trigger = 'asked_number', extra: object = {}) => {
  const o = (await open(lead, words, trigger)).offer!
  const r = await update({ offer_id: o.offer_id, ...COMP, ...extra, street: STREET, call_prices: PRICES })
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
  for (const k of ['off', 'asked', 'rule', 'trailer', 'yes', 'unreached', 'retail', 'cap', 'word', 'short', 'short2']) C[k] = await card(k.toUpperCase() + ' OWNER')
}, 120_000)

describe('off until someone says who and why', () => {
  it('starts off: Grok cannot approve, and the older flow stands', async () => {
    expect(await one<boolean>(`(select grok_ok from public.text_offer_rules where id = 1)`)).toBe(false)
    const o = (await open(C.off, 'what would you pay')).offer!
    expect(o.next.step).toBe('ask_condition')
    expect((await approve({ offer_id: o.offer_id, number: 100000, basis: BASIS })).reason).toContain('switched off')
    await one(`public.text_offer_close($1, 'other', 'test tidy', 'desk')`, [o.offer_id])
  })
  it('refuses to turn on without a name and a reason, then turns on', async () => {
    expect((await one<{ ok: boolean }>(`public.text_offer_grok_set(true, '', '')`)).ok).toBe(false)
    expect((await grok(true)).ok).toBe(true)
  })
  it('the door has the tool', () => {
    expect(TOOLS.find((t) => t.name === 'offer_approve')).toBeTruthy()
  })
})

describe('a seller who asked for a number', () => {
  it('goes comp, prices, then Grok approval: no condition question first', async () => {
    const o = (await open(C.asked, 'make me an offer')).offer!
    expect(o.next).toMatchObject({ step: 'comp', who: 'muse' })
    expect(o.next.say).toContain('They asked what we would pay')
    const a = await update({ offer_id: o.offer_id, ...COMP })
    expect(a.offer!.next.step).toBe('call_prices')
    const b = await update({ offer_id: o.offer_id, street: STREET, call_prices: PRICES })
    expect(b.offer!.next).toMatchObject({ step: 'approve', who: 'grok' })
    expect(b.offer!.next.say).toContain('Inside light')
    expect(b.offer!.next.say).toContain('$103,500')
    expect(await problem(C.asked, 'I could do $103,500')).toContain('Colin has not OK')
  })
  it('only Grok approves, inside the row, with a reason', async () => {
    const id = (await offer(C.asked)).id
    expect((await approve({ offer_id: id, number: 103500, inside: 'Inside light', basis: BASIS }, 'Muse')).reason).toContain('only Grok')
    expect((await approve({ offer_id: id, number: 120000, inside: 'Inside light', basis: BASIS })).reason).toContain('is above')
    expect((await approve({ offer_id: id, number: 103500, inside: 'Inside light', basis: 'ok' })).reason).toContain('basis')
    expect((await approve({ offer_id: id, number: 103500, inside: 'No such row', basis: BASIS })).reason).toContain('The rows')
    expect((await approve({ offer_id: id, number: 60000, inside: 'Inside heavy', basis: BASIS })).reason).toContain('is above')
    expect((await approve({ offer_id: id, number: 10350, inside: 'Inside light', basis: BASIS })).reason).toContain('less than half')
  })
  it('approved: Muse may text that figure and no other, and is told it depends on the inside', async () => {
    const r = await approve({ lead_id: C.asked, number: 103500, inside: 'Inside light', basis: BASIS })
    expect(r).toMatchObject({ ok: true, approved: 103500 })
    expect(r.offer!.next).toMatchObject({ step: 'send_number', who: 'muse' })
    expect(r.offer!.next.say).toContain('Grok approved $103,500')
    expect(r.offer!.next.say).toContain('depends on the inside')
    expect(r.offer!.numbers).toMatchObject({ approved_by: 'grok', assumes_inside: 'Inside light', top_for_a_counter: 114000 })
    expect(await offer(C.asked)).toMatchObject({ ok_by: 'grok', number_inside: 'Inside light' })
    expect(await problem(C.asked, 'Going by the outside I would be around $103,500, depending on the inside')).toBeNull()
    expect(await problem(C.asked, 'I could do $110,000')).toContain('not a figure')
    expect(await one<string>(`(select notes from public.leads where id = $1)`, [C.asked])).toContain('Grok approved $103,500')
  })
  it('Colin is told', async () => {
    const pings = await one<{ kind: string; by: string; number: number; address: string; lead_id: string; offer_id: string; inside: string; note: string }[]>(`public.text_offer_ping_claim($1)`, [NOON])
    const p = pings.find((x) => x.lead_id === C.asked)!
    expect(p).toMatchObject({ kind: 'auto', by: 'grok', inside: 'Inside light' })
    const m = offerPingMessage(p as never, 'https://app.example')
    expect(m.title).toContain('Grok approved $103,500')
    expect(m.body).toContain('Inside light')
    expect((await one<{ lead_id: string }[]>(`public.text_offer_ping_claim($1)`, [NOON])).find((x) => x.lead_id === C.asked)).toBeUndefined()
  })
  it('a text with the figure that is already queued is not sent twice', async () => {
    await db.query(`insert into public.reply_drafts (phone10, lead_id, inbound_at, kind, status, body, send_after, decided_by)
      values ('4145550001', $1, now(), 'team', 'queued', 'Going by the outside I would be around $103,500', now() + interval '10 hours', 'desk')`, [C.asked])
    expect(await next(C.asked)).toMatchObject({ step: 'number_queued', who: 'desk' })
    await db.query(`delete from public.reply_drafts where lead_id = $1`, [C.asked])
    expect((await next(C.asked)).step).toBe('send_number')
  })
  it('a counter is Grok\'s too, held to the row\'s top', async () => {
    await said(C.asked, 'Going by the outside I would be around $103,500')
    const r = await update({ lead_id: C.asked, response: 'counter', response_words: 'I need 120', counter_number: 120000 }, 'Muse')
    expect(r.offer!.next).toMatchObject({ step: 'approve', who: 'grok' })
    expect(r.offer!.next.say).toContain('$114,000')
    expect((await approve({ lead_id: C.asked, number: 120000, basis: BASIS })).reason).toContain('is above')
    const ok = await approve({ lead_id: C.asked, number: 114000, basis: 'Their counter is above the top of the light row; the top is the most.' })
    expect(ok).toMatchObject({ ok: true, approved: 114000 })
    expect(await problem(C.asked, 'I can come up to $114,000')).toBeNull()
  })
})

describe('the rule\'s own figure, from the seller\'s words', () => {
  it('no longer goes by itself: it waits for Grok', async () => {
    await one(`public.text_offer_auto_set(true, 'desk', 'as in production')`)
    const o = (await open(C.rule, 'what is your number')).offer!
    const r = await update({ offer_id: o.offer_id, ...FULL }, 'Muse')
    expect(r.offer!.next).toMatchObject({ step: 'approve', who: 'grok' })
    expect(r.offer!.next.say).toContain('$111,400')
    expect((await offer(C.rule)).ok_by).toBeNull()
    expect((await approve({ offer_id: o.offer_id, number: 112000, basis: BASIS })).reason).toContain('is above')
    const ok = await approve({ offer_id: o.offer_id, number: 111400, basis: 'The rule figure from her own words: kitchen original, medium work.' })
    expect(ok.offer!.next).toMatchObject({ step: 'send_number', who: 'muse' })
    expect(ok.offer!.next.say).not.toContain('depends on the inside')
    expect(await offer(C.rule)).toMatchObject({ ok_by: 'grok', number_inside: null })
  })
})

describe('a card that is Colin\'s to price', () => {
  it('Grok sends its number to Colin, and nothing is texted until he says yes', async () => {
    const o = await valued(C.trailer, 'what would you pay', 'asked_number', { property_kind: 'manufactured' })
    expect(o.next).toMatchObject({ step: 'propose', who: 'grok' })
    const r = await approve({ offer_id: o.offer_id, number: 95000, inside: 'Inside light', basis: BASIS })
    expect(r).toMatchObject({ ok: true, sent_to: 'colin' })
    expect(r.offer!.next).toMatchObject({ step: 'colin', who: 'colin' })
    expect(await offer(C.trailer)).toMatchObject({ ok_by: null, ask_kind: 'grok' })
    expect(await problem(C.trailer, 'I could do $95,000')).toContain('Colin has not OK')
    const pings = await one<{ kind: string; lead_id: string; number: number; note: string }[]>(`public.text_offer_ping_claim($1)`, [NOON])
    expect(pings.find((x) => x.lead_id === C.trailer)).toMatchObject({ kind: 'ask', number: 95000 })
    await as(COLIN)
    expect((await one<{ ok: boolean }>(`public.text_offer_decide($1, 'ok', null, null)`, [o.offer_id])).ok).toBe(true)
    await as(null)
    expect(await next(C.trailer)).toMatchObject({ step: 'send_number', who: 'muse' })
    expect(await offer(C.trailer)).toMatchObject({ ok_by: 'colin', number_inside: 'Inside light' })
    expect(await problem(C.trailer, 'I could do $95,000')).toBeNull()
  })
})

describe('a seller who said yes', () => {
  it('who can be reached is asked about the house or called, as before', async () => {
    const o = await valued(C.yes, 'yes I would sell', 'yes_to_selling')
    expect(o.next.step).toBe('ask_condition')
    expect((await approve({ offer_id: o.offer_id, number: 103500, inside: 'Inside light', basis: BASIS })).reason).toContain('nothing to approve')
  })
  it('whom nobody can reach in six calls over two days gets a number', async () => {
    const o = await valued(C.unreached, 'yes', 'yes_to_selling')
    for (let i = 0; i < 6; i++) {
      await db.query(`insert into public.messages (lead_id, direction, channel, body, status, sent_at) values ($1, 'out', 'call', 'no answer', 'no_answer', now())`, [C.unreached])
    }
    expect((await next(C.unreached)).step).toBe('ask_condition')      // opened today: too soon
    await db.query(`update public.text_offers set opened_at = now() - interval '3 days' where id = $1`, [o.offer_id])
    const v = await next(C.unreached)
    expect(v).toMatchObject({ step: 'approve', who: 'grok' })
    expect(v.say).toContain('6 calls since and nobody reached')
  })
  it('the short ways people ask count as asking for a number', async () => {
    await valued(C.short, 'yes', 'yes_to_selling')
    expect((await next(C.short)).step).toBe('ask_condition')
    await db.query(`insert into public.twilio_inbound (sid, from10, to_number, body, is_opt_out, lead_id, received_at)
      values ('SMshort1', '4145550001', '+12624180202', 'How much you willing to spend', false, $1, now())`, [C.short])
    expect(await next(C.short)).toMatchObject({ step: 'approve', who: 'grok' })
    await valued(C.short2, 'yes', 'yes_to_selling')
    await db.query(`insert into public.twilio_inbound (sid, from10, to_number, body, is_opt_out, lead_id, received_at)
      values ('SMshort2', '4145550002', '+12624180202', 'Offer?', false, $1, now())`, [C.short2])
    expect((await next(C.short2)).step).toBe('approve')
  })
  it('their own number caps it, and a number above the value is retail', async () => {
    const o = await valued(C.retail, 'what would you pay')
    await update({ offer_id: o.offer_id, their_number: 90000, their_words: 'I want 90' }, 'Muse')
    expect((await approve({ offer_id: o.offer_id, number: 103500, inside: 'Inside light', basis: BASIS })).reason).toContain('is above')
    await update({ offer_id: o.offer_id, their_number: 300000, their_words: 'I want 300' }, 'Muse')
    expect((await next(C.retail)).step).toBe('retail')
  })
})

describe('the day\'s limit and Colin\'s own word', () => {
  it('stops at the limit', async () => {
    const o = await valued(C.cap, 'send me an offer')
    const done = await one<number>(`(select count(*)::int from public.text_offers where ok_by = 'grok')`)
    await db.query(`update public.text_offer_rules set grok_day_cap = $1 where id = 1`, [done])
    expect((await approve({ offer_id: o.offer_id, number: 103500, inside: 'Inside light', basis: BASIS })).reason).toContain("day's limit")
    await db.query(`update public.text_offer_rules set grok_day_cap = 10 where id = 1`)
  })
  it('a number Colin said himself is entered as his', async () => {
    await valued(C.word, 'what would you pay')
    expect((await one<{ ok: boolean }>(`public.text_offer_ok_by_word($1, 100000, 'Inside light', '', 'desk')`, [C.word])).ok).toBe(false)
    expect((await one<{ ok: boolean }>(`public.text_offer_ok_by_word($1, 100000, 'Inside light', 'Colin in chat 2026-12-01: send it at 10', 'desk')`, [C.word])).ok).toBe(true)
    expect(await offer(C.word)).toMatchObject({ ok_by: 'colin', number_inside: 'Inside light' })
    expect(await next(C.word)).toMatchObject({ step: 'send_number', who: 'muse' })
    expect(await problem(C.word, 'I would be around $100,000')).toBeNull()
  })
})
