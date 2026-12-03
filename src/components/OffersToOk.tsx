// Offers by text waiting for Colin (Colin 2026-11-13: "Muse needs to check with me first"). Muse does the comp and the
// one condition question; the server works the number by the rule (65% of the value fixed up, minus repairs; the most
// at 70%) and puts it here. Nothing with a dollar figure leaves until Colin OKs that figure; a counter comes back
// here too. A seller's yes shows here with one tap (0351, Colin 2026-12-02): the written offer is made at the number
// they said yes to and the signing link is texted to them on the thread they are on. No email is needed.
import { useState } from 'react'
import { Link } from 'react-router-dom'
import { useQuery, useQueryClient } from '@tanstack/react-query'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Badge, Empty, ErrorNote, Section } from '@/components/ui/form'
import { supabase } from '@/lib/supabaseClient'
import { api } from '@/lib/queries'
import { fmtDateTime, fmtPhone } from '@/lib/format'
import { displayOwner } from '@/lib/cardTop'

type Comp = { address?: string; sold_price?: number | string; sold_date?: string; sqft?: number | string; distance?: string | number; note?: string; url?: string }
type Offer = {
  offer_id: string; lead_id: string; owner_name: string | null; address: string | null; city: string | null; county: string | null
  opened_at: string; opened_by: string; their_words_that_opened_it: string | null
  next: { step: string; who: string | null; due_at: string | null; late: boolean; gate: string | null; say: string }
  seller: { need: string | null; their_number: number | null; their_words: string | null; flexible: string; timeline: string | null; signers: string | null
    seller_email: string | null; occupancy: string | null; condition_words: string | null; repair_items: string[]; repair_level: string | null }
  comp: { arv: number | null; basis: string | null; sold_comps: number; sqft: number | null }
  numbers: { repairs: number | null; repairs_basis: string | null; offer: number | null; most: number | null; wholesale: number | null
    asked_of_colin: number | null; ok_number: number | null }
  answer: { response: string | null; words: string | null; counter: number | null; accepted: number | null }
  comps: Comp[]; ask_kind: string | null; ask_note: string | null
  /** 0351: who the contract would go to by text, and what stops it (only once they said yes) */
  contract?: { phone10: string | null; name: string | null; can_text: boolean; why_not: string | null; voice: string | null; warn: string[]; email: string | null
    out: { contract_id: string; status: string; sent_at: string } | null } | null
  records: { tier: string | null; why: string | null; equity: string | null; equity_line: string | null } | null
}

const usd = (n: number | string | null | undefined) => (n === null || n === undefined || n === '' ? '?' : `$${Math.round(Number(n)).toLocaleString('en-US')}`)
const STEP: Record<string, string> = {
  ask_condition: 'Muse asks about the condition', comp: 'Muse comps it', wait_condition: 'waiting on the seller (condition)', read_condition: 'Muse reads the condition',
  retail: 'retail: Muse closes it', stop: 'the records say no: Muse closes it', passed: 'you passed: Muse closes it', answer_colin: 'Muse answers your question',
  ask_colin: 'coming to you', send_number: 'Muse texts the number', wait_reply: 'waiting on the seller (the number)', read_reply: 'Muse reads their answer',
  approve: 'Grok approves the number', propose: 'Grok sends you its number', number_queued: 'the text with the number is queued',
  signing: 'out for signature', caller_has_it: 'a caller has the thread', close: 'Muse closes it',
}

