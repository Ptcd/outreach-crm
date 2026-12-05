// 0356: Power hour's header says how many cards are on the caller's list, not how many it has loaded. On 2026-12-05
// Tyler had 937 ranked cards and the screen said "40 left", because the queue loads 40 at a time.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATIONS = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')
const NOON = '2026-11-17T18:00:00Z'      // Tuesday noon CT
const ADIL = { sub: '00000000-0000-0000-0000-00000000000b', email: 'adil@example.com' }
const THALIA = { sub: '00000000-0000-0000-0000-00000000000c', email: 'thalia@example.com' }
let db: PGlite
const one = async <T = Record<string, unknown>>(sql: string, params: unknown[] = []) => (await db.query<T>(sql, params)).rows[0]
async function as<T>(claims: object, fn: () => Promise<T>): Promise<T> {
  await db.query(`select set_config('request.jwt.claims', $1, false)`, [JSON.stringify(claims)])
  await db.exec('set role authenticated')
  try { return await fn() } finally { await db.exec('reset role'); await db.query(`select set_config('request.jwt.claims', '', false)`) }
}
const left = (who: object) => as(who, async () => (await one<{ n: number }>(`select public.power_list_left($1::timestamptz) n`, [NOON])).n)
let n = 0
async function card(caller: string, opts: { stage?: string; named?: string | null; dialedToday?: boolean; source?: string } = {}) {
  n += 1
  const id = (await one<{ id: string }>(
    `insert into public.leads (wpie_owner_id, owner_name, lane, stage, property_address, municipality, mailing_state, locked_to, assigned_to, named_date)
     values ($1, $2, 'flip', $3::public.lead_stage, $4, 'Green Bay', 'WI', $5::public.team_person, $5::public.team_person, $6::timestamptz) returning id`,
    [-9000 - n, `OWNER ${n}`, opts.stage ?? 'opener_sent', `${n} Oak St`, caller, opts.named ?? null])).id
  await db.query(`insert into public.contacts (lead_id, kind, value, value_normalized, line_type) values ($1, 'phone', $2, $2, 'mobile')`, [id, `414555${String(1000 + n)}`])
  await db.query(`insert into public.tasks (lead_id, due_at, kind, owner, source, source_key, title)
    values ($1, $2::timestamptz - interval '6 hours', 'call', $3::public.team_person, $4, $5, 'Need first: foreclosure')`, [id, NOON, caller, opts.source ?? 'power_hour', `need:t:${id}`])
  if (opts.dialedToday) {
    await db.query(`insert into public.messages (lead_id, direction, channel, body, sent_at, status) values ($1, 'in', 'call', 'Call (Tyler): No answer', $2::timestamptz - interval '1 hour', 'no_answer')`, [id, NOON])
  }
  return id
}

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATIONS)
  await db.exec(`insert into public.team_members (email, role, person, display_name) values
    ('adil@example.com', 'caller', 'adil', 'Tyler'), ('thalia@example.com', 'caller', 'thalia', 'Thalia')`)
}, 120_000)

describe('how long the caller\'s list is', () => {
  it('counts the caller\'s own list cards that can still come up today, far past the 40 the screen loads', async () => {
    for (let i = 0; i < 55; i += 1) await card('adil')
    await card('adil', { dialedToday: true })                      // tried today: not left
    await card('adil', { named: '2027-01-15T15:00:00Z' })          // held to a later date
    await card('adil', { stage: 'dead' })                          // closed
    await card('adil', { source: 'belt' })                         // a follow-up call, not the list
    await card('thalia')                                           // the other caller's
    expect(await left(ADIL)).toBe(55)
    expect(await left(THALIA)).toBe(1)
  })

  it('a card comes off the count once it is dialed', async () => {
    const before = await left(ADIL)
    const id = await card('adil')
    expect(await left(ADIL)).toBe(before + 1)
    await db.query(`insert into public.messages (lead_id, direction, channel, body, sent_at, status) values ($1, 'in', 'call', 'Call (Tyler): No answer', $2::timestamptz - interval '5 minutes', 'no_answer')`, [id, NOON])
    expect(await left(ADIL)).toBe(before)
  })

  it('is nothing to someone who is not on the team', async () => {
    expect(await left({ sub: '00000000-0000-0000-0000-0000000000ff', email: 'stranger@example.com' })).toBe(0)
  })
})
