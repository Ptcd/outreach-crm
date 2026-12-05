// 0342: a seller who writes back interested dings their caller until the caller dials. On the real migrations: when
// each ding goes, what stops it, what waits for the caller's hours, the line to Colin when nobody dialed, the daily
// "N are waiting" line, the test ding, and the Call now screen's data (the card's own caller only). Then the sender
// with fake push and email, and the screen's own rules.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, beforeEach, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'
import { callNowMessage, runCallNowDings, type CallNowDing } from '../supabase/functions/_shared/callNow'
import { agoWords, autoDialLead, bookedWords, sayName, shouldAutoDial } from '../src/lib/callNow'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')
const T = (hhmm: string, day = '2026-11-24') => `${day}T${hhmm}:00-06:00`       // Central, Tuesday Nov 24
const plus = (iso: string, min: number) => new Date(new Date(iso).getTime() + min * 60_000).toISOString()

let db: PGlite
const rows = async <R>(sql: string, params: unknown[] = []) => (await db.query<R>(sql, params)).rows
const as = async (email: string | null) => { await db.query(`select set_config('request.jwt.claims', $1, false)`, [email ? JSON.stringify({ email }) : '']) }
const rpc = async (fn: string, args: Record<string, unknown>) => {
  const names = Object.keys(args)
  try {
    const r = await db.query<{ r: unknown }>(`select public.${fn}(${names.map((n, i) => `${n} => $${i + 1}`).join(', ')}) as r`, names.map((n) => args[n]))
    return { data: r.rows[0]?.r ?? null, error: null }
  } catch (e) { return { data: null, error: { message: String(e) } } }
}
const claim = async (at: string) => ((await rpc('call_now_claim', { p_now: at })).data ?? []) as CallNowDing[]
let n = 700
const card = async (name: string, who: 'thalia' | 'adil' = 'adil', reasons: string[] = ['Money judgment']) => {
  n += 1
  const id = (await rows<{ id: string }>(
    `insert into public.leads (wpie_owner_id, owner_name, lane, stage, property_address, municipality, locked_to, mailing_state, reasons_to_sell)
     values ($1, $2, 'flip', 'follow_up', $3, 'Racine', $4::public.team_person, 'WI', $5) returning id`, [n, name, `${n} Test St`, who, reasons]))[0].id
  await db.query(`insert into public.contacts (lead_id, kind, value, value_normalized, line_type, person_name) values ($1, 'phone', $2, $2, 'mobile', $3)`, [id, `414555${n}0`, name])
  return id
}
const reply = (lead: string, at: string, body = 'Yes I would sell', intent = 'interested') =>
  db.query(`insert into public.reply_drafts (phone10, lead_id, inbound_body, inbound_at, intent, kind, status)
            values ((select value_normalized from public.contacts where lead_id = $1 limit 1), $1, $2, $3::timestamptz, $4, 'candidate', 'no_reply')`, [lead, body, at, intent])
// 0347: a call booked for a time (the belt call_booked; named_date is the time the seller was given)
const book = (lead: string, at: string, belt = 'call_booked') =>
  db.query(`update public.leads set belt = $3, belt_step = 2, named_event = 'call', named_date = $2::timestamptz where id = $1`, [lead, at, belt])
// 0355: a call of theirs nobody picked up (inbound_calls, as the phone server logs it); lead null = the number was on no card
let sid = 0
const missedCall = async (lead: string | null, at: string, phone?: string, status = 'missed') => {
  sid += 1
  const p = phone ?? (await rows<{ v: string }>(`select value_normalized as v from public.contacts where lead_id = $1 limit 1`, [lead]))[0].v
  await db.query(`insert into public.inbound_calls (call_sid, lead_id, from10, to_number, status, created_at, updated_at) values ($1, $2, $3, '+12626675223', $4, $5::timestamptz, $5::timestamptz)`,
    [`CA${String(sid).padStart(32, '0')}`, lead, p, status, at])
  return p
}
const dings = async (lead: string) => rows<{ kind: string; n: number; person: string }>(`select kind, n, person::text from public.call_now_dings where lead_id = $1 order by at, n`, [lead])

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
  await as(null)
  await db.exec(`delete from public.call_now_dings; delete from public.reply_drafts; delete from public.inbound_calls; delete from public.messages; delete from public.tasks;
    update public.leads set human_takeover_at = null, named_date = null where human_takeover_at is not null or named_date is not null;
    update public.campaign_control set call_now_dings = true, booked_call_dings = true, missed_call_dings = true where id = 1`)
  await appOpen(['thalia', 'adil'])           // both at work unless a test says otherwise: each keeps their own cards
})
// whose app is open right now (softphone_seen): that is who is working (0344)
const appOpen = async (people: string[]) => {
  await db.exec(`delete from public.softphone_seen`)
  for (const p of people) await db.query(`insert into public.softphone_seen (person, first_at, last_at) values ($1::public.team_person, now(), '2027-01-01')`, [p])
}

