import test from 'node:test'
import assert from 'node:assert/strict'
import {SEAT_PATH, renewSeat} from '../js/keep_seat.mjs'

const page = token => ({
  querySelector: () => token && {getAttribute: () => token},
})

test('posts to the seat address with the page\'s CSRF token', async () => {
  const calls = []
  await renewSeat(page('abc'), (...args) => { calls.push(args); return Promise.resolve() })
  assert.equal(calls.length, 1)
  const [path, options] = calls[0]
  assert.equal(path, SEAT_PATH)
  assert.equal(options.method, 'POST')
  assert.equal(options.headers['x-csrf-token'], 'abc')
  assert.equal(options.credentials, 'same-origin')
})

test('a failed request never breaks the table', async () => {
  await renewSeat(page('abc'), () => Promise.reject(new Error('offline')))
  await renewSeat(page('abc'), () => { throw new Error('blocked') })
  await renewSeat(page('abc'), undefined)
})

test('a page without a token sends nothing', async () => {
  await renewSeat(page(null), () => assert.fail('sent'))
})