export function OffersToOk() {
  const qc = useQueryClient()
  const q = useQuery({ queryKey: ['text_offers'], refetchInterval: 60_000, queryFn: async () => {
    const r = await supabase.rpc('text_offers_for_colin')
    if (r.error) throw new Error(r.error.message)
    return (r.data ?? []) as Offer[]
  } })
  const all = q.data ?? []
  const mine = all.filter((o) => o.next.who === 'colin')
  const rest = all.filter((o) => o.next.who !== 'colin')
  const done = () => void qc.invalidateQueries({ queryKey: ['text_offers'] })
  return (
    <Section title={`Offers by text${q.data ? ` (${mine.length} for you, ${rest.length} moving)` : ''}`}>
      <p className="mb-3 text-sm text-muted-foreground">
        A seller asked for a number. Muse comps it and asks about the condition; the number is 65% of the value fixed up, minus repairs. No figure is texted until you OK it here.
      </p>
      <ErrorNote error={q.error} />
      {q.data && mine.length === 0 && <Empty>Nothing waiting for you.</Empty>}
      <div className="space-y-4">
        {mine.map((o) => (o.next.step === 'written_offer' ? <YesCard key={o.offer_id} o={o} onDone={done} /> : <AskCard key={o.offer_id} o={o} onDone={done} />))}
      </div>
      {rest.length > 0 && (
        <ul className="mt-4 divide-y text-sm">
          {rest.map((o) => (
            <li key={o.offer_id} className="flex flex-wrap items-center gap-x-2 gap-y-1 py-2">
              <Link to={`/lead/${o.lead_id}`} className="font-medium underline">{o.address ?? 'a card'}</Link>
              <span className="text-muted-foreground">{STEP[o.next.step] ?? o.next.step}</span>
              {o.next.due_at && o.next.who === 'muse' && <span className="text-xs text-muted-foreground">by {fmtDateTime(o.next.due_at)}</span>}
              {o.next.late && <Badge tone="bad">late</Badge>}
              {o.numbers.ok_number !== null && <Badge tone="good">you OK&apos;d {usd(o.numbers.ok_number)}</Badge>}
            </li>
          ))}
        </ul>
      )}
    </Section>
  )
}

function Line({ k, children }: { k: string; children: React.ReactNode }) {
  return <p className="text-sm"><span className="text-muted-foreground">{k}: </span>{children}</p>
}