describe('the dings for one seller', () => {
  it('dings at once, again after 5 minutes, then 10, then every 30, six in all, then tells Colin once', async () => {
    const c = await card('MARY LEBARRON')
    const t0 = T('15:00')
    await reply(c, plus(t0, -1), 'what will u give me for it')
    const first = await claim(t0)
    expect(first).toHaveLength(1)
    expect(first[0]).toMatchObject({ kind: 'ding', person: 'adil', n: 1, of: 6, lead_id: c, said: 'what will u give me for it', email: 'tyler.alerts@example.com' })
    expect(await claim(t0)).toEqual([])                               // the same minute again: nothing twice
    expect(await claim(plus(t0, 4))).toEqual([])
    const second = await claim(plus(t0, 5))
    expect(second[0]).toMatchObject({ kind: 'ding', n: 2, email: null })      // the email goes once
    expect(await claim(plus(t0, 14))).toEqual([])
    expect((await claim(plus(t0, 15)))[0]).toMatchObject({ n: 3 })
    expect((await claim(plus(t0, 45)))[0]).toMatchObject({ n: 4 })
    expect((await claim(plus(t0, 75)))[0]).toMatchObject({ n: 5 })
    expect((await claim(plus(t0, 105)))[0]).toMatchObject({ n: 6 })
    expect(await claim(plus(t0, 120))).toEqual([])                    // every ding went; Colin hears half an hour after the last
    const gave = await claim(plus(t0, 135))
    expect(gave).toHaveLength(1)
    expect(gave[0]).toMatchObject({ kind: 'gave_up', person: 'colin', card_caller: 'adil', card_caller_name: 'Tyler', lead_id: c })
    expect(await claim(plus(t0, 170))).toEqual([])                    // and only once
    expect((await dings(c)).map((d) => `${d.kind}${d.n}`)).toEqual(['ding1', 'ding2', 'ding3', 'ding4', 'ding5', 'ding6', 'gave_up6'])
  })

  it('stops the moment the caller dials: a logged call, or a dial still in progress', async () => {
    const a = await card('LOGGED LARRY')
    const b = await card('RINGING RHONDA', 'thalia')
    const t0 = T('15:00')
    await reply(a, plus(t0, -1)); await reply(b, plus(t0, -1))
    expect((await claim(t0)).map((d) => d.person).sort()).toEqual(['adil', 'thalia'])
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'call', 'in', 'no_answer', 'Call: No answer', $2)`, [a, plus(t0, 2)])
    await db.query(`update public.leads set human_takeover_at = $2 where id = $1`, [b, plus(t0, 3)])
    expect(await claim(plus(t0, 5))).toEqual([])
    expect(await claim(plus(t0, 200))).toEqual([])                    // no line to Colin either: they did it
  })

  it('sends the first two at any hour outside quiet hours and holds the rest until the caller can act: their hours, or their app open (0355)', async () => {
    const c = await card('MORNING MOE', 'thalia')
    const d = await card('MORNING MAY', 'thalia')
    await appOpen([])                                                 // nobody's app is open: a weekday card stays Thalia's
    const t0 = T('09:00')
    await reply(c, plus(t0, -1))
    expect((await claim(t0))[0]).toMatchObject({ n: 1, person: 'thalia' })
    expect((await claim(plus(t0, 5)))[0]).toMatchObject({ n: 2 })
    expect(await claim(plus(t0, 60))).toEqual([])                     // 10 AM: outside 2 PM to 7 PM, and her app is shut
    expect(await claim(T('13:59'))).toEqual([])
    const due = await claim(T('14:00'))
    expect(due.find((x) => x.kind === 'ding')).toMatchObject({ n: 3 })
    // the same morning with her app open at 10: the third goes then, hours or not
    await db.exec(`delete from public.call_now_dings`)
    await reply(d, plus(t0, -1))
    await db.query(`update public.reply_drafts set intent = 'not_interested' where lead_id = $1`, [c])
    expect((await claim(t0))[0]).toMatchObject({ n: 1, lead_id: d })
    expect((await claim(plus(t0, 5)))[0]).toMatchObject({ n: 2 })
    expect(await claim(plus(t0, 30))).toEqual([])
    await appOpen(['thalia'])
    expect((await claim(plus(t0, 60))).find((x) => x.kind === 'ding')).toMatchObject({ n: 3, lead_id: d })
  })

  it('says nothing in quiet hours, on the caller\'s day off, or with the switch off', async () => {
    const c = await card('NIGHT NED')
    await reply(c, T('21:59'))
    expect(await claim(T('22:00'))).toEqual([])
    await db.query(`insert into public.caller_off (person, day) values ('adil', '2026-11-25'), ('thalia', '2026-11-25')`)
    expect(await claim(T('09:00', '2026-11-25'))).toEqual([])        // both off that day: nobody to ding, nobody to move it to
    await db.exec(`delete from public.caller_off; update public.campaign_control set call_now_dings = false where id = 1`)
    expect(await claim(T('09:00', '2026-11-25'))).toEqual([])
    await db.exec(`update public.campaign_control set call_now_dings = true where id = 1`)
    expect((await claim(T('09:00', '2026-11-25')))[0]).toMatchObject({ kind: 'ding', n: 1 })
  })

  it('starts again for the new caller when the card moves (0343)', async () => {
    const c = await card('MOVED MEG')
    const t0 = T('15:00')
    await reply(c, plus(t0, -1))
    expect((await claim(t0))[0]).toMatchObject({ person: 'adil', n: 1 })
    expect((await claim(plus(t0, 5)))[0]).toMatchObject({ person: 'adil', n: 2 })
    await db.query(`select public.card_move($1, 'thalia', 'the seller is texting now', 'Colin')`, [c])
    const first = await claim(plus(t0, 7))
    expect(first).toHaveLength(1)
    expect(first[0]).toMatchObject({ person: 'thalia', n: 1, email: 'thalia.alerts@example.com' })
    expect((await claim(plus(t0, 12)))[0]).toMatchObject({ person: 'thalia', n: 2 })
    expect((await dings(c)).map((d) => `${d.person}${d.n}`)).toEqual(['adil1', 'adil2', 'thalia1', 'thalia2'])
  })

  it('stops when the seller is no longer waiting: reached by phone, or a later no', async () => {
    const a = await card('REACHED RITA')
    const b = await card('NOPE NORA')
    const t0 = T('15:00')
    await reply(a, plus(t0, -1)); await reply(b, plus(t0, -1))
    expect(await claim(t0)).toHaveLength(2)
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'call', 'in', 'reached', 'Call', $2)`, [a, plus(t0, 2)])
    await reply(b, plus(t0, 3), 'Not interested', 'not_interested')
    expect(await claim(plus(t0, 6))).toEqual([])
  })
})

