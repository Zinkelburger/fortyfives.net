import test from 'node:test'
import assert from 'node:assert/strict'
import {
  TIMING, around, canAnimate, center, dealSource, discardPoint, flipTransform,
  planMotion, seatPoint, travelTransform,
} from '../js/card_motion.mjs'

// A portrait table: seats across the top, the trick below them, the hand at
// the bottom. Boxes are {x, y, w, h} in viewport pixels.
const SEATS = {1: {x: 10, y: 100, w: 100, h: 40}, 2: {x: 145, y: 100, w: 100, h: 40}, 3: {x: 280, y: 100, w: 100, h: 40}}
const TABLE = {x: 10, y: 150, w: 370, h: 250}
const STAGE = {x: 10, y: 90, w: 370, h: 320}
const PANEL = {x: 10, y: 600, w: 370, h: 200}
const look = (opacity = 1) => ({opacity, radius: '5px', background: 'rgb(233, 238, 241)', filter: 'none', shadow: 'none', outline: '', outlineOffset: '0px'})

const handCard = (value, x, extra = {}) => ({
  value, rect: {x, y: 640, w: 70, h: 107}, transform: '', opacity: 1,
  img: {rect: {x, y: 640, w: 70, h: 107}, src: `/images/cards/${value}.png`, look: look()}, ...extra,
})
const slot = (pos, value, extra = {}) => ({
  pos, value, rect: value ? {x: 30 + pos * 80, y: 200, w: 60, h: 92} : null,
  src: value ? `/images/cards/${value}.png` : null, look: value ? look() : null, ...extra,
})
const emptyTrick = () => [0, 1, 2, 3].map(pos => slot(pos, null))
const table = (over = {}) => ({
  hand: [], slots: emptyTrick(), seats: SEATS, winner: null,
  handPanel: PANEL, table: TABLE, stage: STAGE, ...over,
})
const kinds = steps => steps.map(step => `${step.kind}:${step.value}`)

test('geometry: a FLIP puts the resting box over the old one', () => {
  const from = {x: 0, y: 0, w: 100, h: 150}
  const to = {x: 200, y: 100, w: 50, h: 75}
  assert.equal(flipTransform(from, to), 'translate(-175px, -62.5px) scale(2)')
  // A resting transform (a selected card's lift) sits between the two.
  assert.equal(flipTransform(from, to, 'matrix(1, 0, 0, 1, 0, -8)', 1),
    'translate(-175px, -62.5px) matrix(1, 0, 0, 1, 0, -8) scale(1)')
  assert.equal(travelTransform(from, {x: 50, y: 75}, 0.5), 'translate(0px, 0px) scale(0.5)')
  assert.deepEqual(around({x: 100, y: 100}, {w: 20, h: 40}), {x: 90, y: 80, w: 20, h: 40})
  assert.deepEqual(center(TABLE), {x: 195, y: 275})
})

test('sources and targets come from the boxes on the page', () => {
  assert.deepEqual(dealSource(table()), center(TABLE))
  // Bidding has no trick: the deal comes from the area above the hand.
  assert.deepEqual(dealSource(table({table: null})), center(STAGE))
  // A hidden table (zero size) counts as absent.
  assert.deepEqual(dealSource(table({table: {x: 0, y: 0, w: 0, h: 0}})), center(STAGE))
  // Landscape keep: the eight cards hide the table; it was there a moment ago.
  assert.deepEqual(dealSource(table({table: null, stage: null}), table({table: null})), center(STAGE))
  assert.deepEqual(dealSource(table({table: null, stage: null})), center(PANEL))
  const from = {x: 100, y: 640, w: 70, h: 107}
  const point = discardPoint(from, table())
  assert.ok(point.y < from.y && point.y > TABLE.y, 'rises toward the table without reaching it')
  assert.deepEqual(discardPoint(from, table({table: null, stage: null})), {x: 135, y: 693.5 - 107 * 1.2})
  assert.deepEqual(seatPoint(2, table(), table()), center(SEATS[2]))
  assert.equal(seatPoint(0, table(), table()).x, PANEL.x + PANEL.w / 2)
  // The seats may be gone after the patch (the scores); the old boxes serve.
  assert.deepEqual(seatPoint(3, table(), table({seats: {}})), center(SEATS[3]))
  assert.equal(seatPoint(null, table(), table()), null)
})

