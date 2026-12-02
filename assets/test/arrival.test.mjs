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

test('a page load says how long after the navigation started it was ready to join', () => {
  const win = fakeWindow({type: 'navigate'})
  win.performance.now = () => 412.4
  const arrival = createArrival(win)
  assert.deepEqual(arrival.params(), {_nav: 'navigate', _redir: 0, _ms: 412})

  win.fire('phx:navigate', {detail: {pop: true, direction: 'backward'}})
  assert.deepEqual(arrival.params(), {_nav: 'back'})
})

// The socket under LiveView, and the document's visibility.
function withSocket(t, visibility = 'visible') {
  let now = 1_000_000
  t.mock.method(Date, 'now', () => now)
  const win = fakeWindow({type: 'navigate'})
  const closes = []
  let onVisibility = () => {}
  win.document = {visibilityState: visibility, addEventListener: (_name, fn) => { onVisibility = fn }}
  const arrival = createArrival(win)
  let open = true
  arrival.watch({onClose: fn => closes.push(fn), isConnected: () => open})
  return {
    arrival,
    close() { open = false; closes.forEach(fn => fn()) },
    // The socket is open again; `joined`: and the page has joined on it.
    reopen(joined = true) { open = true; if (joined) win.fire('phx:page-loading-stop') },
    loadingStop: () => win.fire('phx:page-loading-stop'),
    advance(ms) { now += ms },
    visibility(state) { win.document.visibilityState = state; onVisibility() },
  }
}

test('a join after the connection dropped says how long it was down, once', t => {
  const page = withSocket(t)
  assert.deepEqual(page.arrival.params(), {_nav: 'navigate', _redir: 0})

  page.close()
  page.advance(1_500)
  // Every failed attempt to reconnect closes the socket again.
  page.close()
  page.advance(2_800)
  // Read for the attempt to connect, then again for the join.
  assert.deepEqual(page.arrival.params(), {_nav: 'navigate', _redir: 0, _gap: 4_300})
  page.loadingStop()
  page.reopen(false)
  assert.deepEqual(page.arrival.params(), {_nav: 'navigate', _redir: 0, _gap: 4_300})
  page.reopen()
  assert.deepEqual(page.arrival.params(), {_nav: 'navigate', _redir: 0})
})

test('a connection that dropped in the background says so', t => {
  const hidden = withSocket(t, 'hidden')
  hidden.close()
  hidden.advance(60_000)
  assert.equal(hidden.arrival.params()._hid, 1)

  const later = withSocket(t)
  later.close()
  later.visibility('hidden')
  later.visibility('visible')
  assert.equal(later.arrival.params()._hid, 1)
})

test('a close found as the page wakes was a background one; a later close was not', t => {
  const woke = withSocket(t, 'hidden')
  woke.advance(600_000)
  woke.visibility('visible')
  woke.advance(900)
  woke.close()
  woke.advance(300)
  assert.deepEqual(woke.arrival.params(), {_nav: 'navigate', _redir: 0, _gap: 300, _hid: 1})

  const awake = withSocket(t, 'hidden')
  awake.visibility('visible')
  awake.advance(6_000)
  awake.close()
  assert.equal(awake.arrival.params()._hid, undefined)
})

