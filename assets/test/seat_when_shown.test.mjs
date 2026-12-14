import test from 'node:test'
import assert from 'node:assert/strict'
import {onScreen, createSeatWhenShown} from '../js/seat_when_shown.mjs'

// A document in the given state, and a hook on it as LiveView would run it.
function page(state) {
  const listeners = new Set()
  const doc = {
    visibilityState: state,
    addEventListener: (name, fn) => { if (name === 'visibilitychange') listeners.add(fn) },
    removeEventListener: (name, fn) => { if (name === 'visibilitychange') listeners.delete(fn) },
  }
  const pushed = []
  const hook = Object.create(createSeatWhenShown(doc))
  hook.pushEvent = (name, payload) => { pushed.push([name, payload]) }
  return {
    doc, hook, pushed, listeners,
    turn(to) { doc.visibilityState = to; [...listeners].forEach(fn => fn()) },
  }
}

test('only a page that says it is visible is on a screen', () => {
  assert.equal(onScreen({visibilityState: 'visible'}), true)
  assert.equal(onScreen({visibilityState: 'hidden'}), false)
  // A page the browser loads ahead of a tap, in browsers that named it.
  assert.equal(onScreen({visibilityState: 'prerender'}), false)
  // A browser that does not say.
  assert.equal(onScreen({}), false)
  assert.equal(onScreen(null), false)
})

test('a page that is never shown never asks for its seat', () => {
  const {hook, pushed, turn} = page('hidden')
  hook.mounted()
  hook.reconnected()
  turn('hidden')
  assert.deepEqual(pushed, [])
})

test('a hidden page asks for its seat the moment it is shown', () => {
  const {hook, pushed, turn} = page('hidden')
  hook.mounted()
  assert.deepEqual(pushed, [])
  turn('visible')
  assert.deepEqual(pushed, [['on_screen', {}]])
})

test('a page already on a screen asks at once', () => {
  const {hook, pushed} = page('visible')
  hook.mounted()
  assert.deepEqual(pushed, [['on_screen', {}]])
})

test('a page shown while its connection was down asks again when it is back', () => {
  const {doc, hook, pushed} = page('hidden')
  hook.mounted()
  doc.visibilityState = 'visible'
  hook.reconnected()
  assert.deepEqual(pushed, [['on_screen', {}]])
})

test('a push that throws is dropped', () => {
  const {hook, turn} = page('hidden')
  hook.mounted()
  hook.pushEvent = () => { throw new Error('not connected') }
  assert.doesNotThrow(() => turn('visible'))
})

test('a hook that is gone stops listening', () => {
  const {hook, pushed, turn, listeners} = page('hidden')
  hook.mounted()
  hook.destroyed()
  assert.equal(listeners.size, 0)
  turn('visible')
  assert.deepEqual(pushed, [])
})
