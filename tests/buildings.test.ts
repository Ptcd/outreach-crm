import { describe, expect, it } from 'vitest'
import { factsLine, STATUS } from '@/pages/Buildings'

// Buildings (0334): the facts line prints only what is on record, never a blank label.
describe('a building\'s facts line', () => {
  it('reads everything that is on record', () => {
    expect(factsLine({ kind: 'industrial', use_name: null, units: null, building_sqft: 63170, year_built: 1958, value: 517800 }))
      .toBe('Industrial · 63,170 sq ft · built 1958 · on record at $517,800')
  })
  it('names the use and the units when the record has them', () => {
    expect(factsLine({ kind: 'apartments', use_name: null, units: 24, building_sqft: null, year_built: null, value: 1060000 }))
      .toBe('Apartments · 24 units · on record at $1,060,000')
    expect(factsLine({ kind: 'commercial', use_name: 'restaurant or bar', units: null, building_sqft: null, year_built: null, value: null }))
      .toBe('Commercial (restaurant or bar)')
  })
  it('has the six places a building can stand', () => {
    expect(Object.keys(STATUS)).toEqual(['new', 'calling', 'talking', 'offer', 'passed', 'bought'])
  })
})
