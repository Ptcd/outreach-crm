/* eslint-disable react-refresh/only-export-components -- provider module intentionally exports its tested call helpers */
// The app's own dialer (Colin 2026-10-22: "make it so we can call out right from the property card ...
// app/browser based dialer"). Tap Call on a lead: the browser places the call through Twilio's Voice SDK
// from the signed-in person's identity; Twilio asks the TwiML App "WPIE app dialer" (pm-phone's
// /api/twilio/voice/client), which dials the owner and shows a seller number as caller ID. The
// hot-lead nag stops when a call starts (mark_called); the outcome is logged afterwards with the call desk's
// "Save the call" on the lead card (log_call, migration 0013). WPIE's follow-up texts stop on their own once
// the call shows in Twilio's log.
//
// Calls in, too (Colin 2026-10-22: "if a lead calls in should the app ring or have a call coming in thing
// and then show the property card stuff"): the Device registers under the person's identity, and a seller
// calling a seller line rings here as well as Colin's cell (pm-phone dials both; whoever answers first takes
// it). The caller's number is looked up on the call desk (phone_lookup) while it rings, so the bar names the
// owner and property; Accept runs the call in the same in-call bar, opens the lead card, and marks the hot
// alert as called. Only an app that is open on screen rings; otherwise the cell rings as before.
//
// A seller calling in while the caller is already on a call (Colin 2026-10-28: "if our inbound phone rings when she's
// calling out she should take that call"): it shows too (busy), with a short ring in the headset. Accept ends the
// call she is on and takes theirs; Power hour drops a call that is still only ringing out on its own.
import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import { supabase } from './supabaseClient'
import { fmtPhone } from './format'
import { useAuth } from '@/providers/AuthProvider'
import type { PhoneMatch } from './queries'
import { callAttemptKey, callerLineFor, humanCallAuthorized, humanCallProviderParams, poolLineFor } from './callAttempt'
import { LineGroup, type CallLike, type LineResult, type LineSpec } from './lines'

// The seller line the call shows (the pool's main texting number). Any number in the seller pool works;
// pm-phone refuses one that is not ours.
export const CALLER_ID = (import.meta.env.VITE_SELLER_CALLER_ID as string | undefined) || '+12629996513'

export type CallStatus = 'idle' | 'connecting' | 'ringing' | 'in_call' | 'ended' | 'error'

/** Twilio's error codes for a call the phone network refused (31005 "Error sent from gateway in HANGUP", 31003, 31009):
 *  almost always the number itself, disconnected or not taking calls, not the app. */
export function likelyDisconnected(error: string | null | undefined): boolean {
  return /\b3100[359]\b|gateway in HANGUP/i.test(error ?? '')
}
/** What the call bar says about a failed call. */
/** What a thrown value says, never the word "undefined": an Error's message, else its name, else the value. */
export function errorText(e: unknown): string {
  if (e instanceof Error) return e.message || e.name || 'Call failed'
  if (e && typeof e === 'object' && 'message' in e && typeof (e as { message?: unknown }).message === 'string') return (e as { message: string }).message
  return e === undefined || e === null ? 'Call failed (no error given)' : String(e)
}

export function plainCallError(error: string): string {
  return likelyDisconnected(error) ? 'The phone network hung up before it rang: usually a disconnected number. Tap Disconnected, or try once more.' : error
}

export interface ActiveCall {
  status: CallStatus
  to: string             // the other party's number
  label: string          // "Laurie - 3424 N Main St"
  leadId: string | null
  startedAt: number | null
  muted: boolean
  error: string | null
  answered: boolean
  inbound: boolean       // they called us
  line: string | null    // the seller number they called (inbound only)
  quiet?: boolean        // Power hour asks the outcome on its own card, so the call bar does not
  lines?: number         // three lines at once (lib/lines): how many lines are still up
  /** The recorded voicemail (0319): may this number get one (null while the app is still asking), and was it left on this call. */
  vm?: { ok: boolean; why: string | null } | null
  vmLeft?: boolean
}

/** A call ringing in, before Accept / Decline. `matches` is null while the call desk is still looking. */
export interface IncomingCall {
  from: string
  line: string | null
  matches: PhoneMatch[] | null
  lookupError: string | null
  busy: boolean          // she was on a call when it rang: Accept ends that call
  micError?: string | null   // Answer was tapped and the microphone would not open: the call is still ringing
}

/** A call quieted on this phone (0336): the ringing stopped here, the seller rang on to the assistant, and the bar
 *  offers the call back. */
export interface QuietedCall { from: string; line: string | null; leadId: string | null; label: string; at: number }

