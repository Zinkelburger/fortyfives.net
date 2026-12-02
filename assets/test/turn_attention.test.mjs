import test from 'node:test'
import assert from 'node:assert/strict'
import {MESSAGE, TurnAttention, YOUR_TURN_TITLE, titleFor} from '../js/turn_attention.mjs'

// A document whose <title> reports writes to a MutationObserver the way a
// browser does, so LiveView's own title writes can be simulated.
function fixture(t, {yourTurn = 'false', hidden = false, still = false, title = 'Playing 45s | Forty Fives', message = "Bot1's turn"} = {}) {
  const observers = []
  const listeners = new Map()
  const animations = []
  const doc = {
    hidden,
    _title: title,
    get title() { return this._title },
    set title(value) { this._title = value; observers.forEach(o => o.callback([])) },
    querySelector(selector) {
      if (selector === 'title') return titleEl
      if (selector.includes('hand-panel')) return hand
      return null
    },
    addEventListener(name, fn) { listeners.set(name, fn) },
    removeEventListener(name) { listeners.delete(name) },
  }
  const titleEl = {}
  const animate = target => (keyframes, options) => {
    const animation = {target, keyframes, options, cancelled: false, cancel() { this.cancelled = true }}
    animations.push(animation)
    return animation
  }
  const hand = {animate: animate('hand')}
  const line = {textContent: message, animate: animate('line')}
  class Observer {
    constructor(callback) { this.callback = callback }
    observe(target) { this.target = target; observers.push(this) }
    disconnect() { observers.splice(observers.indexOf(this), 1) }
  }
  doc.defaultView = {MutationObserver: Observer, matchMedia: () => ({matches: still})}
  const el = {dataset: {yourTurn}, ownerDocument: doc, animate: animate('bar'),
    querySelector: selector => (selector === '.turn-text' ? line : null)}
  const hook = {...TurnAttention, el}
  hook.mounted()
  t.after(() => { if (observers.length) hook.destroyed() })
  return {hook, doc, el, animations, observers, listeners,
    set(value, text) { el.dataset.yourTurn = value; if (text !== undefined) line.textContent = text; hook.updated() },
    // LiveView writes the title itself (DOM.putTitle).
    liveViewTitle(value) { doc.title = value }}
}

test('the title reads "Your turn" only on your turn', () => {
  assert.equal(titleFor(true, 'Playing 45s | Forty Fives'), YOUR_TURN_TITLE)
  assert.equal(titleFor(false, 'Playing 45s | Forty Fives'), 'Playing 45s | Forty Fives')
  assert.equal(YOUR_TURN_TITLE, 'Your turn | Forty Fives')
})

test('the tab title follows the turn and goes back to what LiveView set', t => {
  const f = fixture(t)
  assert.equal(f.doc.title, 'Playing 45s | Forty Fives')
  f.set('true')
  assert.equal(f.doc.title, YOUR_TURN_TITLE)
  f.set('false')
  assert.equal(f.doc.title, 'Playing 45s | Forty Fives')
})

test('a title LiveView writes during your turn is kept underneath and ours stays on top', t => {
  const f = fixture(t, {yourTurn: 'true'})
  assert.equal(f.doc.title, YOUR_TURN_TITLE)
  f.liveViewTitle('Hand results | Forty Fives')
  assert.equal(f.doc.title, YOUR_TURN_TITLE)
  f.set('false')
  assert.equal(f.doc.title, 'Hand results | Forty Fives')
  // Off turn, LiveView's writes stand.
  f.liveViewTitle('Playing 45s | Forty Fives')
  assert.equal(f.doc.title, 'Playing 45s | Forty Fives')
})

test('the turn comes on with no pulse: the bar and the hand only ease in (CSS)', t => {
  const f = fixture(t)
  f.set('true')
  f.hook.updated()
  assert.ok(f.animations.every(a => a.target === 'line'), 'nothing flashes the bar or the hand')
})

test('a new message on the line slides in once; the same one stays still', t => {
  const f = fixture(t)
  assert.equal(f.animations.length, 0, 'not on mount')
  f.set('true', 'Your turn · Choose a card')
  assert.deepEqual(f.animations.map(a => a.target), ['line'])
  assert.deepEqual(f.animations[0].keyframes, MESSAGE.frames)
  assert.ok(f.animations.every(a => a.options.iterations === undefined))
  f.hook.updated(); f.set('true', 'Your turn · Choose a card')
  assert.equal(f.animations.length, 1)
  f.set('false', 'Bot2’s turn')
  assert.equal(f.animations.length, 2)
  assert.ok(f.animations[0].cancelled, 'an unfinished slide gives way to the next')
  f.set('false', '')
  assert.equal(f.animations.length, 2, 'an empty line does not slide')
})

test('no slide in a hidden tab or with reduced motion; the title still changes', t => {
  const hidden = fixture(t, {hidden: true})
  hidden.set('true', 'Your turn · Choose a card')
  assert.equal(hidden.animations.length, 0)
  assert.equal(hidden.doc.title, YOUR_TURN_TITLE)
})

test('reduced motion keeps the bar and title but drops the slide', t => {
  const f = fixture(t, {still: true})
  f.set('true', 'Your turn · Choose a card')
  assert.equal(f.animations.length, 0)
  assert.equal(f.doc.title, YOUR_TURN_TITLE)
})

test('leaving the table restores the title and lets go of the document', t => {
  const f = fixture(t, {yourTurn: 'true'})
  f.hook.destroyed()
  assert.equal(f.doc.title, 'Playing 45s | Forty Fives')
  assert.equal(f.observers.length, 0)
})

test('an old table destroyed after the next one mounted leaves its title alone', t => {
  const f = fixture(t)
  const el = {dataset: {yourTurn: 'true'}, ownerDocument: f.doc, animate: () => ({cancel() {}}), querySelector: () => null}
  const next = {...TurnAttention, el}
  next.mounted()
  assert.equal(f.doc.title, YOUR_TURN_TITLE)

  f.hook.destroyed()
  assert.equal(f.doc.title, YOUR_TURN_TITLE)

  next.destroyed()
  assert.equal(f.doc.title, 'Playing 45s | Forty Fives')
  assert.equal(f.observers.length, 0)
})
