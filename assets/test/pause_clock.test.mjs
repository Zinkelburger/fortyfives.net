import test from 'node:test'
import assert from 'node:assert/strict'
import {PauseClock, clockText} from '../js/pause_clock.mjs'

test('the time left reads m:ss, rounded up to the second', () => {
  assert.equal(clockText(30 * 60 * 1000), '30:00')
  assert.equal(clockText(29 * 60 * 1000 + 59001), '30:00')
  assert.equal(clockText(29 * 60 * 1000 + 59000), '29:59')
  assert.equal(clockText(61000), '1:01')
  assert.equal(clockText(9000), '0:09')
  assert.equal(clockText(1), '0:01')
})

test('a missing or late reading reads 0:00', () => {
  for (const left of [0, -500, NaN, undefined]) assert.equal(clockText(left), '0:00')
})

function fixture(t, msLeft) {
  let now = 1_000_000
  t.mock.method(Date, 'now', () => now)
  const timers = []
  t.mock.method(globalThis, 'setInterval', fn => { timers.push(fn); return timers.length })
  t.mock.method(globalThis, 'clearInterval', () => {})
  const el = {dataset: {msLeft: String(msLeft)}, textContent: ''}
  const hook = {...PauseClock, el}
  hook.mounted()
  return {hook, el, advance(ms) { now += ms; timers.at(-1)() }}
}

test('the clock counts down from the server reading', t => {
  const f = fixture(t, 90_000)
  assert.equal(f.el.textContent, '1:30')
  f.advance(1000)
  assert.equal(f.el.textContent, '1:29')
})

test('a patch that puts the stale reading back is redrawn, not restarted', t => {
  const f = fixture(t, 90_000)
  f.advance(5000)
  f.el.textContent = '1:30' // LiveView re-rendered the server's text
  f.hook.updated()
  assert.equal(f.el.textContent, '1:25')
  // A new reading re-anchors the count.
  f.el.dataset.msLeft = '60000'
  f.hook.updated()
  assert.equal(f.el.textContent, '1:00')
})