interface DialerApi {
  active: ActiveCall | null
  incoming: IncomingCall | null
  /** Stop this call ringing HERE without ending it for the seller (never a reject), and remember it for a call back. */
  quiet: () => void
  quieted: QuietedCall | null
  clearQuieted: () => void
  supported: boolean
  ready: boolean          // registered with Twilio: a seller's call can ring here
  start: (x: { to: string; label: string; leadId: string | null; contactId: string | null; quiet?: boolean }) => Promise<void>
  /** Three lines at once (lib/lines): ring these cards together; the first person to pick up becomes `active`. */
  startLines: (xs: LineSpec[], opts?: { quiet?: boolean }) => Promise<void>
  /** Lines of the last round that did not become the call; takeLineResults hands them over once. */
  lineResults: LineResult[]
  takeLineResults: () => LineResult[]
  /** Settings, "Test the assistant": this browser calls the inbound assistant as a test; Muse plays the seller on the speaker. */
  testAssistant: (mode: 'known' | 'unknown' | 'spanish') => Promise<void>
  accept: () => Promise<{ leadId: string | null; phone: string } | null>
  decline: () => void
  hangUp: () => void
  toggleMute: () => void
  dismiss: () => void
  /** Put Colin on this call (0282): the seller stays on; null when he is being dialled, else why not. */
  addColin: () => Promise<string | null>
  /** Leave the recorded voicemail on this call (0319) and end it; null when it was left, else why not. */
  dropVoicemail: () => Promise<string | null>
}

type TwilioCall = import('@twilio/voice-sdk').Call
type TwilioDevice = import('@twilio/voice-sdk').Device

const Ctx = createContext<DialerApi | null>(null)

/** "Laurie - 3424 N Main St" from what the card knows. */
export function callLabel(name: string | null | undefined, address: string | null | undefined): string {
  return [name?.trim(), address?.trim()].filter(Boolean).join(' - ') || 'the owner'
}

/** The ten digits of a caller's number ("+14145551234" -> "4145551234"), or "" for a withheld number. */
export function callerDigits(from: string | null | undefined): string {
  const d = (from ?? '').replace(/\D/g, '').replace(/^1(?=\d{10}$)/, '')
  return d.length === 10 ? d : ''
}

/** The lead a caller most likely is: the exact-number match first, then the call desk's own order. */
export function pickInbound(matches: PhoneMatch[] | null | undefined): PhoneMatch | null {
  if (!matches?.length) return null
  return matches.find((m) => m.exact) ?? matches[0]
}

/** Tell the server what happened to a call that rang in (0339: who answered, who quieted, who declined), so the calls
 *  can be coached. Never in the way of the call itself. */
function noteInbound(from: string, action: 'answered' | 'quieted' | 'declined', line: string | null) {
  try { void supabase.rpc('inbound_call_action', { p_from: from, p_action: action, p_line: line }).then(() => undefined, () => undefined) } catch { /* nothing to tell */ }
}

/** How long a quieted call stays silent here: the phone server rings a seller 45 seconds, trying the app every few. */
const QUIET_MS = 75_000

/** What the incoming bar says under the number. */
export function inboundLabel(from: string, matches: PhoneMatch[] | null | undefined): string {
  const pick = pickInbound(matches)
  if (!pick) return fmtPhone(from) || 'Withheld number'
  return callLabel(pick.owner_name, [pick.property_address, pick.municipality].filter(Boolean).join(', ') || null)
}