function AskCard({ o, onDone }: { o: Offer; onDone: () => void }) {
  const [num, setNum] = useState(String(o.numbers.asked_of_colin ?? ''))
  const [note, setNote] = useState('')
  const [showComps, setShowComps] = useState(false)
  const [busy, setBusy] = useState(false)
  const [msg, setMsg] = useState<string | null>(null)
  const say = async (what: 'ok' | 'pass' | 'ask') => {
    setBusy(true); setMsg(null)
    const n = Number(String(num).replace(/[^0-9.]/g, ''))
    const r = await supabase.rpc('text_offer_decide', { p_id: o.offer_id, p_say: what, p_number: what === 'ok' ? n : null, p_note: note.trim() || null })
    setBusy(false)
    if (r.error) { setMsg(r.error.message); return }
    const d = r.data as { ok: boolean; reason?: string }
    if (!d.ok) { setMsg(d.reason ?? 'not saved'); return }
    onDone()
  }
  const kind = o.ask_kind === 'counter' ? 'Their counter' : o.ask_kind === 'their_number' ? 'Their own number (under the rule)' : 'First number'
  return (
    <div className="rounded-xl border border-amber-300 bg-amber-50/60 p-3 dark:bg-amber-950/20">
      <div className="flex flex-wrap items-center gap-2">
        <Badge tone="warn">{kind}</Badge>
        <Link to={`/lead/${o.lead_id}`} className="text-sm font-semibold underline">{o.address ?? 'a card'}{o.city ? `, ${o.city}` : ''}</Link>
        <span className="text-xs text-muted-foreground">{o.owner_name}</span>
        {o.next.late && <Badge tone="bad">waiting since {fmtDateTime(o.next.due_at)}</Badge>}
      </div>
      <div className="mt-2 space-y-1">
        {o.their_words_that_opened_it && <Line k="They wrote">&ldquo;{o.their_words_that_opened_it}&rdquo;</Line>}
        {o.ask_note && <Line k="Note">{o.ask_note}</Line>}
        <Line k="Worth fixed up">{usd(o.comp.arv)} from {o.comp.sold_comps} sold comps{o.comp.sqft ? `, ${o.comp.sqft.toLocaleString('en-US')} sq ft` : ''}. {o.comp.basis}{' '}
          {o.comps.length > 0 && <button type="button" className="underline" onClick={() => setShowComps(!showComps)}>{showComps ? 'hide comps' : 'see comps'}</button>}</Line>
        {showComps && (
          <ul className="rounded-lg bg-background p-2 text-xs">
            {o.comps.map((c, i) => <li key={i}>{c.address} · {usd(c.sold_price)} · {c.sold_date}{c.sqft ? ` · ${c.sqft} sq ft` : ''}{c.distance ? ` · ${c.distance}` : ''}{c.note ? ` · ${c.note}` : ''}</li>)}
          </ul>
        )}
        <Line k="Condition, their words">{o.seller.condition_words ? <>&ldquo;{o.seller.condition_words}&rdquo;</> : '(none)'}</Line>
        <Line k="Repairs">{usd(o.numbers.repairs)} ({o.numbers.repairs_basis})</Line>
        <Line k="The rule">offer {usd(o.numbers.offer)}, the most {usd(o.numbers.most)}, a wholesale buyer about {usd(o.numbers.wholesale)}</Line>
        {(o.seller.their_number !== null || o.seller.their_words) && <Line k="Their number">{o.seller.their_number !== null ? usd(o.seller.their_number) : ''} {o.seller.their_words ? `"${o.seller.their_words}"` : ''} ({o.seller.flexible})</Line>}
        {o.seller.need && <Line k="Why they would sell">{o.seller.need}</Line>}
        {o.records && (o.records.why || o.records.equity_line) && <Line k="Records">{[o.records.tier ? `tier ${o.records.tier}` : null, o.records.why, o.records.equity_line].filter(Boolean).join(' · ')}</Line>}
        {o.numbers.ok_number !== null && <Line k="You OK'd before">{usd(o.numbers.ok_number)}</Line>}
      </div>
      <div className="mt-3 flex flex-wrap items-end gap-2">
        <label className="text-sm font-medium">Number to text
          <Input inputMode="numeric" value={num} onChange={(e) => setNum(e.target.value)} className="mt-1 w-36" />
        </label>
        <label className="min-w-0 flex-1 text-sm font-medium">Note (needed to pass or to ask)
          <Input value={note} onChange={(e) => setNote(e.target.value)} placeholder="a few words for Muse" className="mt-1" />
        </label>
      </div>
      <div className="mt-3 flex flex-wrap items-center gap-2">
        <Button className="h-12 sm:h-10" disabled={busy || !Number(String(num).replace(/[^0-9.]/g, ''))} onClick={() => void say('ok')}>OK, text {usd(String(num).replace(/[^0-9.]/g, ''))}</Button>
        <Button className="h-12 sm:h-10" variant="outline" disabled={busy} onClick={() => void say('pass')}>Pass</Button>
        <Button className="h-12 sm:h-10" variant="outline" disabled={busy} onClick={() => void say('ask')}>Ask Muse</Button>
        {msg && <span className="text-sm text-red-600">{msg}</span>}
      </div>
    </div>
  )
}

const TZ = 'America/Chicago'
const todayIso = () => new Date().toLocaleDateString('en-CA', { timeZone: TZ })
const addDays = (iso: string, n: number) => {
  const [y, m, d] = iso.split('-').map(Number)
  return new Date(Date.UTC(y, m - 1, d + n)).toISOString().slice(0, 10)
}
const niceDay = (iso: string) => new Date(`${iso}T12:00:00Z`).toLocaleDateString('en-US', { timeZone: 'UTC', month: 'long', day: 'numeric' })
const CLOSE_IN = [14, 21, 30, 45, 60]

/** A seller said yes to a texted number. One tap makes the written offer at that number, signed for the company with
 *  the kept signature, and texts the signing link to the phone they are texting from. The server decides whether a
 *  text may go (contract_text_check) and takes the offer back if the text is refused. */
