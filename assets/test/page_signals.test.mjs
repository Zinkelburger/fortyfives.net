import test from 'node:test'
import assert from 'node:assert/strict'
import {createPageSignals, BEACON_PATH, NO_CONNECT_MS} from '../js/page_signals.mjs'

// A window as far as the signals look at it. `navigation` is the Navigation
// API where the browser has one.
function fakeWindow(t, {pathname = '/play', visibility = 'visible', navigation = true, main = true, token = 'tok'} = {}) {
  let now = 1_000_000
  t.mock.method(Date, 'now', () => now)
  const listeners = {win: {}, doc: {}, nav: {}}
  const on = kind => (name, fn) => { (listeners[kind][name] ||= []).push(fn) }
  const fire = kind => (name, event = {}) => (listeners[kind][name] || []).forEach(fn => fn(event))
  const beacons = []
  const timers = []
  const win = {
    location: {pathname, origin: 'https://fortyfives.net', href: 'https://fortyfives.net' + pathname},
    innerWidth: 390,
    innerHeight: 844,
    document: {
      visibilityState: visibility,
      referrer: 'https://www.facebook.com/',
      addEventListener: on('doc'),
      querySelector: selector => {
        if (selector === '[data-phx-main]') return main ? {} : null
        if (selector === "meta[name='csrf-token']" && token) return {getAttribute: name => (name === 'content' ? token : null)}
        return null
      },
    },
    navigator: {
      onLine: true,
      sendBeacon(url, body) { beacons.push({url, ...Object.fromEntries(body)}); return true },
    },
    addEventListener: on('win'),
    setTimeout: (fn, ms) => { timers.push({fn, ms}) },
  }
  if (navigation) win.navigation = {currentEntry: {index: 3}, addEventListener: on('nav')}

  const pushed = []
  const signals = createPageSignals(win)
  const hook = () => ({...signals.hook, pushEvent(event, payload, reply) {
    assert.equal(event, 'page_signal')
    assert.equal(typeof reply, 'function')
    pushed.push(payload)
  }})
  return {
    win, pushed, beacons, timers, hook,
    advance(ms) { now += ms },
    visibility(state) { win.document.visibilityState = state; fire('doc')('visibilitychange') },
    click: target => fire('doc')('click', {target}),
    navigate: event => fire('nav')('navigate', event),
    pagehide: (event = {persisted: false}) => fire('win')('pagehide', event),
    pageshow: event => fire('win')('pageshow', event),
  }
}

function element(tag, {id = '', className = '', text = '', phx = null, inside = null} = {}) {
  const el = {tagName: tag.toUpperCase(), id, className, textContent: text,
    getAttribute: name => (name === 'phx-click' ? phx : null)}
  el.closest = () => inside || (['BUTTON', 'A'].includes(el.tagName) ? el : null)
  return el
}

test('the lobby going to the background and coming back is pushed, with how long it was away', t => {
  const page = fakeWindow(t)
  page.hook().mounted()

  page.visibility('hidden')
  page.advance(42_000)
  page.visibility('visible')

  assert.deepEqual(page.pushed, [
    {name: 'page_hidden', data: {}},
    {name: 'page_shown', data: {hidden_ms: 42_000}},
  ])
})

test('the table is watched too; other pages are not', t => {
  const table = fakeWindow(t, {pathname: '/game/ABC123'})
  table.hook().mounted()
  table.visibility('hidden')
  assert.equal(table.pushed.length, 1)

  const rules = fakeWindow(t, {pathname: '/rules'})
  rules.hook().mounted()
  rules.visibility('hidden')
  rules.visibility('visible')
  assert.deepEqual(rules.pushed, [])
})

