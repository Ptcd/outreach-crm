import { useMemo, useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { Empty, ErrorNote } from '@/components/ui/form'
import { supabase } from '@/lib/supabaseClient'
import { cn } from '@/lib/utils'

// Buildings (0334; Colin 2026-11-29: "wpie should start also allowing commercial and industrial buildings ... let's
// stick close to home ... I need to be close to operate those"). Troubled commercial, industrial and apartment
// buildings in his seven counties, worst trouble first. It is a list of its own, not cards: nothing here is texted,
// dealt to a caller, traced by an agent or priced by a formula. The laptop writes the facts each night
// (wpie.commercial.select); Colin writes where each one stands. Only an owner login reads this page.

type Phone = { name: string | null; number: string; type: string | null }
type Person = { name: string; role: string | null }
export type Building = {
  id: string; county: string | null; municipality: string | null; address: string | null; zip: string | null; parcel_id: string | null
  kind: 'industrial' | 'commercial' | 'apartments'; use_name: string | null; units: number | null; building_sqft: number | null
  year_built: number | null; value: number | null; last_sale_date: string | null; last_sale_price: number | null
  score: number; trouble_line: string | null; caution: string | null
  owner_name: string | null; owner_type: string | null; owner_mailing: string | null; owner_out_of_state: boolean
  people: Person[]; phones: Phone[]; status: string; status_at: string | null; notes: string | null; next_on: string | null
}

export const STATUS: Record<string, string> = { new: 'Not called', calling: 'Calling', talking: 'Talking', offer: 'Offer out', passed: 'Passed', bought: 'Bought' }
const KIND: Record<string, string> = { industrial: 'Industrial', commercial: 'Commercial', apartments: 'Apartments' }
const money = (v: number | null) => (v == null ? null : '$' + Math.round(v).toLocaleString('en-US'))
const phoneText = (n: string) => { const d = n.replace(/\D/g, '').slice(-10); return d.length === 10 ? `${d.slice(0, 3)}-${d.slice(3, 6)}-${d.slice(6)}` : n }

// the facts line under the address: only what is on record, never a blank label
export function factsLine(b: Pick<Building, 'kind' | 'use_name' | 'units' | 'building_sqft' | 'year_built' | 'value'>): string {
  return [KIND[b.kind] + (b.use_name ? ` (${b.use_name})` : ''), b.units ? `${b.units} units` : null,
    b.building_sqft ? `${Math.round(b.building_sqft).toLocaleString('en-US')} sq ft` : null, b.year_built ? `built ${b.year_built}` : null,
    b.value ? `on record at ${money(b.value)}` : null].filter(Boolean).join(' · ')
}

function Row({ b }: { b: Building }) {
  const qc = useQueryClient()
  const [notes, setNotes] = useState(b.notes ?? '')
  const save = useMutation({
    mutationFn: async (patch: Partial<Pick<Building, 'status' | 'notes' | 'next_on'>>) => {
      const r = await supabase.from('buildings').update(patch).eq('id', b.id); if (r.error) throw r.error
    },
    onSuccess: () => qc.invalidateQueries({ queryKey: ['buildings'] }),
  })
  return (
    <li className="rounded-lg border bg-card p-3 space-y-2">
      <div className="flex flex-wrap items-start justify-between gap-2">
        <div className="min-w-0">
          <p className="font-semibold">{b.address ?? 'No address on record'}</p>
          <p className="text-sm text-muted-foreground">{[b.municipality, b.county ? `${b.county} County` : null, b.zip].filter(Boolean).join(', ')}</p>
        </div>
        <label className="text-xs text-muted-foreground">
          <span className="sr-only">Where it stands</span>
          <select id={`status-${b.id}`} className="h-10 rounded-md border bg-background px-2 text-sm text-foreground" value={b.status}
            onChange={(e) => save.mutate({ status: e.target.value })}>
            {Object.entries(STATUS).map(([k, v]) => <option key={k} value={k}>{v}</option>)}
          </select>
        </label>
      </div>
      <p className="text-sm">{factsLine(b)}</p>
      {b.trouble_line && <p className="text-sm font-medium text-red-700 dark:text-red-300">{b.trouble_line}</p>}
      {b.caution && <p className="rounded bg-amber-100 px-2 py-1 text-sm text-amber-900 dark:bg-amber-950/40 dark:text-amber-200">{b.caution}</p>}
      <div className="text-sm">
        <p><span className="text-muted-foreground">Owner: </span>{b.owner_name ?? 'not on record'}{b.owner_type ? ` (${b.owner_type})` : ''}{b.owner_out_of_state ? ', out of state' : ''}</p>
        {b.owner_mailing && <p className="text-muted-foreground">{b.owner_mailing}</p>}
        {b.people.length > 0 && <p><span className="text-muted-foreground">People: </span>{b.people.map((p) => p.name + (p.role ? ` (${p.role})` : '')).join(', ')}</p>}
        {b.phones.length > 0
          ? <p className="flex flex-wrap gap-x-3 gap-y-1"><span className="text-muted-foreground">Phones:</span>{b.phones.map((p) => (
              <a key={p.number} href={`tel:${p.number.replace(/\D/g, '').slice(-10)}`} className="underline underline-offset-2">{phoneText(p.number)}{p.name ? ` ${p.name}` : ''}</a>))}</p>
          : <p className="text-muted-foreground">No phone on record yet.</p>}
        {b.last_sale_date && <p className="text-muted-foreground">Last sold {b.last_sale_date}{b.last_sale_price ? ` for ${money(b.last_sale_price)}` : ''}</p>}
      </div>
      <div className="flex flex-wrap items-end gap-2">
        <label className="min-w-0 flex-1 text-xs text-muted-foreground">Notes
          <textarea id={`notes-${b.id}`} className="mt-1 block w-full rounded-md border bg-background p-2 text-sm text-foreground" rows={2} value={notes}
            onChange={(e) => setNotes(e.target.value)} onBlur={() => { if (notes !== (b.notes ?? '')) save.mutate({ notes }) }} />
        </label>
        <label className="text-xs text-muted-foreground">Next call
          <input id={`next-${b.id}`} type="date" className="mt-1 block h-10 rounded-md border bg-background px-2 text-sm text-foreground" value={b.next_on ?? ''}
            onChange={(e) => save.mutate({ next_on: e.target.value || null })} />
        </label>
      </div>
      <ErrorNote error={save.error} />
    </li>
  )
}

export default function Buildings() {
  const q = useQuery({ queryKey: ['buildings'], queryFn: async () => {
    const r = await supabase.from('buildings').select('*').eq('on_list', true).order('score', { ascending: false }).order('value', { ascending: false }).limit(1000)
    if (r.error) throw r.error; return r.data as Building[] } })
  const [county, setCounty] = useState(''); const [kind, setKind] = useState(''); const [status, setStatus] = useState('open'); const [find, setFind] = useState('')
  const all = q.data ?? []
  const counties = useMemo(() => [...new Set(all.map((b) => b.county).filter(Boolean) as string[])].sort(), [all])
  const shown = all.filter((b) => (!county || b.county === county) && (!kind || b.kind === kind)
    && (status === 'all' || (status === 'open' ? !['passed', 'bought'].includes(b.status) : b.status === status))
    && (!find || [b.address, b.municipality, b.owner_name, b.trouble_line].some((t) => (t ?? '').toLowerCase().includes(find.toLowerCase()))))
  const sel = 'h-10 rounded-md border bg-background px-2 text-sm'
  return (
    <div className="space-y-4">
      <h1 className="text-2xl font-bold tracking-tight">Buildings</h1>
      <p className="text-sm text-muted-foreground">
        Commercial, industrial and apartment buildings near home with real trouble on record, worst first. These are yours to call: nothing here is texted,
        given to a caller or priced by a formula. The list refreshes each night; your notes and where each one stands are kept.
      </p>
      <ErrorNote error={q.error} />
      {q.isLoading && <p className="text-sm text-muted-foreground">Reading the list...</p>}
      {q.data && (
        <>
          <p className="text-sm">{all.length} on the list: {Object.entries(STATUS).map(([k, v]) => `${all.filter((b) => b.status === k).length} ${v.toLowerCase()}`).join(', ')}.</p>
          <div className="flex flex-wrap gap-2">
            <select id="buildings-county" aria-label="County" className={sel} value={county} onChange={(e) => setCounty(e.target.value)}>
              <option value="">Every county</option>{counties.map((c) => <option key={c} value={c}>{c}</option>)}
            </select>
            <select id="buildings-kind" aria-label="Kind of building" className={sel} value={kind} onChange={(e) => setKind(e.target.value)}>
              <option value="">Every kind</option>{Object.entries(KIND).map(([k, v]) => <option key={k} value={k}>{v}</option>)}
            </select>
            <select id="buildings-status" aria-label="Where it stands" className={sel} value={status} onChange={(e) => setStatus(e.target.value)}>
              <option value="open">Still open</option><option value="all">Everything</option>{Object.entries(STATUS).map(([k, v]) => <option key={k} value={k}>{v}</option>)}
            </select>
            <input id="buildings-find" aria-label="Find" placeholder="Street, town or owner" className={cn(sel, 'min-w-0 flex-1')} value={find} onChange={(e) => setFind(e.target.value)} />
          </div>
          {shown.length === 0 ? <Empty>Nothing matches.</Empty> : <ul className="space-y-3">{shown.slice(0, 150).map((b) => <Row key={b.id} b={b} />)}</ul>}
          {shown.length > 150 && <p className="text-sm text-muted-foreground">Showing the first 150 of {shown.length}. Narrow it with the filters.</p>}
        </>
      )}
    </div>
  )
}
