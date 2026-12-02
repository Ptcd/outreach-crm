// The Inbox's sorting rules, kept pure so tests can pin them.
// Nothing here computes or suggests an offer, value or price.
import type { DraftStatus, LeadStage, Message, PlannedOpener, ReplyDraft, ReplyThread, SendStatus, TwilioInbound } from './types'

export interface InboxLead {
  opener: PlannedOpener
  lead: {
    id: string
    owner_name: string
    property_address: string | null
    municipality?: string | null
    property_zip?: string | null
    stage: LeadStage
    next_action_at: string | null
    next_action: string | null
    assigned_to: string | null
    dead_reason: string | null
    belt: string | null
    named_date: string | null
  } | null
  messages: Message[]
  thread: ReplyThread | null
  inbound: TwilioInbound[]
  drafts: ReplyDraft[]
}

export type Bucket = 'needs_me' | 'ai' | 'booked' | 'dead' | 'waiting'

export const BUCKETS: { id: Bucket; label: string }[] = [
  { id: 'needs_me', label: 'Needs me' },
  { id: 'ai', label: 'AI handling' },
  { id: 'booked', label: 'Booked' },
  { id: 'waiting', label: 'No reply yet' },
  { id: 'dead', label: 'Dead' },
]

const DEAD_STAGES: LeadStage[] = ['dead', 'closed_no_contact', 'dnc', 'mail_only']
const BOOKED_STAGES: LeadStage[] = ['walk_decision', 'walkthrough_booked', 'offer', 'under_contract', 'closed_won']
const NEEDS_ME_STAGES: LeadStage[] = ['reply_received', 'handoff', 'human_owned', 'data_fix', 'follow_up']

export interface ThreadLine {
  key: string
  who: 'us' | 'them'
  body: string
  at: string
  note?: string
}

/** Opener + replies in time order. A reply the server pulled from Twilio is shown until
 *  WPIE records the same text (same body within 10 minutes). */
export function threadOf(x: InboxLead): ThreadLine[] {
  const lines: ThreadLine[] = x.messages.map((m) => ({
    key: m.id, who: m.direction === 'out' ? 'us' : 'them', body: m.body ?? '', at: m.sent_at,
    note: m.is_opt_out ? 'STOP' : undefined,
  }))
  const hasOpener = x.messages.some((m) => m.direction === 'out' && m.is_opener)
  if (!hasOpener && x.opener.sent_at) {
    lines.push({ key: `opener-${x.opener.id}`, who: 'us', body: x.opener.body, at: x.opener.sent_at })
  }
  for (const d of x.drafts ?? []) {
    if (d.status === 'sent' && d.sent_body && d.sent_at && !x.messages.some((m) => m.direction === 'out' && (m.body ?? '') === d.sent_body)) {
      lines.push({ key: `reply-${d.id}`, who: 'us', body: d.sent_body, at: d.sent_at, note: d.kind === 'routine' ? 'auto' : undefined })
    }
  }
  for (const t of x.inbound) {
    const dup = x.messages.some((m) => m.direction === 'in' && (m.body ?? '').trim() === (t.body ?? '').trim()
      && Math.abs(new Date(m.sent_at).getTime() - new Date(t.received_at).getTime()) < 10 * 60_000)
    if (!dup) lines.push({ key: t.sid, who: 'them', body: t.body ?? '', at: t.received_at, note: t.is_opt_out ? 'STOP' : 'new' })
  }
  return lines.sort((a, b) => a.at.localeCompare(b.at))
}

export function optedOut(x: InboxLead): boolean {
  return x.messages.some((m) => m.direction === 'in' && m.is_opt_out) || x.inbound.some((t) => t.is_opt_out)
    || x.lead?.stage === 'dnc' || x.thread?.outcome === 'close_dnc'
}

export function hasReply(x: InboxLead): boolean {
  return x.messages.some((m) => m.direction === 'in') || x.inbound.length > 0
}

export function bucketOf(x: InboxLead): Bucket {
  const stage = x.lead?.stage
  if (optedOut(x) || (stage && DEAD_STAGES.includes(stage)) || x.thread?.outcome === 'close_not_interested'
      || x.thread?.outcome === 'close_wrong_number') {
    return 'dead'
  }
  if ((stage && BOOKED_STAGES.includes(stage)) || (stage === 'colin_call' && x.lead?.next_action_at) || x.thread?.callback_slot) {
    return 'booked'
  }
  if ((x.drafts ?? []).some((d) => d.status === 'awaiting_approval')) return 'needs_me'
  if (!hasReply(x)) return 'waiting'
  const ds = x.drafts ?? []
  const last = ds[ds.length - 1]
  if (last && last.kind === 'routine') return 'ai'
  const t = x.thread
  const aiActive = t && !t.human_owned && !t.outcome && t.agent_stage !== 'closed' && stage !== 'human_owned'
  if (aiActive && (!stage || stage === 'ai_qualifying' || stage === 'opener_sent' || stage === 'reply_received')) return 'ai'
  if (stage && (NEEDS_ME_STAGES.includes(stage) || stage === 'colin_call')) return 'needs_me'
  return 'needs_me'
}

