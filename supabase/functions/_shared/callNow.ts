// A seller who writes back interested dings their caller until the caller dials (0342; Colin 2026-11-30: "a
// notification that dings and then dings again every like 5 minutes or something until they do it ... have everything
// right there in 1 touch"). Every minute the reply agent asks call_now_claim what is due and sends it: a ding to the
// card's caller (push to the devices registered under their login, an email with the first one), once a day a line
// with how many sellers are still waiting, and a line to Colin when every ding went and nobody dialed. The database
// decides who, when and when to stop; this only words it and sends it. Tapping a ding opens /call-now/<card>, which
// dials (the address ends #callnow-..., which public/sw.js reads to make the alert stay up, buzz and carry Call now).
// Since 0347 a booked call dings the same way (why = 'booked'): a heads-up ten minutes before, which opens the screen
// and does not dial, then the Call now ding at the booked minute and on, until the caller dials.
// Since 0349 a booked call back with no number on its Deal sheet two hours before is said once to Colin and to the
// card's caller (kind 'no_number', from booked_number_claim): a caller with no number at the booked time has nothing to say.
// Since 0355 a call nobody picked up dings the same way (why = 'missed'), and a call we owe (booked or missed) is
// dinged every couple of minutes until it is dialed.
// Since 0364 a seller who filled the form on the website (wicashhomebuyers.com) dings the same way (why = 'web'): a call
// we owe, every couple of minutes, the card first going to whoever is working.
// Nothing here texts or calls a seller.
import { firstName, snippet } from './notify.ts'

type Rpc = (fn: string, args: Record<string, unknown>) => Promise<{ data: unknown; error: { message: string } | null }>
export type PushTo = (person: string, message: { title: string; body: string; url: string }) => Promise<number>

export interface CallNowDing {
  id: string; kind: 'ding' | 'waiting' | 'gave_up' | 'test' | 'no_number'; lead_id: string | null; person: string; email: string | null
  n?: number; of?: number; owner_name?: string | null; address?: string | null; municipality?: string | null
  said?: string | null; warm_at?: string | null; estate?: boolean; count?: number; card_caller?: string; card_caller_name?: string
  moved_from?: string | null   // 0344: the card just moved to this caller from the other one
  why?: 'reply' | 'booked' | 'missed' | 'web'   // 0347: a booked call (booked_at is the time the seller was given); 0355: a call nobody picked up (warm_at is when they rang); 0364: the website form (warm_at is when they sent it)
  phone10?: string | null
  booked_at?: string | null
  early?: boolean              // the heads-up before the booked time: it opens the screen and never dials
}
export interface CallNowSummary { dings: number; waiting: number; gave_up: number; tests: number; pushes: number; emails: number; nothing: number; errors: string[]; off?: string; no_number?: number }

