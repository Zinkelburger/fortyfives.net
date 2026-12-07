import test from 'node:test'
import assert from 'node:assert/strict'
import {PlayReasons} from '../js/play_reasons.mjs'

function row(expanded) {
  const toggle = {expanded, getAttribute: () => String(toggle.expanded)}
  const calls = []
  const el = {querySelector: () => toggle, scrollIntoView: options => calls.push(options)}
  return {hook: {...PlayReasons, el}, toggle, calls}
}

test('opening the row brings its points into view, moving no more than needed', () => {
  const {hook, toggle, calls} = row(false)
  hook.beforeUpdate()
  toggle.expanded = true
  hook.updated()
  assert.deepEqual(calls, [{block: 'nearest'}])
})

test('closing it, or a patch that leaves it as it was, moves nothing', () => {
  const {hook, toggle, calls} = row(true)
  hook.beforeUpdate()
  hook.updated()
  hook.beforeUpdate()
  toggle.expanded = false
  hook.updated()
  hook.beforeUpdate()
  hook.updated()
  assert.deepEqual(calls, [])
})
