import test from 'node:test'
import assert from 'node:assert/strict'
import {beats, turnOrder, SPEEDS, speedAfter, stepStart, stepBefore, stepAfter, pausable, STOPPED, TIMING} from '../js/hand_replay.mjs'

// The rules page's example hand, as RulesGuide.replay/0 gives it.
const hand = {
  seats: ['you', 'left', 'top', 'right'],
  dealer: 'top',
  bidder: 'you',
  bids: [{seat: 'right', bid: 15}, {seat: 'you', bid: 20}, {seat: 'left', bid: 0}, {seat: 'top', bid: 0}],
  kept: {you: 2, left: 1, top: 2, right: 3},
  tricks: [
    {plays: ['you', 'left', 'top', 'right'], winner: 'you'},
    {plays: ['you', 'left', 'top', 'right'], winner: 'right'},
    {plays: ['right', 'you', 'left', 'top'], winner: 'right'},
    {plays: ['right', 'you', 'left', 'top'], winner: 'top'},
    {plays: ['top', 'right', 'you', 'left'], winner: 'you'},
  ],
}

test('the turn starts on the dealer\'s left and ends with the dealer', () => {
  assert.deepEqual(turnOrder(hand.seats, 'top'), ['right', 'you', 'left', 'top'])
  assert.deepEqual(turnOrder(hand.seats, 'right'), ['you', 'left', 'top', 'right'])
})

test('the beats go through the five steps in order', () => {
  const steps = beats(hand).map(beat => beat.step)
  assert.deepEqual([...new Set(steps)], [0, 1, 2, 3, 4, 5])
  assert.deepEqual(steps, [...steps].sort((a, b) => a - b))
})

test('the cards add up at every beat: five each to play, and five tricks taken', () => {
  const held = {you: 0, left: 0, top: 0, right: 0, kitty: 0}
  const taken = {}
  let trick = []
  for (const beat of beats(hand)) {
    if (beat.act === 'deal') held[beat.seat] += beat.count
    if (beat.act === 'kitty') { held[beat.seat] += held.kitty; held.kitty = 0 }
    if (beat.act === 'discard') {
      assert.deepEqual(held, {you: 8, left: 5, top: 5, right: 5, kitty: 0})
      for (const seat of hand.seats) held[seat] = beat.kept[seat]
    }
    if (beat.act === 'play') {
      if (trick.length === 0) assert.ok(hand.seats.every(seat => held[seat] === held[beat.seat]))
      assert.ok(held[beat.seat] > 0)
      held[beat.seat] -= 1
      trick.push(beat.seat)
    }
    if (beat.act === 'take') {
      assert.equal(trick.length, 4)
      taken[beat.seat] = (taken[beat.seat] || 0) + 1
      trick = []
    }
    if (beat.act === 'score') assert.deepEqual(held, {you: 0, left: 0, top: 0, right: 0, kitty: 0})
  }
  assert.deepEqual(taken, {you: 2, right: 2, top: 1})
})

test('the first trick is led with five cards in every hand', () => {
  const list = beats(hand)
  const before = list.slice(0, list.findIndex(beat => beat.act === 'play'))
  const dealt = seat => before.filter(b => b.act === 'deal' && b.seat === seat).reduce((n, b) => n + b.count, 0)
  assert.equal(dealt('left'), 5 + (5 - hand.kept.left))
  assert.equal(dealt('kitty'), 3)
})

test('the bids are said in turn, then only the bid that won stays', () => {
  const said = beats(hand).filter(beat => beat.step === 2 && beat.act !== 'begin')
  assert.deepEqual(said.map(beat => [beat.act, beat.seat]),
    [['say', 'right'], ['say', 'you'], ['say', 'left'], ['say', 'top'], ['bid', 'you']])
})

test('the table rests between two steps, and the next step is marked before it moves', () => {
  const list = beats(hand)
  for (const step of [2, 3, 4, 5]) {
    const at = stepStart(list, step)
    assert.deepEqual([list[at].act, list[at].wait], ['begin', TIMING.lead])
    assert.ok(list[at - 1].wait >= TIMING.rest, `step ${step - 1} ends with a rest`)
  }
  assert.equal(list.filter(beat => beat.act === 'begin').length, 5)
})

test('Play holds on Setup before the deal', () => {
  const list = beats(hand)
  assert.deepEqual([list[0].step, list[0].act, list[0].wait], [0, 'begin', TIMING.settle])
  assert.equal(list[1].act, 'gather')
  assert.ok(TIMING.settle <= TIMING.rest)
})

