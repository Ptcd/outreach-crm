// Call now (0342; Colin 2026-11-30: "it should ring or something and then have everything right there in 1 touch that
// they will need to do to get it"). A seller wrote back interested and their caller was dinged; tapping the ding lands
// here. /call-now/<card> shows who, where, what they wrote, what to say first, the answers to get and the texts,
// under one big Call button. Arriving from the ding (the address ends #callnow-<card>), it dials by itself after three
// seconds unless "Not yet" is tapped: the tap on the ding is the one touch. /call-now is the list of everyone waiting.
// The call itself, its bar and its outcome are the app's usual ones (lib/dialer, CallBar).
// Since 0347 a booked call lands here too: the screen says the time, opens with the booked line, and the list puts
// booked calls whose time is here first.
import { useEffect, useRef, useState } from 'react'
import { Link, useLocation, useNavigate, useParams } from 'react-router-dom'
import { useQuery } from '@tanstack/react-query'
import { Phone } from 'lucide-react'
import { Button } from '@/components/ui/button'
import { Empty, ErrorNote, Section } from '@/components/ui/form'
import { pickupLine } from '@/components/CallScript'
import { PHONE_SCRIPT } from '@/lib/callScript'
import { callLabel, useDialer } from '@/lib/dialer'
import { whyLine } from '@/lib/cardTop'
import { fmtPhone } from '@/lib/format'
import { personLabel } from '@/lib/wpie'
import { supabase } from '@/lib/supabaseClient'
import { useAuth } from '@/providers/AuthProvider'
import { AUTO_DIAL_SECONDS, FIVE_LABELS, agoWords, autoDialLead, bookedWords, sayName, shouldAutoDial, type CallNowCard, type CallNowRow } from '@/lib/callNow'

const where = (x: { address: string | null; municipality: string | null }) => [x.address, x.municipality].filter(Boolean).join(', ')

export default function CallNow() {
  const { id } = useParams<{ id: string }>()
  return id ? <One key={id} id={id} /> : <Waiting />
}

function Waiting() {
  const { member } = useAuth()
  const owner = member?.role !== 'caller'
  const q = useQuery({
    queryKey: ['call_now_list'],
    refetchInterval: 30_000,
    queryFn: async () => {
      const r = await supabase.rpc('call_now_list')
      if (r.error) throw new Error(r.error.message)
      return (r.data ?? []) as CallNowRow[]
    },
  })
  const rows = q.data ?? []
  return (
    <div className="space-y-4">
      <div>
        <h1 className="text-2xl font-bold tracking-tight">Call now</h1>
        <p className="text-sm text-muted-foreground">Booked calls whose time is here, then sellers who wrote back and are waiting for a call. Tap one and it dials.</p>
      </div>
      <ErrorNote error={q.error} />
      {q.data && rows.length === 0 && <Empty>Nobody is waiting for a call. Nice.</Empty>}
      <ul className="space-y-2">
        {rows.map((r) => {
          const name = sayName({ owner_name: r.owner_name, phone_name: null, estate: r.estate }).full
          return (
            <li key={r.lead_id}>
              <Link to={`/call-now/${r.lead_id}#callnow-${r.lead_id}`}
                className="flex items-center gap-3 rounded-2xl border border-border/70 bg-card p-4 shadow-[var(--shadow-soft)] active:bg-muted">
                <span className="flex h-12 w-12 shrink-0 items-center justify-center rounded-full bg-emerald-600 text-white"><Phone className="h-5 w-5" aria-hidden /></span>
                <span className="min-w-0 flex-1">
                  <span className="block truncate font-semibold">{name || where(r) || 'A seller'}</span>
                  {name && <span className="block truncate text-sm text-muted-foreground">{where(r)}</span>}
                  {r.booked_at
                    ? <span className="block text-sm font-medium text-emerald-800 dark:text-emerald-300">Booked call for {bookedWords(r.booked_at)}. They are expecting it.</span>
                    : <span className="block text-sm">&ldquo;{r.said}&rdquo; <span className="text-muted-foreground">{agoWords(r.said_at)}</span></span>}
                  <span className="block text-xs text-muted-foreground">
                    {r.booked_at ? 'Not called yet' : r.dials > 0 ? `Called ${r.dials} time${r.dials === 1 ? '' : 's'}, nobody reached` : 'Not called yet'}{owner ? ` · ${personLabel(r.caller) || r.caller}'s card` : ''}
                  </span>
                </span>
              </Link>
            </li>
          )
        })}
      </ul>
    </div>
  )
}

