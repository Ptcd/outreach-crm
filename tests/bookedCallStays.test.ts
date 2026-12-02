// 0346 (2026-12-02, 15878 Second St, Hayward). A seller answered a number with "Tomorrow after 1pm"; Muse booked
// Thursday 3:30 PM and asked "this number best?"; he wrote "Yes". That "Yes" was read as a new yes to selling, the
// booked call was closed and the caller was told to call now. A booked call now stays booked unless the text is a no
// or names another time.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')

let db: PGlite
type Json = Record<string, any>
const CARD = '00000000-0000-0000-0000-00000000b461'    // Thalia's card
const WED_10 = '2026-12-02T16:15:00Z'                   // Wednesday 10:15 AM Central
const THU_330 = '2026-12-03T21:30:00Z'                  // Thursday 3:30 PM Central: inside Thalia's hours
const records = async (fn: string, args: Record<string, unknown>) => {
  const keys = Object.keys(args)
  await db.exec('set role service_role')
  try {
    return (await db.query<{ r: unknown }>(`select public.${fn}(${keys.map((k, i) => `${k} => $${i + 1}`).join(', ')}) as r`,
      keys.map((k) => typeof args[k] === 'object' && args[k] !== null ? JSON.stringify(args[k]) : args[k]))).rows[0].r as Json
  } finally { await db.exec('reset role') }
}
const card = async (id: string) => (await db.query<Json>(
  `select belt, belt_step, next_stop_who, named_date, locked_to::text as locked_to from public.leads where id = $1`, [id])).rows[0]
const openCalls = async (id: string) => (await db.query<Json>(
  `select owner::text as owner, title, due_at from public.tasks where lead_id = $1 and source = 'belt' and kind = 'call' and done_at is null order by due_at`, [id])).rows
const text = (id: string, said: string, at: string, extra: Json = {}) =>
  records('belt_event', { p_lead_id: id, p_event: 'inbound_text', p_payload: { said, intent: 'interested', outcome: 'open', at, ...extra }, p_by: 'reply agent', p_now: at })
const book = (id: string, phone: string, now = WED_10) =>
  records('agent_book_call', { p_lead_id: id, p_at: THU_330, p_phone: phone, p_words: 'Tomorrow after 1pm', p_agent: 'Muse', p_now: now })

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATION)
  await db.exec(`
    insert into public.team_members (email, role, person, display_name) values
      ('colin@example.com', 'owner', 'colin', 'Colin'), ('adil@example.com', 'caller', 'adil', 'Tyler'), ('thalia@example.com', 'caller', 'thalia', 'Thalia')
    on conflict (email) do update set role = excluded.role, person = excluded.person, display_name = excluded.display_name;
    insert into public.leads (id, wpie_owner_id, owner_name, lane, stage, property_address, municipality, county, mailing_state, locked_to, assigned_to) values
      ('${CARD}', 9461, 'DILLON SELLER', 'flip', 'reply_received', '15878 TEST ST', 'CITY OF TEST', 'Sawyer', 'WI', 'thalia', 'thalia');
    insert into public.contacts (lead_id, kind, value, value_normalized, line_type) values
      ('${CARD}', 'phone', '7155550461', '7155550461', 'mobile');`)
}, 180_000)

describe('a booked call stays booked', () => {
  it('the test for a text that names a time', async () => {
    const names = async (t: string | null) => (await db.query<{ r: boolean }>(`select public.text_names_a_time($1) as r`, [t])).rows[0].r
    for (const t of ['Yes', 'ok', 'Sounds good', 'yes this number', 'I need at least 380k for it', '👍', '', null]) expect(await names(t), String(t)).toBe(false)
    for (const t of ["can't, call me Friday", 'Tomorrow after 1pm', 'call me now', 'make it 4pm', 'how about 2:30', 'I am busy then', 'later in the week']) expect(await names(t), t).toBe(true)
  })

  it('a "Yes" after the booking leaves the call where it is, on the caller\'s list', async () => {
    expect(await book(CARD, '7155550461')).toMatchObject({ ok: true, caller: 'Thalia' })
    expect(await card(CARD)).toMatchObject({ belt: 'call_booked' })
    const r = await text(CARD, 'Yes', '2026-12-02T16:16:02Z')
    expect(r).toMatchObject({ ok: true, belt: 'call_booked' })
    const c = await card(CARD)
    expect(c.belt).toBe('call_booked')
    expect(new Date(c.named_date).toISOString()).toBe(new Date(THU_330).toISOString())
    const calls = await openCalls(CARD)
    expect(calls).toHaveLength(1)
    expect(calls[0]).toMatchObject({ owner: 'thalia' })
    expect(calls[0].title).toMatch(/^Call booked/)
    expect(new Date(calls[0].due_at).toISOString()).toBe(new Date(THU_330).toISOString())
    const ev = (await db.query<Json>(`select from_belt, to_belt, payload->>'note' as note from public.belt_events where lead_id = $1 order by id desc limit 1`, [CARD])).rows[0]
    expect(ev).toMatchObject({ from_belt: 'call_booked', to_belt: 'call_booked' })
    expect(ev.note).toMatch(/does not move it/)
  })

  it('a price in the text does not move it either', async () => {
    await text(CARD, 'I need at least 90k for it', '2026-12-02T17:00:00Z', { intent: 'price_first' })
    expect((await card(CARD)).belt).toBe('call_booked')
    expect(await openCalls(CARD)).toHaveLength(1)
  })

  it('a text that names another time puts the call on now, as before, so the caller reads it', async () => {
    await text(CARD, "can't do that, call me Friday", '2026-12-02T18:00:00Z')
    expect(await card(CARD)).toMatchObject({ belt: 'yes_unbooked' })
    const calls = await openCalls(CARD)
    expect(calls).toHaveLength(1)
    expect(calls[0].title).toMatch(/^Said yes, not booked/)
  })

  it('a no still ends it', async () => {
    await book(CARD, '7155550461', '2026-12-02T18:30:00Z')
    expect((await card(CARD)).belt).toBe('call_booked')
    await records('belt_event', { p_lead_id: CARD, p_event: 'inbound_text', p_payload: { said: 'not interested', intent: 'not_interested', outcome: 'not_interested', at: '2026-12-02T19:00:00Z' }, p_by: 'reply agent', p_now: '2026-12-02T19:00:00Z' })
    expect((await card(CARD)).belt).not.toBe('call_booked')
    expect(await openCalls(CARD)).toHaveLength(0)
  })

  it('once the booked time has passed, an interested text is a call now again', async () => {
    await db.exec(`update public.leads set stage = 'reply_received', belt = null where id = '${CARD}'`)
    await book(CARD, '7155550461', '2026-12-02T19:30:00Z')
    await text(CARD, 'Yes', '2026-12-04T15:00:00Z')
    expect((await card(CARD)).belt).toBe('yes_unbooked')
  })
})