describe('the card goes to whoever is working (0344)', () => {
  it('moves to the other caller when only their app is open, and dings them from the start', async () => {
    const c = await card('LEANNE SCHERF')                       // Tyler's card
    await appOpen(['thalia'])
    const t0 = T('15:00')
    await reply(c, plus(t0, -1), 'Selling it moving to North Carolina')
    const out = await claim(t0)
    expect(out).toHaveLength(1)
    expect(out[0]).toMatchObject({ kind: 'ding', person: 'thalia', n: 1, moved_from: 'Tyler', email: 'thalia.alerts@example.com' })
    expect((await rows<{ who: string }>(`select public.card_caller($1)::text as who`, [c]))[0].who).toBe('thalia')
    expect(callNowMessage(out[0], 'https://a.example').body).toContain("This card is yours now (it was Tyler's)")
    // it moves once: Tyler's app opening later does not take it back, and Thalia's dings carry on
    await appOpen(['adil'])
    const next = await claim(plus(t0, 5))
    expect(next[0]).toMatchObject({ person: 'thalia', n: 2, moved_from: null })
    expect((await dings(c)).filter((d) => d.kind === 'moved')).toHaveLength(1)
  })

  it('stays with its own caller while their app is open', async () => {
    const c = await card('STAYS STAN')
    await appOpen(['adil', 'thalia'])
    await reply(c, T('14:59'))
    expect((await claim(T('15:00')))[0]).toMatchObject({ person: 'adil', moved_from: null })
  })

  it('goes to whoever has the phone that day when no app is open: Thalia on a weekday, Tyler on a weekend', async () => {
    const wk = await card('WEEKDAY WES')                         // Tyler's card, a Tuesday
    await appOpen([])
    await reply(wk, T('14:59'))
    expect((await claim(T('15:00')))[0]).toMatchObject({ person: 'thalia', moved_from: 'Tyler' })
    const we = await card('WEEKEND WILMA', 'thalia')             // Thalia's card, a Saturday
    await reply(we, T('14:59', '2026-11-28'))
    const sat = await claim(T('15:00', '2026-11-28'))
    expect(sat.find((d) => d.lead_id === we)).toMatchObject({ person: 'adil', moved_from: 'Thalia' })
  })

  it('never picks a caller who is off today, and carries the ones already waiting', async () => {
    const old = await card('OLD OLIVE')                          // Tyler's, wrote two days ago: no series of her own
    await reply(old, T('10:00', '2026-11-22'))
    await appOpen(['thalia'])
    await db.query(`insert into public.caller_off (person, day) values ('thalia', '2026-11-24')`)
    expect(await claim(T('09:00'))).toEqual([])                   // Thalia is off: it stays Tyler's, and he is outside his hours
    expect((await rows<{ who: string }>(`select public.card_caller($1)::text as who`, [old]))[0].who).toBe('adil')
    await db.exec(`delete from public.caller_off`)
    const out = await claim(T('14:00'))
    expect((await rows<{ who: string }>(`select public.card_caller($1)::text as who`, [old]))[0].who).toBe('thalia')
    expect(out.find((d) => d.kind === 'waiting')).toMatchObject({ person: 'thalia', count: 1 })
    expect(out.filter((d) => d.kind === 'ding')).toEqual([])      // an old reply still gets no series
  })

  it('leaves a seller their own caller already dialed', async () => {
    const c = await card('DIALED DAN')
    await appOpen(['thalia'])
    await reply(c, T('14:00'))
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'call', 'in', 'no_answer', 'Call: No answer', $2)`, [c, T('14:30')])
    expect(await claim(T('15:00'))).toEqual([])
    expect((await rows<{ who: string }>(`select public.card_caller($1)::text as who`, [c]))[0].who).toBe('adil')
  })
})

describe('the ones already waiting', () => {
  it('get no series of their own; the caller gets one line a day with how many, inside their hours', async () => {
    const old1 = await card('OLD OLIVE')
    const old2 = await card('OLD OSCAR')
    await card('OTHER CALLER OTTO', 'thalia')
    await reply(old1, T('10:00', '2026-11-22')); await reply(old2, T('10:00', '2026-11-21'))
    expect(await claim(T('09:00'))).toEqual([])                       // outside the caller's hours: not yet
    const line = await claim(T('14:00'))
    expect(line).toHaveLength(1)
    expect(line[0]).toMatchObject({ kind: 'waiting', person: 'adil', count: 2, email: 'tyler.alerts@example.com' })
    expect(await claim(T('15:00'))).toEqual([])                       // once a day
    expect((await claim(T('14:00', '2026-11-25')))[0]).toMatchObject({ kind: 'waiting', count: 2 })
    expect(await dings(old1)).toEqual([])
  })
})

describe('the test ding', () => {
  it('goes on the next run whatever the switch says, once', async () => {
    const c = await card('TEST POWER 99')
    await db.exec(`update public.campaign_control set call_now_dings = false where id = 1`)
    const asked = (await rpc('call_now_test', { p_person: 'colin', p_lead: c })).data as { ok: boolean; id: string }
    expect(asked.ok).toBe(true)
    const out = await claim(new Date().toISOString())
    expect(out).toHaveLength(1)
    expect(out[0]).toMatchObject({ kind: 'test', person: 'colin', lead_id: c, id: asked.id })
    expect(await claim(new Date().toISOString())).toEqual([])
    expect(((await rpc('call_now_test', { p_person: 'nobody', p_lead: c })).data as { ok: boolean }).ok).toBe(false)
  })
})

describe('the Call now screen', () => {
  it('gives the card\'s caller what they need, and nothing of the other caller\'s card', async () => {
    const mine = await card('MARY LEBARRON')
    const other = await card('THALIAS TOM', 'thalia')
    const also = await card('SECOND SAM')
    const t0 = T('15:00')
    await reply(mine, plus(t0, -10), 'what will u give me for it'); await reply(other, plus(t0, -9)); await reply(also, plus(t0, -5), 'Yes')
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'sms', 'out', 'delivered', 'Hi Mary, do you still own the house?', $2)`, [mine, plus(t0, -60)])
    await db.query(`insert into public.twilio_inbound (sid, from10, body, lead_id, received_at) values ('SMcn1', (select value_normalized from public.contacts where lead_id = $1 limit 1), 'what will u give me for it', $1, $2)`, [mine, plus(t0, -10)])
    await as('adil@example.com')
    const c = (await rpc('call_now_card', { p_lead_id: mine, p_now: t0 })).data as Record<string, unknown>
    expect(c).toMatchObject({ lead_id: mine, owner_name: 'MARY LEBARRON', municipality: 'Racine', caller: 'adil', said: 'what will u give me for it',
      estate: false, dialed: false, more: 1, next_lead: also })
    expect(String(c.phone10)).toMatch(/^414555\d{4}$/)
    expect(c.contact_id).toBeTruthy()
    expect((c.thread as { who: string }[]).map((t) => t.who)).toEqual(['us', 'them'])
    const bad = await rpc('call_now_card', { p_lead_id: other, p_now: t0 })
    expect(bad.data).toBeNull()
    expect(bad.error?.message).toBeTruthy()
    const list = (await rpc('call_now_list', { p_now: t0 })).data as { lead_id: string }[]
    expect(list.map((r) => r.lead_id)).toEqual([also, mine])           // newest first, only his
    await as('colin@example.com')
    expect(((await rpc('call_now_list', { p_now: t0 })).data as unknown[]).length).toBe(3)
  })

  it('names nobody on an estate card', async () => {
    const c = await card('RUSSEL THOMPSON', 'adil', ['Probate filed'])
    await reply(c, T('14:59'))
    const d = (await claim(T('15:00')))[0]
    expect(d.estate).toBe(true)
    const m = callNowMessage(d, 'https://app.example.com')
    expect(m.title).not.toMatch(/russel/i)
    expect(m.title).toContain('Test St')
  })
})

