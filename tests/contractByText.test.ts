// The contract by text (0351, Colin 2026-12-02): a seller says yes to a texted number, Colin taps once, and the
// signing link goes to them by text on the thread they are on. On the real migrations, with the phone company and
// the file store stood in for. What is checked: who may send, when a text may go, what the text says, that the link
// is kept nowhere, that a refused text takes the offer back, and that the seller can sign from the link.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import * as PDFLib from 'pdf-lib'
import { beforeAll, beforeEach, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'
import { b64ToBytes, type PdfLib } from '../supabase/functions/_shared/contractPdf'
import { WB11_B64 } from '../supabase/functions/_shared/wb11Template.generated'
import { linkText, maskLink, openForSigner, quickGate, type ContractPorts, type OfferContext, type TextSent } from '../supabase/functions/_shared/contracts'
import { handleContract } from '../supabase/functions/_shared/contractApi'
import { offerPingMessage } from '../supabase/functions/_shared/textOffers'
import type { Rpc } from '../supabase/functions/_shared/sending'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')
const LEAD = '00000000-0000-0000-0000-0000000000e1'
const PHONE = '7155550142'
const OURS = '+12624409051'
const T0 = new Date('2026-12-03T20:00:00Z')        // Thursday 2:00 p.m. Central

let db: PGlite
const rpc: Rpc = async (fn, args) => {
  const names = Object.keys(args)
  try {
    await db.exec('set role service_role')
    const r = await db.query<{ r: unknown }>(`select public.${fn}(${names.map((n, i) => `${n} => $${i + 1}`).join(', ')}) as r`,
      names.map((n) => { const v = args[n]; return v !== null && typeof v === 'object' ? JSON.stringify(v) : v }))
    return { data: r.rows[0]?.r ?? null, error: null }
  } catch (e) {
    return { data: null, error: { message: String(e) } }
  } finally {
    await db.exec('reset role')
  }
}
const rows = async <T>(sql: string, params: unknown[] = []) => (await db.query<T>(sql, params)).rows
const one = async <T>(sql: string, params: unknown[] = []) => (await rows<{ r: T }>(`select ${sql} as r`, params))[0].r

const files = new Map<string, Uint8Array>()
const texts: { to10: string; from: string; body: string }[] = []
let clock = T0
let phoneCo: (() => TextSent) | null = null
const ports = (): ContractPorts => ({
  rpc, lib: PDFLib as unknown as PdfLib, template: b64ToBytes(WB11_B64), appUrl: 'https://offers.example.com', now: () => clock,
  storage: {
    put: async (p, bytes) => { if (files.has(p)) throw new Error(`exists: ${p}`); files.set(p, bytes) },
    get: async (p) => { const b = files.get(p); if (!b) throw new Error(`missing ${p}`); return b },
    signedUrl: async (p) => `https://storage.example.com/${p}?sig=1`,
  },
  mail: async () => undefined,
  text: async (m) => { texts.push(m); return phoneCo ? phoneCo() : { ok: true, sid: `SM-contract-${texts.length}` } },
})
const ctxFor = async (email: string): Promise<OfferContext> => (await rpc('offer_context', { p_lead_id: LEAD, p_email: email })).data as OfferContext
const tap = async (email = 'colin@example.com', over: Record<string, unknown> = {}) =>
  (await handleContract(ports(), await ctxFor(email), { action: 'quick_send', via: 'text', lead_id: LEAD, price: 84600, closing_on: '2027-01-04',
    sellers: [{ name: 'Dale Novak', email: '', phone: PHONE }], ...over }, { userId: null, ip: '10.0.0.1', ua: 'Colin phone' })).body as
    { ok: boolean; reason?: string; id?: string; links?: { url: string; texted_to?: string }[] }
const check = (phone = PHONE, at = clock) => one<{ ok: boolean; reason?: string; to10?: string; from?: string; voice?: string }>(
  `public.contract_text_check($1, $2, $3)`, [LEAD, phone, at.toISOString()])

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATION)
  await db.exec(`
    insert into public.team_members (email, role, person, display_name) values
      ('colin@example.com', 'owner', 'colin', 'Colin'), ('thalia@example.com', 'caller', 'thalia', 'Thalia')
    on conflict do nothing;
    update public.offer_standards set buyer_email = 'colin@example.com', earnest_holder = 'Knight Barry Title' where id = 1;
    update public.campaign_control set day_rules_on = false where id = 1;`)
}, 120_000)

