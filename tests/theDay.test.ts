// The day (0219): one list a day, built by the server from the whole store by one set of rules. On the real
// migrations: which cards are ready and the one reason each of the others is not; the order of the list (a floor of
// new people, then the follow-ups that are due, then more new people); ready_to_text serving that list; the queue
// refusing what the records forbid, a second name in a thread and a STOP line on a follow-up; the evening report on
// the desk; the backstop writing the settled wording when it is switched on.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')
const NOW = '2026-11-12T16:00:00Z'          // Thursday 10:00 AM Central
const TODAY = '2026-11-12'

let db: PGlite
const rows = async <T>(sql: string, params: unknown[] = []) => (await db.query<T>(sql, params)).rows
const one = async <T>(sql: string, params: unknown[] = []) => (await rows<{ r: T }>(`select ${sql} as r`, params))[0].r

type CardOpts = { owner: string; address?: string; lockedTo?: 'thalia' | 'adil'; reasons?: string[]; phone?: string; lineType?: string; parked?: boolean; stage?: string }
const card = async (ownerId: number, o: CardOpts) => {
  const id = (await rows<{ id: string }>(
    `insert into public.leads (wpie_owner_id, owner_name, lane, stage, property_address, locked_to, reasons_to_sell, parked_at, mailing_state)
     values ($1, $2, 'flip', $3::public.lead_stage, $4, $5::public.team_person, $6, $7, 'WI') returning id`,
    [ownerId, o.owner, o.stage ?? 'opener_queued', o.address ?? `${Math.abs(ownerId)} Test St`, o.lockedTo ?? 'thalia', o.reasons ?? [],
      o.parked ? NOW : null]))[0].id
  if (o.phone !== '') {
    const p = o.phone ?? `414555${String(1000 + Math.abs(ownerId)).slice(-4)}`
    await db.query(`insert into public.contacts (lead_id, kind, value, value_normalized, line_type, person_name) values ($1, 'phone', $2, $2, $3, $4)`,
      [id, p, o.lineType ?? 'mobile', o.owner])
  }
  return id
}
const fit = (ownerId: number, verdict: string, x: { need?: boolean; tier?: string; equity?: string; sale?: string | null; asOf?: string } = {}) =>
  db.query(`insert into public.text_fitness (wpie_owner_id, verdict, need, need_why, tier, equity, sale_date, as_of)
            values ($1, $2, $3, 'test', $4, $5, $6, $7)`,
    [ownerId, verdict, x.need ?? true, x.tier ?? null, x.equity ?? 'unknown', x.sale ?? null, x.asOf ?? TODAY])
const pool = () => rows<{ lead_id: string; kind: string; step: number; block: string | null; ord: string; tier: string | null }>(
  `select lead_id, kind, step, block, ord, tier from public.text_pool($1) order by kind, ord`, [NOW])
const queue = (lead: string, phone: string, body: string, step = 1, now = NOW) =>
  one<{ status: string; reason?: string }>(`public.agent_queue_text($1, $2, $3, $4, null, 'Muse', $5)`, [lead, phone, body, step, now])
const phoneOf = async (lead: string) => (await rows<{ v: string }>(`select value_normalized v from public.contacts where lead_id = $1 limit 1`, [lead]))[0].v

