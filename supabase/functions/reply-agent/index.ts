// reply-agent : called every minute by pg_cron (supabase/setup/reply_agent_cron.sql).
// Pulls new texts to the reply numbers from Twilio, decides each one (removal / routine line /
// a draft for Colin), and sends routine replies and held approvals that are due. Dry unless
// TWILIO_LIVE_SENDING=1 and every Twilio setting is set; routine replies also need Colin's
// "Auto-answer routine replies" switch, which needs a passing red-team score.
import { createClient } from 'npm:@supabase/supabase-js@2.56.1'
import { runReplyAgent } from '../_shared/replyAgent.ts'
import { claudeDrafter } from '../_shared/drafter.ts'
import { pushAll, runNotifications, type NotifySummary } from '../_shared/notify.ts'
import { runPackageMail } from '../_shared/packages.ts'
import { runOfferPings } from '../_shared/textOffers.ts'
import { runVoicemailRead } from '../_shared/voicemailRead.ts'
import { pmPhoneSender, pmPhoneWhatsApp, runHotAlerts } from '../_shared/hotLeads.ts'
import { runMissedCallAlerts } from '../_shared/missedCalls.ts'
import { runFollowupReminders, runWeeklyDigest } from '../_shared/followupAlerts.ts'
import { runLiveThreadAlerts } from '../_shared/liveThreads.ts'
import { runYesReadyAlerts } from '../_shared/yesReady.ts'
import { runCallNowDings } from '../_shared/callNow.ts'
import { metaWhatsAppSender } from '../_shared/metaWhatsApp.ts'
import { hotPush, notifyDeps, pushToPerson } from '../_shared/notifyDeno.ts'
import { senderEnv, twilioPort, type Rpc } from '../_shared/sending.ts'
import type { RedteamRow } from '../_shared/replyBrain.ts'
import redteam from '../_shared/replyRedteam.generated.json' with { type: 'json' }

