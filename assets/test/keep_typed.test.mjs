import test from 'node:test'
import assert from 'node:assert/strict'
import {keepTyped} from '../js/keep_typed.mjs'

// A field on a page whose view has the given class, or is in no view.
function field(value, {type = 'text', drawn = '', view = ''} = {}) {
  return {
    type, value, defaultValue: drawn,
    closest: () => view === null ? null : {classList: {contains: name => view.split(' ').includes(name)}},
  }
}

function after(from, server = '') {
  const to = {type: from.type, value: server}
  keepTyped(from, to)
  return to.value
}

test('text typed before the page connects is kept', () => {
  assert.equal(after(field('Grandpa')), 'Grandpa')
  assert.equal(after(field('g@x.co', {type: 'email'})), 'g@x.co')
  assert.equal(after(field('a note', {type: 'textarea'})), 'a note')
})

test('so is text on a page whose connection dropped', () => {
  assert.equal(after(field('Grandpa', {view: 'phx-loading phx-error'})), 'Grandpa')
})

test('a field typed empty stays empty', () => {
  assert.equal(after(field('', {drawn: 'Grandpa'}), 'Grandpa'), '')
})

test('a field nobody touched takes the value the server has', () => {
  assert.equal(after(field(''), 'Grandpa'), 'Grandpa')
  assert.equal(after(field('Bob', {drawn: 'Bob'}), 'Grandpa'), 'Grandpa')
})

test('once connected the server has the say', () => {
  assert.equal(after(field('KWP', {view: 'phx-connected'}), 'KWPX'), 'KWPX')
})

test('only fields that are typed in are kept', () => {
  assert.equal(after(field('new', {type: 'hidden', drawn: 'old'}), 'token'), 'token')
  assert.equal(after(field('spades', {type: 'select-one', drawn: 'hearts'}), 'clubs'), 'clubs')
  assert.equal(after(field('Grandpa', {view: null})), '')
})
