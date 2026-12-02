import test from 'node:test'
import assert from 'node:assert/strict'
import {BLOCKS, countSteps, enterFrames, figure, planPhase} from '../js/phase_motion.mjs'
import {RIFFLE, riffleFrames} from '../js/shuffle.mjs'

const parts = (shown, hidden = []) =>
  new Map([...shown.map(id => [id, {shown: true}]), ...hidden.map(id => [id, {shown: false}])])

test('the last trick: the seats, trick and hand go and the sheet comes', () => {
  const plan = planPhase(parts(['seat-row', 'table', 'player-hand'], ['phase-heading']),
    parts(['phase-heading', 'scoring-panel']))
  assert.deepEqual(plan.leaving, ['seat-row', 'table', 'player-hand'])
  assert.deepEqual(plan.entering, ['phase-heading', 'scoring-panel'])
})

test('from bid to keep only the bid keys and the trick change; the seats and hand stay', () => {
  const plan = planPhase(parts(['seat-row', 'bidding-panel', 'player-hand'], ['phase-heading']),
    parts(['seat-row', 'table', 'player-hand'], ['phase-heading']))
  assert.deepEqual(plan, {leaving: ['bidding-panel'], entering: ['table']})
})

test('nothing moves when the phase does not change', () => {
  const same = parts(['seat-row', 'table', 'player-hand'])
  assert.deepEqual(planPhase(same, same), {leaving: [], entering: []})
})

test('a part that was hidden comes in when it shows; one hidden when it went does not leave', () => {
  assert.deepEqual(planPhase(parts([], ['phase-heading']), parts(['phase-heading'])).entering, ['phase-heading'])
  assert.deepEqual(planPhase(parts([], ['phase-heading']), parts([])).leaving, [])
  // The hand's results heading hides (for screen readers) when the bidding starts.
  assert.deepEqual(planPhase(parts(['phase-heading']), parts([], ['phase-heading'])).leaving, ['phase-heading'])
})

test('every part has an id the template gives it', () => {
  assert.deepEqual(BLOCKS, ['phase-heading', 'seat-row', 'bidding-panel', 'table', 'player-hand', 'scoring-panel'])
})

test('parts that hold moving cards only fade; reduced motion only fades', () => {
  for (const id of ['table', 'player-hand']) assert.deepEqual(enterFrames(id, false), [{opacity: 0.01}, {opacity: 1}])
  for (const id of BLOCKS) assert.deepEqual(enterFrames(id, true), [{opacity: 0.01}, {opacity: 1}])
  assert.match(enterFrames('scoring-panel', false)[0].transform, /translateY/)
})

test('totals count up in fives, and down for a set', () => {
  assert.deepEqual(countSteps(0, 30), [5, 10, 15, 20, 25, 30])
  assert.deepEqual(countSteps(35, 15), [30, 25, 20, 15])
  assert.deepEqual(countSteps(-20, 5), [-15, -10, -5, 0, 5])
  assert.deepEqual(countSteps(10, 10), [])
  assert.deepEqual(countSteps(null, 10), [])
  assert.deepEqual(countSteps(0, 12), [5, 10, 12])
})

test('figures read the sheet as written, with its minus sign', () => {
  assert.equal(figure(' 35 '), 35)
  assert.equal(figure('−20'), -20)
  assert.equal(figure('+15'), 15)
  assert.equal(figure('—'), null)
})

test('the riffle: every card starts and ends in the squared pack, in time order', () => {
  for (let i = 0; i < RIFFLE.cards; i++) {
    const frames = riffleFrames(i)
    const offsets = frames.map(f => f.offset)
    assert.deepEqual(offsets, [...offsets].sort((a, b) => a - b), `card ${i}`)
    assert.ok(offsets.at(-1) === 1 && offsets[0] === 0)
    assert.equal(frames[0].transform, frames.at(-1).transform)
    assert.ok(offsets[4] < RIFFLE.square, `card ${i} is down before the pack is squared`)
  }
  // The halves go opposite ways, alternating, so falling in order interleaves them.
  assert.match(riffleFrames(0)[1].transform, /translate\(-/)
  assert.match(riffleFrames(1)[1].transform, /translate\(74/)
})