test('Deal, Bid and Keep take six to twelve seconds each, the rest after them included', () => {
  const length = step => beats(hand).filter(b => b.step === step).reduce((ms, b) => ms + b.wait, 0)
  for (const step of [1, 2, 3]) assert.ok(length(step) > 6000 && length(step) < 12000, `step ${step}: ${length(step)}`)
  assert.ok(TIMING.card <= TIMING.seat)
})

test('a step begins at its first beat, and what came before it is the table it starts from', () => {
  const list = beats(hand)
  assert.equal(stepStart(list, 0), 0)
  assert.equal(stepStart(list, 1), 1)
  for (const step of [2, 3, 4, 5]) {
    const at = stepStart(list, step)
    assert.equal(list[at].step, step)
    assert.equal(list[at - 1].step, step - 1)
  }
  assert.equal(list[stepStart(list, 3) + 1].act, 'kitty')
  assert.equal(list[stepStart(list, 4) + 1].act, 'play')
  assert.equal(stepStart(list, 6), list.length)
})

test('the speed button steps through the speeds and comes back round', () => {
  assert.deepEqual(SPEEDS, [1, 1.5, 2])
  assert.equal(speedAfter(1), 1.5)
  assert.equal(speedAfter(1.5), 2)
  assert.equal(speedAfter(2), 1)
})

test('Back and Next stay between Setup and the last step', () => {
  assert.equal(stepBefore(0), 0)
  assert.equal(stepBefore(1), 0)
  assert.equal(stepBefore(4), 3)
  assert.equal(stepAfter(0, 5), 1)
  assert.equal(stepAfter(5, 5), 5)
})

function fakeTimers() {
  const timers = new Map()
  let id = 0
  const clock = {time: 0}
  return {
    clock, timers,
    setTimeout: (fn, ms) => { timers.set(++id, {fn, at: clock.time + ms}); return id },
    clearTimeout: handle => timers.delete(handle),
    now: () => clock.time,
    advance(ms) {
      clock.time += ms
      for (const [handle, timer] of [...timers]) {
        if (timer.at <= clock.time) { timers.delete(handle); timer.fn() }
      }
    },
  }
}

test('a wait runs out', async () => {
  const timers = fakeTimers()
  const clock = pausable(timers)
  let done = false
  const wait = clock.sleep(300).then(() => { done = true })
  timers.advance(299)
  await Promise.resolve()
  assert.equal(done, false)
  timers.advance(1)
  await wait
  assert.equal(done, true)
})

test('Pause holds a wait and Resume lets the rest of it run out', async () => {
  const timers = fakeTimers()
  const clock = pausable(timers)
  let done = false
  const wait = clock.sleep(300).then(() => { done = true })
  timers.advance(100)
  clock.pause()
  timers.advance(5000)
  await Promise.resolve()
  assert.equal(done, false)
  clock.resume()
  timers.advance(199)
  await Promise.resolve()
  assert.equal(done, false)
  timers.advance(1)
  await wait
  assert.equal(done, true)
})

test('a wait begun while paused starts on Resume', async () => {
  const timers = fakeTimers()
  const clock = pausable(timers)
  clock.pause()
  let done = false
  const wait = clock.sleep(50).then(() => { done = true })
  timers.advance(500)
  await Promise.resolve()
  assert.equal(done, false)
  clock.resume()
  timers.advance(50)
  await wait
  assert.equal(done, true)
})

test('a new speed stretches what is left of the wait, paused or not', async () => {
  const timers = fakeTimers()
  const clock = pausable(timers)
  let done = false
  const wait = clock.sleep(1000).then(() => { done = true })
  timers.advance(400)
  clock.rescale(0.5)
  timers.advance(299)
  await Promise.resolve()
  assert.equal(done, false)
  timers.advance(1)
  await wait
  assert.equal(done, true)

  let later = false
  const held = clock.sleep(100).then(() => { later = true })
  clock.pause()
  clock.rescale(2)
  clock.resume()
  timers.advance(199)
  await Promise.resolve()
  assert.equal(later, false)
  timers.advance(1)
  await held
})

test('stop ends the wait under way, paused or not', async () => {
  const timers = fakeTimers()
  const clock = pausable(timers)
  const wait = clock.sleep(300)
  clock.pause()
  clock.stop()
  await assert.rejects(wait, reason => reason === STOPPED)
  assert.equal(timers.timers.size, 0)
  const next = clock.sleep(10)
  timers.advance(10)
  await next
})