const C: Record<string, string> = {}

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATION)
  await db.exec(`insert into public.team_members (email, role, person, display_name) values
    ('colin@example.com', 'owner', 'colin', 'Colin'), ('thalia@example.com', 'caller', 'thalia', 'Thalia'), ('adil@example.com', 'caller', 'adil', 'Tyler')
    on conflict do nothing`)
  await db.exec(`update public.campaign_control set daily_cap = 3, day_first_floor = 1 where id = 1`)
  C.best = await card(109, { owner: 'PAT A BEST', lockedTo: 'adil', reasons: ['foreclosure', 'behind on taxes'] }); await fit(109, 'ok', { tier: 'A', equity: 'likely' })
  C.good = await card(101, { owner: 'GOOD, SAM J' }); await fit(101, 'ok', { tier: 'B' })
  C.weak = await card(102, { owner: 'WENDY WEAK' }); await fit(102, 'weak_distress', { need: false })
  C.sale = await card(103, { owner: 'SALLY SALE' }); await fit(103, 'ok', { tier: 'C', sale: '2026-11-22' })      // 10 days out
  C.unjudged = await card(104, { owner: 'ULA UNJUDGED', reasons: ['foreclosure'] })
  C.want = await card(-5, { owner: 'WALT WANT', reasons: ['tired landlord', 'long held'] })
  C.muse = await card(-6, { owner: 'ACME HOLDINGS LLC', reasons: ['probate'] })
  C.parked = await card(105, { owner: 'PAULA PARKED', parked: true }); await fit(105, 'ok', { tier: 'C' })
  C.landline = await card(106, { owner: 'LARRY LANDLINE', lineType: 'landline' }); await fit(106, 'ok', { tier: 'C' })
  C.thin = await card(107, { owner: 'THEO THIN' }); await fit(107, 'ok', { tier: 'C', equity: 'thin' })
  C.listed = await card(108, { owner: 'LISA LISTED' }); await fit(108, 'actively_listed')
  C.stale = await card(110, { owner: 'STAN STALE' }); await fit(110, 'ok', { tier: 'C', asOf: '2026-11-01' })
  C.farSale = await card(111, { owner: 'FARRAH FARSALE' }); await fit(111, 'ok', { tier: 'C', sale: '2026-12-15' })   // 33 days out
}, 120_000)

