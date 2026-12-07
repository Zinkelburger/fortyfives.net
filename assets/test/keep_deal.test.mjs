import test from 'node:test'
import assert from 'node:assert/strict'
import {dealTimes, duration, TIMING} from '../js/keep_deal.mjs'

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