test('nothing moves when the cards are where they were', () => {
  const hand = ['AH', 'JD', '5D', 'KC', '2S'].map((v, i) => handCard(v, 20 + i * 72))
  assert.deepEqual(planMotion(table({hand}), table({hand})), [])
  // A layout shift alone (text wrapping above the hand) is not a card move.
  const shifted = hand.map(card => ({...card, rect: {...card.rect, y: card.rect.y + 12}}))
  assert.deepEqual(planMotion(table({hand}), table({hand: shifted})), [])
  // A selection lifts a card; that is the stylesheet's job, not a move.
  const lifted = hand.map((card, i) => i ? card : {...card, rect: {...card.rect, y: 632}, transform: 'matrix(1, 0, 0, 1, 0, -8)'})
  assert.deepEqual(planMotion(table({hand}), table({hand: lifted})), [])
  assert.deepEqual(planMotion(null, table({hand})), [])
})

test('deal: five cards come from the table, one after another', () => {
  const hand = ['AH', 'JD', '5D', 'KC', '2S'].map((v, i) => handCard(v, 20 + i * 72))
  const steps = planMotion(table({hand: [], table: null, handPanel: null}), table({hand, table: null}))
  assert.deepEqual(kinds(steps), hand.map(card => `enter:${card.value}`))
  assert.deepEqual(steps.map(step => step.delay), [0, 1, 2, 3, 4].map(i => i * TIMING.stagger))
  for (const step of steps) assert.deepEqual(center(step.from), center(STAGE))
  assert.ok(4 * TIMING.stagger + TIMING.enter <= 620, 'the deal is done within about 600 ms')
})

test('kitty: three new cards arrive and the five held cards move over', () => {
  const five = ['AH', 'JD', '5D', 'KC', '2S'].map((v, i) => handCard(v, 20 + i * 72))
  const eight = ['AH', 'QH', 'JD', '5D', '9D', 'KC', '2S', '3C'].map((v, i) =>
    handCard(v, 20 + (i % 4) * 50, {rect: {x: 20 + (i % 4) * 50, y: 620 + Math.floor(i / 4) * 80, w: 45, h: 69}}))
  const steps = planMotion(table({hand: five}), table({hand: eight}))
  assert.deepEqual(kinds(steps).sort(), [
    'enter:3C', 'enter:9D', 'enter:QH',
    'move:2S', 'move:5D', 'move:AH', 'move:JD', 'move:KC',
  ])
  const move = steps.find(step => step.value === 'KC')
  assert.equal(move.from, five[3].rect)
  assert.equal(move.to.w, 45)
  assert.deepEqual(steps.filter(s => s.kind === 'enter').map(s => s.delay), [0, 1, 2].map(i => i * TIMING.stagger))
})

test('discard: dropped cards leave toward the table, kept cards close ranks', () => {
  const eight = ['AH', 'QH', 'JD', '5D', '9D', 'KC', '2S', '3C'].map((v, i) => handCard(v, 20 + i * 45))
  const kept = ['AH', 'JD', 'KC'].map((v, i) => handCard(v, 100 + i * 72))
  const steps = planMotion(table({hand: eight}), table({hand: kept}))
  assert.deepEqual(kinds(steps), [
    'discard:QH', 'discard:5D', 'discard:9D', 'discard:2S', 'discard:3C',
    'move:AH', 'move:JD', 'move:KC',
  ])
  const discard = steps[0]
  assert.equal(discard.src, '/images/cards/QH.png')
  assert.equal(discard.from, eight[1].img.rect)
  assert.ok(discard.to.y < discard.from.y)
})

test('refill: new cards come in once the discards are away', () => {
  const kept = ['AH', 'KC'].map((v, i) => handCard(v, 100 + i * 72))
  const five = ['AH', '10H', 'KC', '4C', '7S'].map((v, i) => handCard(v, 20 + i * 72))
  const later = planMotion(table({hand: kept}), table({hand: five}))
  assert.deepEqual(kinds(later), ['move:AH', 'enter:10H', 'move:KC', 'enter:4C', 'enter:7S'])
  assert.deepEqual(later.filter(s => s.kind === 'enter').map(s => s.delay), [0, 1, 2].map(i => i * TIMING.stagger))
  // Keeping last: the discard and the deal back arrive in one patch.
  const eight = ['AH', 'QH', 'JD', 'KC', '2S', '3C', '9D', '6S'].map((v, i) => handCard(v, 20 + i * 45))
  const both = planMotion(table({hand: eight}), table({hand: five}))
  const enters = both.filter(s => s.kind === 'enter')
  assert.equal(both.filter(s => s.kind === 'discard').length, 6)
  assert.deepEqual(enters.map(s => s.delay), [0, 1, 2].map(i => TIMING.afterDiscard + i * TIMING.stagger))
})

