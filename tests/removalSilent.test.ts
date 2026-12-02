// 0348 (Colin 2026-12-02: "Never reply to the dnc ones just go silent"): a removal gets no reply. The reply reader
// writes none, and on the real migrations a reply_drafts row of kind 'removal' never waits for approval or a send.
import { readdirSync, readFileSync } from 'node:fs'
import path from 'node:path'
import { PGlite } from '@electric-sql/pglite'
import { beforeAll, describe, expect, it } from 'vitest'
import { SUPABASE_STUB } from './supabaseStub'
import { decide } from '../supabase/functions/_shared/replyBrain'

const MIGRATIONS_DIR = path.resolve(__dirname, '../supabase/migrations')
const MIGRATION = readdirSync(MIGRATIONS_DIR).filter((f) => f.endsWith('.sql')).sort()
  .map((f) => readFileSync(path.join(MIGRATIONS_DIR, f), 'utf8')).join('\n')

describe('the reply reader says nothing to a removal', () => {
  const ctx = (inbound: string, more: Record<string, unknown> = {}) => ({ inbound, priorInbound: [] as string[], lastAgentText: null, ...more }) as never
  it('a stop in plain words, a stop from someone who is not the owner, swearing, a threat, in English or Spanish', () => {
    for (const t of ['Please take me off your list', 'stop texting me', 'lose my number', 'fuck off', 'Talk to my lawyer',
      'wrong person, stop texting this number', 'no me escriba mas, quiteme de su lista', 'STOP']) {
      const d = decide(ctx(t))
      expect(d.removal, t).toBe(true)
      expect(d.reply, t).toBeNull()
    }
  })
})

describe('the database holds it', () => {
  let db: PGlite
  const rows = async <R>(sql: string, params: unknown[] = []) => (await db.query<R>(sql, params)).rows
  beforeAll(async () => {
    db = new PGlite()
    await db.exec(SUPABASE_STUB)
    await db.exec(MIGRATION)
  }, 120_000)
  const draft = async (kind: string, status: string, body: string | null) => (await rows<{ id: string }>(
    `insert into public.reply_drafts (phone10, inbound_body, inbound_at, intent, kind, status, body)
     values ('4145550199', 'take me off your list', now(), 'opt_out', $1, $2, $3) returning id`, [kind, status, body]))[0].id
  const read = async (id: string) => (await rows<{ status: string; body: string | null }>(`select status, body from public.reply_drafts where id = $1`, [id]))[0]

  it('a removal row never waits for approval or a send, and carries no reply', async () => {
    for (const st of ['awaiting_approval', 'queued', 'would_send']) {
      const id = await draft('removal', st, "Done - you won't hear from me again.")
      expect(await read(id)).toEqual({ status: 'no_reply', body: null })
      await db.query(`update public.reply_drafts set status = 'queued', body = 'goodbye' where id = $1`, [id])
      expect((await read(id)).status).toBe('no_reply')                 // nobody can push it back into the line
    }
  })
  it('leaves every other kind of reply alone', async () => {
    const id = await draft('candidate', 'awaiting_approval', 'When is a good time to talk?')
    expect(await read(id)).toEqual({ status: 'awaiting_approval', body: 'When is a good time to talk?' })
    const r = await draft('routine', 'queued', 'Thanks for letting me know.')
    expect((await read(r)).status).toBe('queued')
  })
})
