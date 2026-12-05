// 0357: a card's id opens nothing for the other caller, and neither does an old help line about that house.
// Colin 2026-12-05: "why the fuck can he see anything about her card and vice versa". The read rules covered tables;
// a handful of server functions ran above them and never asked whose card it was.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATIONS = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')
const ADIL = { sub: '00000000-0000-0000-0000-00000000000b', email: 'adil@example.com' }
const THALIA = { sub: '00000000-0000-0000-0000-00000000000c', email: 'thalia@example.com' }
const COLIN = { sub: '00000000-0000-0000-0000-00000000000a', email: 'colin@example.com' }
let db: PGlite
const one = async <T = Record<string, unknown>>(sql: string, params: unknown[] = []) => (await db.query<T>(sql, params)).rows[0]
async function as<T>(claims: object, fn: () => Promise<T>): Promise<T> {
  await db.query(`select set_config('request.jwt.claims', $1, false)`, [JSON.stringify(claims)])
  await db.exec('set role authenticated')
  try { return await fn() } finally { await db.exec('reset role'); await db.query(`select set_config('request.jwt.claims', '', false)`) }
}
const call = <T = unknown>(who: object, sql: string, params: unknown[] = []) => as(who, async () => (await one<{ r: T }>(sql, params)).r)
let n = 0
async function card(caller: string | null, address: string, phone: string, owner = 'PALACE INVESTMENTS LLC') {
  n += 1
  const id = (await one<{ id: string }>(
    `insert into public.leads (wpie_owner_id, owner_name, lane, stage, property_address, municipality, mailing_state, locked_to, assigned_to, belt, next_stop_say)
     values ($1, $2, 'flip', 'opener_sent', $3, 'Milwaukee', 'WI', $4::public.team_person, $4::public.team_person, 'questions_quiet', 'Their last answer: the price is too low') returning id`,
    [-7000 - n, owner, address, caller])).id
  await db.query(`insert into public.contacts (lead_id, kind, value, value_normalized, line_type) values ($1, 'phone', $2, $2, 'mobile')`, [id, phone])
  return id
}
let hers: string, his: string
const say = async (author: string, to: string[], body: string) =>
  (await one<{ id: number }>(`insert into public.room_messages (author, to_whom, body) values ($1, $2, $3) returning id`, [author, to, body])).id
const lines = async (who: object) => {
  const r = await call<{ lines: { body: string }[]; new: number }>(who, `select public.room_mine() r`)
  return r.lines.map((l) => l.body)
}

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATIONS)
  await db.exec(`insert into public.team_members (email, role, person, display_name) values
    ('colin@example.com', 'owner', 'colin', 'Colin'), ('adil@example.com', 'caller', 'adil', 'Tyler'), ('thalia@example.com', 'caller', 'thalia', 'Thalia')`)
  hers = await card('thalia', '1719 S 2ND ST', '4145550001')
  his = await card('adil', '420 HILTON AVE', '4145550002', 'JOHN SMITH')
  const person = (await one<{ id: string }>(`insert into public.people (name, name_key) values ('Antonia Example', 'antonia example') returning id`)).id
  await db.query(`insert into public.interests (lead_id, person_id, role) values ($1, $3, 'owner_of_record'), ($2, $3, 'other')`, [hers, his, person])
  await db.query(`update public.contacts set person_id = $2 where lead_id = $1`, [hers, person])
}, 120_000)

describe('the other caller\'s card, by its id', () => {
  it('gives the other caller no people, phones, belt line or first-call facts', async () => {
    expect(await call(ADIL, `select public.card_interests($1::uuid) r`, [hers])).toEqual([])
    expect(await call(ADIL, `select public.belt_card($1::uuid) r`, [hers])).toBeNull()
    expect(await call(ADIL, `select public.card_links($1::uuid) r`, [hers])).toEqual([])
    expect(await call(ADIL, `select public.call_facts_plain($1::uuid) r`, [hers])).toEqual({})
  })

  it('still gives all of it to the card\'s caller and to Colin', async () => {
    for (const who of [THALIA, COLIN]) {
      const people = await call<{ name: string; phones: { phone: string }[] }[]>(who, `select public.card_interests($1::uuid) r`, [hers])
      const antonia = people.find((x) => x.name === 'Antonia Example')
      expect(antonia?.phones[0].phone).toBe('4145550001')
      const belt = await call<{ line: string }>(who, `select public.belt_card($1::uuid) r`, [hers])
      expect(belt.line).toContain('price is too low')
    }
  })

  it('does not list the other caller\'s card among a person\'s other cards', async () => {
    type Row = { name: string; other_cards: { lead_id: string }[] | null }
    const mine = await call<Row[]>(ADIL, `select public.card_interests($1::uuid) r`, [his])
    expect(mine.find((x) => x.name === 'Antonia Example')?.other_cards).toBeNull()
    expect(JSON.stringify(mine)).not.toContain(hers)
    const colin = await call<Row[]>(COLIN, `select public.card_interests($1::uuid) r`, [his])
    expect(colin.find((x) => x.name === 'Antonia Example')?.other_cards?.[0].lead_id).toBe(hers)
  })

  it('does not hand back the other caller\'s card for a phone number or an address', async () => {
    const r = await call<{ ok: boolean; lead_id?: string; reason?: string }>(ADIL, `select public.new_caller('4145550001', null) r`)
    expect(r.ok).toBe(false)
    expect(r.lead_id).toBeUndefined()
    expect(JSON.stringify(r)).not.toContain(hers)
    const own = await call<{ ok: boolean; lead_id?: string }>(THALIA, `select public.new_caller('4145550001', null) r`)
    expect(own).toMatchObject({ ok: true, lead_id: hers, existing: true })
    const found = await as(ADIL, async () => (await db.query<{ lead_id: string }>(`select lead_id from public.voice_match_card('1719 S 2nd St', 'Milwaukee')`)).rows)
    expect(found).toEqual([])
    const foundHers = await as(THALIA, async () => (await db.query<{ lead_id: string }>(`select lead_id from public.voice_match_card('1719 S 2nd St', 'Milwaukee')`)).rows)
    expect(foundHers.map((x) => x.lead_id)).toEqual([hers])
  })

  it('will not lock a card that is the other caller\'s by assignment', async () => {
    const loose = await card(null, '9 ELM ST', '4145550009', 'LOOSE OWNER')
    await db.query(`update public.leads set assigned_to = 'thalia' where id = $1`, [loose])
    expect(await call(ADIL, `select public.lock_card_to($1::uuid, 'adil'::public.team_person, 'mine now') r`, [loose])).toBe(false)
    expect((await one<{ locked_to: string | null }>(`select locked_to::text from public.leads where id = $1`, [loose])).locked_to).not.toBe('adil')
  })
})

