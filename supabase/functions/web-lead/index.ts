// The seller site's form posts here (0364). Public: no login, checked by Origin, a hidden field, a fill time and five
// forms an hour per connection. The work is in _shared/webLead.ts and the database (web_lead_take).
import { createClient } from 'npm:@supabase/supabase-js@2.56.1'
import { handleWebLead, type Rpc } from '../_shared/webLead.ts'

const sb = createClient(Deno.env.get('SUPABASE_URL') ?? '', Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '', { auth: { persistSession: false } })
const rpc: Rpc = async (fn, args) => {
  const r = await sb.rpc(fn, args)
  return { data: r.data, error: r.error ? { message: r.error.message } : null }
}

Deno.serve((req) => handleWebLead(req, { rpc }))