export const WORDING: Record<string, string> = {
  hold: 'Landlord / building',
  flip: 'House',
  estate: 'Estate',
  llc: 'Company owner',
}

export const SEND_LABEL: Record<SendStatus, string> = {
  planned: 'Planned',
  would_send: 'Would send (test run)',
  sending: 'Sending',
  sent: 'Sent',
  delivered: 'Delivered',
  undelivered: 'Not delivered',
  failed: 'Failed',
  uncertain: 'Unclear - check Twilio',
  skipped: 'Skipped',
  withdrawn: 'Withdrawn',
}

export function sendTone(s: SendStatus): 'muted' | 'warn' | 'bad' | 'good' | 'info' {
  if (s === 'delivered' || s === 'sent') return 'good'
  if (s === 'failed' || s === 'undelivered' || s === 'uncertain') return 'bad'
  if (s === 'skipped' || s === 'withdrawn') return 'muted'
  if (s === 'sending' || s === 'would_send') return 'info'
  return 'warn'
}

/** Why a text was skipped, in plain words (reasons come from claim_next_opener). */
export function reasonText(r: string | null | undefined): string {
  if (!r) return ''
  const map: Record<string, string> = {
    phone_suppressed: 'this phone said STOP',
    owner_opted_out_on_another_phone: 'the owner said STOP on another phone',
    owner_replied: 'the owner already replied',
    phone_dnc_positive: 'phone is on a do-not-call list',
    phone_marked_bad: 'phone marked bad',
    phone_shared: 'phone belongs to more than one owner',
    owner_already_texted: 'this owner was already texted once',
    no_recipient_window: 'no safe sending time for this person',
    body_changed_since_plan: 'wording changed after it was checked',
    phone_invalid: 'not a valid phone number',
    no_lead: 'no lead record',
    dnc_unscreened_under_require_scrub: 'phone not DNC-screened',
    dnc_scrub_older_than_31_days: 'DNC scrub older than 31 days',
  }
  if (map[r]) return map[r]
  if (r.startsWith('lead_stage_')) return `lead is already "${r.slice(11).replace(/_/g, ' ')}"`
  if (r.startsWith('template:')) return `wording problem (${r.slice(9).replace(/_/g, ' ')})`
  return r.replace(/_/g, ' ')
}

/** Plain words for the reply agent's coarse intent (wpie/reply/rules.py classify). */
export function intentText(i: string | null | undefined): string {
  if (!i) return ''
  const map: Record<string, string> = {
    opt_out: 'Wants no more texts', wrong_number: 'Wrong number', who_is_this: 'Asking who this is', tenant: 'A tenant answered',
    hostile: 'Hostile', price_anger: 'Angry at our number', annoyed: 'Annoyed', manager: 'Property manager', elderly: 'Older owner / needs care', bot_question: 'Asking if this is a bot',
    sold: 'Says it is sold', middleman: 'Asking if we are a middleman', listed: 'Says it is listed', estate: 'Estate / owner passed',
    foreclosure: 'Mentions foreclosure', relative: 'A relative answered', burned: 'Burned by investors before', other_buyer: 'Talking to another buyer',
    worth: 'Asking what it is worth', terms: 'Talking terms', firm: 'Firm on their number', joke_number: 'Joke number',
    number_only: 'Sent a number', price_first: 'Wants a price first', not_now: 'Not right now', my_home: 'It is their home',
    not_interested: 'Not interested', busy: 'Busy right now', prefer_text: 'Prefers text', wants_call: 'Wants a call',
    interested: 'Interested', statement: 'Said something else', empty: 'Empty text',
  }
  return map[i] ?? i.replace(/_/g, ' ')
}

/** Next weekday 10:00 Milwaukee time after `now`, as a datetime-local value. */
export function nextBusinessMorning(now: Date = new Date()): string {
  const fmt = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Chicago', year: 'numeric', month: '2-digit', day: '2-digit', weekday: 'short' })
  for (let add = 1; add < 8; add++) {
    const d = new Date(now.getTime() + add * 86400_000)
    const parts = fmt.formatToParts(d)
    const get = (t: string) => parts.find((p) => p.type === t)?.value ?? ''
    if (get('weekday') !== 'Sat' && get('weekday') !== 'Sun') return `${get('year')}-${get('month')}-${get('day')}T10:00`
  }
  return ''
}

