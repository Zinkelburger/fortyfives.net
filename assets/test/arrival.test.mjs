import test from 'node:test'
import assert from 'node:assert/strict'
import {createArrival} from '../js/arrival.mjs'

// A window with the navigation entry the browser would report, and the
// Navigation API's history indexes where `from` and `here` are given.
function fakeWindow({type, redirectCount = 0, from, here, activation = 'traverse', stored = {}} = {}) {
  const listeners = {}
  const win = {
    performance: {getEntriesByType: name => (name === 'navigation' && type ? [{type, redirectCount}] : [])},
    sessionStorage: {
      getItem: key => stored[key] ?? null,
      setItem: (key, value) => { stored[key] = value },
      removeItem: key => { delete stored[key] },
    },
    addEventListener: (name, fn) => { (listeners[name] ||= []).push(fn) },
    fire: (name, event = {}) => (listeners[name] || []).forEach(fn => fn(event)),
    stored,
  }
  if (from !== undefined) {
    win.navigation = {activation: {navigationType: activation, from: {index: from}}, currentEntry: {index: here}}
  }
  return win
}

test('a page load reports what the browser says of it', () => {
  assert.deepEqual(createArrival(fakeWindow({type: 'navigate'})).params(), {_nav: 'navigate', _redir: 0})
  assert.deepEqual(createArrival(fakeWindow({type: 'reload'})).params(), {_nav: 'reload', _redir: 0})
  assert.deepEqual(createArrival(fakeWindow()).params(), {_nav: null, _redir: 0})
})

test('Back and Forward are told apart where the browser gives the history position', () => {
  assert.equal(createArrival(fakeWindow({type: 'back_forward', from: 2, here: 1})).params()._nav, 'back')
  assert.equal(createArrival(fakeWindow({type: 'back_forward', from: 1, here: 2})).params()._nav, 'forward')
  assert.equal(createArrival(fakeWindow({type: 'back_forward'})).params()._nav, 'back_forward')
  assert.equal(createArrival(fakeWindow({type: 'back_forward', from: -1, here: 1})).params()._nav, 'back_forward')
  assert.equal(
    createArrival(fakeWindow({type: 'back_forward', from: 2, here: 1, activation: 'push'})).params()._nav,
    'back_forward'
  )
})

test('Back onto a page that redirects carries the redirect count', () => {
  const win = fakeWindow({type: 'back_forward', redirectCount: 1, from: 2, here: 1})
  assert.deepEqual(createArrival(win).params(), {_nav: 'back', _redir: 1})
})

test('a page restored from the back/forward cache says so on the reload that follows', () => {
  const stored = {}
  const before = fakeWindow({type: 'navigate', from: 3, here: 2, stored})
  createArrival(before)
  before.fire('pageshow', {persisted: false})
  assert.deepEqual(stored, {})
  before.fire('pageshow', {persisted: true})
  assert.deepEqual(stored, {ff_restored: 'back'})

  const after = fakeWindow({type: 'reload', stored})
  assert.equal(createArrival(after).params()._nav, 'back')
  assert.deepEqual(stored, {})
  // Only that one load: the visitor's own reload afterwards is a reload.
  assert.equal(createArrival(fakeWindow({type: 'reload', stored})).params()._nav, 'reload')
})

test('a stale or garbled restore note is not believed', () => {
  assert.equal(createArrival(fakeWindow({type: 'navigate', stored: {ff_restored: 'back'}})).params()._nav, 'navigate')
  assert.equal(createArrival(fakeWindow({type: 'reload', stored: {ff_restored: 'x'}})).params()._nav, 'reload')
})

test('Back between live pages is reported until a link is followed', () => {
  const win = fakeWindow({type: 'navigate', redirectCount: 1})
  const arrival = createArrival(win)

  win.fire('phx:navigate', {detail: {pop: true, direction: 'backward'}})
  assert.deepEqual(arrival.params(), {_nav: 'back'})
  win.fire('phx:navigate', {detail: {pop: true, direction: 'forward'}})
  assert.deepEqual(arrival.params(), {_nav: 'forward'})

  // A link: loading starts before the page joins, phx:navigate comes after.
  win.fire('phx:page-loading-start', {detail: {kind: 'redirect'}})
  assert.deepEqual(arrival.params(), {_nav: 'navigate', _redir: 1})
  win.fire('phx:navigate', {detail: {pop: false, direction: 'forward'}})
  assert.deepEqual(arrival.params(), {_nav: 'navigate', _redir: 1})

  win.fire('phx:navigate', {detail: {pop: true, direction: 'backward'}})
  win.fire('phx:page-loading-start', {detail: {kind: 'initial'}})
  assert.deepEqual(arrival.params(), {_nav: 'back'})
})

test('a browser without storage or navigation timing still gets its page', () => {
  const win = fakeWindow({type: 'navigate'})
  win.performance = undefined
  win.sessionStorage = {getItem() { throw new Error('denied') }, setItem() { throw new Error('denied') }}
  const arrival = createArrival(win)
  win.fire('pageshow', {persisted: true})
  assert.deepEqual(arrival.params(), {_nav: null, _redir: 0})
})