test('a page that comes back with its connection down says so once it is connected again', t => {
  const page = fakeWindow(t)
  const hook = page.hook()
  hook.mounted()
  page.visibility('hidden')
  hook.disconnected()
  page.advance(600_000)
  page.visibility('visible')
  assert.deepEqual(page.pushed, [{name: 'page_hidden', data: {}}])

  hook.reconnected()
  assert.deepEqual(page.pushed[1], {name: 'page_shown', data: {hidden_ms: 600_000}})
  hook.reconnected()
  assert.equal(page.pushed.length, 2)
})

test('a page that was hidden when it loaded says how long once it is shown', t => {
  const page = fakeWindow(t, {visibility: 'hidden'})
  page.hook().mounted()
  page.advance(5_000)
  page.visibility('visible')
  assert.deepEqual(page.pushed, [{name: 'page_shown', data: {hidden_ms: 5_000}}])
})

test('a push that throws is dropped', t => {
  const page = fakeWindow(t)
  const hook = {...page.hook(), pushEvent() { throw new Error('view gone') }}
  hook.mounted()
  page.visibility('hidden')
  page.visibility('visible')
})

test('the next page takes over from the one before, in either order', t => {
  const page = fakeWindow(t)
  const first = page.hook()
  const second = page.hook()
  first.mounted()
  second.mounted()
  first.destroyed()
  page.visibility('hidden')
  assert.equal(page.pushed.length, 1)

  second.destroyed()
  page.visibility('visible')
  assert.equal(page.pushed.length, 1)
})

test('taps in the lobby are described, and a tap on nothing is a dead one', t => {
  const page = fakeWindow(t, {pathname: '/play/private/abc'})
  page.hook().mounted()

  page.click(element('button', {id: 'join-queue-button', className: 'green-button big', text: ' Join Queue ', phx: 'join'}))
  page.click(element('div', {className: 'lobby'}))
  page.click({})

  assert.deepEqual(page.pushed, [
    {name: 'tap', data: {el: 'button#join-queue-button.green-button.big', phx: 'join', text: 'Join Queue', dead: false}},
    {name: 'tap', data: {el: 'div.lobby', phx: null, text: null, dead: true}},
  ])
})

test('taps elsewhere are not sent, and the lobby sends only so many', t => {
  const table = fakeWindow(t, {pathname: '/game/ABC123'})
  table.hook().mounted()
  table.click(element('button'))
  assert.deepEqual(table.pushed, [])

  const lobby = fakeWindow(t)
  lobby.hook().mounted()
  for (let i = 0; i < 70; i++) lobby.click(element('button'))
  assert.equal(lobby.pushed.length, 60)
})

test('Back announced by the browser is the reason the page gives as it unloads', t => {
  const page = fakeWindow(t)
  page.navigate({navigationType: 'traverse', userInitiated: true,
    destination: {url: 'https://fortyfives.net/game/ABC123', index: 2, sameDocument: false}})
  page.advance(300)
  page.pagehide()

  assert.deepEqual(page.beacons, [{
    url: BEACON_PATH, name: 'page_exit', path: '/play', _csrf_token: 'tok', how: 'back', to: '/game/ABC123',
    vw: '390', vh: '844', ref: 'https://www.facebook.com/',
  }])
})

test('Forward, a reload, a link out and the site\'s own redirect are told apart', t => {
  const exits = [
    [{navigationType: 'traverse', userInitiated: true, destination: {url: '/rules', index: 4}}, {how: 'forward', to: '/rules'}],
    [{navigationType: 'traverse', userInitiated: true, destination: {url: '/rules', index: -1}}, {how: 'back_forward', to: '/rules'}],
    [{navigationType: 'reload', userInitiated: true, destination: {url: '/play'}}, {how: 'reload', to: '/play'}],
    [{navigationType: 'reload', userInitiated: false, destination: {url: '/play'}}, {how: 'reload', to: '/play', by_site: '1'}],
    [{navigationType: 'push', userInitiated: true, destination: {url: 'https://www.facebook.com/groups/1'}}, {how: 'link', to_host: 'www.facebook.com'}],
    [{navigationType: 'push', userInitiated: false, destination: {url: '/game/ABC123'}}, {how: 'link', to: '/game/ABC123', by_site: '1'}],
  ]
  for (const [event, expected] of exits) {
    const page = fakeWindow(t)
    page.navigate(event)
    page.pagehide()
    const {url: _url, path: _path, name: _name, _csrf_token: _token, vw: _vw, vh: _vh, ref: _ref, ...exit} = page.beacons[0]
    assert.deepEqual(exit, expected)
  }
})