export const DRAFT_LABEL: Record<DraftStatus, string> = {
  no_reply: 'Nothing to send',
  would_send: 'Would auto-send this (routine replies are off)',
  awaiting_approval: 'Waiting for you',
  queued: 'Queued - goes out when allowed',
  sending: 'Sending',
  sent: 'Sent',
  dry_sent: 'Approved - would send (live sending is off)',
  failed: 'Failed',
  uncertain: 'Unclear - check Twilio',
  skipped: 'Skipped',
  superseded: 'Replaced by a newer text',
}

/** Statuses where Colin can still approve (with edits) or skip. */
export const DRAFT_OPEN: DraftStatus[] = ['awaiting_approval', 'would_send', 'no_reply', 'dry_sent']

/** When the owner last texted us (ISO), or null. */
export function lastReplyAt(x: InboxLead): string | null {
  const ats = [...x.messages.filter((m) => m.direction === 'in').map((m) => m.sent_at), ...x.inbound.map((t) => t.received_at)]
  return ats.length ? ats.sort().slice(-1)[0] : null
}

/** Inbox order (Adil 2026-10-24: "I am not able to find the replies at the top"): replies waiting for
 *  an answer first, then every other owner who replied, newest reply first, then the rest by when we texted. */
export function inboxOrder(a: InboxLead, b: InboxLead): number {
  const need = (x: InboxLead) => Number(bucketOf(x) === 'needs_me')
  if (need(a) !== need(b)) return need(b) - need(a)
  const ra = lastReplyAt(a), rb = lastReplyAt(b)
  if (!!ra !== !!rb) return ra ? -1 : 1
  if (ra && rb && ra !== rb) return rb.localeCompare(ra)
  return (b.opener.sent_at ?? b.opener.scheduled_at ?? '').localeCompare(a.opener.sent_at ?? a.opener.scheduled_at ?? '')
}

/** The first name a person would use ("PATRICIA C GARRITY TRUSTEE" -> "Patricia"); '' for a company. */
export function firstNameOf(owner: string | null | undefined): string {
  const s = (owner ?? '').trim()
  if (!s || /\b(LLC|INC|CORP|COMPANY|HOLDINGS|PROPERTIES|INVESTMENTS?|GROUP|PARTNERS|REALTY|MANAGEMENT|BANK|CHURCH)\b/i.test(s)) return ''
  const comma = s.match(/^([A-Za-z'-]{2,}),\s*([A-Za-z'-]{2,})/)
  const w = comma ? comma[2] : s.split(/[\s,&]+/).find((x) => x.length > 1 && !/^(THE|MR|MRS|MS|DR)$/i.test(x)) ?? ''
  return w ? w[0].toUpperCase() + w.slice(1).toLowerCase() : ''
}

export interface TimelineItem {
  key: string
  at: string
  who: 'us' | 'them' | 'team'
  kind: 'text' | 'call' | 'note' | 'email' | 'stage' | 'task' | 'move'
  title: string
  body: string
  badges: string[]
}

/** Every contact with one owner, newest first (Adil 2026-10-24: "when I click on the name of the prospect, it
 *  should show me the whole history of every type of communication"): texts both ways, calls, emails, notes,
 *  texts Twilio has that WPIE has not recorded yet, stage changes and finished tasks. Names, not numbers. */