Deno.serve(async (req) => {
  const url = Deno.env.get('SUPABASE_URL') ?? ''
  const sb = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '', { auth: { persistSession: false } })
  const rpc: Rpc = async (fn, args) => {
    const r = await sb.rpc(fn, args)
    return { data: r.data, error: r.error ? { message: r.error.message } : null }
  }
  const ok = await rpc('cron_secret_ok', { p_secret: req.headers.get('x-wpie-cron-secret') })
  if (ok.error || ok.data !== true) return new Response('forbidden', { status: 403 })

  const env = senderEnv((n) => Deno.env.get(n), `${url}/functions/v1`)
  const control = await sb.from('campaign_control').select('reply_numbers, redteam_version, agent_last_run_at, test_opener').eq('id', 1).single()
  if (control.error) return Response.json({ error: control.error.message }, { status: 500 })
  const key = Deno.env.get('ANTHROPIC_API_KEY') ?? ''
  try {
    const summary = await runReplyAgent({
      rpc, env, control: control.data,
      twilio: env.twilio ? twilioPort(env.twilio, fetch) : null,
      drafter: key ? claudeDrafter({ apiKey: key, model: Deno.env.get('REPLY_MODEL') ?? undefined,
        effort: Deno.env.get('REPLY_EFFORT') ?? 'low', companyName: Deno.env.get('REPLY_COMPANY_NAME') ?? undefined, fetchFn: fetch }) : null,
      redteamRows: redteam.rows as unknown as RedteamRow[],
    })
    let notified: unknown = null
    try {
      notified = await runNotifications(notifyDeps(sb, rpc))
    } catch (e) {
      notified = { error: String(e).slice(0, 200) }
    }
    // Hot alerts also go by email to every member with an alert email on file (Settings page, migration 0028).
    const deps = notifyDeps(sb, rpc)
    const hotEmail = deps.email ? { send: deps.email, recipients: async () => {
      const r = await rpc('alert_email_recipients', {})
      return Array.isArray(r.data) ? (r.data as { person: string; email: string }[]) : []
    } } : null
    const hot = await runHotAlerts({ rpc, send: pmPhoneSender((n) => Deno.env.get(n), fetch), push: hotPush(sb), email: hotEmail, tell: deps.tell,
      appUrl: Deno.env.get('NOTIFY_APP_URL') || 'https://deals.junkcarsmequon.com' }).catch((e) => ({ error: String(e).slice(0, 200) }))
    // packages (migration 0085): the email to Colin with everything, and the "number ready" push for the callback
    const packages = await runPackageMail(deps, rpc, async (m, leadId) => {
      const s: NotifySummary = { drafts: 0, reminders: 0, tasks: 0, pushes_ok: 0, pushes_failed: 0, emails: 0, email_errors: [] }
      await pushAll(deps, m, s, { lead: leadId })
    }).catch((e) => ({ error: String(e).slice(0, 200) }))
    // offers by text (migration 0223): a number waiting for Colin's OK, and a seller's yes waiting for the written offer
    const offers = await runOfferPings(deps, rpc).catch((e) => ({ error: String(e).slice(0, 200) }))
    // voicemails (migration 0118): who gets a call back, and who doesn't (upset, not a seller, a stop, the wrong person)
    const voicemails = await runVoicemailRead(rpc, { apiKey: key, fetchFn: fetch, model: Deno.env.get('VOICEMAIL_MODEL') || undefined })
      .catch((e) => ({ error: String(e).slice(0, 200) }))
    // missed calls (0139/0145): the caller the call-back belongs to gets an email and a WhatsApp, once per call.
    // WhatsApp goes through Meta's Cloud API when META_WHATSAPP_TOKEN is set, else the forwarding app's sandbox route.
    const whatsapp = metaWhatsAppSender((n) => Deno.env.get(n), fetch, rpc) ?? pmPhoneWhatsApp((n) => Deno.env.get(n), fetch)
    const missed = await runMissedCallAlerts({ rpc, email: deps.email, whatsapp, appUrl: Deno.env.get('NOTIFY_APP_URL') || 'https://deals.junkcarsmequon.com' })
      .catch((e) => ({ error: String(e).slice(0, 200) }))
    // a caller's own follow-up reminds them ten minutes before (0170/0171): push to their phones, email to their address
    const reminders = await runFollowupReminders({ rpc, push: pushToPerson(sb), email: deps.email, appUrl: Deno.env.get('NOTIFY_APP_URL') || 'https://deals.junkcarsmequon.com' })
      .catch((e) => ({ error: String(e).slice(0, 200) }))
    // a seller texting back and forth right now: the card's caller is told, once an hour per card (0246)
    const live = await runLiveThreadAlerts({ rpc, push: pushToPerson(sb), email: deps.email, appUrl: Deno.env.get('NOTIFY_APP_URL') || 'https://deals.junkcarsmequon.com' })
      .catch((e) => ({ error: String(e).slice(0, 200) }))
    // a said-yes card whose prices or story just landed: its caller is told it is ready to call (0269)
    const yesReady = await runYesReadyAlerts({ rpc, push: pushToPerson(sb), email: deps.email, appUrl: Deno.env.get('NOTIFY_APP_URL') || 'https://deals.junkcarsmequon.com' })
      .catch((e) => ({ error: String(e).slice(0, 200) }))
    // a seller who wrote back interested dings their caller until the caller dials (0342)
    const callNow = await runCallNowDings({ rpc, push: pushToPerson(sb), email: deps.email, appUrl: Deno.env.get('NOTIFY_APP_URL') || 'https://deals.junkcarsmequon.com' })
      .catch((e) => ({ error: String(e).slice(0, 200) }))
    // a rested card wakes on its own when its day comes (0186): the lists already treat it as awake, this tidies the row
    const woke = await rpc('wake_rested', { p_now: new Date().toISOString() }).then((r) => (r.error ? { error: r.error.message.slice(0, 200) } : Number(r.data ?? 0)))
    if (typeof woke === 'number' && woke > 0) console.log(`wake_rested: ${woke} card(s) back`)
    // Monday 8 AM Central: each caller's week in one push and one email (0187)
    const digest = await runWeeklyDigest({ rpc, push: pushToPerson(sb), email: deps.email, appUrl: Deno.env.get('NOTIFY_APP_URL') || 'https://deals.junkcarsmequon.com' })
      .catch((e) => ({ error: String(e).slice(0, 200) }))
    await rpc('note_agent_run', { p_summary: { ...summary, notified, hot_alerts: hot, packages, offers, voicemails, missed_calls: missed, reminders, live_threads: live, yes_ready: yesReady, call_now: callNow, woke, digest, drafter: key ? 'claude' : 'none (ANTHROPIC_API_KEY not set)' } })
    return Response.json({ ...summary, notified, hot_alerts: hot, packages, offers, voicemails, missed_calls: missed, reminders, live_threads: live, yes_ready: yesReady, call_now: callNow, woke, digest })
  } catch (e) {
    await rpc('note_agent_run', { p_summary: { error: String(e instanceof Error ? e.message : e).slice(0, 300) } })
    return Response.json({ error: String(e) }, { status: 500 })
  }
})
