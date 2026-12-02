// 0349: one card from the first call to the offer, on the real migrations. The caller taps the first call's answers
// and books the call back; the booking asks Grok for the comp and the story (Grok's alone, with what the seller said);
// two hours before the call with no number, Colin and the caller are told once; with Grok's prices on the card the
// sheet has a number for each shape of the inside; the seller's yes at the sheet's number is the number Send offer
// goes out at. And each morning the first cards on a caller's list get a story asked of Grok.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'
import { callNowMessage, runCallNowDings, type CallNowDing } from '../supabase/functions/_shared/callNow'
import { firstCallLines } from '../src/components/CallScript'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')

type Json = Record<string, any>
let db: PGlite
const THALIA = 'thalia@example.com', COLIN = 'colin@example.com'
const rows = async <R>(sql: string, params: unknown[] = []) => (await db.query<R>(sql, params)).rows
const asUser = async <T = Json>(email: string, sql: string, params: unknown[] = []) => {
  await db.query(`select set_config('request.jwt.claims', $1, false)`, [JSON.stringify({ email })])
  await db.exec('set role authenticated')
  try { return (await db.query<T>(sql, params)).rows } finally { await db.exec('reset role'); await db.query(`select set_config('request.jwt.claims', '', false)`) }
}
const call = async (email: string, sql: string, params: unknown[] = []) => (await asUser<{ r: Json }>(email, `select ${sql} as r`, params))[0].r
const svc = async (sql: string, params: unknown[] = []) => (await rows<{ r: any }>(`select ${sql} as r`, params))[0].r
const rpc = async (fn: string, args: Record<string, unknown>) => {
  const names = Object.keys(args)
  try {
    const r = await db.query<{ r: unknown }>(`select public.${fn}(${names.map((n, i) => `${n} => $${i + 1}`).join(', ')}) as r`, names.map((n) => args[n]))
    return { data: r.rows[0]?.r ?? null, error: null }
  } catch (e) { return { data: null, error: { message: String(e) } } }
}
const inMin = (m: number) => new Date(Date.now() + m * 60_000).toISOString()
const LEAD = '00000000-0000-0000-0000-00000000f349'
// the call back: tomorrow at 3 PM Central (always ahead of the real clock, and never inside quiet hours)
const WHEN = new Date(`${new Date(Date.now() + 24 * 3600_000).toLocaleDateString('en-CA', { timeZone: 'America/Chicago' })}T15:00:00-06:00`).toISOString()

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATION)
  await db.exec(`insert into public.team_members (email, role, person, display_name, alert_email) values
    ('colin@example.com', 'owner', 'colin', 'Colin', 'colin.alerts@example.com'), ('thalia@example.com', 'caller', 'thalia', 'Thalia', 'thalia.alerts@example.com'),
    ('adil@example.com', 'caller', 'adil', 'Tyler', null) on conflict (email) do update set alert_email = excluded.alert_email`)
  await db.exec(`update public.deal_sheet_rules set mode = 'on' where id = 1`)     // as it is live: callers see the sheet
  await db.query(`insert into public.leads (id, wpie_owner_id, owner_name, lane, stage, property_address, municipality, county, locked_to, mailing_state, reasons_to_sell)
                  values ($1, 934901, 'Dale Mercer', 'flip', 'follow_up', '349 Test St', 'Racine', 'Racine', 'thalia', 'WI', '{"Unpaid taxes"}')`, [LEAD])
  await db.query(`insert into public.contacts (lead_id, kind, value, value_normalized, line_type, person_name) values ($1, 'phone', '4145553490', '4145553490', 'mobile', 'Dale Mercer')`, [LEAD])
}, 120_000)

