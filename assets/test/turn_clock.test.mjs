import test from 'node:test'
import assert from 'node:assert/strict'
import {clockView, clockWords, LAST_SECONDS, DRAIN_SECONDS} from '../js/turn_clock.mjs'

test('the edge waits for the last seconds, then drains from full to empty', () => {
  assert.deepEqual(clockView(30000, 30000), {seconds: 30, part: 1, last: false, draining: false})
  assert.equal(clockView(DRAIN_SECONDS * 1000 + 1, 30000).draining, false)
  assert.deepEqual(clockView(DRAIN_SECONDS * 1000, 30000), {seconds: 15, part: 1, last: false, draining: true})
  assert.equal(clockView(7500, 30000).part, 0.5)
  assert.deepEqual(clockView(0, 30000), {seconds: 0, part: 0, last: false, draining: false})
})

test('a turn shorter than the drain drains over all of it', () => {
  assert.deepEqual(clockView(8000, 8000), {seconds: 8, part: 1, last: true, draining: true})
  assert.equal(clockView(4000, 8000).part, 0.5)
})

test('the last seconds are the ones the pill counts', () => {
  assert.equal(clockView(LAST_SECONDS * 1000 + 1, 30000).last, false)
  assert.deepEqual(clockView(LAST_SECONDS * 1000, 30000), {seconds: 10, part: 2 / 3, last: true, draining: true})
  assert.deepEqual(clockView(1, 30000), {seconds: 1, part: 1 / 15000, last: true, draining: true})
})

test('with reduced motion the edge moves once a second', () => {
  assert.equal(clockView(7499, 30000, true).part, 8 / 15)
  assert.equal(clockView(7001, 30000, true).part, 8 / 15)
  assert.equal(clockView(7000, 30000, true).part, 7 / 15)
})

test('a missing or late reading shows nothing', () => {
  for (const left of [NaN, -250, undefined]) {
    assert.deepEqual(clockView(left, 30000), {seconds: 0, part: 0, last: false, draining: false})
  }
})

test('a reading longer than the timeout, or no timeout, cannot overdraw the edge', () => {
  assert.equal(clockView(31000, 30000).part, 1)
  assert.deepEqual(clockView(5000, NaN), {seconds: 5, part: 0, last: true, draining: false})
  assert.equal(clockView(5000, 0).part, 0)
})

test('the pill names what the clock ends in: a bot, or a pause at a table of bots', () => {
  assert.deepEqual(clockWords(10, 'bot'), ['Bot in 10s', 'A bot plays for you in 10 seconds'])
  assert.deepEqual(clockWords(10, undefined), ['Bot in 10s', 'A bot plays for you in 10 seconds'])
  assert.deepEqual(clockWords(7, 'pause'), ['Pauses in 7s', 'The game pauses in 7 seconds'])
})
