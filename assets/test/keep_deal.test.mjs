import test from 'node:test'
import assert from 'node:assert/strict'
import {dealTimes, duration, KeepDeal, TIMING} from '../js/keep_deal.mjs'

const t = {discard: 300, close: 200, card: 300, stagger: 100, seat: 250}

test('a seat is dealt card after card, then the next seat after a pause', () => {
  // The rules page's hand: Opponent 2 keeps 3, you 2, Opponent 1 1, Partner 2.
  assert.deepEqual(dealTimes([2, 3, 4, 3], t), [
    [0, 100],
    [350, 450, 550],
    [800, 900, 1000, 1100],
    [1350, 1450, 1550],
  ])
})

test('a seat dealt nothing takes no time but the pause', () => {
  assert.deepEqual(dealTimes([0, 1], t), [[], [250]])
})

test('the deal ends when the last card lands', () => {
  assert.equal(duration(dealTimes([2, 3, 4, 3], t), t), 300 + 100 + 1550 + 300)
  assert.ok(duration(dealTimes([2, 3, 4, 3])) > TIMING.discard)
})

// The hook on the keep exercise, its table watched by a stand-in observer.
function keep(t, stage) {
  t.mock.timers.enable({apis: ['setTimeout']})
  const observers = []
  globalThis.window = {matchMedia: () => ({matches: false})}
  globalThis.IntersectionObserver = class {
    constructor(seen) { this.seen = seen; this.watching = true; observers.push(this) }
    observe(el) { this.el = el }
    disconnect() { this.watching = false }
  }
  t.after(() => { delete globalThis.window; delete globalThis.IntersectionObserver })
  const table = {}
  const pushed = []
  const hook = {
    ...KeepDeal,
    el: {dataset: {stage}, querySelector: selector => selector === '.play-table' ? table : null},
    pushEvent: (name, payload) => pushed.push([name, payload]),
  }
  return {hook, table, pushed, observers}
}

test('the kitty is asked for once its table has stayed in view a moment', t => {
  const {hook, table, pushed, observers} = keep(t, 'pickup')
  hook.mounted()
  assert.equal(observers[0].el, table)
  t.mock.timers.tick(TIMING.pause * 2)
  assert.deepEqual(pushed, [], 'not before the reader has it in view')

  // The page moving past it does not count.
  observers[0].seen([{isIntersecting: true}])
  t.mock.timers.tick(TIMING.pause - 1)
  observers[0].seen([{isIntersecting: false}])
  t.mock.timers.tick(TIMING.pause)
  assert.deepEqual(pushed, [])

  observers[0].seen([{isIntersecting: true}])
  t.mock.timers.tick(TIMING.pause)
  assert.deepEqual(pushed, [['play_along', {scene: 'discarding', do: 'pickup'}]])

  // Once it is in the hand, nothing is watched or asked again.
  hook.el.dataset.stage = 'turn'
  hook.updated()
  assert.equal(observers[0].watching, false)
  assert.equal(observers.length, 1)
})

test('a keep opened past the kitty watches nothing', t => {
  const {hook, pushed, observers} = keep(t, 'turn')
  hook.mounted()
  t.mock.timers.tick(TIMING.pause * 2)
  assert.deepEqual(observers, [])
  assert.deepEqual(pushed, [])
})