describe('from the first call to the offer (0349)', () => {
  it('the first call: answers tapped, the call back booked, and the booking asks Grok', async () => {
    for (const [k, v] of [['motivation', { text: 'Mom passed in March and nobody wants the house' }], ['timeline', { text: 'before the spring taxes' }]] as const) {
      expect(await call(THALIA, `public.call_answer($1, $2, $3::jsonb)`, [LEAD, k, JSON.stringify(v)])).toMatchObject({ ok: true })
    }
    const b = await call(THALIA, `public.call_answer($1, 'next_step', $2::jsonb)`, [LEAD, JSON.stringify({ choices: ['callback'], kind: 'callback', when: WHEN, at: WHEN })])
    expect(b).toMatchObject({ ok: true, belt: 'call_booked' })
    const l = (await rows<{ belt: string; named_date: string }>(`select belt, named_date from public.leads where id = $1`, [LEAD]))[0]
    expect(new Date(l.named_date).getTime()).toBe(new Date(WHEN).getTime())
    // a comp nobody texts, and the story, both wanted now
    const o = await rows<{ status: string; trigger: string; trigger_text: string }>(`select status, trigger, trigger_text from public.text_offers where lead_id = $1`, [LEAD])
    expect(o).toHaveLength(1)
    expect(o[0]).toMatchObject({ status: 'open', trigger: 'caller_asked' })
    expect(o[0].trigger_text).toMatch(/call back is booked/)
    expect(await rows(`select status from public.call_briefs where lead_id = $1`, [LEAD])).toEqual([{ status: 'wanted' }])
    expect(await svc(`public.card_asked_for_grok($1)`, [LEAD])).toBe(true)
  })

  it('Grok is handed the card with the booked time and what the seller said; Muse is not', async () => {
    const lw = await svc(`public.agent_live_work(now(), 'grok')`) as Json
    const mine = (lw.cards as Json[]).find((c) => c.lead_id === LEAD)!
    expect(mine).toBeTruthy()
    expect(new Date(mine.call_booked_at).getTime()).toBe(new Date(WHEN).getTime())
    expect(mine.first_call).toMatchObject({ motivation: 'Mom passed in March and nobody wants the house', timeline: 'before the spring taxes' })
    expect((mine.todo as Json[]).map((t) => t.what)).toEqual(expect.arrayContaining(['comp', 'brief']))
    expect(String(lw.packet)).toMatch(/A CALL BACK IS BOOKED/)
    const muse = await svc(`public.agent_live_work(now(), 'muse')`) as Json
    expect(((muse.cards ?? []) as Json[]).some((c) => c.lead_id === LEAD)).toBe(false)
  })

  it('booking it again for another time asks nothing twice', async () => {
    const later = new Date(new Date(WHEN).getTime() + 3600_000).toISOString()
    await call(THALIA, `public.call_answer($1, 'next_step', $2::jsonb)`, [LEAD, JSON.stringify({ choices: ['callback'], kind: 'callback', when: later, at: later })])
    expect((await rows(`select 1 from public.text_offers where lead_id = $1`, [LEAD])).length).toBe(1)
    await call(THALIA, `public.call_answer($1, 'next_step', $2::jsonb)`, [LEAD, JSON.stringify({ choices: ['callback'], kind: 'callback', when: WHEN, at: WHEN })])
  })

  it('two hours before with no number: Colin and the caller are each told once, by push and email', async () => {
    expect(await svc(`public.booked_number_claim(now())`)).toEqual([])                       // a day ahead: nothing yet
    const at = new Date(new Date(WHEN).getTime() - 100 * 60_000).toISOString()
    const pushes: { person: string; title: string; body: string; url: string }[] = []
    const mails: { to: string; subject: string }[] = []
    const s = await runCallNowDings({ rpc, push: async (person, m) => { pushes.push({ person, ...m }); return 1 },
      email: async (m) => { mails.push({ to: m.to, subject: m.subject }) }, appUrl: 'https://app.example', now: () => new Date(at) })
    expect(s.errors).toEqual([])
    expect(s.no_number).toBe(2)
    expect(pushes.map((p) => p.person).sort()).toEqual(['colin', 'thalia'])
    expect(pushes[0].title).toMatch(/^No number yet for the .* call: Dale, 349 Test St$/)
    expect(pushes.find((p) => p.person === 'colin')!.body).toMatch(/^Thalia calls them back at /)
    expect(pushes.find((p) => p.person === 'thalia')!.body).toMatch(/Colin has been told/)
    expect(pushes.every((p) => p.url === `https://app.example/lead/${LEAD}`)).toBe(true)
    expect(mails.map((m) => m.to).sort()).toEqual(['colin.alerts@example.com', 'thalia.alerts@example.com'])
    expect(await svc(`public.booked_number_claim($1::timestamptz)`, [at])).toEqual([])        // once a booking
    expect((await rows(`select 1 from public.call_now_dings where lead_id = $1 and kind = 'no_number' and sent_at is not null`, [LEAD])).length).toBe(2)
  })

  it('a booked first conversation (nobody has talked yet) owes no number', async () => {
    const id = (await rows<{ id: string }>(`insert into public.leads (wpie_owner_id, owner_name, lane, stage, property_address, municipality, locked_to, mailing_state)
      values (934902, 'Fern Holt', 'flip', 'follow_up', '350 Test St', 'Racine', 'thalia', 'WI') returning id`))[0].id
    await db.query(`update public.leads set belt = 'call_booked', belt_step = 2, named_event = 'call', named_date = $2::timestamptz where id = $1`, [id, inMin(60)])
    expect(((await svc(`public.booked_number_claim(now())`)) as Json[]).filter((d) => d.lead_id === id)).toEqual([])
  })

  it("with Grok's comp and prices on the card, the sheet has a number for each shape, and no alert is owed", async () => {
    await db.query(`update public.text_offers set arv = 180000, sqft = 1300, arv_basis = 'three sold on the next streets', comps = $2::jsonb,
        street = '{"image_date": "June 2025", "seen": []}'::jsonb, call_prices = $3::jsonb, valued_at = now(), valued_by = 'Grok' where lead_id = $1`,
      [LEAD, JSON.stringify([175000, 180000, 185000].map((p, i) => ({ address: `${10 + i} Near St`, sold_price: p, sold_date: `2026-0${i + 4}-15`, sqft: 1300 }))),
        JSON.stringify([{ inside: 'Inside light', repairs: 15000, repairs_basis: 'paint and floors', open: 1, top: 2 },
          { inside: 'Inside heavy', repairs: 45000, repairs_basis: 'kitchen, baths, furnace', open: 1, top: 2 }])])
    await db.query(`delete from public.call_now_dings where lead_id = $1`, [LEAD])
    const s = await call(THALIA, `public.deal_sheet_get($1)`, [LEAD])
    const withNumber = (s.by_condition as Json[]).filter((r) => r.number != null)
    expect(withNumber.length).toBe(2)
    expect(await svc(`public.booked_number_claim($1::timestamptz)`, [new Date(new Date(WHEN).getTime() - 100 * 60_000).toISOString()])).toEqual([])
  })

  it('a number already texted to the seller is the first thing the sheet says (0350)', async () => {
    const first = async () => String((((await call(THALIA, `public.deal_sheet_get($1)`, [LEAD])).heads_up ?? []) as string[])[0] ?? '')
    await db.query(`update public.text_offers set ok_number = 84600, ok_at = now() where lead_id = $1`, [LEAD])
    expect(await first()).not.toMatch(/already texted/)                                     // OK'd, never sent: nothing to say
    await db.query(`insert into public.messages (lead_id, direction, channel, body, status, sent_at)
      values ($1, 'out', 'sms', 'Going by the outside I''d be around $84,600, depending on the inside.', 'sent', '2026-12-02T16:00:00Z')`, [LEAD])
    expect(await first()).toMatch(/^They were already texted \$84,600 on Dec 2, depending on the inside\./)
    await db.query(`update public.messages set status = 'undelivered' where lead_id = $1 and channel = 'sms'`, [LEAD])
    expect(await first()).not.toMatch(/already texted/)                                     // it bounced: they never read it
    await db.query(`delete from public.messages where lead_id = $1 and channel = 'sms' and direction = 'out'`, [LEAD])
    await db.query(`update public.text_offers set ok_number = null, ok_at = null where lead_id = $1`, [LEAD])
  })

  it('the call back: the screen carries the first call, the number is said, the yes is the number Send offer goes out at', async () => {
    const c = await call(THALIA, `public.call_now_card($1)`, [LEAD])
    expect(c.talked).toBe(true)
    expect(new Date(c.booked_at).getTime()).toBe(new Date(WHEN).getTime())
    const told = firstCallLines(c.call_facts)
    expect(told.map((t) => t.id)).toEqual(expect.arrayContaining(['motivation', 'timeline']))
    expect(told.find((t) => t.id === 'motivation')!.text).toMatch(/Mom passed in March/)
    // before a yes there is nothing to send at
    expect((await call(THALIA, `public.offer_setup($1)`, [LEAD])).colin_number).toBeNull()
    await call(THALIA, `public.deal_sheet_inside($1, 1)`, [LEAD])
    const s = await call(THALIA, `public.deal_sheet_get($1)`, [LEAD])
    const number = Number((s.steps as unknown[])[0])
    expect(number).toBeGreaterThan(0)
    expect(await call(THALIA, `public.deal_sheet_said($1, $2, 'yes', 'ok lets do it', null)`, [LEAD, number])).toMatchObject({ ok: true })
    const setup = await call(THALIA, `public.offer_setup($1)`, [LEAD])
    expect(setup.can_send).toBe(true)
    expect(Number(setup.colin_number)).toBe(number)
    // a number the sheet never showed is not one a caller can agree to
    expect(await call(THALIA, `public.deal_sheet_said($1, $2, 'yes', null, null)`, [LEAD, number + 12345])).toMatchObject({ ok: false })
  })

  it("each morning the first cards on a caller's list get a story asked of Grok, once", async () => {
    const ids: string[] = []
    for (let i = 0; i < 3; i += 1) {
      const id = (await rows<{ id: string }>(`insert into public.leads (wpie_owner_id, owner_name, lane, stage, property_address, municipality, locked_to, mailing_state)
        values ($1, $2, 'flip', 'follow_up', $3, 'Racine', 'adil', 'WI') returning id`, [934910 + i, `List Card ${i}`, `${360 + i} Test St`]))[0].id
      ids.push(id)
      await db.query(`insert into public.tasks (lead_id, kind, owner, due_at, source, title) values ($1, 'call', 'adil', now() + ($2 || ' minutes')::interval, 'power_hour', 'Call list')`, [id, String(i)])
    }
    await db.exec(`update public.campaign_control set power_list_briefs = 2 where id = 1`)
    expect(await svc(`public.power_list_briefs_want(now())`)).toMatchObject({ ok: true, asked: 2 })
    expect((await rows<{ lead_id: string }>(`select lead_id from public.call_briefs where lead_id = any($1) and status = 'wanted'`, [ids])).map((r) => r.lead_id).sort())
      .toEqual([ids[0], ids[1]].sort())
    expect(await svc(`public.power_list_briefs_want(now())`)).toMatchObject({ asked: 0 })
    await db.exec(`update public.campaign_control set power_list_briefs = 0 where id = 1`)
    expect(await svc(`public.power_list_briefs_want(now())`)).toMatchObject({ off: true })
  })

  it('the no-number alert reads the same whoever gets it, and opens the card', () => {
    const d = { id: 'x', kind: 'no_number', why: 'booked', lead_id: LEAD, person: 'colin', email: null, owner_name: 'Dale Mercer', address: '349 Test St',
      municipality: 'Racine', said: 'Colin prices this one.', booked_at: '2026-12-03T21:30:00Z', warm_at: '2026-12-03T21:30:00Z', card_caller: 'thalia', card_caller_name: 'Thalia' } as CallNowDing
    const m = callNowMessage(d, 'https://app.example/')
    expect(m.title).toBe('No number yet for the 3:30 PM call: Dale, 349 Test St')
    expect(m.body).toBe('Thalia calls them back at 3:30 PM and the Deal sheet has no number to say. Colin prices this one.')
    expect(m.url).toBe(`https://app.example/lead/${LEAD}`)
  })
})