export function timelineOf(x: {
  ownerName: string | null | undefined
  messages: Message[]
  inbound?: TwilioInbound[]
  stageEvents?: { id: number | string; from_stage: string | null; to_stage: string; at: string; source: string }[]
  tasks?: { id: string; kind: string; owner: string; done_at: string | null; note: string | null; title?: string | null }[]
  stageLabel?: (s: string) => string
  // one timeline (0172): the belt's moves, every reschedule, and who wrote each note or logged each call
  beltEvents?: { id: number | string; event: string; from_belt: string | null; to_belt: string | null; step: number | null; payload: Record<string, unknown> | null; at: string; by: string | null }[]
  taskMoves?: { id: number | string; by: string; from_at: string | null; to_at: string | null; why: string | null; at: string }[]
  people?: Record<string, { person: string; display_name: string | null }>
  beltLabel?: (b: string) => string
  fmtWhen?: (iso: string) => string
}): TimelineItem[] {
  const author = (uid: string | null | undefined) => (uid && x.people?.[uid]) ? (x.people[uid].display_name || x.people[uid].person) : null
  const cap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1)
  const name = firstNameOf(x.ownerName) || 'the owner'
  const items: TimelineItem[] = []
  for (const m of x.messages) {
    const them = m.direction === 'in'
    const badges = [m.status && m.channel === 'sms' ? m.status.replace(/_/g, ' ') : '', m.is_opt_out ? 'STOP' : ''].filter(Boolean)
    const vm = m.channel === 'call' ? (m.body ?? '').match(/Voicemail: "([\s\S]*)"/) : null
    const title = m.channel === 'sms'
      ? (them ? `Text from ${name}` : m.is_opener ? `First text to ${name}` : `Text to ${name}`)
      : vm ? `Voicemail from ${name}`
      : m.channel === 'call' ? (them ? `Call from ${name}` : `Call with ${name}`)
      : m.channel === 'email' ? (them ? `Email from ${name}` : `Email to ${name}`) : 'Note'
    // a voicemail: their words first, then the call line under them
    const rest = (m.body ?? '').replace(/\n?Voicemail: "[\s\S]*"/, '').trim()
    const body = vm ? `"${vm[1]}"\n\n${rest}` : m.body ?? ''
    const by = (m.channel === 'note' || (m.channel === 'call' && !them)) ? author((m as { created_by?: string | null }).created_by) : null
    items.push({ key: `m-${m.id}`, at: m.sent_at, who: m.channel === 'note' ? 'team' : them ? 'them' : 'us',
      kind: m.channel === 'sms' ? 'text' : m.channel, title: by ? `${title} (${by})` : title, body, badges: vm ? [...badges, 'voicemail'] : badges })
  }
  for (const t of x.inbound ?? []) {
    const dup = x.messages.some((m) => m.direction === 'in' && (m.body ?? '').trim() === (t.body ?? '').trim()
      && Math.abs(new Date(m.sent_at).getTime() - new Date(t.received_at).getTime()) < 10 * 60_000)
    if (!dup) items.push({ key: `t-${t.sid}`, at: t.received_at, who: 'them', kind: 'text', title: `Text from ${name}`,
      body: t.body ?? '', badges: t.is_opt_out ? ['STOP'] : [] })
  }
  for (const e of x.stageEvents ?? []) {
    const label = x.stageLabel ?? ((s: string) => s.replace(/_/g, ' '))
    items.push({ key: `s-${e.id}`, at: e.at, who: 'team', kind: 'stage', title: `Moved to ${label(e.to_stage)}`,
      body: e.from_stage ? `from ${label(e.from_stage)}` : '', badges: [] })
  }
  for (const t of x.tasks ?? []) {
    if (!t.done_at) continue
    items.push({ key: `k-${t.id}`, at: t.done_at, who: 'team', kind: 'task', title: `Done: ${t.title || t.kind.replace(/_/g, ' ')}`,
      body: t.note ?? '', badges: [t.owner] })
  }
  const bl = x.beltLabel ?? ((b: string) => b.replace(/_/g, ' '))
  const fw = x.fmtWhen ?? ((iso: string) => iso)
  for (const e of x.beltEvents ?? []) {
    // the belt's own bookkeeping is noise; a move, a stop done or missed, a reassignment is history
    if (!['move', 'named_date', 'stop_done', 'stop_missed', 'reassigned', 'stop_moved', 'verdict_no', 'flag'].includes(e.event)) continue
    const pl = e.payload ?? {}
    const title = e.event === 'reassigned' ? `Card moved to ${cap(String(pl.to ?? ''))}`
      : e.event === 'stop_moved' ? 'Follow-up moved'
      : e.event === 'stop_done' ? `Stop done: ${String(pl.outcome ?? 'done').replace(/_/g, ' ')}`
      : e.event === 'stop_missed' ? 'Stop missed'
      : e.event === 'named_date' ? 'They named a date'
      : e.event === 'verdict_no' ? "Don't book"
      : e.event === 'flag' ? 'Flagged'
      : e.to_belt && e.to_belt !== e.from_belt ? `Belt: ${bl(e.to_belt)}` : `Belt: ${bl(e.to_belt ?? e.from_belt ?? '')}`
    const body = [pl.why, pl.reason, pl.note, pl.event, e.event === 'stop_moved' && pl.to ? `to ${fw(String(pl.to))}` : null].filter(Boolean).map(String).join(' - ')
    items.push({ key: `b-${e.id}`, at: e.at, who: 'team', kind: 'move', title, body, badges: e.by ? [e.by] : [] })
  }
  for (const t of x.taskMoves ?? []) {
    const title = t.to_at ? `Follow-up moved to ${fw(t.to_at)}` : 'Follow-up deleted'
    items.push({ key: `tm-${t.id}`, at: t.at, who: 'team', kind: 'move', title, body: t.why ?? '', badges: [cap(t.by)] })
  }
  // a reschedule shows once: the belt's own line wins when both wrote one within the same minute
  const seen = new Set<string>()
  const out = items.filter((i) => {
    if (i.kind !== 'move' || !i.title.startsWith('Follow-up moved')) return true
    const k = i.at.slice(0, 16)
    if (seen.has(k)) return false
    seen.add(k); return true
  })
  return out.sort((a, b) => b.at.localeCompare(a.at))
}
