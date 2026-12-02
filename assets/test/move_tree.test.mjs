import test from 'node:test'
import assert from 'node:assert/strict'
import {MoveTree, LONG_PRESS_MS} from '../js/move_tree.mjs'

// The list with one move in it, and what the hook pushes.
function setup() {
  const handlers = {}
  const move = {dataset: {node: '7'}}
  const list = {
    scrollTop: 0, scrollHeight: 100, clientHeight: 50,
    addEventListener(name, fn) { handlers[name] = fn },
    contains: el => el === move,
    querySelector: () => null,
    getBoundingClientRect: () => ({top: 0, bottom: 50}),
  }
  move.closest = () => move
  const pushed = []
  const hook = Object.assign(Object.create(MoveTree), {el: list, pushEvent: (e, p) => pushed.push([e, p])})
  hook.mounted()
  return {handlers, move, pushed}
}

const event = (extra = {}) => {
  const e = {prevented: false, stopped: false, preventDefault() { e.prevented = true }, stopPropagation() { e.stopped = true }, ...extra}
  return e
}

test('a right-click on a move opens its menu where the pointer is', () => {
  const {handlers, move, pushed} = setup()
  const e = event({target: move, clientX: 40.4, clientY: 90})
  handlers.contextmenu(e)
  assert.ok(e.prevented)
  assert.deepEqual(pushed, [['menu', {id: '7', x: '40', y: '90'}]])
})

test('a long press opens the menu, and its tap does not also go to the move', t => {
  t.mock.timers.enable({apis: ['setTimeout']})
  const {handlers, move, pushed} = setup()
  handlers.pointerdown(event({target: move, pointerType: 'touch', clientX: 10, clientY: 10}))
  t.mock.timers.tick(LONG_PRESS_MS - 1)
  assert.equal(pushed.length, 0)
  t.mock.timers.tick(1)
  assert.deepEqual(pushed, [['menu', {id: '7', x: '10', y: '10'}]])

  const click = event({target: move})
  handlers.click(click)
  assert.ok(click.prevented && click.stopped)
  // The next tap is a tap.
  const next = event({target: move})
  handlers.click(next)
  assert.ok(!next.prevented)
})

test('a finger that moves is scrolling, and a mouse press is a click', t => {
  t.mock.timers.enable({apis: ['setTimeout']})
  const {handlers, move, pushed} = setup()
  handlers.pointerdown(event({target: move, pointerType: 'touch', clientX: 10, clientY: 10}))
  handlers.pointermove(event({clientX: 10, clientY: 30}))
  t.mock.timers.tick(LONG_PRESS_MS * 2)
  handlers.pointerdown(event({target: move, pointerType: 'mouse', clientX: 10, clientY: 10}))
  t.mock.timers.tick(LONG_PRESS_MS * 2)
  assert.equal(pushed.length, 0)
})
