import test from 'node:test'
import assert from 'node:assert/strict'
import {RulesNav, PrintPage, currentIndex} from '../js/rules_nav.mjs'

test('the section being read is the last whose heading reached the line', () => {
  assert.equal(currentIndex([300, 900, 1500], 24), 0)
  assert.equal(currentIndex([-200, 24, 600], 24), 1)
  assert.equal(currentIndex([-900, -300, 25], 24), 1)
  assert.equal(currentIndex([-900, -300, -10], 24), 2)
})

function fixture(t, {tops, barTop = 0, scrollY = 0, pageHeight = 5000}) {
  const listeners = {}
  const section = (id, title, top) => ({
    id, dataset: {rulesSection: title}, getBoundingClientRect: () => ({top}),
  })
  const link = id => {
    const attrs = {}
    return {
      dataset: {section: id}, attrs,
      setAttribute(name, value) { attrs[name] = value },
      removeAttribute(name) { delete attrs[name] },
    }
  }
  const sections = [section('glance', 'At a glance', tops[0]), section('cards', 'Card ranks', tops[1]),
    section('online', 'Playing online', tops[2])]
  const links = ['glance', 'cards', 'online', 'glance', 'cards', 'online'].map(link)
  const bar = {
    offsetHeight: 52,
    getBoundingClientRect: () => ({bottom: barTop + 52}),
  }
  const toggleAttrs = {}
  const toggle = {
    contains: target => target === toggle,
    setAttribute(name, value) { toggleAttrs[name] = value },
    focus() { toggle.focused = true },
  }
  const label = {textContent: 'At a glance'}
  const list = {hidden: true, style: {}}
  const el = {
    querySelectorAll: selector => selector === '[data-rules-section]' ? sections : links,
    querySelector: selector => ({
      '.learn-bar': bar, '.learn-bar-toggle': toggle, '.learn-bar-current': label,
      '.learn-bar-list': list,
    })[selector],
  }
  const target = {
    addEventListener(name, fn) { listeners[name] = fn },
    removeEventListener(name) { delete listeners[name] },
  }
  globalThis.window = {...target, innerHeight: 800, scrollY}
  globalThis.document = {...target, documentElement: {scrollHeight: pageHeight}}
  globalThis.requestAnimationFrame = fn => { fn(); return 1 }
  globalThis.cancelAnimationFrame = () => {}
  t.after(() => { delete globalThis.window; delete globalThis.document })

  const hook = {...RulesNav, el}
  hook.mounted()
  return {hook, links, label, list, toggle, toggleAttrs, listeners}
}

test('at the top the first section is current', t => {
  const {label, links} = fixture(t, {tops: [400, 1200, 3000], barTop: 100})
  assert.equal(label.textContent, 'At a glance')
  assert.deepEqual(links.map(l => l.attrs['aria-current']),
    ['location', undefined, undefined, 'location', undefined, undefined])
})

test('further down the bar names the section being read, in every list', t => {
  const {label, links} = fixture(t, {tops: [-900, 60, 2000]})
  // 60 is above the reading line once the bar's own height is counted.
  assert.equal(label.textContent, 'Card ranks')
  assert.deepEqual(links.map(l => l.attrs['aria-current']),
    [undefined, 'location', undefined, undefined, 'location', undefined])
})

test('the open list is as tall as the window under the bar', t => {
  const {list, toggle, listeners} = fixture(t, {tops: [400, 1200, 3000], barTop: 100})
  listeners.click({target: toggle})
  // 800 of window, the bar's foot at 152, and 12 clear under the list.
  assert.equal(list.style.maxHeight, '636px')
})

test('the end of the page is the last section, however short', t => {
  const {label} = fixture(t, {
    tops: [-4000, -3000, 500], scrollY: 4200, pageHeight: 5000,
  })
  assert.equal(label.textContent, 'Playing online')
})

test('a tap on the bar opens its list; a tap elsewhere or Escape closes it', t => {
  const {list, toggle, toggleAttrs, listeners} =
    fixture(t, {tops: [-900, 60, 2000]})

  listeners.click({target: toggle})
  assert.equal(list.hidden, false)
  assert.equal(toggleAttrs['aria-expanded'], 'true')

  listeners.click({target: {}})
  assert.equal(list.hidden, true)
  assert.equal(toggleAttrs['aria-expanded'], 'false')

  listeners.click({target: toggle})
  listeners.keydown({key: 'Escape'})
  assert.equal(list.hidden, true)
  assert.equal(toggle.focused, true)
})

test('a section inside a part is the one being read, and its part is marked', t => {
  const {hook, links, label} = fixture(t, {tops: [-900, -300, 2000]})
  const [, part] = hook.sections
  const inside = {
    id: 'trump-order', dataset: {rulesSection: 'Trump'}, getBoundingClientRect: () => ({top: -100}),
    parentElement: {closest: () => part},
  }
  hook.sections.splice(2, 0, inside)
  const attrs = {}
  hook.links.push({
    dataset: {section: 'trump-order'}, attrs,
    setAttribute(name, value) { attrs[name] = value },
    removeAttribute(name) { delete attrs[name] },
  })
  hook.update()

  assert.equal(label.textContent, 'Trump')
  assert.equal(attrs['aria-current'], 'location')
  assert.deepEqual(links.map(l => 'data-within' in l.attrs),
    [false, true, false, false, true, false])
  assert.deepEqual(links.map(l => l.attrs['aria-current']), Array(6).fill(undefined))
})

test('the Print button prints the page', t => {
  const {listeners, list} = fixture(t, {tops: [400, 1200, 3000]})
  let printed = 0
  globalThis.window.print = () => { printed += 1 }
  listeners.click({target: {closest: selector => selector === '[data-print]' ? {} : null}})
  assert.equal(printed, 1)
  assert.equal(list.hidden, true)
})

test('a page with only the Print button prints too', t => {
  let printed = 0
  const listeners = {}
  globalThis.window = {print: () => { printed += 1 }}
  t.after(() => { delete globalThis.window })
  const el = {
    addEventListener(name, fn) { listeners[name] = fn },
    removeEventListener(name) { delete listeners[name] },
  }
  const hook = {...PrintPage, el}
  hook.mounted()

  listeners.click({target: {closest: selector => selector === '[data-print]' ? {} : null}})
  listeners.click({target: {closest: () => null}})
  assert.equal(printed, 1)

  hook.destroyed()
  assert.equal(listeners.click, undefined)
})
