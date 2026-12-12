import { AddNumber } from '@/components/AddNumber'
import { useNavigate } from 'react-router-dom'
import { Button } from '@/components/ui/button'
import { CallButton, PersonalCallButton } from '@/components/CallButton'
import { answerOf, type CallFacts } from '@/lib/callGate'
import { firstNameOf } from '@/lib/inbox'
import { fmtDate, fmtPhone } from '@/lib/format'
import { cn } from '@/lib/utils'
import type { Contact, Lead, Message, TwilioInbound } from '@/lib/types'
import { rankPhones, personTag, type CardPerson } from '@/lib/cardTop'
import { isOwnersPhone } from '@/lib/phoneOrder'

/** The name our first text greeted ("Hi Laurie, Colin Merrill here ..."), else the owner's first name. A trust's
 *  texts go to a person (Laurie), not to the name on title ("R Darrell Sutton Revocable Trust"). */
export function greetedName(messages: Message[] | undefined, ownerName: string): string {
  const first = [...(messages ?? [])].filter((m) => m.direction === 'out' && m.channel === 'sms')
    .sort((a, b) => a.sent_at.localeCompare(b.sent_at))[0]
  const m = (first?.body ?? '').match(/^(?:Hi|Hey|Hello)\s+([A-Z][a-z]+)\b|^([A-Z][a-z]+),/)
  return (m && (m[1] || m[2])) || firstNameOf(ownerName)
}

/** The four pillars (Rick: motivation, condition, timeline, price) plus who signs and the booking, in call order.
 *  `call` is the call script's answer id; `reply` is what their texts already told us. */
export const PILLARS: { id: string; label: string; call: string[]; reply: string[] }[] = [
  { id: 'motivation', label: 'Why selling', call: ['motivation'], reply: ['motivation'] },
  { id: 'condition', label: 'Condition', call: ['condition', 'occupancy', 'work_list'], reply: ['condition', 'occupancy'] },
  { id: 'timeline', label: 'Timeline', call: ['timeline'], reply: ['timeline'] },
  { id: 'signers', label: 'Who signs', call: ['decision_makers'], reply: ['decision_makers'] },
  { id: 'price', label: 'Their number', call: ['price'], reply: ['price_expectation', 'price_confirmed'] },
  { id: 'booked', label: 'Booked', call: ['next_step'], reply: ['callback_slot'] },
]

export function pillarsDone(callFacts: CallFacts, replyFacts: Record<string, unknown>): Record<string, boolean> {
  return Object.fromEntries(PILLARS.map((p) => [p.id,
    p.call.some((k) => !!answerOf(callFacts, k)) || p.reply.some((k) => typeof replyFacts[k] === 'string' && !!(replyFacts[k] as string).trim())]))
}

/** The number to call: the one they texted us from, else the first usable phone on the card. */
export function bestPhone(contacts: Contact[], inbound: TwilioInbound[], ownerName?: string | null): Contact | null {
  const phones = contacts.filter((c) => c.kind === 'phone' && c.status !== 'bad' && !c.dnc_app && !c.suppressed)
  const texted = [...(inbound ?? [])].sort((a, b) => b.received_at.localeCompare(a.received_at)).map((t) => t.from10)
  for (const p of texted) {
    const hit = phones.find((c) => (c.value_normalized ?? c.value).replace(/\D/g, '').slice(-10) === p)
    if (hit) return hit
  }
  // the owner's own mobile first (lib/phoneOrder), then any mobile
  return phones.find((c) => c.line_type === 'mobile' && isOwnersPhone(c, ownerName)) ?? phones.find((c) => c.line_type === 'mobile') ?? phones[0] ?? null
}

