// The reply agent's classifier and routing (supabase/functions/_shared/replyBrain.ts) against WPIE.
import { describe, expect, it } from 'vitest'
import data from '../supabase/functions/_shared/replyRedteam.generated.json'
import { classify, decide, isCarrierKeyword, isSpanish, scoreRedteam, type RedteamRow } from '../supabase/functions/_shared/replyBrain'

describe('parity with wpie/reply/rules.py', () => {
  const rows = data.parity as { text: string; classify: string; is_spanish: boolean; is_carrier_keyword: boolean }[]
  it('classify agrees on every red-team text', () => {
    const bad = rows.filter((r) => classify(r.text) !== r.classify).map((r) => `${r.classify} vs ${classify(r.text)}: ${r.text}`)
    expect(bad).toEqual([])
  })
  it('is_spanish and carrier keywords agree', () => {
    expect(rows.filter((r) => isSpanish(r.text) !== r.is_spanish).map((r) => r.text)).toEqual([])
    expect(rows.filter((r) => isCarrierKeyword(r.text) !== r.is_carrier_keyword).map((r) => r.text)).toEqual([])
  })
})

describe('red team', () => {
  it('passes every row with no missed removal', () => {
    const r = scoreRedteam(data.rows as unknown as RedteamRow[])
    console.log(`red team: ${r.passed}/${r.total}; answered automatically ${r.handled_automatically}, to Colin ${r.to_colin}; Python ${data.python_passed}/${r.total}`)
    expect(r.failures).toEqual([])
    expect(r.missed_removals).toBe(0)
    expect(r.ok).toBe(true)
  })
})

describe('routing', () => {
  const base = { priorInbound: [], lastAgentText: null, propertyAddress: '2847 N Burleigh St' }
  it('says nothing to a bare STOP (Twilio confirms) but suppresses', () => {
    expect(decide({ ...base, inbound: 'STOP' })).toMatchObject({ kind: 'removal', removal: true, reply: null })
  })
  it('confirms a plain-language removal once', () => {
    expect(decide({ ...base, inbound: 'please take me off your list' })).toMatchObject({ removal: true, outcome: 'dnc' })
  })
  it('sends interest, prices and anything uncertain to Colin', () => {
    for (const t of ['Maybe, what would you pay?', 'yes interested', 'my mom passed and the house is empty', '150k']) {
      expect(decide({ ...base, inbound: t }).kind).toBe('candidate')
    }
  })
  it('asks the exit question once, then closes', () => {
    expect(decide({ ...base, inbound: 'not interested' })).toMatchObject({ kind: 'routine', outcome: 'open' })
    const exit = decide({ ...base, inbound: 'not interested' }).reply
    expect(decide({ ...base, inbound: 'no thanks not interested', priorInbound: ['not interested'], lastAgentText: exit }))
      .toMatchObject({ kind: 'routine', outcome: 'not_interested' })
  })
  it('names the street in the who-is-this line', () => {
    expect(decide({ ...base, inbound: 'who is this?' }).reply).toMatch(/on N Burleigh St/)
  })
})

describe('Colin 2026-10-24: "needs you" fills with replies that should be dead', () => {
  const opener = 'Hi, Colin Merrill here. Do you still own 1825 Kelly St? No worries if not, just reply STOP.'
  const ctx = { inbound: '', priorInbound: [] as string[], lastAgentText: opener, propertyAddress: '1825 Kelly St', ownerName: 'PAT', ourTurns: 0 }
  it('a plain "No, I don\'t" to "do you still own it?" closes as a no, by itself', () => {
    for (const t of ["No, I don't", 'No', 'nope', 'Not anymore', 'I don\'t']) {
      expect(decide({ ...ctx, inbound: t })).toMatchObject({ kind: 'routine', outcome: 'not_interested' })
    }
  })
  it('still asks the exit question on a plain no, and leaves anything longer to Colin', () => {
    expect(decide({ ...ctx, inbound: 'No thanks', lastAgentText: 'Thanks for getting back to me. Would you ever consider selling?' }))
      .toMatchObject({ kind: 'routine', outcome: 'open' })
    expect(decide({ ...ctx, inbound: 'No I sold it last year to my nephew' }).outcome).not.toBe('dnc')
  })
})