beforeEach(async () => {
  files.clear()
  texts.length = 0
  clock = T0
  phoneCo = null
  await db.exec(`
    truncate public.contracts, public.tasks, public.deals, public.messages, public.twilio_inbound, public.suppressed_phones, public.leads cascade;
    insert into public.leads (id, wpie_owner_id, owner_name, property_address, municipality, county, stage, locked_to, mailing_state)
    values ('${LEAD}', 79, 'NOVAK, DALE', '15878 Second St', 'CITY OF HAYWARD', 'Sawyer', 'ai_qualifying', 'thalia', 'WI');
    insert into public.contacts (lead_id, kind, value, value_normalized, person_name) values ('${LEAD}', 'phone', '${PHONE}', '${PHONE}', 'Dale Novak');
    insert into public.messages (lead_id, direction, channel, body, from_number, to_number, provider_sid, status, sent_at) values
      ('${LEAD}', 'out', 'sms', 'Hi Dale, this is Thalia. Do you still own the house on Second St?', '${OURS}', '+1${PHONE}', 'SM-open-1', 'delivered', '2026-12-01T16:00:00Z'),
      ('${LEAD}', 'out', 'sms', 'I can do $84,600, depending on the inside.', '${OURS}', '+1${PHONE}', 'SM-num-1', 'delivered', '2026-12-02T16:00:00Z');
    insert into public.twilio_inbound (sid, from10, to_number, body, lead_id, received_at) values
      ('SM-in-1', '${PHONE}', '${OURS}', 'What would you pay', '${LEAD}', '2026-12-01T17:00:00Z'),
      ('SM-in-2', '${PHONE}', '${OURS}', 'Ok I will take it', '${LEAD}', '2026-12-03T19:00:00Z');`)
})

describe('when a text may go', () => {
  it('to a phone on the card that has written to us, from the number the thread is on, in the name the thread speaks in', async () => {
    expect(await check()).toEqual({ ok: true, to10: PHONE, from: OURS, voice: 'Thalia' })
  })
  it('not at night, not to a phone that opted out, not to one that never wrote, not on a do-not-contact card', async () => {
    expect((await check(PHONE, new Date('2026-12-04T03:30:00Z'))).reason).toMatch(/Texts stop for the night\. Tap again after 8:00 AM Central\./)
    expect((await check('4145550000')).reason).toMatch(/not a usable number on this card/)
    await db.exec(`insert into public.contacts (lead_id, kind, value, value_normalized) values ('${LEAD}', 'phone', '7155550199', '7155550199')`)
    expect((await check('7155550199')).reason).toMatch(/has never texted us about this house/)
    await db.exec(`insert into public.suppressed_phones (phone10, reason) values ('${PHONE}', 'stop')`)
    expect((await check()).reason).toMatch(/opted out of texts/)
    await db.exec(`delete from public.suppressed_phones; update public.leads set stage = 'dnc' where id = '${LEAD}'`)
    expect((await check()).reason).toMatch(/Do Not Contact/)
  })
})

describe('who may send it', () => {
  it('needs a phone and one seller; an agent never; a caller only at an agreed number', async () => {
    const colin = await ctxFor('colin@example.com')
    expect(quickGate(colin, { price: 84600, sellers: [{ name: 'Dale Novak' }], via: 'text' }, true).problems).toEqual(['There is no phone to text the offer to.'])
    expect(quickGate(colin, { price: 84600, sellers: [{ name: 'Dale Novak', phone: PHONE }, { name: 'Lee Novak', phone: '7155550143' }], via: 'text' }, true).problems.join(' '))
      .toMatch(/one link to one phone/)
    expect(quickGate(colin, { price: 84600, sellers: [{ name: 'Dale Novak', phone: PHONE }], via: 'text' }, true).problems).toEqual([])
    expect((await tap('colin.merrill1+muse@gmail.com')).reason).toMatch(/An agent does not send or change contracts/)
    expect((await tap('thalia@example.com')).reason).toMatch(/No agreed number on this card yet/)
    expect(texts).toEqual([])
    expect(await rows(`select 1 from public.contracts`)).toEqual([])
  })
})