export function DialerProvider({ children }: { children: ReactNode }) {
  const { member } = useAuth()
  const qc = useQueryClient()
  const [active, setActive] = useState<ActiveCall | null>(null)
  const [incoming, setIncoming] = useState<IncomingCall | null>(null)
  const [quieted, setQuieted] = useState<QuietedCall | null>(null)
  const quietRef = useRef<{ digits: string; until: number } | null>(null)
  const [ready, setReady] = useState(false)
  const deviceRef = useRef<TwilioDevice | null>(null)
  const devicePending = useRef<Promise<TwilioDevice> | null>(null)
  const callRef = useRef<TwilioCall | null>(null)
  const incomingRef = useRef<TwilioCall | null>(null)
  const lookupRef = useRef<Promise<PhoneMatch[]> | null>(null)
  const answeredRef = useRef(false)
  // three lines at once: the round in progress, the two extra softphones it rings on, and what became of each line
  const groupRef = useRef<LineGroup | null>(null)
  const sideDevs = useRef<TwilioDevice[]>([])
  const resultsRef = useRef<LineResult[]>([])
  const [lineResults, setLineResults] = useState<LineResult[]>([])
  const supported = typeof window !== 'undefined' && !!navigator.mediaDevices && typeof RTCPeerConnection !== 'undefined'
  // the app's self-update (lib/appUpdate) never reloads during a call or while one is ringing in
  useEffect(() => {
    (window as Window & { __wpieOnCall?: boolean }).__wpieOnCall =
      (!!active && ['connecting', 'ringing', 'in_call'].includes(active.status)) || !!incoming
  }, [active, incoming])

  // The ring she hears while a call out is ringing (Tyler 2026-11-14: "when calling out the phone doesn't make a
  // ringing noise like normal it's just silent then someone answers"). The phone network only sometimes sends its own
  // ringing down the line; when it does not, the phone library says so and leaves the sound to the app, which never
  // played one. Now the app plays an ordinary ring (public/sounds/ringback.wav) whenever a call out is ringing and the
  // line itself is silent, and stops the moment it is answered or over. A three-line round always uses this ring: the
  // lines themselves are silent until one is answered (lib/lines).
  const toneRef = useRef<HTMLAudioElement | null>(null)
  const ownRing = useRef(false)           // this call's ringing is the app's to play
  const ringOut = !!active && !active.inbound && active.status === 'ringing'
  useEffect(() => {
    if (!ringOut || !ownRing.current || typeof Audio === 'undefined') return
    const tone = toneRef.current ?? (toneRef.current = new Audio('/sounds/ringback.wav'))
    tone.loop = true
    try { tone.currentTime = 0 } catch { /* not loaded yet */ }
    void tone.play()?.catch?.(() => undefined)
    return () => { try { tone.pause() } catch { /* */ } }
  }, [ringOut])

  const finish = useCallback((status: CallStatus, error: string | null) => {
    callRef.current = null
    setActive((a) => (a ? { ...a, status, error, answered: answeredRef.current } : a))
  }, [])

  // A seller calling in: hold the call, look the number up, and let the bar ask Accept / Decline.
  const onIncoming = useCallback((call: TwilioCall) => {
    // one ringing in at a time. The second is left alone, never rejected: a reject tells the phone company the line is
    // busy and ends the seller's call for every softphone under this name, the one showing Accept included (2026-11-14)
    if (incomingRef.current) { call.ignore(); return }
    // quieted a moment ago (0336): the phone server keeps trying this app while the seller rings, and those tries stay
    // silent. Ignored, never rejected.
    const hush = quietRef.current && Date.now() < quietRef.current.until ? quietRef.current : null
    if (hush && hush.digits && callerDigits(call.parameters.From ?? '') === hush.digits) { call.ignore(); return }
    incomingRef.current = call
    const busy = !!callRef.current || !!groupRef.current
    if (busy || hush) {   // Twilio stays quiet when a call is up, and the ring is off after a quiet: one short ring instead
      try { void new Audio('/sounds/ring.wav').play().catch(() => undefined) } catch { /* no audio here */ }
    }
    const from = call.parameters.From ?? ''
    const line = call.customParameters.get('line') ?? null
    const digits = callerDigits(from)
    setIncoming({ from, line, matches: null, lookupError: null, busy })
    const lookup: Promise<PhoneMatch[]> = (async () => {
      if (!digits) return []
      const r = await supabase.rpc('phone_lookup', { p_digits: digits })
      if (r.error) throw new Error(r.error.message)
      return (r.data ?? []) as PhoneMatch[]
    })()
    lookupRef.current = lookup
    const stillThis = (i: IncomingCall | null) => i && i.from === from && incomingRef.current === call
    lookup.then((m) => setIncoming((i) => (stillThis(i) ? { ...i!, matches: m } : i)))
      .catch((e: unknown) => setIncoming((i) => (stillThis(i) ? { ...i!, matches: [], lookupError: e instanceof Error ? e.message : String(e) } : i)))
    const gone = () => {   // the caller hung up, or Colin's cell answered first
      if (incomingRef.current === call) { incomingRef.current = null; lookupRef.current = null; setIncoming(null) }
    }
    call.on('cancel', gone)
    call.on('reject', gone)
    call.on('disconnect', () => { if (callRef.current === call) finish('ended', null); else gone() })
    call.on('error', (e: { message?: string }) => { if (callRef.current === call) finish('error', plainCallError(e?.message ?? 'Call failed')); else gone() })
  }, [finish])

  // One softphone, however many ask for it at once. The app used to start one for every sign-in answer that came back
  // while the first was still fetching its pass (three on a normal load), all registered under the caller's name; a
  // seller's call rang all three, the second and third turned it away as "already ringing", and the phone company
  // ended the call as busy within a second, both rings (2026-11-14: every call to Tyler's and Thalia's lines that week).
  const makeDevice = useCallback(async () => {
    const r = await supabase.functions.invoke('voice-token')
    if (r.error) throw new Error(r.error.message)
    const d = r.data as { token?: string; error?: string }
    if (!d.token) throw new Error(d.error ?? 'No dialer token')
    const { Device } = await import('@twilio/voice-sdk')
    // our own ring for incoming calls (Colin 2026-10-27: "change the phone ringing tone"): a desk-phone double ring,
    // public/sounds/ring.wav, in place of Twilio's default
    // allowIncomingWhileBusy: a seller calling in while she is on a call still shows (Twilio's default ignores it)
    const dev = new Device(d.token, { closeProtection: true, logLevel: 'error', allowIncomingWhileBusy: true, sounds: { incoming: '/sounds/ring.wav' } as never })
    dev.on('tokenWillExpire', async () => {
      const rr = await supabase.functions.invoke('voice-token')
      const dd = rr.data as { token?: string } | null
      if (dd?.token) dev.updateToken(dd.token)
    })
    dev.on('registered', () => setReady(true))
    dev.on('unregistered', () => setReady(false))
    dev.on('error', () => setReady(dev.state === 'registered'))
    dev.on('incoming', onIncoming)
    deviceRef.current = dev
    await dev.register().catch(() => undefined)   // without this, calling out still works; only ringing in is lost
    return dev
  }, [onIncoming])
  const device = useCallback((): Promise<TwilioDevice> => {
    if (deviceRef.current) return Promise.resolve(deviceRef.current)
    if (!devicePending.current) {
      const p = makeDevice()
      devicePending.current = p
      // a pass that could not be fetched is asked for again by the next call, not remembered as the answer
      void p.catch(() => undefined).finally(() => { if (devicePending.current === p) devicePending.current = null })
    }
    return devicePending.current
  }, [makeDevice])

  // Registered as soon as a team member is signed in, so a seller's call can ring here; re-registered when
  // the phone comes back online or the app comes back on screen. Keyed on who is signed in, not on the sign-in
  // answer itself, which arrives more than once on a load.
  const who = member?.person ?? (member ? 'team' : null)
  useEffect(() => {
    if (!supported || !who) return
    let alive = true
    void device().catch(() => { if (alive) setReady(false) })
    const kick = () => {
      const dev = deviceRef.current
      if (dev && dev.state === 'unregistered' && (typeof document === 'undefined' || document.visibilityState !== 'hidden')) {
        void dev.register().catch(() => undefined)
      }
    }
    window.addEventListener('online', kick)
    document.addEventListener('visibilitychange', kick)
    // the Stay awake switch (components/StayAwake) nudges every half minute while on: a softphone that silently
    // dropped off re-registers before the next seller call (Adil 2026-11-07: "it rings like a blip, or it doesn't ring")
    window.addEventListener('wpie-kick-dialer', kick)
    return () => { alive = false; window.removeEventListener('online', kick); document.removeEventListener('visibilitychange', kick); window.removeEventListener('wpie-kick-dialer', kick) }
  }, [supported, who, device])

  // A call that ended or failed before pm-phone claimed it never rang anyone: un-pause its card at once.
  // The database decides (migration 0043); a call that was placed stays paused for its outcome.
  // The dialer's own error text rides along (0192), so a phone that never reaches Twilio can be diagnosed from
  // the server: "undefined" on Adil's screen (2026-11-05) said nothing about what his phone actually saw.
  const releaseIfUnclaimed = useCallback((leadId: string, key: string, error?: string | null) => {
    void Promise.resolve(supabase.rpc('release_unclaimed_human_call', { p_lead_id: leadId, p_key: key, p_error: error ?? null }))
      .then(() => qc.invalidateQueries({ queryKey: ['lead', leadId] }))
      .catch(() => undefined)   // the minute sweep releases it anyway
  }, [qc])

  // Closing or leaving the page hangs up: no call is left running in a tab nobody is looking at.
  useEffect(() => {
    const hang = () => { if (groupRef.current) groupRef.current.hangUp(); else callRef.current?.disconnect() }
    window.addEventListener('pagehide', hang)
    return () => window.removeEventListener('pagehide', hang)
  }, [])

  const start = useCallback<DialerApi['start']>(async ({ to, label, leadId, contactId, quiet }) => {
    if (callRef.current || incomingRef.current || groupRef.current) return
    answeredRef.current = false
    ownRing.current = false
    setActive({ status: 'connecting', to, label, leadId, startedAt: null, muted: false, error: null, answered: false, inbound: false, line: null, quiet: !!quiet })
    let takeoverKey: string | null = null
    try {
      const dev = await device()
      if (!leadId) throw new Error('Open the property card before calling this number.')
      // The microphone first, before anything is authorized: a permission prompt nobody answers, or a
      // refusal, never leaves the card paused.
      const mic = await navigator.mediaDevices.getUserMedia({ audio: true })
      mic.getTracks().forEach((t) => t.stop())
      takeoverKey = callAttemptKey()
      const begin = () => supabase.rpc('begin_human_call', { p_lead_id: leadId, p_phone: to, p_source: 'app', p_key: takeoverKey })
      let gate = await begin()
      // a card busy for a moment (the laptop's sync writing it) can time the check out: one quiet retry before
      // showing an error (2026-10-28: "Call failed ... canceling statement due to statement timeout")
      if (gate.error && /statement timeout|lock timeout|deadlock/i.test(gate.error.message)) {
        await new Promise((r) => setTimeout(r, 1500))
        gate = await begin()
      }
      const allowed = gate.data as { ok?: boolean; paused?: boolean; reason?: string } | null
      if (gate.error || !humanCallAuthorized(allowed)) throw new Error(gate.error?.message ?? allowed?.reason ?? 'Call authorization is not active')
      void contactId
      const thread = await supabase.from('messages').select('direction, channel, from_number, to_number, sent_at')
        .eq('lead_id', leadId).eq('channel', 'sms').order('sent_at', { ascending: false }).limit(50)
      // never texted: one of the seller numbers, picked by phone (0 texts = no number of its own yet)
      const pool = await supabase.from('campaign_control').select('reply_numbers').maybeSingle()
      const cold = poolLineFor(((pool.data as { reply_numbers?: string[] } | null)?.reply_numbers) ?? [], to, CALLER_ID)
      const line = callerLineFor(to, (thread.data ?? []) as Parameters<typeof callerLineFor>[1], cold)
      const call = await dev.connect({ params: humanCallProviderParams(to, line, leadId, takeoverKey) })
      callRef.current = call
      // 0319: may this number get the recorded voicemail? Asked now so the button is there (or not) before the beep
      void supabase.rpc('voicemail_drop_check', { p_lead_id: leadId, p_phone: to }).then((r) => {
        const d = r.data as { ok?: boolean; reason?: string } | null
        if (callRef.current === call) setActive((a) => (a ? { ...a, vm: { ok: !r.error && !!d?.ok, why: d?.ok ? null : d?.reason ?? null } } : a))
      })
      // hasEarlyMedia false: the line is silent while it rings, so the app plays the ring (set before the status flips)
      call.on('ringing', (hasEarlyMedia?: boolean) => { ownRing.current = hasEarlyMedia !== true; setActive((a) => (a ? { ...a, status: 'ringing' } : a)) })
      call.on('accept', () => {
        answeredRef.current = true
        setActive((a) => (a ? { ...a, status: 'in_call', startedAt: Date.now() } : a))
      })
      const key = takeoverKey
      const ended = (why?: string | null) => releaseIfUnclaimed(leadId, key, why)
      // a call she ended to take one ringing in no longer owns the bar: only its card is released
      const mine = () => callRef.current === call
      call.on('disconnect', () => { if (mine()) finish('ended', null); ended() })
      call.on('cancel', () => { if (mine()) finish('ended', null); ended() })
      call.on('reject', () => { if (mine()) finish('ended', 'They declined the call.'); ended() })
      call.on('error', (e: { message?: string; code?: number }) => {
        const why = `${e?.message ?? 'Call failed'}${e?.code ? ` (Twilio ${e.code})` : ''}`
        if (mine()) finish('error', plainCallError(e?.message ?? 'Call failed'))
        ended(why)
      })
    } catch (e) {
      // Authorized but the call failed: released if pm-phone never claimed it (nobody rang); a claimed
      // call stays paused for its outcome, with "call did not happen — resume" on the card.
      const msg = errorText(e)
      const state = deviceRef.current ? ` (dialer ${deviceRef.current.state})` : ' (no dialer)'
      if (takeoverKey && leadId) releaseIfUnclaimed(leadId, takeoverKey, msg + state)
      finish('error', /Permission|NotAllowed|microphone/i.test(msg) ? 'Allow the microphone to call from here.' : msg)
    }
  }, [device, finish, releaseIfUnclaimed])

  // ---------------------------------------------------------------- three lines at once (lib/lines)
  // An extra softphone for the second and third line: the Voice SDK carries one outgoing call per Device. It never
  // registers, so a seller's call still rings only on the main one.
  const sideDevice = useCallback(async (i: number) => {
    if (sideDevs.current[i]) return sideDevs.current[i]
    const r = await supabase.functions.invoke('voice-token')
    if (r.error) throw new Error(r.error.message)
    const d = r.data as { token?: string; error?: string }
    if (!d.token) throw new Error(d.error ?? 'No dialer token')
    const { Device } = await import('@twilio/voice-sdk')
    const dev = new Device(d.token, { closeProtection: true, logLevel: 'error' })
    dev.on('tokenWillExpire', async () => {
      const rr = await supabase.functions.invoke('voice-token')
      const dd = rr.data as { token?: string } | null
      if (dd?.token) dev.updateToken(dd.token)
    })
    sideDevs.current[i] = dev
    return dev
  }, [])

  // One line: the same pause on the card and the same caller line as a single call (start, above), then the call.
  // amd "1" asks the phone server to screen the line for a machine. Throws with the reason when it cannot be placed.
  const openLine = useCallback(async (dev: TwilioDevice, x: LineSpec) => {
    const key = callAttemptKey()
    const begin = () => supabase.rpc('begin_human_call', { p_lead_id: x.leadId, p_phone: x.to, p_source: 'app', p_key: key })
    let gate = await begin()
    if (gate.error && /statement timeout|lock timeout|deadlock/i.test(gate.error.message)) {
      await new Promise((r) => setTimeout(r, 1500))
      gate = await begin()
    }
    const allowed = gate.data as { ok?: boolean; paused?: boolean; reason?: string } | null
    if (gate.error || !humanCallAuthorized(allowed)) throw new Error(gate.error?.message ?? allowed?.reason ?? 'Call authorization is not active')
    try {
      const thread = await supabase.from('messages').select('direction, channel, from_number, to_number, sent_at')
        .eq('lead_id', x.leadId).eq('channel', 'sms').order('sent_at', { ascending: false }).limit(50)
      const pool = await supabase.from('campaign_control').select('reply_numbers').maybeSingle()
      const cold = poolLineFor(((pool.data as { reply_numbers?: string[] } | null)?.reply_numbers) ?? [], x.to, CALLER_ID)
      const line = callerLineFor(x.to, (thread.data ?? []) as Parameters<typeof callerLineFor>[1], cold)
      const call = await dev.connect({ params: { ...humanCallProviderParams(x.to, line, x.leadId, key), amd: '1' } })
      return { call, key }
    } catch (e) {
      releaseIfUnclaimed(x.leadId, key, errorText(e))
      throw e
    }
  }, [releaseIfUnclaimed])

  const startLines = useCallback<DialerApi['startLines']>(async (xs, opts) => {
    if (callRef.current || incomingRef.current || groupRef.current || xs.length === 0) return
    answeredRef.current = false
    resultsRef.current = []
    setLineResults([])
    const first = xs[0]
    const base = { muted: false, error: null, inbound: false, line: null, quiet: !!opts?.quiet }
    setActive({ ...base, status: 'connecting', to: first.to, label: first.label, leadId: first.leadId, startedAt: null, answered: false, lines: xs.length })
    const keys = new Map<string, string>()
    const release = (leadId: string, why?: string | null) => { const k = keys.get(leadId); if (k) releaseIfUnclaimed(leadId, k, why) }
    try {
      const mic = await navigator.mediaDevices.getUserMedia({ audio: true })
      mic.getTracks().forEach((t) => t.stop())
    } catch (e) {
      const msg = errorText(e)
      finish('error', /Permission|NotAllowed|microphone/i.test(msg) ? 'Allow the microphone to call from here.' : msg)
      return
    }
    const g: LineGroup = new LineGroup({
      onHear: (spec, call) => {
        answeredRef.current = true
        callRef.current = call as unknown as TwilioCall
        setActive((a) => ({ ...base, ...(a ?? {}), status: 'in_call', to: spec.to, label: spec.label, leadId: spec.leadId, startedAt: Date.now(), answered: true, muted: false }))
      },
      onRinging: (spec) => {
        if (groupRef.current !== g) return
        ownRing.current = true               // three lines are silent until one is answered: the app plays the ring
        answeredRef.current = false
        callRef.current = null
        setActive((a) => (a ? { ...a, status: 'ringing', to: spec.to, label: spec.label, leadId: spec.leadId, startedAt: null, answered: false } : a))
      },
      onResult: (r) => {
        release(r.leadId, r.error)
        resultsRef.current = [...resultsRef.current, r]
        setLineResults(resultsRef.current)
      },
      onWinnerEnd: (spec, error) => {
        if (groupRef.current === g) groupRef.current = null
        release(spec.leadId, error)
        if (error) finish('error', plainCallError(error)); else finish('ended', null)
      },
      onAllGone: () => {
        if (groupRef.current === g) groupRef.current = null
        answeredRef.current = false
        finish('ended', null)
      },
      onCount: (up) => setActive((a) => (a ? { ...a, lines: up } : a)),
    })
    groupRef.current = g
    // one ear, one mouth (lib/lines): re-applied five times a second while the round is up, because a line's sound
    // can arrive after the moment the rule was last applied
    const keep = setInterval(() => { if (groupRef.current === g) g.enforce(); else clearInterval(keep) }, 200)
    await Promise.all(xs.map(async (x, i) => {
      try {
        const dev = i === 0 ? await device() : await sideDevice(i - 1)
        const { call, key } = await openLine(dev, x)
        keys.set(x.leadId, key)
        g.add(x, call as unknown as CallLike)
      } catch (e) {
        g.fail(x, errorText(e))
      }
    }))
    g.settle()
  }, [device, sideDevice, openLine, finish, releaseIfUnclaimed])

  const takeLineResults = useCallback(() => {
    const out = resultsRef.current
    resultsRef.current = []
    setLineResults([])
    return out
  }, [])

  // Accept the ringing call: it runs in the in-call bar; the matched lead (once the lookup is back) is
  // marked called and handed to the caller so the bar can open its card.
  const accept = useCallback<DialerApi['accept']>(async () => {
    const call = incomingRef.current
    if (!call) return null
    // The microphone first. A softphone told to answer when it cannot open the microphone (never allowed on this
    // phone, or the question is still on screen) drops the call for good, and the seller hears it end. So the call
    // keeps ringing while the phone asks, and if the answer is no the screen says so instead of losing it (2026-11-14).
    try {
      const mic = await navigator.mediaDevices.getUserMedia({ audio: true })
      mic.getTracks().forEach((t) => t.stop())
    } catch {
      setIncoming((i) => (i && incomingRef.current === call ? { ...i, micError: 'This phone has the microphone blocked for the app. Allow it (the lock icon by the address, or the app\'s permissions), then tap Answer again.' } : i))
      return null
    }
    if (incomingRef.current !== call) return null   // they hung up while the phone was asking
    incomingRef.current = null
    const lookup = lookupRef.current ?? Promise.resolve([])
    lookupRef.current = null
    const from = call.parameters.From ?? ''
    const line = call.customParameters.get('line') ?? null
    const digits = callerDigits(from)
    const was = callRef.current   // the call she was on: it ends, theirs is answered
    if (groupRef.current) { const g = groupRef.current; groupRef.current = null; callRef.current = null; g.hangUp() }
    else if (was && was !== call) { callRef.current = null; was.disconnect() }
    answeredRef.current = true
    callRef.current = call
    setIncoming(null)
    setActive({ status: 'in_call', to: from, label: fmtPhone(from) || 'Withheld number', leadId: null, startedAt: Date.now(),
      muted: false, error: null, answered: true, inbound: true, line })
    call.accept()
    noteInbound(from, 'answered', line)
    const matches = await lookup.catch(() => [] as PhoneMatch[])
    const pick = pickInbound(matches)
    if (pick) {
      setActive((a) => (a && a.inbound && a.to === from ? { ...a, leadId: pick.lead_id, label: inboundLabel(from, matches) } : a))
      void supabase.rpc('mark_called', { p_lead_id: pick.lead_id })   // the hot-lead reminders stop
    }
    return { leadId: pick?.lead_id ?? null, phone: digits }
  }, [])

  // Decline here only: Colin's cell keeps ringing, then voicemail, exactly as before the app existed.
  const decline = useCallback(() => {
    const call = incomingRef.current
    if (!call) return
    incomingRef.current = null
    lookupRef.current = null
    setIncoming(null)
    noteInbound(call.parameters.From ?? '', 'declined', call.customParameters.get('line') ?? null)
    call.reject()
  }, [])

  // Quiet (Colin 2026-11-29: "if Tyler can't answer at that moment because on the other line it stops ringing"): the
  // ringing stops on this phone and the screen clears. The call is IGNORED, never rejected: a reject ends the seller's
  // call, an ignore leaves them ringing on to the assistant. The tries that follow in the same ring stay silent too.
  const quiet = useCallback(() => {
    const call = incomingRef.current
    if (!call) return
    const from = call.parameters.From ?? ''
    const line = call.customParameters.get('line') ?? null
    const lookup = lookupRef.current ?? Promise.resolve([] as PhoneMatch[])
    incomingRef.current = null
    lookupRef.current = null
    quietRef.current = { digits: callerDigits(from), until: Date.now() + QUIET_MS }
    setIncoming(null)
    call.ignore()
    noteInbound(from, 'quieted', line)
    const audio = (deviceRef.current as unknown as { audio?: { incoming?: (on: boolean) => unknown } } | null)?.audio
    try { audio?.incoming?.(false) } catch { /* a softphone without the switch: the tries are still ignored */ }
    setTimeout(() => { try { audio?.incoming?.(true) } catch { /* same */ } }, QUIET_MS)
    setQuieted({ from, line, leadId: null, label: fmtPhone(from) || 'Withheld number', at: Date.now() })
    void lookup.then((m) => {
      const pick = pickInbound(m)
      if (pick) setQuieted((q) => (q && q.from === from ? { ...q, leadId: pick.lead_id, label: inboundLabel(from, m) } : q))
    }).catch(() => undefined)
  }, [])
  const clearQuieted = useCallback(() => setQuieted(null), [])

  // An app that is open and registered for calls says so once a minute (0339): when a seller's call is missed, the
  // ring log can tell "the app was not open" from "it rang and nobody answered".
  useEffect(() => {
    if (!ready) return
    const beat = () => { try { void supabase.rpc('softphone_beat').then(() => undefined, () => undefined) } catch { /* not signed in here */ } }
    beat()
    const t = setInterval(beat, 60_000)
    return () => clearInterval(t)
  }, [ready])

  const hangUp = useCallback(() => {
    if (groupRef.current) { groupRef.current.hangUp(); return }     // a three-line round: the call she is on, or all of them
    callRef.current?.disconnect()
    if (!callRef.current) finish('ended', null)
  }, [finish])

  const toggleMute = useCallback(() => {
    const c = callRef.current
    if (!c) return
    const next = !c.isMuted()
    c.mute(next)
    setActive((a) => (a ? { ...a, muted: next } : a))
  }, [])

  const dismiss = useCallback(() => setActive((a) => (a && (a.status === 'ended' || a.status === 'error') ? null : a)), [])

  // 0282: Colin joins the live call; the phone server moves it into a conference and dials his phone
  const addColin = useCallback(async (): Promise<string | null> => {
    const c = callRef.current
    const sid = (c?.parameters as Record<string, string> | undefined)?.CallSid
    const leadId = active?.leadId ?? null
    if (!c || !sid || !leadId || active?.inbound) return 'Only a call you placed from a card can add Colin.'
    const r = await supabase.functions.invoke('call-add', { body: { callSid: sid, leadId } })
    const d = (r.data ?? {}) as { ok?: boolean; error?: string }
    if (r.error || !d.ok) return d.error ?? r.error?.message ?? 'Colin could not be added.'
    return null
  }, [active])

  // 0319: one tap at the beep; the phone server speaks the message to their voicemail and ends this call
  const dropVoicemail = useCallback(async (): Promise<string | null> => {
    const c = callRef.current
    const sid = (c?.parameters as Record<string, string> | undefined)?.CallSid
    const leadId = active?.leadId ?? null
    if (!c || !sid || !leadId || active?.inbound) return 'Only a call you placed from a card.'
    const r = await supabase.functions.invoke('call-voicemail', { body: { callSid: sid, leadId, phone: active?.to ?? '' } })
    const d = (r.data ?? {}) as { ok?: boolean; error?: string }
    if (r.error || !d.ok) return d.error ?? r.error?.message ?? 'The message could not be left.'
    setActive((a) => (a ? { ...a, vmLeft: true } : a))
    return null
  }, [active])

  useEffect(() => () => { deviceRef.current?.destroy(); sideDevs.current.forEach((d) => { try { d.destroy() } catch { /* gone */ } }) }, [])

  // The test call to the assistant (2026-11-07): the same softphone, To "assistant", no card, no authorization gate; the
  // phone system puts the assistant on the line at once as a test, so the browser's speaker and microphone are the call.
  const testAssistant = useCallback(async (mode: 'known' | 'unknown' | 'spanish') => {
    setActive({ status: 'connecting', to: 'assistant', label: `Assistant test (${mode === 'known' ? 'known seller' : mode === 'spanish' ? 'Spanish-speaking seller' : 'unknown number'})`, leadId: null,
      startedAt: null, muted: false, error: null, answered: false, inbound: false, line: null })
    try {
      const dev = await device()
      const mic = await navigator.mediaDevices.getUserMedia({ audio: true })
      mic.getTracks().forEach((t) => t.stop())
      const call = await dev.connect({ params: { To: 'assistant', mode } })
      callRef.current = call
      call.on('accept', () => { answeredRef.current = true; setActive((a) => (a ? { ...a, status: 'in_call', startedAt: Date.now() } : a)) })
      const mine = () => callRef.current === call
      call.on('disconnect', () => { if (mine()) finish('ended', null) })
      call.on('cancel', () => { if (mine()) finish('ended', null) })
      call.on('error', (e: { message?: string }) => { if (mine()) finish('error', e?.message ?? 'Call failed') })
    } catch (e) {
      finish('error', errorText(e))
    }
  }, [device, finish])

  const value = useMemo<DialerApi>(() => ({ active, incoming, quiet, quieted, clearQuieted, supported, ready, start, startLines, lineResults, takeLineResults, accept, decline, hangUp, toggleMute, dismiss, testAssistant, addColin, dropVoicemail }),
    [active, incoming, quiet, quieted, clearQuieted, supported, ready, start, startLines, lineResults, takeLineResults, accept, decline, hangUp, toggleMute, dismiss, testAssistant, addColin, dropVoicemail])
  return <Ctx.Provider value={value}>{children}</Ctx.Provider>
}

const NO_DIALER: DialerApi = {
  active: null, incoming: null, quiet: () => undefined, quieted: null, clearQuieted: () => undefined, supported: false, ready: false, start: async () => undefined, accept: async () => null,
  startLines: async () => undefined, lineResults: [], takeLineResults: () => [],
  decline: () => undefined, hangUp: () => undefined, toggleMute: () => undefined, dismiss: () => undefined, testAssistant: async () => undefined,
  addColin: async () => 'The dialer is not available here.',
  dropVoicemail: async () => 'The dialer is not available here.',
}

/** Outside DialerProvider (tests, previews) the dialer is simply unavailable: buttons render disabled. */
export function useDialer(): DialerApi {
  return useContext(Ctx) ?? NO_DIALER
}

export function fmtDuration(ms: number): string {
  const s = Math.max(0, Math.floor(ms / 1000))
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`
}