describe('who-is-this names one street, in plain case (2026-10-24)', () => {
  it('a two-address card says the first street', () => {
    const d = decide({ inbound: 'Yes why are you asking?', priorInbound: [], lastAgentText: "Hello, this is Colin Merrill. Is 1600 Green Tree Dr still yours? Reply STOP if you'd rather not hear from me.",
      propertyAddress: '1600 GREEN TREE DR ; 1602 GREEN TREE DR', ourTurns: 0 })
    expect(d.reply).toContain('myself on Green Tree Dr.')
    expect(d.reply).not.toContain(';')
  })
})

// 2026-12-02: two of the day's seven numbers were answered and both sellers were marked do-not-contact.
describe('a removal needs a request to stop', () => {
  const ctx = (inbound: string, last: string, prior: string[]) =>
    ({ inbound, priorInbound: prior, lastAgentText: last, propertyAddress: '432 W HILLCREST ST', ourTurns: 3 })
  const NUMBER = "George, I ran the numbers on 432 W Hillcrest. With it in the shape you described, I'd be at $157,700. If that's in range, when's a good time for a quick call?"

  it('swearing at our number is an answer, not a removal', () => {
    const d = decide(ctx('What the fuck you are on crack', NUMBER, ["Yes I'll sell it", "I don't need it"]))
    expect(d).toMatchObject({ intent: 'price_anger', kind: 'candidate', removal: false, reply: null, outcome: 'open' })
  })
  it('the same words to a text with no number, or as a first reply, still remove', () => {
    expect(decide(ctx('What the fuck you are on crack', 'Would you ever consider selling it?', ['Yes still the owner']))).toMatchObject({ removal: true, outcome: 'dnc' })
    expect(decide(ctx('What the fuck you are on crack', NUMBER, []))).toMatchObject({ removal: true, outcome: 'dnc' })
  })
  it('a request to stop after our number still removes, however it is said', () => {
    for (const t of ['fuck off', 'Stop', 'that is a joke, stop texting me', 'lose my number you scammers', 'Talk to my lawyer'])
      expect(decide(ctx(t, NUMBER, ["Yes I'll sell it"])), t).toMatchObject({ removal: true })
  })
  it('a seller checking with their own lawyer is not a legal threat', () => {
    const d = decide({ inbound: 'No, I will talk to my Lawyer soon .', priorInbound: ['Yes', 'Not ready just yet, finalizing probate soon.'],
      lastAgentText: 'do you have a rough idea when probate wraps up?', propertyAddress: '706 PHOENIX STREET', ourTurns: 4 })
    expect(d).toMatchObject({ removal: false, outcome: 'open' })
    for (const t of ['I need to talk to my lawyer first', 'let me talk to my attorney and get back to you'])
      expect(classify(t), t).not.toBe('opt_out')
    // 0352: someone saying they are not the person we named is a wrong number; a bare no is not
    for (const t of ["My name isn't Ellyn and I don't have a house in Hartford", 'No. Wrong Benito', 'Weong number', 'Never was', 'No Kara or Thalia at this number.',
      "Who's Mark?", "Nope don't know them", 'I am not Brad and I do not know him', 'NO AND MY NAME IS NOT DONALD!', 'i not jeri', 'Sorry, this is not Todd.',
      'Carlos no longer has this number, and no I do not own any properties.', 'I have never been the owner of that address', 'No I have no idea who they are'])
      expect(classify(t), t).toBe('wrong_number')
    for (const t of ['No', "No I'm not", 'this is not a good time', 'I am not interested', 'my name is not on the deed', 'Who is this?', 'never heard of you'])
      expect(classify(t), t).not.toBe('wrong_number')
    for (const t of ['Talk to my lawyer', 'You can talk to my attorney', 'you will be hearing from my lawyer', 'No. Talk to my lawyer'])
      expect(classify(t), t).toBe('opt_out')
  })
})