describe('the help line after a card has moved', () => {
  it('hides a line about a house that is now the other caller\'s, and keeps the rest', async () => {
    // written while the card was his
    await db.query(`update public.leads set locked_to = 'adil', assigned_to = 'adil' where id = $1`, [hers])
    await say('grok', ['adil'], 'Tyler, the 1719 S 2nd brief is updated. Your numbers for both houses are $67,000 open to $76,000 top.')
    await say('grok', ['adil'], 'Tyler, 420 Hilton brief is ready; call after 3 PM.')
    await say('grok', ['adil'], 'Tyler, your 3 PM list is ready: 10 calls, top 3 are 1719 S 2nd, 420 Hilton; scripts are on each card.')
    await db.query(`update public.leads set locked_to = 'thalia', assigned_to = 'thalia' where id = $1`, [hers])
    await say('adil', [], 'What happened to 1719 S 2nd St?')
    await say('grok', ['adil'], 'Tyler, call 100 people a day and $5,462 in taxes means nothing here.')
    const tyler = await lines(ADIL)
    expect(tyler.some((b) => b.includes('$67,000'))).toBe(false)
    expect(tyler.some((b) => b.includes('420 Hilton brief'))).toBe(true)
    expect(tyler.some((b) => b.includes('top 3 are'))).toBe(false)              // one house in it is hers
    expect(tyler.some((b) => b.includes('What happened'))).toBe(true)           // his own words stay
    expect(tyler.some((b) => b.includes('100 people a day'))).toBe(true)
    expect(await call(ADIL, `select public.room_mine_unread() r`)).toBe(0)
  })

  it('counts only the lines the caller can read as new', async () => {
    await db.query(`update public.leads set locked_to = 'thalia', assigned_to = 'thalia' where id = $1`, [his])
    await say('grok', ['thalia'], 'Thalia, 420 Hilton is worth a look.')        // hers when written, his again after
    await db.query(`update public.leads set locked_to = 'adil', assigned_to = 'adil' where id = $1`, [his])
    await say('grok', ['thalia'], 'Thalia, the 1719 S 2nd brief is current.')
    expect(await call(THALIA, `select public.room_mine_unread() r`)).toBe(1)
    const hersLines = await lines(THALIA)
    expect(hersLines).toEqual(['Thalia, the 1719 S 2nd brief is current.'])
  })

  it('does not post an agent\'s line to a caller about the other caller\'s card (0358)', async () => {
    await expect(say('grok', ['adil'], 'Tyler, two callbacks for you today, since Thalia is off weekends. (1) 1719 S 2nd St: she said the family will sell.'))
      .rejects.toThrow(/not Tyler's card \(1719 2nd\)/)
    expect((await one<{ n: number }>(`select count(*)::int n from public.room_messages where body like 'Tyler, two callbacks%'`)).n).toBe(0)
    await say('grok', ['thalia'], 'Thalia, 1719 S 2nd St: call her after 9.')                    // her own card: posted
    await say('colin', ['adil'], 'Tyler, leave 1719 S 2nd St alone, it is Thalia\'s now.')       // Colin's lines are his
    await say('grok', [], 'Desk: 1719 S 2nd St has a new brief.')                              // not to a caller
    await say('adil', [], 'Can I have 1719 S 2nd St back?')                                    // a caller's own words
  })

  it('shows the line again when the card comes back, and tags a line when it is written', async () => {
    await db.query(`update public.leads set locked_to = 'adil', assigned_to = 'adil' where id = $1`, [hers])
    expect((await lines(ADIL)).some((b) => b.includes('$67,000'))).toBe(true)
    await db.query(`update public.leads set locked_to = 'thalia', assigned_to = 'thalia' where id = $1`, [hers])
    expect((await lines(ADIL)).some((b) => b.includes('$67,000'))).toBe(false)
    const tagged = await one<{ n: number }>(`select count(*)::int n from public.room_line_cards where lead_id = $1`, [hers])
    expect(tagged.n).toBeGreaterThanOrEqual(3)
  })
})