describe('the day', () => {
  it('a card\'s number in a wireless block is texted before an older one in a landline block (0301)', async () => {
    const first = async () => (await rows<{ phone: string }>(`select phone from public.text_pool($1) where lead_id = $2 and kind = 'first'`, [NOW, C.best]))[0]?.phone
    const mine = await phoneOf(C.best)
    await db.query(`insert into public.contacts (lead_id, kind, value, value_normalized, line_type, person_name, created_at)
                    values ($1, 'phone', '4145550999', '4145550999', 'mobile', 'PAT A BEST', now() - interval '30 days')`, [C.best])
    expect(await first()).toBe('4145550999')                                  // as it was: the oldest
    await db.query(`update public.contacts set block_rank = case value_normalized when '4145550999' then 3 else 0 end where lead_id = $1`, [C.best])
    expect(await first()).toBe(mine)
    await db.query(`delete from public.contacts where lead_id = $1 and value_normalized = '4145550999'`, [C.best])
    await db.query(`update public.contacts set block_rank = null where lead_id = $1`, [C.best])
  })

  it('every first-text card is ready or carries the one reason it is not', async () => {
    const p = await pool()
    const by = Object.fromEntries(p.filter((r) => r.kind === 'first').map((r) => [r.lead_id, r.block]))
    expect(by).toEqual({
      [C.best]: null, [C.good]: null, [C.muse]: null, [C.farSale]: null,
      [C.weak]: 'weak_distress', [C.sale]: 'sheriff_sale_inside_14d', [C.unjudged]: 'no_record_verdict', [C.want]: 'want_not_need',
      [C.parked]: 'parked', [C.landline]: 'no_textable_phone', [C.thin]: 'equity_thin', [C.listed]: 'actively_listed', [C.stale]: 'record_verdict_stale',
    })
    // a sale ahead is the first text of the day (0233); then need: tier A, then B, then the agent's own card with no tier
    expect(p.filter((r) => r.kind === 'first' && r.block === null).map((r) => r.lead_id)).toEqual([C.farSale, C.best, C.good, C.muse])
  })

  it('a name fit to greet with, or "there"', async () => {
    const f = (n: string) => one<string>('public.text_first_name($1)', [n])
    expect([await f('SMITH, JOHN A'), await f('JOHN A SMITH'), await f('ACME HOLDINGS LLC'), await f('ESTATE OF MARY JONES'), await f('J R EWING'), await f('')])
      .toEqual(['John', 'John', 'there', 'there', 'there', 'there'])
  })

  it('builds the list to the cap, need first, and ready_to_text serves it with the phone and the name', async () => {
    const b = await one<{ built: boolean; listed: number; added: Record<string, number> }>('public.text_day_build($1)', [NOW])
    expect(b).toMatchObject({ built: true, listed: 3, added: { first_floor: 1, more_first: 2 } })
    expect(await rows(`select lead_id, kind, step, voice, ord from public.text_day where day = $1 order by ord`, [TODAY])).toEqual([
      { lead_id: C.farSale, kind: 'first', step: 1, voice: 'Thalia', ord: 1 },
      { lead_id: C.best, kind: 'first', step: 1, voice: 'Tyler', ord: 2 },
      { lead_id: C.good, kind: 'first', step: 1, voice: 'Thalia', ord: 3 },
    ])
    // a second build the same morning changes nothing
    expect(await one<{ listed: number }>('public.text_day_build($1)', [NOW])).toMatchObject({ listed: 3 })
    const ready = await one<{ new_cards: { lead_id: string; voice: string; phone: string; tier: string }[]; the_day: { left_to_write: number; list_built: boolean } }>(
      'public.agent_ready_to_text(50, true, false, $1)', [NOW])
    expect(ready.new_cards.map((c) => [c.lead_id, c.voice, c.tier])).toEqual([[C.farSale, 'Thalia', 'C'], [C.best, 'Tyler', 'A'], [C.good, 'Thalia', 'B']])
    expect(ready.new_cards[1].phone).toBe(await phoneOf(C.best))
    expect(ready.the_day).toMatchObject({ list_built: true, left_to_write: 3 })
  })

  it('the queue refuses a second name, a first text with no name, and what the records forbid', async () => {
    const ph = await phoneOf(C.best)
    expect(await queue(C.best, ph, 'Hi Pat, this is Thalia. Are you the current owner of 109 Test St? Reply STOP to opt out.'))
      .toMatchObject({ status: 'refused', reason: expect.stringContaining('hears from Tyler, not Thalia') })
    expect(await queue(C.best, ph, 'Hi Pat, are you the current owner of 109 Test St? Reply STOP to opt out.'))
      .toMatchObject({ status: 'refused', reason: expect.stringContaining('says who is writing') })
    expect(await queue(C.weak, await phoneOf(C.weak), 'Hi Wendy, this is Thalia. Are you the current owner of 102 Test St? Reply STOP to opt out.'))
      .toMatchObject({ status: 'refused', reason: expect.stringContaining('weak_distress') })
    expect(await queue(C.want, await phoneOf(C.want), 'Hi Walt, this is Thalia. Are you the current owner of 5 Test St? Reply STOP to opt out.'))
      .toMatchObject({ status: 'refused', reason: expect.stringContaining('a want is not a need') })
    expect(await queue(C.listed, await phoneOf(C.listed), 'Hi Lisa, this is Thalia. Are you the current owner of 108 Test St? Reply STOP to opt out.'))
      .toMatchObject({ status: 'refused', reason: expect.stringContaining('a listed property is not a lead') })
    expect(await queue(C.best, ph, 'Hi Pat, this is Tyler. Are you the current owner of 109 Test St? Reply STOP to opt out.')).toMatchObject({ status: 'queued' })
    // written: it stays on the list and leaves what is left to write
    const ready = await one<{ new_cards: { lead_id: string }[]; the_day: { left_to_write: number } }>('public.agent_ready_to_text(50, true, false, $1)', [NOW])
    expect(ready.new_cards.map((c) => c.lead_id)).toEqual([C.farSale, C.good])
    expect(await one<{ listed: number; not_written: number }>('public.text_day_report($1)', [NOW])).toMatchObject({ listed: 3, not_written: 2 })
  })

  it('a follow-up keeps the name the seller saw, carries no STOP line, and gets its place on the next list', async () => {
    const ph = await phoneOf(C.best)
    // the first text went out and was delivered; three days pass
    await db.query(`update public.planned_openers set send_status = 'delivered', sent_at = $2, provider_sid = 'SM1' where lead_id = $1 and step = 1`, [C.best, NOW])
    await db.query(`insert into public.messages (lead_id, direction, channel, body, provider_sid, is_opener, sent_at, status, to_number)
                    values ($1, 'out', 'sms', 'Hi Pat, this is Tyler. Are you the current owner of 109 Test St? Reply STOP to opt out.', 'SM1', true, $2, 'delivered', $3)`,
      [C.best, NOW, '+1' + ph])
    await db.query(`update public.leads set stage = 'opener_sent', locked_to = 'thalia' where id = $1`, [C.best])
    const later = '2026-11-16T16:00:00Z'      // Monday: day 3 was Saturday, so it is due
    expect(await one<string>('public.card_voice($1)', [C.best])).toBe('Tyler')       // the card changed hands; the thread did not change its name
    const p = await rows<{ lead_id: string; step: number; block: string | null }>(
      `select lead_id, step, block from public.text_pool($1) where kind = 'followup'`, [later])
    expect(p).toEqual([{ lead_id: C.best, step: 2, block: null }])
    const b = await one<{ added: Record<string, number> }>('public.text_day_build($1)', [later])
    expect(b.added).toMatchObject({ first_floor: 1, followups_2_3: 1 })
    expect(await queue(C.best, ph, 'Hi Pat, Tyler again about 109 Test St. Still the owner there? Reply STOP to opt out.', 2, later))
      .toMatchObject({ status: 'refused', reason: expect.stringContaining('carries no STOP line') })
    expect(await queue(C.best, ph, 'Hi Pat, Thalia again about 109 Test St. Still the owner there?', 2, later))
      .toMatchObject({ status: 'refused', reason: expect.stringContaining('hears from Tyler') })
    expect(await queue(C.best, ph, 'Hi Pat, Tyler again about 109 Test St. Still the owner there? Just checking I have the right place.', 2, later))
      .toMatchObject({ status: 'queued' })
  })

  it('the name follows the person to another card, and the intro is only for the first text to a person (0221, Colin 2026-11-10)', async () => {
    const ph = await phoneOf(C.best)
    // Pat's second property, a new card on Thalia's pile, with the same phone: Pat hears from Tyler there too
    const second = await card(112, { owner: 'PAT A BEST', address: '112 Other St', lockedTo: 'thalia', phone: ph })
    await fit(112, 'ok', { tier: 'C' })
    expect(await one<string>('public.card_voice($1)', [second])).toBe('Tyler')
    expect(await one<boolean>('public.card_texted_before($1)', [second])).toBe(true)
    // a first text on that card needs no intro (Pat has met Tyler), and may not introduce Thalia
    expect(await one<string | null>(`public.text_rule_problem($1, 'Hi Pat, also wanted to ask about 112 Other St. Is that one yours too? Reply STOP to opt out.', 1, $2)`,
      [second, NOW])).toBeNull()
    expect(await one<string | null>(`public.text_rule_problem($1, 'Hi Pat, this is Thalia. Is 112 Other St yours too? Reply STOP to opt out.', 1, $2)`, [second, NOW]))
      .toContain('hears from Tyler, not Thalia')
    // someone nobody has texted still gets the intro on their first text
    expect(await one<boolean>('public.card_texted_before($1)', [C.good])).toBe(false)
    expect(await one<string | null>(`public.text_rule_problem($1, 'Hi Sam, are you the current owner of 101 Test St? Reply STOP to opt out.', 1, $2)`, [C.good, NOW]))
      .toContain('says who is writing')
  })

  it('the clock: the evening report goes on the desk once, flagged when the new people are about to run out', async () => {
    const evening = '2026-11-17T01:20:00Z'    // Monday 7:20 PM Central
    const t = await one<{ report?: string; low_supply?: boolean }>('public.text_day_tick($1)', [evening])
    expect(t).toMatchObject({ report: 'posted', low_supply: true })
    const posts = await rows<{ topic: string; body: string; kind: string }>(`select topic, body, kind from public.desk_messages where topic like 'The day %' order by id`)
    expect(posts).toHaveLength(1)
    expect(posts[0].topic).toContain('NEW PEOPLE RUN OUT')
    expect(posts[0].body).toContain('weak_distress')
    expect(await one<Record<string, unknown>>('public.text_day_tick($1)', [evening])).toEqual({})     // once a day
    // 0277: a Sunday is a day like any other (Colin 2026-11-22)
    expect((await one<Record<string, unknown>>('public.text_day_tick($1)', ['2026-11-15T16:00:00Z'])).why).toBeUndefined()
  })

  it('the backstop, switched on, writes the day: settled wording, the sale text, spaced out, a stretch at a time (0236)', async () => {
    const early = '2026-11-17T14:45:00Z'      // Tuesday 8:45 AM Central, 15 minutes before the sending window opens
    const tue = '2026-11-17T17:10:00Z'        // Tuesday 11:10 AM Central
    expect(await one<{ ran: boolean }>('public.text_day_backstop($1)', [tue])).toMatchObject({ ran: false })
    await db.exec(`update public.campaign_control set day_backstop = true, day_backstop_after = '08:40', daily_cap = 10, window_start = '09:00', window_end = '19:00' where id = 1`)
    await db.exec(`update public.text_fitness set as_of = '2026-11-17'`)
    expect((await one<{ listed: number }>('public.text_day_build($1)', [early])).listed).toBeGreaterThanOrEqual(4)
    // four to write over nine hours: 3 minutes apart at most, and only what goes in the next 20 minutes is written now
    expect(await one<Record<string, unknown>>('public.text_day_backstop($1)', [early])).toMatchObject({ ran: true, queued: 2, left: 2, seconds_apart: 180 })
    const mine = () => rows<{ body: string; variant: string; template_lane: string; decided_by_name: string; at: string }>(
      `select body, variant, template_lane, decided_by_name, to_char(scheduled_at at time zone 'UTC', 'HH24:MI:SS') as at
         from public.planned_openers where decided_by_name = 'Muse (the day)' order by scheduled_at`)
    let sent = await mine()
    expect(sent.map((x) => x.at)).toEqual(['15:00:00', '15:03:00'])           // from 9:00 AM sharp
    // a sale ahead is first on the list and gets the sale text
    expect(sent[0]).toMatchObject({ variant: 'S', template_lane: 'sale_date',
      body: "Hi Farrah, Thalia here about 111 Test St. I know a sale date may be coming up. If selling before then and walking away with something would help, I'd like to talk. Would you be open to that? Reply STOP to opt out." })
    // while the server writes the day, the agent is handed only what it leaves: here the first text to someone texted before
    const ready = await one<{ new_cards: { address: string }[] }>('public.agent_ready_to_text(50, true, true, $1)', [early])
    expect(ready.new_cards.map((x) => x.address)).toEqual(['112 Other St'])
    // the next tick writes the next stretch, after what is already waiting
    const t = await one<{ backstop: Record<string, unknown> }>('public.text_day_tick($1)', [tue])
    expect(t.backstop).toMatchObject({ ran: true, queued: 2, left: 0 })
    sent = await mine()
    expect(sent.map((x) => x.at).slice(2)).toEqual(['17:10:30', '17:13:30'])
    expect(sent.filter((x) => x.template_lane === 'day_backstop').map((x) => x.body).sort()).toEqual([
      'Hi Sam, this is Thalia. Are you the current owner of 101 Test St? Reply STOP to opt out.',
      'Hi Stan, this is Thalia. Are you the current owner of 110 Test St? Reply STOP to opt out.',   // judged again, no longer stale
      'Hi there, this is Thalia. Are you the right person to ask about 6 Test St? Reply STOP to opt out.',
    ])
    expect(sent[1]).toMatchObject({ variant: 'V4', decided_by_name: 'Muse (the day)' })
    expect(await one<Record<string, unknown>>('public.text_day_backstop($1)', [tue])).toMatchObject({ ran: true, queued: 0, left: 0 })
  })

  it('the opener test, switched on, writes one of three first texts to a living owner at a plain address; the rest keep theirs (0300)', async () => {
    const tue = '2026-11-17T17:10:00Z'
    const street = async (x: string) => one<string | null>('public.text_street_name($1)', [x])
    expect(await street('33 S CONCORD RD')).toBe('S Concord Rd')
    expect(await street('515 KASE ST')).toBe('Kase St')
    expect(await street('W5436 LAKEWOOD CT')).toBe('Lakewood Ct')
    expect(await street('N52W37031 Washington St')).toBe('Washington St')
    expect(await street('S 7325 STATE ROAD 27')).toBe('State Road 27')
    expect(await street('1011 19TH STREET')).toBe('19th Street')
    expect(await street('8715 STH 42')).toBe('Hwy 42')
    expect(await street('6060 CTH K')).toBe('County Rd K')
    expect(await street('7201 FLAGSHIP DR UNIT 2')).toBeNull()                      // "the house" is wrong for a unit
    expect(await street('LOT 4')).toBeNull()
    for (const [m, c] of [['CITY OF OSHKOSH', 'Oshkosh'], ['Village of Mt Pleasant', 'Mt Pleasant'], ['Fond Du Lac', 'Fond du Lac'], ['TOWN OF PINE LAKE', 'Pine Lake'], ['mcfarland', 'McFarland'], ['', null], [null, null]] as const)
      expect(await one<string | null>('public.text_city($1)', [m])).toBe(c)
    // the texts already written that day are taken back, the switch goes on, and the server writes them again
    await db.exec(`delete from public.planned_openers where decided_by_name = 'Muse (the day)' and plan_date = '2026-11-17';
                   update public.leads set municipality = 'CITY OF TESTVILLE' where property_address in ('101 Test St', '110 Test St', '6 Test St');
                   update public.campaign_control set opener_test = true where id = 1`)
    expect(await one<Record<string, unknown>>('public.text_day_backstop($1)', [tue])).toMatchObject({ ran: true })
    const sent = await rows<{ body: string; variant: string; template_lane: string }>(
      `select body, variant, template_lane from public.planned_openers where decided_by_name = 'Muse (the day)' and plan_date = '2026-11-17' order by body`)
    const test = sent.filter((x) => x.template_lane === 'opener_test_1')
    expect(test.length).toBeGreaterThanOrEqual(1)
    const ARMS: Record<string, RegExp> = {
      OA: /^Hi (Sam|Stan), this is Thalia\. Do you still own the house on Test St in Testville\? Reply STOP to opt out\.$/,
      OB: /^Hi (Sam|Stan), Thalia here\. I'm a local buyer looking around Testville\. Would you ever consider selling the house on Test St\? Reply STOP to opt out\.$/,
      OC: /^Hi (Sam|Stan), this is Thalia\. Are you the right person to talk to about the house on Test St in Testville\? No rush at all\. Reply STOP to opt out\.$/,
    }
    for (const x of test) { expect(Object.keys(ARMS)).toContain(x.variant); expect(x.body).toMatch(ARMS[x.variant]); expect(x.body.length).toBeLessThanOrEqual(160) }
    // the estate card and the sale-date card are not in the test
    expect(sent.map((x) => x.body)).toContain('Hi there, this is Thalia. Are you the right person to ask about 6 Test St? Reply STOP to opt out.')
    expect(sent.find((x) => x.variant === 'S')?.template_lane).toBe('sale_date')
    await db.exec(`update public.campaign_control set opener_test = false where id = 1`)
  })

  it('the kill switch turns the rule gate off', async () => {
    await db.exec(`update public.campaign_control set day_rules_on = false where id = 1`)
    expect(await one<string | null>('public.card_record_block($1, $2)', [C.weak, TODAY])).toBeNull()
    expect(await one<string | null>(`public.text_rule_problem($1, 'Hi, Colin here about the house', 2, $2)`, [C.good, NOW])).toBeNull()
    await db.exec(`update public.campaign_control set day_rules_on = true where id = 1`)
    expect(await one<string | null>('public.card_record_block($1, $2)', [C.weak, TODAY])).toBe('weak_distress')
  })
})

