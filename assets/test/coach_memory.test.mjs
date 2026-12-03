import test from 'node:test'
import assert from 'node:assert/strict'
import {KEY, read, remember} from '../js/coach_memory.mjs'

function storage(initial = {}) {
  const data = {...initial}
  return {
    getItem: key => (key in data ? data[key] : null),
    setItem: (key, value) => { data[key] = value },
    data,
  }
}

test('nothing stored is nothing seen', () => {
  assert.deepEqual(read(storage()), [])
})

test('remembers each kind once, in a fixed order', () => {
  const store = storage()
  remember(store, 'play')
  remember(store, 'bid')
  remember(store, 'play')
  assert.deepEqual(read(store), ['bid', 'play'])
  assert.equal(store.data[KEY], '["bid","play"]')
})

test('ignores kinds it does not know and values it cannot read', () => {
  const store = storage()
  remember(store, 'score')
  assert.deepEqual(read(store), [])
  assert.deepEqual(read(storage({[KEY]: 'not json'})), [])
  assert.deepEqual(read(storage({[KEY]: '{"bid":true}'})), [])
  assert.deepEqual(read(storage({[KEY]: '["bid","other"]'})), ['bid'])
})

test('storage that throws is treated as empty and never breaks the table', () => {
  const broken = {
    getItem() { throw new Error('blocked') },
    setItem() { throw new Error('blocked') },
  }
  assert.deepEqual(read(broken), [])
  assert.doesNotThrow(() => remember(broken, 'bid'))
})

test('remembers that a hand was played here', () => {
  const store = storage()
  remember(store, 'hand')
  remember(store, 'bid')
  assert.deepEqual(read(store), ['bid', 'hand'])
})
