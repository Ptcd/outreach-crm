// A work agreement (0341) end to end on the real migrations: the company signs with its kept name, the other party is
// emailed a private link, opens it, signs, and the sealed PDF goes to both. And what it must NOT do: no card, no
// deal, no card note, no closing track, no alert to the team. An offer on a card still behaves as before
// (tests/contracts.test.ts).
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import * as PDFLib from 'pdf-lib'
import { beforeAll, beforeEach, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'
import { b64ToBytes, type PdfLib } from '../supabase/functions/_shared/contractPdf'
import { WB11_B64 } from '../supabase/functions/_shared/wb11Template.generated'
import { handleAgreement, handleContractSign } from '../supabase/functions/_shared/contractApi'
import { type ContractPorts, type OutMail } from '../supabase/functions/_shared/contracts'
import type { Rpc } from '../supabase/functions/_shared/sending'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')
const T0 = new Date('2026-11-30T17:00:00Z')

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
const files = new Map<string, Uint8Array>()
const mails: OutMail[] = []
const pushes: unknown[] = []
const ports = (): ContractPorts => ({
  rpc, lib: PDFLib as unknown as PdfLib, template: b64ToBytes(WB11_B64), appUrl: 'https://offers.example.com', now: () => T0,
  storage: {
    put: async (p, bytes) => { if (files.has(p)) throw new Error(`exists: ${p}`); files.set(p, bytes) },
    get: async (p) => { const b = files.get(p); if (!b) throw new Error(`missing ${p}`); return b },
    signedUrl: async (p, _s, name) => `https://storage.example.com/${p}?as=${encodeURIComponent(name ?? '')}`,
  },
  notify: async (m) => { pushes.push(m) },
  mail: async (m) => { mails.push(m); return { from: 'offers@example.com' } },
})
const BY = { actor: 'WPIE desk, for Colin', ip: null, ua: null }
const TERMS = {
  title: 'Flooring Installation Agreement', where: '5060 S Packard Ave, Cudahy, Wisconsin (middle apartment)',
  facts: [{ label: 'Price', value: '$750, paid when the work is complete' }],
  sections: [{ heading: 'The work', text: 'Contractor will install the flooring.' }, { heading: 'Price', text: '$750.00 in total.' }],
}
const SIGNER = { name: 'Pat Example', email: 'pat@example.com' }
const one = async <T,>(sql: string) => (await db.query<T>(sql)).rows[0]
const count = async (table: string) => (await one<{ n: number }>(`select count(*)::int n from public.${table}`)).n
const send = async () => {
  const r = await handleAgreement(ports(), { action: 'agreement_send', terms: TERMS, signer: SIGNER }, BY)
  const b = r.body as { ok: boolean; reason?: string; id: string; link: { url: string; emailed_to?: string } }
  if (!b.ok) throw new Error(b.reason)
  return b
}
const pages = async (bytes: Uint8Array) => (await PDFLib.PDFDocument.load(bytes)).getPageCount()

beforeAll(async () => {
  db = new PGlite()
  await db.exec(SUPABASE_STUB)
  await db.exec(MIGRATION)
  await db.exec(`update public.offer_standards set buyer_email = 'owner@example.com'`)   // the company's own inbox gets a signed copy
}, 300_000)

beforeEach(async () => {
  files.clear(); mails.length = 0; pushes.length = 0
  await db.exec('truncate public.contracts, public.tasks, public.deals, public.messages cascade')
})

describe('a work agreement', () => {
  it('is signed by the company, emailed as a private link, and makes no deal or card note', async () => {
    const b = await send()
    expect(b.link.emailed_to).toBe('pat@example.com')
    expect(b.link.url).toMatch(/^https:\/\/offers\.example\.com\/sign\/[A-Za-z0-9_-]{30,60}$/)
    const c = await one<{ lead_id: string | null; form: string; status: string; buyer_name: string; terms: { intro: string; buyerSigner: string } }>(
      'select lead_id, form, status, buyer_name, terms from public.contracts')
    expect(c).toMatchObject({ lead_id: null, form: 'Work agreement', status: 'sent', buyer_name: 'WeLiveWI LLC' })
    expect(c.terms.intro).toContain('between WeLiveWI LLC ("Owner")')
    expect(c.terms.intro).toContain('and Pat Example ("Contractor")')
    expect(await count('deals')).toBe(0)
    expect(await count('messages')).toBe(0)
    expect(mails).toHaveLength(1)
    expect(mails[0].subject).toBe('Flooring Installation Agreement: review and sign')
    expect(mails[0].text).toContain(b.link.url)
    expect(mails[0].text).toContain('WeLiveWI LLC has already signed it')
    expect(mails[0].text).not.toMatch(/\boffer\b|\(262\)/i)      // not an offer, and no seller phone line
    expect(await pages(files.get(`${b.id}/agreement.pdf`)!)).toBe(1)
    const ev = await db.query<{ kind: string }>('select kind from public.contract_events order by id')
    expect(ev.rows.map((r) => r.kind)).toEqual(['buyer_signed', 'created', 'emailed', 'email_sender'])
  })

  it('opens for the other party, takes their signature, seals and emails both sides', async () => {
    const b = await send()
    const token = b.link.url.split('/sign/')[1]
    const open = await handleContractSign(ports(), { action: 'open', token }, { ip: '10.1.1.1', ua: 'phone' })
    const view = (open.body as { ok: boolean; view: { terms: { kind: string; title: string; sections: unknown[] }; include_recr: boolean; offer_download_url: string } }).view
    expect(view.terms).toMatchObject({ kind: 'agreement', title: 'Flooring Installation Agreement' })
    expect(view.terms.sections).toHaveLength(2)
    expect(view.include_recr).toBe(false)
    expect(view.offer_download_url).toContain('Agreement.pdf')

    const no = await handleContractSign(ports(), { action: 'sign', token, consent: false, name: 'Pat Example' }, { ip: null, ua: null })
    expect(no.body.ok).toBe(false)
    const yes = await handleContractSign(ports(), { action: 'sign', token, consent: true, name: 'Pat Example' }, { ip: '10.1.1.1', ua: 'phone' })
    expect(yes.body).toMatchObject({ ok: true, allSigned: true, sealed: true })
    expect(String(yes.body.finalDownloadUrl)).toContain('Signed%20agreement.pdf')
    expect(yes.body.copies as string[]).toContain('pat@example.com')
    expect(yes.body.copies as string[]).toHaveLength(2)          // the other party and the company's own inbox

    const c = await one<{ status: string; final_path: string }>('select status, final_path from public.contracts')
    expect(c.status).toBe('signed')
    expect(await pages(files.get(c.final_path)!)).toBe(2)       // the agreement and the certificate
    const signed = mails.filter((m) => m.subject === 'Signed: Flooring Installation Agreement')
    expect(signed).toHaveLength(2)
    expect(signed[0].attachments?.[0].filename).toBe('Signed - Flooring Installation Agreement.pdf')
    // nothing a card would get: no deal, no closing step, no task, no card note, no alert to the team
    expect(await count('deals')).toBe(0)
    expect(await count('tasks')).toBe(0)
    expect(await count('messages')).toBe(0)
    expect(pushes).toHaveLength(0)
    const again = await handleContractSign(ports(), { action: 'sign', token, consent: true, name: 'Pat Example' }, { ip: null, ua: null })
    expect(again.body).toMatchObject({ ok: false, reason: 'This agreement is signed.' })
  })

  it('can be previewed, withdrawn, and refuses a send with no email or no words', async () => {
    const pv = await handleAgreement(ports(), { action: 'agreement_preview', terms: TERMS, signer: SIGNER }, BY)
    expect(pv.body.ok).toBe(true)
    expect(await pages(b64ToBytes(String(pv.body.pdf_b64)))).toBe(1)
    expect(await count('contracts')).toBe(0)

    const bad = await handleAgreement(ports(), { action: 'agreement_send', terms: { ...TERMS, sections: [] }, signer: { name: 'Pat Example' } }, BY)
    expect(bad.body.ok).toBe(false)
    expect(String(bad.body.reason)).toMatch(/email/)
    expect(String(bad.body.reason)).toMatch(/sections/)

    const b = await send()
    const v = await handleAgreement(ports(), { action: 'agreement_void', id: b.id, reason: 'wrong price' }, BY)
    expect(v.body.ok).toBe(true)
    const open = await handleContractSign(ports(), { action: 'open', token: b.link.url.split('/sign/')[1] }, { ip: null, ua: null })
    expect(open.body).toMatchObject({ ok: false, reason: 'This agreement was withdrawn.' })
  })

  it('is read by an owner login only', async () => {
    const pol = await db.query<{ polname: string; q: string }>(
      `select polname, pg_get_expr(polqual, polrelid) q from pg_policy where polrelid in ('public.contracts'::regclass, 'public.contract_signers'::regclass, 'public.contract_events'::regclass)`)
    expect(pol.rows).toHaveLength(3)
    for (const p of pol.rows) expect(p.q).toMatch(/is_owner\(\)/)
  })
})