describe('500 delivered a day (0310, Colin 2026-11-23)', () => {
  it('a dead-number bounce gives the day its slot back, a filtered one does not, never past the ceiling', async () => {
    await db.query(`update public.campaign_control set daily_cap = 500, day_send_ceiling = 700 where id = 1`)
    const before = await one<number>(`public.day_cap_now($1::timestamptz)`, [NOW])
    const mk = async (i: number, code: string) => db.query(
      `insert into public.planned_openers (plan_date, wpie_owner_id, attempt, lane, phone, body, send_status, error_code, send_updated_at)
       values ($1::date, $2::int, 1, 'agent', $5::text, 'x', 'undelivered', $3, $4::timestamptz)`, [TODAY, 990000 + i, code, NOW, '+141455500' + String(10 + i)])
    await mk(1, '30005'); await mk(2, '30003'); await mk(3, '30006'); await mk(4, '30007'); await mk(5, '30008')
    expect(await one<number>(`public.day_dead_bounces($1::date)`, [TODAY])).toBe(3)                  // 30007 and 30008 are not dead numbers
    expect(await one<number>(`public.day_cap_now($1::timestamptz)`, [NOW])).toBe(before + 3)
    await db.query(`update public.campaign_control set day_send_ceiling = 502 where id = 1`)
    expect(await one<number>(`public.day_cap_now($1::timestamptz)`, [NOW])).toBe(502)
    await db.query(`delete from public.planned_openers where wpie_owner_id between 990001 and 990005`)
    await db.query(`update public.campaign_control set daily_cap = 400, day_send_ceiling = 700 where id = 1`)
  })
})

