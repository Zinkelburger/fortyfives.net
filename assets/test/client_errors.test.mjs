import test from 'node:test'
import assert from 'node:assert/strict'
import {createClientErrors, ownSource} from '../js/client_errors.mjs'

const ORIGIN = 'https://fortyfives.net'

function page() {
  const listeners = {}
  const win = {
    location: {origin: ORIGIN},
    addEventListener(name, fn) { listeners[name] = fn },
  }
  const {hook} = createClientErrors(win)
  const mount = () => {
    const sent = []
    const mounted = {...hook, pushEvent: (event, payload) => sent.push({event, ...payload})}
    mounted.mounted()
    return {mounted, sent}
  }
  const error = (message, filename = `${ORIGIN}/assets/app-0123456789abcdef0123456789abcdef.js`) =>
    listeners.error({message, filename, lineno: 1, colno: 2345})
  return {listeners, mount, error}
}

test('only this site\'s scripts count, named without their digest', () => {
  assert.equal(ownSource(`${ORIGIN}/assets/app-0123456789abcdef0123456789abcdef.js`, ORIGIN), 'app.js')
  assert.equal(ownSource(`${ORIGIN}/assets/admin.js?vsn=d`, ORIGIN), 'admin.js')
  assert.equal(ownSource('chrome-extension://abcdef/content.js', ORIGIN), null)
  assert.equal(ownSource('https://example.com/assets/app.js', ORIGIN), null)
  assert.equal(ownSource('', ORIGIN), null)
  assert.equal(ownSource(undefined, ORIGIN), null)
})

test('an error is sent through the page\'s hook', () => {
  const {mount, error} = page()
  const {sent} = mount()
  error('x is not a function')
  assert.deepEqual(sent, [{
    event: 'site_track', name: 'client_error',
    data: {kind: 'error', message: 'x is not a function', source: 'app.js', line: 1, col: 2345},
  }])
})

test('an error thrown before the page joined is sent when it has', () => {
  const {mount, error} = page()
  error('early')
  const {sent} = mount()
  assert.deepEqual(sent.map(s => s.data.message), ['early'])
})

test('the same error is sent once, and a page load sends three at most', () => {
  const {mount, error} = page()
  const {sent} = mount()
  for (const message of ['a', 'a', 'b', 'c', 'd', 'e']) error(message)
  assert.deepEqual(sent.map(s => s.data.message), ['a', 'b', 'c'])
})

test('another origin\'s script and a foreign rejection are left out', () => {
  const {mount, error, listeners} = page()
  const {sent} = mount()
  error('Script error.', '')
  error('boom', 'moz-extension://x/y.js')
  listeners.unhandledrejection({reason: new Error('theirs')})
  assert.deepEqual(sent, [])
})

test('a rejection from this site\'s scripts is sent', () => {
  const {mount, listeners} = page()
  const {sent} = mount()
  const reason = {message: 'no connection', stack: `Error\n at f (${ORIGIN}/assets/app-abc.js:1:10)`}
  listeners.unhandledrejection({reason})
  assert.deepEqual(sent.map(s => s.data), [{kind: 'rejection', message: 'no connection', source: 'promise'}])
})

test('after a live navigation the next page\'s hook sends', () => {
  const {mount, error} = page()
  const first = mount()
  const second = mount()
  first.mounted.destroyed()
  error('later')
  assert.deepEqual(first.sent, [])
  assert.deepEqual(second.sent.map(s => s.data.message), ['later'])
})