function One({ id }: { id: string }) {
  const { member } = useAuth()
  const nav = useNavigate()
  const loc = useLocation()
  const { active, start, supported } = useDialer()
  // the ding's mark is read once and taken off the address, so a reload or a later visit never dials by itself
  const [hashLead] = useState(() => autoDialLead(typeof window === 'undefined' ? '' : window.location.hash))
  useEffect(() => {
    if (!autoDialLead(loc.hash)) return
    try { window.history.replaceState(window.history.state, '', loc.pathname + loc.search) } catch { /* the mark stays: the screen still asks before a second call */ }
  }, [loc.hash, loc.pathname, loc.search])
  const q = useQuery({
    queryKey: ['call_now_card', id],
    queryFn: async () => {
      const r = await supabase.rpc('call_now_card', { p_lead_id: id })
      if (r.error) throw new Error(r.error.message)
      return r.data as CallNowCard | null
    },
  })
  const c = q.data
  const busy = !!active && (active.status === 'connecting' || active.status === 'ringing' || active.status === 'in_call')
  const name = c ? sayName(c) : { full: '', first: '' }
  const place = c ? where(c) : ''
  const dial = () => {
    if (!c?.phone10) return
    void start({ to: c.phone10, label: callLabel(name.full || null, c.address), leadId: c.lead_id, contactId: c.contact_id })
  }
  const dialRef = useRef(dial)
  dialRef.current = dial

  // One touch: the tap on the ding brought them here, so the call starts by itself after a short count they can stop.
  const [count, setCount] = useState<number | null>(null)
  const armed = useRef(false)
  const auto = shouldAutoDial({ hashLead, card: c, supported, busy })
  useEffect(() => {
    if (!auto || armed.current) return
    armed.current = true
    setCount(AUTO_DIAL_SECONDS)
  }, [auto])
  useEffect(() => {
    if (count === null) return
    if (count <= 0) { setCount(null); dialRef.current(); return }
    const t = setTimeout(() => setCount((n) => (n === null ? null : n - 1)), 1000)
    return () => clearTimeout(t)
  }, [count])

  if (q.error) return <div className="space-y-3"><ErrorNote error={q.error} /><Button variant="outline" asChild><Link to="/call-now">Everyone waiting for a call</Link></Button></div>
  if (!c) return <p className="p-6 text-center text-muted-foreground">{q.isLoading ? 'Opening...' : 'That card is not here any more.'}</p>

  const caller = member?.person ?? c.caller ?? 'colin'
  const street = c.address ?? 'the property'
  const booked = c.booked_at ?? null
  const opener = pickupLine(caller, booked ? 'booked' : 'hot_text', { first_name: name.first || 'there', street, estate: c.estate ? '1' : '' })
  const five = (PHONE_SCRIPT as unknown as { core?: string[]; questions: { id: string; say: string }[] })
  const asks = (five.core ?? []).map((qid) => five.questions.find((x) => x.id === qid)).filter((x): x is { id: string; say: string } => !!x)
  const why = whyLine(c.reasons)
  return (
    <div className="space-y-4">
      <section className="rounded-2xl border border-emerald-600/40 bg-emerald-50 p-4 shadow-[var(--shadow-soft)] dark:bg-emerald-950/30 sm:p-5" aria-label="Call now">
        <p className="text-xs font-semibold uppercase tracking-wide text-emerald-800 dark:text-emerald-300">
          {booked ? `Booked call for ${bookedWords(booked)}. They are expecting it.` : 'A seller wrote back. Call now.'}
        </p>
        <h1 className="mt-1 text-2xl font-bold leading-tight tracking-tight">{name.full || place || 'A seller'}</h1>
        {name.full && <p className="text-sm text-muted-foreground">{place}</p>}
        {c.estate && <p className="mt-1 text-sm font-medium text-amber-800 dark:text-amber-300">Estate card: the name on it may be the person who died. Ask who you are speaking with.</p>}
        {c.said && (
          <p className="mt-3 rounded-xl bg-background p-3 text-base">
            <span className="text-xs text-muted-foreground">They wrote {agoWords(c.said_at)}</span><br />&ldquo;{c.said}&rdquo;
          </p>
        )}
        {c.phone10 ? (
          <>
            <Button className="mt-3 h-16 w-full bg-emerald-600 text-lg font-bold text-white hover:bg-emerald-700" disabled={busy || !supported}
              onClick={() => { setCount(null); dial() }}>
              <Phone className="mr-2 h-5 w-5" aria-hidden />
              {busy ? 'On the call...' : count !== null ? `Calling in ${count}...` : `Call ${fmtPhone(c.phone10)}`}
            </Button>
            {count !== null && <Button variant="outline" className="mt-2 h-12 w-full text-base" onClick={() => setCount(null)}>Not yet</Button>}
            {!supported && <p className="mt-2 text-sm text-rose-700">This browser cannot place calls. Open the app in Chrome.</p>}
            {c.dialed && !busy && <p className="mt-2 text-sm text-muted-foreground">{booked ? 'Someone has already dialed this card for the booked call.' : 'Someone has already dialed this card since they wrote.'}</p>}
          </>
        ) : (
          <p className="mt-3 text-sm font-medium text-rose-700">No number on this card can be called. Open the card and add one.</p>
        )}
      </section>

      <Section title="Say this first">
        <p className="text-base">&ldquo;{opener}&rdquo;</p>
        {booked ? (
          <p className="mt-2 text-sm text-muted-foreground">
            First call with them: let them talk, get the story and the walk through the house, say it back, and book the call back. No number on a first call.
            The call back after a first call: open the full card. The number to say is on the Deal sheet, and only there.
          </p>
        ) : (
          <p className="mt-2 text-sm text-muted-foreground">Let them talk. Get the story and the walk through the house, say it back to them, and book the call back. No number on this call.</p>
        )}
      </Section>

      <Section title="Get these answers">
        <ol className="space-y-2">
          {asks.map((a, i) => (
            <li key={a.id} className="flex gap-3">
              <span className="flex h-6 w-6 shrink-0 items-center justify-center rounded-full bg-primary text-xs font-bold text-primary-foreground">{i + 1}</span>
              <span className="min-w-0"><span className="block text-sm font-semibold">{FIVE_LABELS[a.id] ?? a.id}</span><span className="block text-sm text-muted-foreground">&ldquo;{a.say}&rdquo;</span></span>
            </li>
          ))}
        </ol>
      </Section>

      {(why.length > 0 || c.thread.length > 0) && (
        <Section title="What we know">
          {why.length > 0 && <p className="mb-2 text-sm"><span className="text-muted-foreground">On our list for:</span> {why.join(' · ')}. <span className="text-muted-foreground">Never bring it up first.</span></p>}
          <ul className="space-y-1.5">
            {c.thread.map((t, i) => (
              <li key={i} className={t.who === 'them' ? 'rounded-xl bg-muted p-2 text-sm' : 'rounded-xl border p-2 text-sm text-muted-foreground'}>
                <span className="text-xs font-semibold">{t.who === 'them' ? 'They wrote' : 'We wrote'}</span> {t.body}
              </li>
            ))}
          </ul>
        </Section>
      )}

      <div className="flex flex-wrap gap-2">
        <Button variant="outline" asChild><Link to={`/lead/${c.lead_id}?call=1#call-script`}>Open the full card</Link></Button>
        {c.next_lead && (
          <Button variant="outline" disabled={busy} onClick={() => nav(`/call-now/${c.next_lead}#callnow-${c.next_lead}`)}>
            Next seller ({c.more} more waiting)
          </Button>
        )}
        <Button variant="ghost" asChild><Link to="/call-now">Everyone waiting</Link></Button>
      </div>
    </div>
  )
}
