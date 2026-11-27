import test from 'node:test'
import assert from 'node:assert/strict'
import {ScoringCountdown} from '../js/scoring_countdown.mjs'

function fixture(t, {seconds = '6', paused = 'false'} = {}) {
  let timer = null
  t.mock.method(globalThis, 'setInterval', fn => { timer = fn; return 1 })
  t.mock.method(globalThis, 'clearInterval', () => { timer = null })
  const el = {dataset: {seconds, paused}, textContent: seconds}
  const hook = {...ScoringCountdown, el}
  hook.mounted()
  return {
    hook, el,
    running: () => timer !== null,
    tick(n = 1) { for (let i = 0; i < n; i++) timer?.() },
    patch(changes = {}) { Object.assign(el.dataset, changes); el.textContent = el.dataset.seconds; hook.updated() },
  }
}

test('counts down once a second and stops at zero', t => {
  const f = fixture(t)
  assert.equal(f.el.textContent, '6')
  f.tick(2)
  assert.equal(f.el.textContent, '4')
  f.tick(10)
  assert.equal(f.el.textContent, '0')
  assert.equal(f.running(), false)
  // A later patch does not start it over.
  f.patch()
  assert.equal(f.el.textContent, '0')
  assert.equal(f.running(), false)
})

test('a patch that puts the server number back keeps the count', t => {
  const f = fixture(t)
  f.tick(3)
  f.patch()
  assert.equal(f.el.textContent, '3')
})

test('a pause holds it at the full time and Resume starts it over', t => {
  const f = fixture(t)
  f.tick(4)
  assert.equal(f.el.textContent, '2')
  f.patch({paused: 'true'})
  assert.equal(f.running(), false)
  assert.equal(f.el.textContent, '6')
  f.patch({paused: 'true'})
  assert.equal(f.el.textContent, '6')
  f.patch({paused: 'false'})
  assert.equal(f.running(), true)
  assert.equal(f.el.textContent, '6')
  f.tick()
  assert.equal(f.el.textContent, '5')
})

test('scores first shown paused wait for Resume', t => {
  const f = fixture(t, {paused: 'true'})
  assert.equal(f.running(), false)
  assert.equal(f.el.textContent, '6')
  f.patch({paused: 'false'})
  f.tick()
  assert.equal(f.el.textContent, '5')
})

test('destroyed stops the count', t => {
  const f = fixture(t)
  f.hook.destroyed()
  assert.equal(f.running(), false)
})