describe("Colin's one tap", () => {
  it('makes the offer at the number they said yes to and texts the link on their thread', async () => {
    const r = await tap()
    expect(r.ok).toBe(true)
    expect(texts).toHaveLength(1)
    expect(texts[0]).toMatchObject({ to10: PHONE, from: OURS })
    expect(texts[0].body).toMatch(/^Here is the offer in writing: \$84,600, closing January 4, 2027\. You can read it and sign right on your phone, no account needed: https:\/\/offers\.example\.com\/sign\/[A-Za-z0-9_-]{30,60} It is good through December 8, 2026\. Any questions, text me here\.$/)
    expect(texts[0].body).not.toMatch(/welivewi|llc|cash|as.is|colin|thalia/i)
    expect(r.links![0].texted_to).toBe(PHONE)

    // the contract is the standing terms at that price, and the page they open says the name the thread spoke in
    const c = (await rows<{ status: string; terms: { price: number; sentBy: string; buyerName: string } }>(`select status, terms from public.contracts`))[0]
    expect(c).toMatchObject({ status: 'sent', terms: { price: 84600, sentBy: 'Thalia', buyerName: 'WeLiveWI LLC' } })
    const sg = (await rows<{ name: string; phone: string; texted_to: string; texted_at: string | null; email: string | null }>(`select name, phone, texted_to, texted_at, email from public.contract_signers`))[0]
    expect(sg).toMatchObject({ name: 'Dale Novak', texted_to: PHONE, email: null })
    expect(sg.texted_at).not.toBeNull()

    // the link opens for the seller
    const token = texts[0].body.split('/sign/')[1].split(' ')[0]
    const v = await openForSigner(ports(), token, '10.0.0.9', 'seller phone')
    expect(v.ok).toBe(true)

    // and is kept nowhere: the thread shows the words with the link cut out
    const m = (await rows<{ body: string; from_number: string; to_number: string; status: string; provider_sid: string; created_by: string | null }>(
      `select body, from_number, to_number, status, provider_sid, created_by from public.messages where source_key like 'contract:%'`))[0]
    expect(m).toMatchObject({ from_number: OURS, to_number: `+1${PHONE}`, status: 'sent', provider_sid: 'SM-contract-1', created_by: null })
    expect(m.body).toContain('$84,600')
    expect(m.body).toContain('/sign/(link not kept)')
    expect(m.body).not.toContain(token)
    const everywhere = JSON.stringify([await rows(`select * from public.messages`), await rows(`select * from public.contract_events`), await rows(`select * from public.contract_signers`)])
    expect(everywhere).not.toContain(token)
    expect((await rows<{ kind: string; actor: string }>(`select kind, actor from public.contract_events where kind = 'texted'`))).toEqual([{ kind: 'texted', actor: 'Colin' }])
    // a text from the system is not a person taking the thread over
    expect(await one<string | null>(`(select human_takeover_at::text from public.leads where id = $1)`, [LEAD])).toBeNull()
  })

  it('a second tap is refused while the first offer is out', async () => {
    expect((await tap()).ok).toBe(true)
    expect((await tap()).reason).toMatch(/An offer is already out for signature/)
    expect(texts).toHaveLength(1)
  })

  it('nothing is made at night', async () => {
    clock = new Date('2026-12-04T03:30:00Z')     // 9:30 p.m. Central
    expect((await tap()).reason).toMatch(/Texts stop for the night/)
    expect(texts).toEqual([])
    expect(await rows(`select 1 from public.contracts`)).toEqual([])
  })

  it('a text the phone company refuses takes the offer back, so the next tap starts clean', async () => {
    phoneCo = () => ({ ok: false, reason: '400 21610 Attempt to send to unsubscribed recipient' })
    const r = await tap()
    expect(r).toMatchObject({ ok: false })
    expect(r.reason).toMatch(/The text did not go \(400 21610.*\), so the offer was withdrawn\. Nothing reached the seller\./)
    expect((await rows<{ status: string }>(`select status from public.contracts`))).toEqual([{ status: 'void' }])
    expect((await rows<{ kind: string }>(`select kind from public.contract_events where kind in ('texted', 'text_failed')`))).toEqual([{ kind: 'text_failed' }])
    expect(await one<string>(`(select body from public.messages where channel = 'note' and status = 'contract' and body like 'The offer text%' limit 1)`)).toMatch(/The offer text to 7155550142 did not go/)
    phoneCo = null
    expect((await tap()).ok).toBe(true)
  })

  it('no clear answer from the phone company leaves the offer out and says to look first', async () => {
    phoneCo = () => ({ ok: false, reason: 'no answer', uncertain: true })
    const r = await tap()
    expect(r.ok).toBe(false)
    expect(r.reason).toMatch(/may or may not have gone\. Look at the thread on the card before sending again\. The offer is still out\./)
    expect((await rows<{ status: string }>(`select status from public.contracts`))).toEqual([{ status: 'sent' }])
  })

  it("the carrier's word on that text goes on the message and the contract", async () => {
    await tap()
    expect(await one<{ ok: boolean; contract_text?: string }>(`public.record_delivery('SM-contract-1', 'undelivered', '30007', now())`)).toMatchObject({ ok: true, contract_text: 'undelivered' })
    expect(await one<string>(`(select status from public.messages where provider_sid = 'SM-contract-1')`)).toBe('undelivered')
    expect((await rows<{ kind: string; detail: { code: string } }>(`select kind, detail from public.contract_events where kind like 'text_%deliver%'`))).toEqual([{ kind: 'text_undelivered', detail: { code: '30007' } }])
    expect(await one<{ ok: boolean; reason?: string }>(`public.record_delivery('SM-nobody', 'delivered', null, now())`)).toMatchObject({ ok: false, reason: 'unknown_sid' })
  })
})

describe('the words', () => {
  it('the text and what is kept of it', () => {
    const t = { price: 84600, closing: 'January 4, 2027', acceptBy: '2026-12-08' } as Parameters<typeof linkText>[0]
    const body = linkText(t, 'https://offers.example.com/sign/abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ')
    expect(body.length).toBeLessThan(320)
    expect(maskLink(body)).toBe('Here is the offer in writing: $84,600, closing January 4, 2027. You can read it and sign right on your phone, no account needed: https://offers.example.com/sign/(link not kept) It is good through December 8, 2026. Any questions, text me here.')
  })
  it("Colin's alert on a yes goes to the Approve screen", () => {
    const m = offerPingMessage({ kind: 'written', offer_id: 'o1', lead_id: LEAD, address: '15878 Second St', owner_name: 'NOVAK, DALE', number: 84600 }, 'https://deals.example.com')
    expect(m).toMatchObject({ title: 'They said yes to $84,600: 15878 Second St', body: 'One tap texts them the contract to sign.', url: 'https://deals.example.com/approvals' })
  })
})
