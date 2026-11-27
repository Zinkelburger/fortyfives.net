import test from 'node:test'
import assert from 'node:assert/strict'
import {TurnAttention, YOUR_TURN_TITLE, titleFor} from '../js/turn_attention.mjs'

// A document whose <title> reports writes to a MutationObserver the way a
// browser does, so LiveView's own title writes can be simulated.
function fixture(t, {yourTurn = 'false', hidden = false, still = false, title = 'Playing 45s | Forty Fives'} = {}) {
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
  class Observer {
    constructor(callback) { this.callback = callback }
    observe(target) { this.target = target; observers.push(this) }
    disconnect() { observers.splice(observers.indexOf(this), 1) }
  }
  doc.defaultView = {MutationObserver: Observer, matchMedia: () => ({matches: still})}
  const el = {dataset: {yourTurn}, ownerDocument: doc, animate: animate('bar')}
  const hook = {...TurnAttention, el}
  hook.mounted()
  t.after(() => { if (observers.length) hook.destroyed() })
  return {hook, doc, el, animations, observers, listeners,
    set(value) { el.dataset.yourTurn = value; hook.updated() },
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

test('one pulse on the way into the turn, none while it lasts', t => {
  const f = fixture(t)
  assert.equal(f.animations.length, 0)
  f.set('true')
  assert.deepEqual(f.animations.map(a => a.target), ['bar', 'hand'])
  assert.equal(f.animations[0].options.pseudoElement, '::before')
  assert.ok(f.animations.every(a => a.options.iterations === undefined || a.options.iterations === 1))
  f.hook.updated(); f.hook.updated()
  assert.equal(f.animations.length, 2)
  f.set('false'); f.set('true')
  assert.equal(f.animations.length, 4)
  assert.ok(f.animations[0].cancelled, 'an unfinished pulse gives way to the new one')
})

test('a turn that starts in a hidden tab pulses when the player comes back', t => {
  const f = fixture(t, {hidden: true})
  f.set('true')
  assert.equal(f.animations.length, 0)
  assert.equal(f.doc.title, YOUR_TURN_TITLE)
  f.doc.hidden = false
  f.listeners.get('visibilitychange')()
  assert.equal(f.animations.length, 2)
  f.listeners.get('visibilitychange')()
  assert.equal(f.animations.length, 2)
})

test('no pulse if the turn is over before the player comes back', t => {
  const f = fixture(t, {hidden: true})
  f.set('true'); f.set('false')
  f.doc.hidden = false
  f.listeners.get('visibilitychange')()
  assert.equal(f.animations.length, 0)
})

test('reduced motion keeps the bar and title but drops the pulse', t => {
  const f = fixture(t, {still: true})
  f.set('true')
  assert.equal(f.animations.length, 0)
  assert.equal(f.doc.title, YOUR_TURN_TITLE)
})

test('leaving the table restores the title and lets go of the document', t => {
  const f = fixture(t, {yourTurn: 'true'})
  f.hook.destroyed()
  assert.equal(f.doc.title, 'Playing 45s | Forty Fives')
  assert.equal(f.observers.length, 0)
  assert.equal(f.listeners.size, 0)
})

test('an old table destroyed after the next one mounted leaves its title alone', t => {
  const f = fixture(t)
  const el = {dataset: {yourTurn: 'true'}, ownerDocument: f.doc, animate: () => ({cancel() {}})}
  const next = {...TurnAttention, el}
  next.mounted()
  assert.equal(f.doc.title, YOUR_TURN_TITLE)

  f.hook.destroyed()
  assert.equal(f.doc.title, YOUR_TURN_TITLE)

  next.destroyed()
  assert.equal(f.doc.title, 'Playing 45s | Forty Fives')
  assert.equal(f.observers.length, 0)
})
