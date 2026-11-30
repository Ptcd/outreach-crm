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
import { agoWords, autoDialLead, sayName, shouldAutoDial } from '../src/lib/callNow'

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
  await db.exec(`delete from public.call_now_dings; delete from public.reply_drafts; delete from public.messages; delete from public.tasks;
    update public.leads set human_takeover_at = null; update public.campaign_control set call_now_dings = true where id = 1`)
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

  it('sends the first two at any hour outside quiet hours and holds the rest for the caller\'s own hours', async () => {
    const c = await card('MORNING MOE')
    const t0 = T('09:00')
    await reply(c, plus(t0, -1))
    expect((await claim(t0))[0]).toMatchObject({ n: 1 })
    expect((await claim(plus(t0, 5)))[0]).toMatchObject({ n: 2 })
    expect(await claim(plus(t0, 60))).toEqual([])                     // 10 AM: outside 2 PM to 7 PM
    expect(await claim(T('13:59'))).toEqual([])
    const due = await claim(T('14:00'))
    expect(due.find((d) => d.kind === 'ding')).toMatchObject({ n: 3 })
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