test('play: your card goes from your hand to your place in the trick', () => {
  const hand = ['AH', 'JD', 'KC'].map((v, i) => handCard(v, 100 + i * 72))
  const after = table({hand: [hand[0], hand[2]].map((card, i) => ({...card, rect: {...card.rect, x: 136 + i * 72}})),
    slots: [slot(0, 'JD'), slot(1, null), slot(2, null), slot(3, null)]})
  const steps = planMotion(table({hand}), after)
  assert.deepEqual(kinds(steps), ['move:AH', 'move:KC', 'play:JD'])
  const play = steps[2]
  assert.equal(play.from, hand[1].img.rect)
  assert.equal(play.to, after.slots[0].rect)
  assert.equal(play.pos, 0)
  // Not also a discard.
  assert.ok(!steps.some(s => s.kind === 'discard'))
})

test('arrive: another player’s card comes from their seat', () => {
  const hand = ['AH', 'JD'].map((v, i) => handCard(v, 100 + i * 72))
  const before = table({hand, slots: [slot(0, null), slot(1, '7C'), slot(2, null), slot(3, null)]})
  const after = table({hand, slots: [slot(0, null), slot(1, '7C'), slot(2, 'QS'), slot(3, null)]})
  const steps = planMotion(before, after)
  assert.deepEqual(kinds(steps), ['arrive:QS'])
  assert.deepEqual(center(steps[0].from), center(SEATS[2]))
  assert.equal(steps[0].to, after.slots[2].rect)
  assert.equal(steps[0].look.opacity, 1)
})

test('trick end: the four cards go to the winner', () => {
  const played = [slot(0, 'JD', {look: look(0.45)}), slot(1, '7C', {look: look(0.45)}), slot(2, 'QS'), slot(3, '2C', {look: look(0.45)})]
  const before = table({hand: [], slots: played, winner: 2})
  const steps = planMotion(before, table({hand: []}))
  assert.deepEqual(kinds(steps), ['sweep:JD', 'sweep:7C', 'sweep:QS', 'sweep:2C'])
  for (const step of steps) assert.deepEqual(step.to, center(SEATS[2]))
  assert.equal(steps[0].look.opacity, 0.45)
  // Your own trick goes to your hand panel.
  const yours = planMotion({...before, winner: 0}, table({hand: []}))
  assert.equal(yours[0].to.x, PANEL.x + PANEL.w / 2)
  // The last trick of a hand: the scores replace the table, the seats and the
  // hand; the cards still go to where the winner was.
  const last = planMotion(before, {...table(), slots: [], seats: {}, handPanel: null, table: null})
  assert.equal(last.length, 4)
  assert.deepEqual(last[2].to, center(SEATS[2]))
})

test('leaving the eight-card layout moves the hand before it is patched', () => {
  const row = ['AH', 'QH', 'JD'].map((v, i) => handCard(v, 20 + i * 90))
  const grid = row.map((card, i) => ({...card, rect: {x: 500 + (i % 2) * 50, y: 100 + Math.floor(i / 2) * 80, w: 45, h: 69}}))
  const steps = planMotion(table({hand: row, layout: 'game-play-area keep-eight'}), table({hand: grid, layout: 'game-play-area'}))
  assert.deepEqual(kinds(steps), ['move:AH', 'move:QH', 'move:JD'])
  // The same move with the layout unchanged is a resize or a reflow: still.
  assert.deepEqual(planMotion(table({hand: row, layout: 'game-play-area'}), table({hand: grid, layout: 'game-play-area'})), [])
})

test('an interrupted shift carries on from where the card is', () => {
  const hand = ['AH', 'JD', 'KC'].map((v, i) => handCard(v, 100 + i * 72))
  const midway = hand.map(card => ({...card, rect: {...card.rect, x: card.rect.x - 20}, opacity: 0.6}))
  const steps = planMotion(table({hand: midway}), table({hand}), new Set(['hand:JD']))
  assert.deepEqual(kinds(steps), ['move:JD'])
  assert.equal(steps[0].duration, TIMING.resume)
  assert.equal(steps[0].fromOpacity, 0.6)
})

test('motion only follows a live change the player can see', () => {
  const live = {supported: true, connected: true, reduced: false, hidden: false, quiet: false, dialog: false}
  assert.equal(canAnimate(live), true)
  assert.equal(canAnimate({...live, reduced: true}), false)
  assert.equal(canAnimate({...live, connected: false}), false)
  assert.equal(canAnimate({...live, quiet: true}), false)
  assert.equal(canAnimate({...live, hidden: true}), false)
  assert.equal(canAnimate({...live, dialog: true}), false)
  assert.equal(canAnimate({...live, supported: false}), false)
})
