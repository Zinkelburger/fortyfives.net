import test from 'node:test'
import assert from 'node:assert/strict'
import {fromPack, spinFor, turnOf, windows} from '../js/deal.mjs'
import {planMotion} from '../js/card_motion.mjs'

test('a card keeps its fan angle but not the shift its pivot adds', () => {
  assert.equal(turnOf('matrix(0.9848, -0.1736, 0.1736, 0.9848, -4.2, 1.1)'), 'matrix(0.9848, -0.1736, 0.1736, 0.9848, 0, 0)')
  assert.equal(turnOf('none'), 'none')
  assert.equal(turnOf(''), 'none')
})

test('a thrown card starts over the pack, at its size', () => {
  const pack = {x: 200, y: 150, w: 45, h: 69}
  const to = {x: 80, y: 300, w: 60, h: 92}
  assert.equal(fromPack(pack, to, 8), 'translate(120px, -150px) rotate(8deg) scale(0.75)')
})

test('throws alternate their spin, and none is flat', () => {
  const spins = [6, 7, 8, 9, 10, 11].map(spinFor)
  for (let i = 1; i < spins.length; i++) assert.notEqual(Math.sign(spins[i]), Math.sign(spins[i - 1]))
  assert.ok(spins.every(s => Math.abs(s) >= 6 && Math.abs(s) <= 10))
})

test("a place is dealt to from its first throw to its last card's landing", () => {
  const w = windows([{key: 'a', at: 600}, {key: 'a', at: 700}, {key: 'b', at: 1200}], 420)
  assert.deepEqual(w.get('a'), {from: 600, to: 1120})
  assert.deepEqual(w.get('b'), {from: 1200, to: 1620})
})

test("the card motion leaves the deal's cards to the deal", () => {
  const card = (value, x, extra = {}) => ({
    value, rect: {x, y: 640, w: 70, h: 107}, transform: '', opacity: 1,
    img: {rect: {x, y: 640, w: 70, h: 107}, src: `/images/cards/${value}.png`, look: {opacity: 1}}, ...extra,
  })
  const table = hand => ({hand, slots: [], seats: {}, winner: null, handPanel: {x: 10, y: 600, w: 370, h: 200},
    table: {x: 10, y: 150, w: 370, h: 250}, stage: null, layout: ''})
  const steps = planMotion(table([card('AH', 20)]), table([card('AH', 20), card('5S', 90, {dealt: true}), card('KD', 160)]))
  assert.deepEqual(steps.filter(s => s.kind === 'enter').map(s => s.value), ['KD'])
})