const esc = (x: string) => x.replace(/[&<>]/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' }[ch] as string))
const CT = 'America/Chicago'
const clock = (iso: string | null | undefined) => (iso ? new Date(iso).toLocaleTimeString('en-US', { timeZone: CT, hour: 'numeric', minute: '2-digit' }) : '')

/** The name to show: never the owner's on an estate card (it may be the person who died), never a company's as a person's. */
export function sellerName(d: Pick<CallNowDing, 'owner_name' | 'estate'>): string {
  if (d.estate) return ''
  return firstName(d.owner_name ?? null, '').replace(/[,;]+$/, '')
}

export function callNowMessage(d: CallNowDing, appUrl: string): { title: string; body: string; url: string; subject: string; text: string; html: string } {
  const app = appUrl.replace(/\/+$/, '')
  if (d.kind === 'waiting') {
    const n = Number(d.count ?? 0)
    const title = n === 1 ? '1 seller who wrote back is waiting for your call' : `${n} sellers who wrote back are waiting for your call`
    const url = `${app}/call-now#callnow-list`
    const body = 'Tap to call them, one after the other. Each one shows what they wrote.'
    return { title, body, url, subject: title, text: `${title}.\n\nOpen the list and call them: ${app}/call-now\nNothing is sent from this email.`,
      html: `<p><strong>${esc(title)}.</strong></p><p><a href="${app}/call-now">Open the list and call them</a>.</p><p style="color:#777;font-size:12px">Nothing is sent from this email.</p>` }
  }
  const who = sellerName(d)
  const where = [d.address, d.municipality].filter(Boolean).join(', ')
  const about = [who, d.address].filter(Boolean).join(', ') || 'A seller'
  const booked = d.why === 'booked'
  const missed = d.why === 'missed'
  const web = d.why === 'web'
  const at = clock(d.booked_at ?? d.warm_at)
  if (d.kind === 'gave_up') {
    const caller = d.card_caller_name ?? d.card_caller ?? 'The caller'
    const title = `Not called: ${about}`
    const body = booked
      ? `${caller} was alerted ${d.n ?? 6} times and has not dialed. The call was booked for ${at}.`
      : missed ? `${caller} was alerted ${d.n ?? 6} times and has not dialed. They rang at ${at} and nobody picked up.`
      : web ? `${caller} was alerted ${d.n ?? 6} times and has not dialed. They filled the website form at ${at}${d.said ? `: "${snippet(d.said, 80)}"` : '.'}`
      : `${caller} was alerted ${d.n ?? 6} times and has not dialed. They wrote at ${clock(d.warm_at)}: "${snippet(d.said ?? '', 80)}"`
    const url = `${app}/lead/${d.lead_id}`
    return { title, body, url, subject: title, text: `${title}\n${body}\n${url}`, html: `<p><strong>${esc(title)}</strong></p><p>${esc(body)}</p><p><a href="${url}">Open the card</a></p>` }
  }
  if (d.kind === 'no_number') {
    const mine = d.person !== 'colin'
    const caller = d.card_caller_name ?? d.card_caller ?? 'The caller'
    const title = `No number yet for the ${at} call: ${about}`
    const why = snippet(d.said ?? '', 140)
    const body = mine
      ? `Your call back is at ${at} and the Deal sheet has no number to say. ${why} Colin has been told. If there is none by ${at}, call anyway: say you are still working on it and book a new time.`
      : `${caller} calls them back at ${at} and the Deal sheet has no number to say. ${why}`
    const url = `${app}/lead/${d.lead_id}`
    return { title, body, url, subject: title, text: `${title}
${body}
${where}
${url}
Nothing is sent from this email.`,
      html: `<p><strong>${esc(title)}</strong></p><p>${esc(body)}</p><p>${esc(where)}</p><p><a href="${url}">Open the card</a></p><p style="color:#777;font-size:12px">Nothing is sent from this email.</p>` }
  }
  const moved = d.moved_from ? `This card is yours now (it was ${d.moved_from}'s). ` : ''
  const plain = `${app}/call-now/${d.lead_id}`
  if (booked) {
    // the heads-up opens the screen and never dials (no #callnow mark); from the booked minute on it is the Call now ding
    const late = (d.n ?? 1) > 1
    const title = d.early ? `Booked call at ${at}: ${about}` : `${late ? 'Still waiting, booked call' : 'Booked call now'}: ${about}`
    const body = d.early
      ? `They are expecting your call at ${at}. ${moved}Tap to open it and get ready.`
      : `They are expecting your call${late ? ` (booked for ${at})` : ''}. ${moved}Tap to call. Everything you need is on the screen.`
    const lead = d.early ? `A seller is expecting your call at ${at} Central.` : `A seller is expecting your call now (booked for ${at} Central).`
    return {
      title, body, url: d.early ? plain : `${plain}#callnow-${d.lead_id}`, subject: `Booked call at ${at}: ${about}`,
      text: `${lead}\n${where}\n\nOpen it and call them: ${plain}\nNothing is sent from this email.`,
      html: `<p><strong>${esc(lead)}</strong></p><p>${esc(where)}</p>`
        + `<p><a href="${plain}" style="display:inline-block;background:#15803d;color:#fff;padding:12px 18px;border-radius:8px;text-decoration:none;font-weight:bold">Open it and call them</a></p>`
        + `<p style="color:#777;font-size:12px">Nothing is sent from this email.</p>`,
    }
  }
  if (missed) {
    // a call nobody picked up: the ding dials the number they rang from
    const late = (d.n ?? 1) > 1
    const title = `${late ? 'Still waiting, missed call' : 'Missed call'}: ${about}`
    const body = `They rang at ${at} and nobody picked up. ${moved}Tap to call them back.`
    const lead = `A seller rang at ${at} Central and nobody picked up.`
    return {
      title, body, url: `${plain}#callnow-${d.lead_id}`, subject: `Missed call at ${at}: ${about}`,
      text: `${lead}\n${where}\n\nCall them back: ${plain}\nNothing is sent from this email.`,
      html: `<p><strong>${esc(lead)}</strong></p><p>${esc(where)}</p>`
        + `<p><a href="${plain}" style="display:inline-block;background:#15803d;color:#fff;padding:12px 18px;border-radius:8px;text-decoration:none;font-weight:bold">Call them back</a></p>`
        + `<p style="color:#777;font-size:12px">Nothing is sent from this email.</p>`,
    }
  }
  if (web) {
    // 0364: they filled the form on the website and asked to be called; the ding dials the number they gave
    const late = (d.n ?? 1) > 1
    const said = snippet(d.said ?? '', 90)
    const title = `${late ? 'Still waiting, website form' : 'Website form, call now'}: ${about}`
    const body = `They filled the form at ${at} and asked for a call.${said ? ` "${said}"` : ''} ${moved}Tap to call them.`
    const lead = `A seller filled the form on the website at ${at} Central and asked for a call.`
    return {
      title, body, url: `${plain}#callnow-${d.lead_id}`, subject: `Website form at ${at}: ${about}`,
      text: `${lead}\n${where}${d.said ? `\n\nThey wrote: ${d.said}` : ''}\n\nCall them now: ${plain}\nNothing is sent from this email.`,
      html: `<p><strong>${esc(lead)}</strong></p><p>${esc(where)}</p>${d.said ? `<p>They wrote: “${esc(d.said)}”</p>` : ''}`
        + `<p><a href="${plain}" style="display:inline-block;background:#15803d;color:#fff;padding:12px 18px;border-radius:8px;text-decoration:none;font-weight:bold">Call them now</a></p>`
        + `<p style="color:#777;font-size:12px">Nothing is sent from this email.</p>`,
    }
  }
  const again = (d.n ?? 1) > 1
  const title = `${d.kind === 'test' ? 'TEST: ' : ''}${again ? 'Still waiting, call now' : 'Call now'}: ${about}`
  const said = snippet(d.said ?? '', 90)
  const body = `${said ? `They wrote: "${said}". ` : ''}${moved}Tap to call. Everything you need is on the screen.`
  const url = `${plain}#callnow-${d.lead_id}`
  return {
    title, body, url, subject: `Call now: ${about}`,
    text: `A seller wrote back and is waiting for a call.\n${where}\n\nThey wrote at ${clock(d.warm_at)}: ${d.said ?? ''}\n\nCall them now: ${plain}\nNothing is sent from this email.`,
    html: `<p><strong>A seller wrote back and is waiting for a call.</strong></p><p>${esc(where)}</p><p>They wrote at ${esc(clock(d.warm_at))}: “${esc(d.said ?? '')}”</p>`
      + `<p><a href="${plain}" style="display:inline-block;background:#15803d;color:#fff;padding:12px 18px;border-radius:8px;text-decoration:none;font-weight:bold">Call them now</a></p>`
      + `<p style="color:#777;font-size:12px">Nothing is sent from this email.</p>`,
  }
}

export async function runCallNowDings(opts: { rpc: Rpc; push: PushTo | null
  email: ((m: { to: string; subject: string; text: string; html: string }) => Promise<void>) | null; appUrl: string; now?: () => Date }): Promise<CallNowSummary> {
  const s: CallNowSummary = { dings: 0, waiting: 0, gave_up: 0, tests: 0, pushes: 0, emails: 0, nothing: 0, errors: [] }
  // nowhere to send anything: claim nothing, so nothing is marked as said that nobody heard
  if (!opts.push && !opts.email) { s.off = 'neither push (VAPID) nor email (SMTP) is set up'; return s }
  const r = await opts.rpc('call_now_claim', { p_now: (opts.now ?? (() => new Date()))().toISOString() })
  if (r.error) { s.errors.push(r.error.message.slice(0, 200)); return s }
  const due = (Array.isArray(r.data) ? r.data : []) as CallNowDing[]
  // 0349: booked call backs coming up with no number (an older database without the function is not an error)
  const nn = await opts.rpc('booked_number_claim', { p_now: (opts.now ?? (() => new Date()))().toISOString() })
  if (!nn.error && Array.isArray(nn.data)) due.push(...(nn.data as CallNowDing[]))
  for (const d of due) {
    if (d.kind === 'no_number') s.no_number = (s.no_number ?? 0) + 1
    else if (d.kind === 'ding') s.dings += 1
    else if (d.kind === 'waiting') s.waiting += 1
    else if (d.kind === 'gave_up') s.gave_up += 1
    else s.tests += 1
    const m = callNowMessage(d, opts.appUrl)
    let pushed = 0
    let emailed = false
    if (opts.push) {
      try { pushed = await opts.push(d.person, { title: m.title, body: m.body, url: m.url }); s.pushes += pushed }
      catch (e) { s.errors.push(`${d.person} push ${d.id.slice(-6)}: ${String(e).slice(0, 160)}`) }
    }
    const mailTo = opts.email && d.email && /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(d.email) ? d.email : null
    if (mailTo) {
      try { await opts.email!({ to: mailTo, subject: m.subject, text: m.text, html: m.html }); s.emails += 1; emailed = true }
      catch (e) { s.errors.push(`${d.person} email ${d.id.slice(-6)}: ${String(e).slice(0, 160)}`) }
    }
    if (pushed === 0 && !emailed) s.nothing += 1
    await opts.rpc('call_now_sent', { p_id: d.id, p_pushed: pushed, p_emailed: emailed,
      p_note: pushed === 0 && !emailed ? `no device registered for alerts${d.email ? '' : ' and no alert email'} for ${d.person}` : null })
  }
  return s
}