function YesCard({ o, onDone }: { o: Offer; onDone: () => void }) {
  const c = o.contract ?? null
  const [name, setName] = useState(c?.name || displayOwner(o.owner_name))
  const [days, setDays] = useState(30)
  const [busy, setBusy] = useState(false)
  const [msg, setMsg] = useState<string | null>(null)
  const [sent, setSent] = useState<string | null>(null)
  const closingOn = addDays(todayIso(), days)
  const send = async () => {
    if (!c?.phone10) return
    setBusy(true); setMsg(null)
    const r = await api.contract({ action: 'quick_send', via: 'text', lead_id: o.lead_id, price: o.answer.accepted, closing_on: closingOn,
      include_recr: true, sellers: [{ name: name.trim(), email: c.email ?? '', phone: c.phone10 }] })
    setBusy(false)
    if (!r.ok) { setMsg(r.reason ?? 'Not sent.'); return }
    const l = ((r.links as { texted_to?: string; emailed_to?: string }[] | undefined) ?? [])[0]
    setSent(`Sent. The signing link was texted to ${fmtPhone(l?.texted_to ?? c.phone10)}${l?.emailed_to ? ` and emailed to ${l.emailed_to}` : ''}.`)
    onDone()
  }
  return (
    <div className="rounded-xl border border-emerald-300 bg-emerald-50/60 p-3 dark:bg-emerald-950/20">
      <div className="flex flex-wrap items-center gap-2">
        <Badge tone="good">They said yes to {usd(o.answer.accepted)}</Badge>
        <Link to={`/lead/${o.lead_id}`} className="text-sm font-semibold underline">{o.address ?? 'a card'}{o.city ? `, ${o.city}` : ''}</Link>
        <span className="text-xs text-muted-foreground">{o.owner_name}</span>
      </div>
      <div className="mt-2 space-y-1">
        {o.answer.words && <Line k="They wrote">&ldquo;{o.answer.words}&rdquo;</Line>}
        {o.seller.signers && <Line k="Who signs, as they said it">{o.seller.signers}</Line>}
        {o.seller.timeline && <Line k="Timing">{o.seller.timeline}</Line>}
        {c?.voice && <Line k="The thread speaks as">{c.voice}</Line>}
        {(c?.warn ?? []).map((w) => <p key={w} className="text-sm font-medium text-amber-700 dark:text-amber-400">{w}</p>)}
      </div>
      {sent ? <p className="mt-3 text-sm font-medium text-emerald-700 dark:text-emerald-400">{sent}</p> : c?.out ? (
        <p className="mt-3 text-sm">An offer is already out for signature on this card. <Link to={`/lead/${o.lead_id}`} className="font-medium underline">Open the card</Link> to see it, send a new link or withdraw it.</p>
      ) : (
        <>
          <div className="mt-3 grid gap-2 sm:grid-cols-[1fr_auto] sm:items-end">
            <label className="block text-sm font-medium">Seller&apos;s name on the contract
              <Input value={name} onChange={(e) => setName(e.target.value)} className="mt-1" />
            </label>
            <label className="block text-sm font-medium">Closing
              <select aria-label="Closing" value={days} onChange={(e) => setDays(Number(e.target.value))}
                className="mt-1 block h-10 w-full rounded-md border border-input bg-background px-2 text-sm">
                {CLOSE_IN.map((n) => <option key={n} value={n}>{n < 30 ? `${n / 7} weeks` : `${n} days`} ({niceDay(addDays(todayIso(), n))})</option>)}
              </select>
            </label>
          </div>
          <p className="mt-2 text-xs text-muted-foreground">
            The offer is the standing terms at {usd(o.answer.accepted)}, signed for the company, with the state condition report for them to fill in. They read it and sign on their phone.
          </p>
          <div className="mt-3 flex flex-wrap items-center gap-2">
            <Button className="h-12 sm:h-10" disabled={busy || !c?.can_text || !name.trim()} onClick={() => void send()}>
              {busy ? 'Sending...' : `Text the contract to ${c?.phone10 ? fmtPhone(c.phone10) : 'them'}`}
            </Button>
            <Link to={`/lead/${o.lead_id}`} className="text-sm underline">or email it from the card</Link>
          </div>
          {!c?.can_text && <p className="mt-2 text-sm text-red-600">{c?.why_not ?? 'No phone to text it to.'}</p>}
          {msg && <p className="mt-2 text-sm text-red-600">{msg}</p>}
        </>
      )}
    </div>
  )
}
