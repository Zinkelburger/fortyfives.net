import test from 'node:test'
import assert from 'node:assert/strict'
import {VariantMenu} from '../js/variant_menu.mjs'

// Four seated in a five-player lobby: the four-player games would start.
function menu() {
  const options = [
    {value: 'team4', dataset: {starts: 'true'}},
    {value: 'ct4', dataset: {starts: 'true'}},
    {value: 'ct5', dataset: {starts: 'false'}},
    {value: 'team6', dataset: {starts: 'false'}},
  ]
  const listeners = {}
  const sent = []
  const el = {
    options, value: 'ct5', dataset: {plays: 'ct5'}, ownerDocument: {},
    get selectedOptions() { return options.filter(o => o.value === this.value) },
    addEventListener(name, fn) { listeners[name] = fn },
    // What reaches LiveView, listening on the window.
    dispatchEvent(event) {
      let stopped = false
      event.stopPropagation = () => { stopped = true }
      listeners[event.type]?.(event)
      if (!stopped && event.type === 'change') sent.push(this.value)
    },
  }
  const hook = {...VariantMenu, el, handleEvent: (_name, fn) => { hook.told = fn }}
  hook.mounted()
  const choose = value => {
    el.value = value
    el.dispatchEvent({type: 'input'})
    el.dispatchEvent({type: 'change'})
  }
  const press = (key, value) => {
    let prevented = false
    listeners.keydown({key, preventDefault() { prevented = true }})
    if (value) choose(value)
    listeners.keyup({key})
    return prevented
  }
  const blur = async (focus = null) => {
    el.ownerDocument.activeElement = focus
    listeners.blur({})
    await new Promise(done => setTimeout(done, 5))
  }
  return {hook, el, sent, choose, press, blur}
}

test('arrow keys pass over a game that would start; Enter plays it', () => {
  const m = menu()
  m.press('ArrowUp', 'ct4')
  m.press('ArrowUp', 'team4')
  assert.deepEqual(m.sent, [])
  assert.equal(m.press('Enter'), true)
  assert.deepEqual(m.sent, ['team4'])
  assert.equal(m.press('Enter'), false)
  assert.deepEqual(m.sent, ['team4'])
})

test('leaving the menu puts back the game the table plays', async () => {
  const m = menu()
  m.press('4', 'ct4')
  // Around a patch the focus only goes for a moment.
  await m.blur(m.el)
  assert.equal(m.el.value, 'ct4')
  await m.blur()
  assert.equal(m.el.value, 'ct5')
  m.press('Enter')
  assert.deepEqual(m.sent, [])
})

test('a key still chooses a game that waits for more players', async () => {
  const m = menu()
  m.press('ArrowUp', 'ct4')
  m.press('ArrowDown', 'team6')
  assert.deepEqual(m.sent, ['team6'])
  await m.blur()
  assert.equal(m.el.value, 'team6')
})

test('a game picked from the open menu is chosen at once', () => {
  const m = menu()
  m.choose('team4')
  assert.deepEqual(m.sent, ['team4'])
  // Arrows inside the open menu choose nothing; Enter there does.
  m.press('ArrowUp')
  m.press('Enter', 'ct4')
  assert.deepEqual(m.sent, ['team4', 'ct4'])
})

test('the server says which game the table plays', () => {
  const m = menu()
  m.hook.told({id: 'team6'})
  assert.equal(m.el.value, 'team6')
  // The answer to a game passed on the way does not undo the one held.
  m.press('ArrowUp', 'ct5')
  m.press('ArrowUp', 'ct4')
  m.el.value = 'ct5'
  m.hook.updated()
  assert.equal(m.el.value, 'ct4')
  m.hook.told({id: 'ct5'})
  assert.equal(m.el.value, 'ct4')
  m.press('Enter')
  assert.deepEqual(m.sent, ['ct5', 'ct4'])
})