describe("weekday texts in the callers' hours (0367, Colin 2026-12-11)", () => {
  it('a weekday inside the dates drips from 3:00 PM; a Saturday and the hire\'s first day keep the full window', async () => {
    await db.exec(`update public.campaign_control set day_backstop = true, day_backstop_after = '08:40', window_start = '09:00', window_end = '19:00' where id = 1`)
    const listed = async (ownerId: number, d: string, lockedTo: 'thalia' | 'adil') => {
      const id = await card(ownerId, { owner: `DREW DRIP`, lockedTo })
      await fit(ownerId, 'ok', { tier: 'B', asOf: d })
      await db.query(`insert into public.text_day (day, lead_id, step, kind, phone, voice, ord) values ($1, $2, 1, 'first', $3, $4, 1)`,
        [d, id, await phoneOf(id), lockedTo === 'adil' ? 'Tyler' : 'Thalia'])
      return id
    }
    const drip = (at: string) => one<Record<string, unknown>>('public.text_day_backstop($1)', [at])
    const when = async (id: string) => (await rows<{ at: string }>(
      `select to_char(scheduled_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI') as at from public.planned_openers where lead_id = $1`, [id])).map((x) => x.at)
    // Tuesday 2026-12-15: nothing is written in the morning; the first text goes at 3:00 PM Central (21:00 UTC)
    const tue = await listed(130, '2026-12-15', 'thalia')
    expect(await drip('2026-12-15T15:00:00Z')).toMatchObject({ ran: true, queued: 0, left: 1 })
    expect(await when(tue)).toEqual([])
    expect(await drip('2026-12-15T20:50:00Z')).toMatchObject({ ran: true, queued: 1, left: 0 })
    expect(await when(tue)).toEqual(['2026-12-15 21:00'])
    // Saturday 2026-12-19 is unchanged: from 9:00 AM Central (15:00 UTC)
    const sat = await listed(131, '2026-12-19', 'adil')
    expect(await drip('2026-12-19T14:50:00Z')).toMatchObject({ ran: true, queued: 1 })
    expect(await when(sat)).toEqual(['2026-12-19 15:00'])
    // Tuesday 2027-01-05, the hire's first day: back to the full window
    const jan = await listed(132, '2027-01-05', 'thalia')
    expect(await drip('2027-01-05T14:50:00Z')).toMatchObject({ ran: true, queued: 1 })
    expect(await when(jan)).toEqual(['2027-01-05 15:00'])
  })
})