describe('sending', () => {
  it('pushes the caller with an address that opens the call screen, emails once, and writes what got through', async () => {
    const c = await card('MARY LEBARRON')
    const t0 = T('15:00')
    await reply(c, plus(t0, -1), 'what will u give me for it')
    const pushes: { person: string; title: string; body: string; url: string }[] = []
    const mails: { to: string; subject: string; text: string }[] = []
    const s = await runCallNowDings({ rpc, appUrl: 'https://app.example.com/', now: () => new Date(t0),
      push: async (person, m) => { pushes.push({ person, ...m }); return person === 'adil' ? 2 : 0 },
      email: async (m) => { mails.push(m) } })
    expect(s).toMatchObject({ dings: 1, pushes: 2, emails: 1, nothing: 0, errors: [] })
    expect(pushes[0]).toMatchObject({ person: 'adil', url: `https://app.example.com/call-now/${c}#callnow-${c}` })
    expect(pushes[0].title).toBe('Call now: Mary, 701 Test St'.replace('701', String(n)))
    expect(pushes[0].body).toContain('what will u give me for it')
    expect(mails[0]).toMatchObject({ to: 'tyler.alerts@example.com' })
    expect(mails[0].text).toContain(`https://app.example.com/call-now/${c}`)
    expect(mails[0].text).not.toContain('#callnow')                   // an email link opens the screen; it never dials by itself
    const row = (await rows<{ pushed: number; emailed: boolean; sent: boolean }>(`select pushed, emailed, sent_at is not null as sent from public.call_now_dings where lead_id = $1`, [c]))[0]
    expect(row).toEqual({ pushed: 2, emailed: true, sent: true })
    const again = await runCallNowDings({ rpc, appUrl: 'https://app.example.com', now: () => new Date(plus(t0, 5)), push: async () => 0, email: null })
    expect(again).toMatchObject({ dings: 1, nothing: 1 })
    expect((await rows<{ note: string }>(`select note from public.call_now_dings where lead_id = $1 and n = 2`, [c]))[0].note).toContain('no device registered')
  })

  it('claims nothing when there is nowhere to send', async () => {
    const c = await card('NOWHERE NAN')
    await reply(c, T('14:59'))
    const s = await runCallNowDings({ rpc, appUrl: 'https://app.example.com', now: () => new Date(T('15:00')), push: null, email: null })
    expect(s.off).toBeTruthy()
    expect(await dings(c)).toEqual([])
  })

  it('words the repeat, the daily line, the line to Colin and the test', () => {
    const base = { id: 'x', lead_id: 'abc', person: 'adil', email: null, owner_name: 'LEBARRON, MARY', address: 'S7325 State Road 27', municipality: 'Reedsburg',
      said: 'what will u give me for it', warm_at: '2026-11-24T21:00:00Z' }
    expect(callNowMessage({ ...base, kind: 'ding', n: 3, of: 6 }, 'https://a.example').title).toBe('Still waiting, call now: Lebarron, S7325 State Road 27')
    expect(callNowMessage({ ...base, kind: 'test', n: 1, of: 1 }, 'https://a.example').title).toMatch(/^TEST: Call now/)
    const w = callNowMessage({ id: 'w', kind: 'waiting', lead_id: null, person: 'adil', email: null, count: 9 }, 'https://a.example')
    expect(w.title).toBe('9 sellers who wrote back are waiting for your call')
    expect(w.url).toBe('https://a.example/call-now#callnow-list')
    const g = callNowMessage({ ...base, kind: 'gave_up', person: 'colin', n: 6, card_caller: 'adil', card_caller_name: 'Tyler' }, 'https://a.example')
    expect(g.title).toBe('Not called: Lebarron, S7325 State Road 27')
    expect(g.body).toContain('Tyler was alerted 6 times and has not dialed')
    expect(g.url).toBe('https://a.example/lead/abc')                  // Colin's line opens the card and never dials
  })
})