test('moves within the page are not a way out', t => {
  const page = fakeWindow(t)
  page.navigate({navigationType: 'push', destination: {url: '/play?tab=private', sameDocument: true}})
  page.navigate({navigationType: 'push', hashChange: true, destination: {url: '/play#x'}})
  page.navigate({navigationType: 'push', downloadRequest: 'file', destination: {url: '/x.pdf'}})
  page.pagehide()
  assert.equal(page.beacons[0].how, 'closed')
})

test('a navigation that was stopped long before is not what closed the page', t => {
  const page = fakeWindow(t)
  page.navigate({navigationType: 'push', userInitiated: true, destination: {url: '/rules'}})
  page.advance(31_000)
  page.pagehide()
  assert.equal(page.beacons[0].how, 'closed')
})

test('a browser that announces nothing says it does not know', t => {
  const page = fakeWindow(t, {navigation: false})
  page.pagehide({persisted: true})
  assert.equal(page.beacons[0].how, 'unknown')
  assert.equal(page.beacons[0].cached, '1')
})

test('a page closed from the background says it was there', t => {
  const page = fakeWindow(t)
  page.hook().mounted()
  page.visibility('hidden')
  page.advance(20_000)
  page.pagehide()
  assert.equal(page.beacons[0].hidden, '1')
})

test('a page turning hidden as it unloads is not a trip to the background', t => {
  const page = fakeWindow(t)
  page.hook().mounted()
  page.pagehide()
  page.visibility('hidden')
  assert.deepEqual(page.pushed, [])
  assert.equal(page.beacons[0].hidden, undefined)

  // Kept by the browser and shown again: it is a page once more.
  page.pageshow({persisted: true})
  page.visibility('visible')
  page.visibility('hidden')
  assert.equal(page.pushed.at(-1).name, 'page_hidden')
})

test('a page with no live connection after the wait says so', t => {
  const page = fakeWindow(t)
  page.win.navigator.onLine = false
  assert.equal(page.timers[0].ms, NO_CONNECT_MS)
  page.timers[0].fn()
  assert.deepEqual(page.beacons, [{
    url: BEACON_PATH, name: 'no_connect', path: '/play', _csrf_token: 'tok', waited_ms: String(NO_CONNECT_MS), offline: '1',
    vw: '390', vh: '844', ref: 'https://www.facebook.com/',
  }])
})

test('a page that connected, a page with nothing live on it and a page already left say nothing', t => {
  const connected = fakeWindow(t)
  connected.hook().mounted()
  connected.timers[0].fn()
  assert.deepEqual(connected.beacons, [])

  const plain = fakeWindow(t, {main: false})
  plain.timers[0].fn()
  assert.deepEqual(plain.beacons, [])

  const left = fakeWindow(t)
  left.pagehide()
  left.timers[0].fn()
  assert.deepEqual(left.beacons.map(b => b.name), ['page_exit'])
})

test('a browser without beacons loses nothing else', t => {
  const page = fakeWindow(t)
  page.win.navigator.sendBeacon = undefined
  page.hook().mounted()
  page.pagehide()
  page.timers[0].fn()
  assert.deepEqual(page.beacons, [])
})

test('a page without a CSRF token sends its beacon without one', t => {
  const page = fakeWindow(t, {token: null})
  page.pagehide()
  assert.equal(page.beacons[0].name, 'page_exit')
  assert.equal('_csrf_token' in page.beacons[0], false)
})