// The top of a card (Colin 2026-10-24: "Where is the place to call", "figuring out how to do the pillars on a call is
// hard"): one big Call for the number they texted from, the pillars as a checklist that fills in as the call script is
// answered, and one tap to the script.
export function CallPanel({ lead, contacts, inbound, replyFacts, messages, askFor, people }: {
  lead: Lead; contacts: Contact[]; inbound: TwilioInbound[]; replyFacts: Record<string, unknown>; messages?: Message[]
  people?: CardPerson[]   // the card's people with their roles: each number says whose it is and what they are
  askFor?: string   // set when someone on the card has died: the living person to ask for, never the name the texts used
}) {
  const nav = useNavigate()
  if (lead.stage === 'dnc') return null
  // the number to dial first, by what happened on each (lib/cardTop, 2026-11-22: a card had 16 numbers and nothing
  // saying which to try); the next two sit under it, the rest are one tap away
  const ranked = rankPhones(contacts, lead.owner_name, messages, inbound).filter((p) => !p.blocked)
  const phone = ranked[0] ?? null
  const others = ranked.slice(1, 3)
  const openPhones = () => {
    const d = document.getElementById('card-more') as HTMLDetailsElement | null
    if (d) d.open = true
    setTimeout(() => document.getElementById('phones')?.scrollIntoView({ behavior: 'smooth', block: 'start' }), 50)
  }
  const done = pillarsDone((lead.call_facts ?? {}) as CallFacts, replyFacts)
  const first = askFor ?? greetedName(messages, lead.owner_name)
  const texted = !!phone && (inbound ?? []).some((t) => (phone.value_normalized ?? phone.value).replace(/\D/g, '').slice(-10) === t.from10)
  // a date the seller gave (0229): say so on the card, where the Call button is
  const waitUntil = lead.belt === 'not_now_dated' && lead.named_date && new Date(lead.named_date).getTime() > Date.now() ? lead.named_date : null
  const openScript = () => {
    nav({ search: '?call=1', hash: '#call-script' })
    setTimeout(() => document.getElementById('call-script')?.scrollIntoView({ behavior: 'smooth', block: 'start' }), 50)
  }
  // Not pinned (Tyler 2026-12-12: "this comes in front of the card and I cannot see what is on the back side"). It was
  // pinned under the header when it was one Call button and the pillars; with three numbers, the add button and the
  // script button it is about 390 px tall and covered 69% of a 1366 x 650 laptop screen as the card scrolled behind it.
  return (
    <section data-call-panel className="space-y-2.5 rounded-2xl border border-emerald-200 bg-gradient-to-br from-emerald-50 via-card to-card p-4 shadow-[var(--shadow-lift)]">
      {waitUntil && (
        <p className="rounded-lg bg-amber-100 px-3 py-2 text-sm font-medium text-amber-900">
          They asked us to check back on {fmtDate(waitUntil)}. The call goes on your list that day; nothing to do before then.
        </p>
      )}
      {phone ? (
        <div className="flex flex-wrap items-center gap-2">
          {/* the words get the whole row on a phone, so the buttons never squeeze them to one word a line */}
          <div className="min-w-0 flex-1 basis-full sm:basis-0">
            <p className="text-sm text-muted-foreground">Call {first || 'them'}{texted ? ' on the number they texted from' : ''}</p>
            <p className="text-lg font-semibold">{fmtPhone(phone.value)}</p>
            <p className="text-xs text-muted-foreground">{[phone.line_type, personTag(people, phone) ?? (phone.owners ? null : phone.person_name ? `${phone.person_name}'s number` : null), texted ? null : phone.note].filter(Boolean).join(' · ')}</p>
          </div>
          <CallButton to={phone.value} name={phone.person_name || lead.owner_name} address={lead.property_address} leadId={lead.id}
            contactId={phone.id} notBefore={lead.belt === 'not_now_dated' ? lead.named_date : null}
            size="default" className="h-12 px-6 text-base" />
          <PersonalCallButton to={phone.value} leadId={lead.id} activeKey={lead.human_takeover_at ? lead.human_takeover_key : null}
            notBefore={lead.belt === 'not_now_dated' ? lead.named_date : null} />
        </div>
      ) : <p className="text-sm">No usable phone on this card.</p>}
      {others.length > 0 && (
        <div className="space-y-1.5 border-t border-emerald-200/70 pt-2">
          <p className="text-xs font-semibold uppercase tracking-wide text-muted-foreground">If that one does not work</p>
          {others.map((o) => (
            <div key={o.id} className="flex flex-wrap items-center gap-2 text-sm">
              <span className="font-medium">{fmtPhone(o.value)}</span>
              <span className="min-w-0 flex-1 text-xs text-muted-foreground">{[o.line_type, personTag(people, o) ?? (o.owners ? null : o.person_name), o.note].filter(Boolean).join(' · ')}</span>
              <CallButton to={o.value} name={o.person_name || lead.owner_name} address={lead.property_address} leadId={lead.id}
                contactId={o.id} notBefore={lead.belt === 'not_now_dated' ? lead.named_date : null} />
            </div>
          ))}
          {ranked.length > 3 && <button type="button" className="text-xs underline" onClick={openPhones}>All {ranked.length} numbers</button>}
        </div>
      )}
      {/* a number or a person the seller gives (Colin 2026-11-22: "Tyler needs an easy way to add in phone numbers and names") */}
      <AddNumber leadId={lead.id} button note="given by the seller" />
      <div className="flex flex-wrap gap-1.5" aria-label="The pillars">
        {PILLARS.map((p) => (
          <span key={p.id} className={cn('inline-flex items-center gap-1 rounded-full border px-2.5 py-1 text-xs font-medium',
            done[p.id] ? 'border-emerald-300 bg-emerald-100 text-emerald-800' : 'border-border bg-card text-muted-foreground')}>
            {done[p.id] ? '✓' : '○'} {p.label}
          </span>
        ))}
      </div>
      <Button variant="outline" className="h-auto min-h-11 w-full whitespace-normal py-2" onClick={openScript}>Open the call script</Button>
    </section>
  )
}