describe('the screen\'s own rules', () => {
  const id = '5e45a8b4-3a25-40c1-9786-8fdab230226c'
  it('dials by itself only for the card the ding was about', () => {
    expect(autoDialLead(`#callnow-${id}`)).toBe(id)
    expect(autoDialLead('#callnow-list')).toBeNull()
    expect(autoDialLead('')).toBeNull()
    const card = { lead_id: id, phone10: '4145551234', dialed: false }
    expect(shouldAutoDial({ hashLead: id, card, supported: true, busy: false })).toBe(true)
    expect(shouldAutoDial({ hashLead: null, card, supported: true, busy: false })).toBe(false)            // opened some other way
    expect(shouldAutoDial({ hashLead: 'aaaaaaaa-3a25-40c1-9786-8fdab230226c', card, supported: true, busy: false })).toBe(false)
    expect(shouldAutoDial({ hashLead: id, card: { ...card, dialed: true }, supported: true, busy: false })).toBe(false)   // already called
    expect(shouldAutoDial({ hashLead: id, card: { ...card, phone10: null }, supported: true, busy: false })).toBe(false)
    expect(shouldAutoDial({ hashLead: id, card, supported: true, busy: true })).toBe(false)                // a call is up
    expect(shouldAutoDial({ hashLead: id, card, supported: false, busy: false })).toBe(false)
  })
  it('says a name a person would say, and none on an estate card or for a company', () => {
    expect(sayName({ owner_name: 'LEBARRON, MARY', phone_name: null, estate: false })).toEqual({ full: 'Mary Lebarron', first: 'Mary' })
    expect(sayName({ owner_name: 'LEBARRON, MARY', phone_name: 'JOHN LEBARRON', estate: false }).first).toBe('John')
    expect(sayName({ owner_name: 'THOMPSON, RUSSEL', phone_name: null, estate: true })).toEqual({ full: '', first: '' })
    expect(sayName({ owner_name: 'PALACE INVESTMENTS LLC', phone_name: null, estate: false }).first).toBe('')
  })
  it('says how long ago in plain words', () => {
    const now = new Date('2026-11-30T20:00:00Z')
    expect(agoWords('2026-11-30T19:59:30Z', now)).toBe('just now')
    expect(agoWords('2026-11-30T19:48:00Z', now)).toBe('12 minutes ago')
    expect(agoWords('2026-11-30T17:00:00Z', now)).toBe('3 hours ago')
    expect(agoWords('2026-11-28T20:00:00Z', now)).toBe('2 days ago')
  })
  it('the phone\'s alert handler knows a call-now ding', () => {
    const sw = readFileSync(path.resolve(__dirname, '../public/sw.js'), 'utf8')
    expect(sw).toMatch(/#callnow-/)
    expect(sw).toMatch(/action: 'call', title: 'Call now'/)
  })
})

describe('a booked call dings its caller until they dial (0347)', () => {
  it('gives a heads-up ten minutes before, the Call now ding at the booked minute, then the same series, then tells Colin', async () => {
    const c = await card('BOOKED BETTY')
    const t0 = T('15:00')
    await book(c, t0)
    expect(await claim(plus(t0, -11))).toEqual([])                    // not yet
    const head = await claim(plus(t0, -10))
    expect(head).toHaveLength(1)
    expect(head[0]).toMatchObject({ kind: 'ding', why: 'booked', early: true, n: 0, person: 'adil', lead_id: c, email: 'tyler.alerts@example.com' })
    expect(await claim(plus(t0, -5))).toEqual([])                     // one heads-up only
    const now = await claim(t0)
    // 0355: a call we owe is dinged every two minutes, fifteen in all, not on the reply's gaps
    expect(now[0]).toMatchObject({ kind: 'ding', why: 'booked', early: false, n: 1, of: 15, person: 'adil', email: null })
    expect(await claim(plus(t0, 1))).toEqual([])
    expect((await claim(plus(t0, 2)))[0]).toMatchObject({ n: 2, person: 'adil' })     // his app is open: the card stays his
    for (let i = 3; i <= 15; i += 1) expect((await claim(plus(t0, 2 * (i - 1))))[0]).toMatchObject({ n: i })
    expect(await claim(plus(t0, 30))).toEqual([])                     // every ding went (the last at :28)
    expect(await claim(plus(t0, 37))).toEqual([])
    const gave = await claim(plus(t0, 38))                            // Colin hears ten minutes after the last
    expect(gave).toHaveLength(1)
    expect(gave[0]).toMatchObject({ kind: 'gave_up', why: 'booked', person: 'colin', card_caller: 'adil', card_caller_name: 'Tyler', lead_id: c })
    expect(await claim(plus(t0, 170))).toEqual([])
    expect((await dings(c)).map((d) => `${d.kind}${d.n}`)).toEqual(['ding0', ...Array.from({ length: 15 }, (_, i) => `ding${i + 1}`), 'gave_up15'])
    expect((await rows<{ why: string }>(`select distinct why from public.call_now_dings where lead_id = $1`, [c])).map((r) => r.why)).toEqual(['booked'])
  })

  it('stops on a dial, and a dial a little early counts', async () => {
    const a = await card('EARLY EDNA')
    const b = await card('LATE LOU', 'thalia')
    const t0 = T('15:00')
    await book(a, t0); await book(b, t0)
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'call', 'in', 'no_answer', 'Call: No answer', $2)`, [a, plus(t0, -20)])
    const head = await claim(plus(t0, -10))
    expect(head.map((d) => d.lead_id)).toEqual([b])                   // Edna was called twenty minutes early: nothing for her
    expect((await claim(t0)).map((d) => d.lead_id)).toEqual([b])
    await db.query(`update public.leads set human_takeover_at = $2 where id = $1`, [b, plus(t0, 2)])
    expect(await claim(plus(t0, 5))).toEqual([])
    expect(await claim(plus(t0, 300))).toEqual([])                    // and no line to Colin
  })

  it('a call made hours before the booked time does not count for it', async () => {
    const c = await card('NOON NORA')
    const t0 = T('15:00')
    await book(c, t0)
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'call', 'in', 'no_answer', 'Call: No answer', $2)`, [c, T('12:00')])
    expect((await claim(t0))[0]).toMatchObject({ why: 'booked', n: 1, early: false, email: 'tyler.alerts@example.com' })   // no heads-up went: the email goes with this one
  })

  it('goes to whoever is working once the card\'s caller is five minutes late, once for the booking', async () => {
    const c = await card('WAITING WANDA')
    const t0 = T('15:00')
    await book(c, t0)
    await appOpen(['thalia'])                                         // Tyler's app is shut
    expect((await claim(plus(t0, -10)))[0]).toMatchObject({ person: 'adil', early: true })   // still his: the heads-up and the booked minute
    expect((await claim(t0))[0]).toMatchObject({ person: 'adil', n: 1 })
    const moved = await claim(plus(t0, 5))
    expect(moved).toHaveLength(1)
    expect(moved[0]).toMatchObject({ kind: 'ding', why: 'booked', person: 'thalia', n: 1, moved_from: 'Tyler', email: 'thalia.alerts@example.com' })
    expect((await rows<{ locked_to: string }>(`select locked_to::text from public.leads where id = $1`, [c]))[0].locked_to).toBe('thalia')
    await appOpen(['adil'])                                           // and it does not bounce back
    expect((await claim(plus(t0, 10)))[0]).toMatchObject({ person: 'thalia', n: 2 })
    expect((await rows<{ n: number }>(`select count(*)::int as n from public.call_now_dings where lead_id = $1 and kind = 'moved'`, [c]))[0].n).toBe(1)
  })

  it('moves at the heads-up when the card\'s caller is off that day', async () => {
    const c = await card('DAYOFF DORA')
    const t0 = T('15:00')
    await book(c, t0)
    await db.query(`insert into public.caller_off (person, day) values ('adil', '2026-11-24')`)
    const head = await claim(plus(t0, -10))
    expect(head[0]).toMatchObject({ person: 'thalia', early: true, moved_from: 'Tyler' })
    await db.exec(`delete from public.caller_off`)
  })

  it('dings a seller once: a booked call due takes the place of the interested-reply series', async () => {
    const c = await card('BOTH BARB')
    const t0 = T('15:00')
    await reply(c, plus(t0, -60))
    expect((await claim(plus(t0, -59)))[0]).toMatchObject({ n: 1, lead_id: c })          // the reply's own ding, an hour before
    expect((await claim(plus(t0, -59)))[0]?.why).toBeUndefined()
    await book(c, t0)
    const due = await claim(t0)
    expect(due).toHaveLength(1)
    expect(due[0]).toMatchObject({ why: 'booked', lead_id: c })
  })

  it('leaves Colin\'s own booked calls, a parked card, an old booking and the switch alone', async () => {
    const mine = await card('COLINS CARL')
    const parked = await card('PARKED PAT')
    const old = await card('OLD OLLIE')
    const t0 = T('15:00')
    await db.query(`update public.leads set locked_to = 'colin' where id = $1`, [mine])
    await db.query(`update public.leads set parked_at = now(), parked_why = 'test' where id = $1`, [parked])
    await book(mine, t0); await book(parked, t0); await book(old, plus(t0, -25 * 60), 'call_missed')
    expect(await claim(t0)).toEqual([])
    const c = await card('SWITCH SAM')
    await book(c, t0)
    await db.exec(`update public.campaign_control set booked_call_dings = false where id = 1`)
    expect(await claim(t0)).toEqual([])
    await db.exec(`update public.campaign_control set booked_call_dings = true where id = 1`)
    expect((await claim(t0))[0]).toMatchObject({ why: 'booked', lead_id: c })
  })

  it('the screen knows the booked time, counts a dial from it, and the list puts booked calls first', async () => {
    const c = await card('BOOKED BETTY')
    const w = await card('WARM WALT')
    const t0 = T('15:00')
    await reply(c, T('10:00')); await reply(w, T('14:00'))
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'call', 'in', 'no_answer', 'Call: No answer', $2)`, [c, T('10:05')])
    await book(c, t0)
    await as('adil@example.com')
    const before = (await rpc('call_now_card', { p_lead_id: c, p_now: T('13:00') })).data as Record<string, unknown>
    expect(before.dialed).toBe(true)                                 // dialed since they wrote, and the booked time is not here yet
    expect(new Date(String(before.booked_at)).toISOString()).toBe(new Date(t0).toISOString())
    const at = (await rpc('call_now_card', { p_lead_id: c, p_now: t0 })).data as Record<string, unknown>
    expect(at.dialed).toBe(false)                                    // the booked call itself has not been made
    const list = (await rpc('call_now_list', { p_now: t0 })).data as { lead_id: string; booked_at: string | null }[]
    expect(list.map((r) => r.lead_id)).toEqual([c, w])
    expect(list[0].booked_at).toBeTruthy()
    expect(list[1].booked_at).toBeNull()
  })

  it('words the heads-up, the booked minute, the repeat and the line to Colin', () => {
    const base = { id: 'x', lead_id: 'abc', person: 'thalia', email: null, owner_name: 'OLSON, ARTHUR', address: '15878 Second St', municipality: 'Hayward',
      said: null, why: 'booked' as const, warm_at: '2026-12-03T21:30:00Z', booked_at: '2026-12-03T21:30:00Z' }
    const h = callNowMessage({ ...base, kind: 'ding', n: 0, of: 6, early: true }, 'https://a.example')
    expect(h.title).toBe('Booked call at 3:30 PM: Olson, 15878 Second St')
    expect(h.url).toBe('https://a.example/call-now/abc')             // the heads-up opens the screen and never dials
    expect(h.body).toContain('expecting your call at 3:30 PM')
    const n = callNowMessage({ ...base, kind: 'ding', n: 1, of: 6, early: false }, 'https://a.example')
    expect(n.title).toBe('Booked call now: Olson, 15878 Second St')
    expect(n.url).toBe('https://a.example/call-now/abc#callnow-abc')
    expect(n.text).not.toContain('#callnow')
    const again = callNowMessage({ ...base, kind: 'ding', n: 3, of: 6, early: false, moved_from: 'Tyler' }, 'https://a.example')
    expect(again.title).toBe('Still waiting, booked call: Olson, 15878 Second St')
    expect(again.body).toContain('booked for 3:30 PM')
    expect(again.body).toContain("it was Tyler's")
    const g = callNowMessage({ ...base, kind: 'gave_up', person: 'colin', n: 6, card_caller: 'thalia', card_caller_name: 'Thalia' }, 'https://a.example')
    expect(g.body).toBe('Thalia was alerted 6 times and has not dialed. The call was booked for 3:30 PM.')
    expect(bookedWords('2026-12-03T21:30:00Z', new Date('2026-12-03T18:00:00Z'))).toBe('3:30 PM')
    expect(bookedWords('2026-12-03T21:30:00Z', new Date('2026-12-02T18:00:00Z'))).toBe('Thu 3:30 PM')
  })
})

describe('a call nobody picked up dings until it is dialed (0355)', () => {
  it('dings at once, then every two minutes, fifteen in all, then tells Colin ten minutes after the last', async () => {
    const c = await card('MISSED MABEL', 'thalia')
    const t0 = T('15:00')
    const phone = await missedCall(c, plus(t0, -1))
    const first = await claim(t0)
    expect(first).toHaveLength(1)
    expect(first[0]).toMatchObject({ kind: 'ding', why: 'missed', person: 'thalia', n: 1, of: 15, lead_id: c, phone10: phone, email: 'thalia.alerts@example.com' })
    expect(await claim(plus(t0, 1))).toEqual([])
    expect((await claim(plus(t0, 2)))[0]).toMatchObject({ why: 'missed', n: 2, email: null })
    for (let i = 3; i <= 15; i += 1) expect((await claim(plus(t0, 2 * (i - 1))))[0]).toMatchObject({ n: i })
    expect(await claim(plus(t0, 37))).toEqual([])
    const gave = await claim(plus(t0, 38))
    expect(gave).toHaveLength(1)
    expect(gave[0]).toMatchObject({ kind: 'gave_up', why: 'missed', person: 'colin', card_caller: 'thalia', lead_id: c })
    expect(await claim(plus(t0, 90))).toEqual([])
  })

  it('stops the moment the caller dials them back, or they get through on a later call', async () => {
    const a = await card('DIALED DAN', 'thalia')
    const b = await card('ANSWERED ANN', 'thalia')
    const t0 = T('15:00')
    await missedCall(a, plus(t0, -1)); const pb = await missedCall(b, plus(t0, -1))
    expect((await claim(t0)).map((d) => d.lead_id).sort()).toEqual([a, b].sort())
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'call', 'in', 'no_answer', 'Call: No answer', $2)`, [a, plus(t0, 1)])
    await missedCall(b, plus(t0, 1), pb, 'answered')
    expect(await claim(plus(t0, 2))).toEqual([])
    expect(await claim(plus(t0, 200))).toEqual([])                    // and no line to Colin
    // they ring again after the call back and nobody picks up: a new series, from that call
    await missedCall(a, plus(t0, 210))
    expect((await claim(plus(t0, 211)))[0]).toMatchObject({ why: 'missed', n: 1, lead_id: a })
  })

  it('a call missed before anyone is at work: one alert at once, then every two minutes from the moment the app opens', async () => {
    const c = await card('EARLY ELLA', 'thalia')
    await appOpen([])
    const t0 = T('08:34')
    await missedCall(c, t0)
    expect((await claim(plus(t0, 1)))[0]).toMatchObject({ why: 'missed', n: 1, person: 'thalia' })
    expect(await claim(plus(t0, 10))).toEqual([])                     // her app is shut and it is not her hours: nothing she could act on
    expect(await claim(plus(t0, 40))).toEqual([])
    await appOpen(['thalia'])                                         // 9:23: she opens the app
    expect((await claim(T('09:23')))[0]).toMatchObject({ why: 'missed', n: 2 })
    expect((await claim(T('09:25')))[0]).toMatchObject({ n: 3 })
    expect((await claim(T('09:27')))[0]).toMatchObject({ n: 4 })
  })

  it('a number on no card when it rang is dinged once it is on exactly one live card', async () => {
    const c = await card('FALLING CHRIS', 'thalia')
    const other = await card('OTHER OWNER', 'thalia')
    const t0 = T('15:00')
    await missedCall(null, plus(t0, -30), '6085550111')
    expect(await claim(t0)).toEqual([])                               // on no card: nobody's to call back from here
    await db.query(`insert into public.contacts (lead_id, kind, value, value_normalized, line_type, person_name) values ($1, 'phone', '6085550111', '6085550111', 'mobile', 'Chris')`, [c])
    const due = await claim(plus(t0, 1))
    expect(due).toHaveLength(1)
    expect(due[0]).toMatchObject({ why: 'missed', n: 1, lead_id: c, phone10: '6085550111' })
    // the same number on two live cards is nobody's: no guess
    await db.exec(`delete from public.call_now_dings`)
    await db.query(`insert into public.contacts (lead_id, kind, value, value_normalized, line_type, person_name) values ($1, 'phone', '6085550111', '6085550111', 'mobile', 'Chris')`, [other])
    expect(await claim(plus(t0, 2))).toEqual([])
  })

  it('never for a do-not-contact card, a blocked or bad number, a test card, Colin\'s card, an old call or with the switch off', async () => {
    const dnc = await card('DNC DON', 'thalia')
    const bad = await card('BAD BEA', 'thalia')
    const stop = await card('STOP STAN', 'thalia')
    const test = await card('TEST POWER 9', 'thalia')
    const mine = await card('COLINS CORA', 'thalia')
    const old = await card('OLD OTIS', 'thalia')
    const t0 = T('15:00')
    await db.query(`update public.leads set stage = 'dnc' where id = $1`, [dnc])
    await db.query(`update public.contacts set status = 'bad' where lead_id = $1`, [bad])
    await db.query(`update public.leads set locked_to = 'colin' where id = $1`, [mine])
    for (const x of [dnc, bad, test, mine]) await missedCall(x, plus(t0, -1))
    const ps = await missedCall(stop, plus(t0, -1))
    await db.query(`insert into public.suppressed_phones (phone10, reason) values ($1, 'opt_out')`, [ps])
    await missedCall(old, plus(t0, -49 * 60))
    expect(await claim(t0)).toEqual([])
    await db.query(`delete from public.suppressed_phones where phone10 = $1`, [ps])
    await db.exec(`update public.campaign_control set missed_call_dings = false where id = 1`)
    expect(await claim(t0)).toEqual([])
    await db.exec(`update public.campaign_control set missed_call_dings = true where id = 1`)
    expect((await claim(t0)).map((d) => d.lead_id)).toEqual([stop])
  })

  it('goes to whoever is working, and is not dinged twice when they also wrote back or a call is booked', async () => {
    const c = await card('WEEKEND WILL', 'thalia')
    const t0 = T('15:00')
    await appOpen(['adil'])                                           // only Tyler's app is open
    await reply(c, plus(t0, -5))
    await missedCall(c, plus(t0, -1))
    const due = await claim(t0)
    expect(due).toHaveLength(1)
    expect(due[0]).toMatchObject({ why: 'missed', person: 'adil', n: 1, moved_from: 'Thalia' })
    expect((await rows<{ locked_to: string }>(`select locked_to::text from public.leads where id = $1`, [c]))[0].locked_to).toBe('adil')
    await book(c, plus(t0, 2))
    const next = await claim(plus(t0, 2))
    expect(next).toHaveLength(1)
    expect(next[0]).toMatchObject({ why: 'booked', lead_id: c })
  })

  it('the screen says when they rang, dials the number they rang from, and counts a dial from then', async () => {
    const c = await card('SCREEN SUE', 'thalia')
    await db.query(`insert into public.contacts (lead_id, kind, value, value_normalized, line_type, person_name) values ($1, 'phone', '9205550222', '9205550222', 'mobile', 'Sue')`, [c])
    const t0 = T('15:00')
    await db.query(`insert into public.messages (lead_id, channel, direction, status, body, sent_at) values ($1, 'call', 'in', 'no_answer', 'Call: No answer', $2)`, [c, T('12:00')])
    await missedCall(c, plus(t0, -1), '9205550222')
    await as('thalia@example.com')
    const card0 = (await rpc('call_now_card', { p_lead_id: c, p_now: t0 })).data as Record<string, unknown>
    expect(new Date(String(card0.missed_at)).toISOString()).toBe(new Date(plus(t0, -1)).toISOString())
    expect(card0.phone10).toBe('9205550222')
    expect(card0.dialed).toBe(false)                                 // the noon dial was before they rang
  })

  it('words the missed call, the repeat and the line to Colin, and one alert a card on the phone', () => {
    const base = { id: 'x', lead_id: 'abc', person: 'thalia', email: null, owner_name: 'JUHL, CHRISTINA', address: '21 Falling Creek Drive', municipality: 'Janesville',
      said: null, why: 'missed' as const, warm_at: '2026-12-04T14:34:00Z' }
    const m = callNowMessage({ ...base, kind: 'ding', n: 1, of: 15 }, 'https://a.example')
    expect(m.title).toBe('Missed call: Juhl, 21 Falling Creek Drive')
    expect(m.body).toContain('They rang at 8:34 AM and nobody picked up')
    expect(m.url).toBe('https://a.example/call-now/abc#callnow-abc')
    expect(m.text).not.toContain('#callnow')
    expect(callNowMessage({ ...base, kind: 'ding', n: 4, of: 15 }, 'https://a.example').title).toBe('Still waiting, missed call: Juhl, 21 Falling Creek Drive')
    const g = callNowMessage({ ...base, kind: 'gave_up', person: 'colin', n: 15, card_caller: 'thalia', card_caller_name: 'Thalia' }, 'https://a.example')
    expect(g.body).toBe('Thalia was alerted 15 times and has not dialed. They rang at 8:34 AM and nobody picked up.')
    const sw = readFileSync(path.resolve(__dirname, '../public/sw.js'), 'utf8')
    expect(sw).toMatch(/tag: options\.tag \|\| callNowTag\[1\], renotify: true/)
  })
})
