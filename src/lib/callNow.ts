// The Call now screen (0342): what a caller sees when they tap the ding for a seller who wrote back. Pure helpers,
// so the wording and the "dial by itself" rule are tested without a browser.
import { displayOwner } from '@/lib/cardTop'

export interface CallNowCard {
  lead_id: string; owner_name: string | null; address: string | null; municipality: string | null; reasons: string[]
  estate: boolean; caller: string | null; said: string | null; said_at: string | null
  booked_at?: string | null   // 0347: a call is booked for this time (ahead, or not a day old)
  missed_at?: string | null   // 0355: they rang at this time and nobody picked up (the last two days)
  web_at?: string | null      // 0364: they filled the form on the website at this time (the last two days); said is what they wrote there
  phone10: string | null; contact_id: string | null; phone_name: string | null; dialed: boolean
  thread: { who: 'us' | 'them'; body: string | null; at: string }[]; more: number; next_lead: string | null
  // 0349: what the caller tapped and typed on the first call, and whether there has been one
  call_facts?: Record<string, { value?: { choices?: string[]; text?: string; number?: string; when?: string }; at?: string; by?: string } | undefined>
  talked?: boolean
}
export interface CallNowRow {
  lead_id: string; caller: string; owner_name: string | null; address: string | null; municipality: string | null
  said: string | null; said_at: string | null; dials: number; last_dial: string | null; estate: boolean
  booked_at?: string | null   // 0347: a booked call whose time is here
  web?: boolean               // 0364: they filled the website form; said is what they wrote on it
}

/** The card a tapped ding asks us to dial: the address ends #callnow-<card id> (public/sw.js, callNow.ts on the server). */
export function autoDialLead(hash: string | null | undefined): string | null {
  const m = /[#&]callnow-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b/i.exec(hash ?? '')
  return m ? m[1].toLowerCase() : null
}

/** The seconds a caller has to say "not yet" before the screen dials by itself. */
export const AUTO_DIAL_SECONDS = 3

/** Dial by itself only when the ding was for THIS card, there is a number, nobody has dialed since they wrote, this
 *  browser can place calls and no call is up. */
export function shouldAutoDial(x: { hashLead: string | null; card: Pick<CallNowCard, 'lead_id' | 'phone10' | 'dialed'> | null | undefined
  supported: boolean; busy: boolean }): boolean {
  return !!x.card && !!x.hashLead && x.hashLead === x.card.lead_id.toLowerCase() && !!x.card.phone10 && !x.card.dialed && x.supported && !x.busy
}

/** Who to ask for. An estate card's owner may be the person who died, so nobody is named; the number's own name
 *  (the person a trace tied to it) beats the title's. */
export function sayName(c: Pick<CallNowCard, 'owner_name' | 'phone_name' | 'estate'>): { full: string; first: string } {
  if (c.estate) return { full: '', first: '' }
  const full = displayOwner(c.phone_name) || displayOwner(c.owner_name)
  const company = /\b(llc|inc|corp|trust|estate|properties|holdings|bank|church|company)\b/i.test(full)
  return { full, first: company ? '' : (full.split(/\s+/)[0] ?? '') }
}

/** The booked time as a caller reads it: "3:30 PM" today, "Thu 3:30 PM" another day (Central, like every time in the app). */
export function bookedWords(iso: string | null | undefined, now: Date = new Date()): string {
  if (!iso) return ''
  const d = new Date(iso)
  const day = (x: Date) => x.toLocaleDateString('en-US', { timeZone: 'America/Chicago' })
  const time = d.toLocaleTimeString('en-US', { timeZone: 'America/Chicago', hour: 'numeric', minute: '2-digit' })
  return day(d) === day(now) ? time : `${d.toLocaleDateString('en-US', { timeZone: 'America/Chicago', weekday: 'short' })} ${time}`
}

/** "just now", "12 minutes ago", "3 hours ago", "2 days ago". */
export function agoWords(iso: string | null | undefined, now: Date = new Date()): string {
  if (!iso) return ''
  const min = Math.max(0, Math.round((now.getTime() - new Date(iso).getTime()) / 60_000))
  if (min < 2) return 'just now'
  if (min < 60) return `${min} minutes ago`
  const h = Math.round(min / 60)
  if (h < 24) return h === 1 ? '1 hour ago' : `${h} hours ago`
  const d = Math.round(h / 24)
  return d === 1 ? '1 day ago' : `${d} days ago`
}

/** The answers Colin needs (six since 2026-12-01: when they need it done), in a few words each (the questions themselves come from the phone script). */
export const FIVE_LABELS: Record<string, string> = {
  q2b_history: 'How long they have had it',
  q3_motivation: 'Why they would sell',
  q4_condition: 'The walk through the house',
  q4e_systems: 'Roof, furnace, water heater, wiring, plumbing',
  q4f_water: 'Water, stains, cracks',
  q4g_finishes: 'Kitchen, baths, floors, windows',
  q4h_smells: 'Smells and pests',
  q4i_contents: 'How much is in there',
  q4a_occupancy: 'Who lives there',
  q4j_permits: 'Code or permit trouble',
  q4b_list_tomorrow: 'What they would fix first',
  q5_timeline: 'When they need it done',
  q6_decision_makers: 'Who decides',
  q7_number: 'Their number',
  q10_owed: 'What is owed',
}
