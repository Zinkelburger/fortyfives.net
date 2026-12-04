import test from 'node:test'
import assert from 'node:assert/strict'
import {parseWeights, evalGroup, evalPlan, createAnalysisNet} from '../js/analysis_net.mjs'

// A weight file in the server's format (Net.load_team!/load_ct!), made from
// a seeded generator, with each net's arrays kept for the reference below.
function weightFile({ct = false, sizes = {bid: [6, 5, 3], pass: [4, 3, 2], keep: [7, 4, 3], play: [9, 5, 4]}, seed = 1} = {}) {
  let s = seed
  const rand = () => { s = (s * 1103515245 + 12345) % 2147483648; return Math.fround(s / 2147483648 - 0.5) }
  const ints = ct ? [0x43543435, 3] : [1]
  const nets = {}
  const parts = []
  for (const name of ['bid', 'pass', 'keep', 'play']) {
    const [inputs, h1, h2] = sizes[name]
    const net = {inputs, h1, h2}
    for (const [key, n] of [['w1', inputs * h1], ['b1', h1], ['w2', h1 * h2], ['b2', h2], ['w3', h2], ['b3', 1]]) {
      net[key] = Array.from({length: n}, rand)
    }
    nets[name] = net
    parts.push({ints: [inputs, h1, h2], floats: [...net.w1, ...net.b1, ...net.w2, ...net.b2, ...net.w3, ...net.b3]})
  }
  const length = ints.length * 4 + parts.reduce((n, p) => n + 12 + p.floats.length * 4, 0)
  const buffer = new ArrayBuffer(length)
  const view = new DataView(buffer)
  let off = 0
  for (const i of ints) { view.setUint32(off, i, true); off += 4 }
  for (const p of parts) {
    for (const i of p.ints) { view.setInt32(off, i, true); off += 4 }
    for (const f of p.floats) { view.setFloat32(off, f, true); off += 4 }
  }
  return {buffer, nets}
}

// The network written out plainly: ReLU(ReLU(x W1 + b1) W2 + b2) w3 + b3.
function reference(net, active) {
  const a1 = net.b1.map((b, j) => Math.max(0, b + active.reduce((acc, i) => acc + net.w1[i * net.h1 + j], 0)))
  const a2 = net.b2.map((b, k) => Math.max(0, b + a1.reduce((acc, x, j) => acc + x * net.w2[j * net.h2 + k], 0)))
  return net.b3[0] + a2.reduce((acc, x, k) => acc + x * net.w3[k], 0)
}

test('a partnership file and a cutthroat file both parse', () => {
  for (const ct of [false, true]) {
    const {buffer} = weightFile({ct})
    const nets = parseWeights(buffer)
    assert.deepEqual(Object.keys(nets), ['bid', 'pass', 'keep', 'play'])
    assert.equal(nets.play.inputs, 9)
    assert.equal(nets.play.h1, 5)
    assert.equal(nets.play.h2, 4)
  }
})

test('a short or long file is refused', () => {
  const {buffer} = weightFile()
  assert.throws(() => parseWeights(buffer.slice(0, buffer.byteLength - 4)), /short/)
  const long = new Uint8Array(buffer.byteLength + 4)
  long.set(new Uint8Array(buffer))
  assert.throws(() => parseWeights(long.buffer), /long/)
})

test('each candidate is valued on the base inputs plus its own', () => {
  for (const seed of [1, 2, 3, 4, 5]) {
    const {buffer, nets: raw} = weightFile({seed})
    const nets = parseWeights(buffer)
    const values = evalGroup(nets, {net: 'keep', base: [0, 3], cands: [[], [1], [2, 6], [6, 2, 5]]})
    const expected = [[0, 3], [0, 3, 1], [0, 3, 2, 6], [0, 3, 6, 2, 5]].map(a => reference(raw.keep, a))
    values.forEach((v, i) => assert.ok(Math.abs(v - expected[i]) < 1e-9, `${v} vs ${expected[i]}`))
  }
})

test('an input may repeat, and a group may have no candidates', () => {
  const {buffer, nets: raw} = weightFile()
  const nets = parseWeights(buffer)
  const [v] = evalGroup(nets, {net: 'bid', base: [], cands: [[2, 2]]})
  assert.ok(Math.abs(v - reference(raw.bid, [2, 2])) < 1e-9)
  assert.deepEqual(evalGroup(nets, {net: 'bid', base: [1], cands: []}), [])
})

test('a plan is valued group by group', () => {
  const {buffer} = weightFile()
  const nets = parseWeights(buffer)
  const plan = [{net: 'pass', base: [], cands: [[0, 1]]}, {net: 'bid', base: [], cands: [[0], [1], [2]]}]
  const values = evalPlan(nets, plan)
  assert.equal(values.length, 2)
  assert.equal(values[0].length, 1)
  assert.equal(values[1].length, 3)
})

test('an input outside the net or an unknown net is an error', () => {
  const nets = parseWeights(weightFile().buffer)
  assert.throws(() => evalGroup(nets, {net: 'bid', base: [6], cands: [[]]}), /bad input/)
  assert.throws(() => evalGroup(nets, {net: 'bid', base: [-1], cands: [[]]}), /bad input/)
  assert.throws(() => evalGroup(nets, {net: 'bid', base: [], cands: [[1.5]]}), /bad input/)
  assert.throws(() => evalGroup(nets, {net: 'belief', base: [], cands: [[]]}), /no belief net/)
})

function mountHook(t, {fetchResults, weights = '/analysis/weights/team4-aa.bin', values}) {
  const fetched = []
  const fetchImpl = async url => {
    fetched.push(url)
    const result = fetchResults.shift()
    if (result instanceof Error) throw result
    return result
  }
  const pushed = []
  const handlers = {}
  const hook = {
    ...createAnalysisNet(fetchImpl),
    el: {dataset: {weights, values}},
    handleEvent(name, fn) { handlers[name] = fn },
    pushEvent(name, payload) { pushed.push([name, payload]) },
  }
  hook.mounted()
  const settle = () => new Promise(resolve => setTimeout(resolve, 0)).then(() => hook.queue)
  return {hook, fetched, pushed, ask: payload => handlers['analysis:eval'](payload), settle}
}

const ok = buffer => ({ok: true, status: 200, arrayBuffer: async () => buffer})

test('the hook fetches the weights once and answers each question in order', async t => {
  const {buffer} = weightFile()
  const {fetched, pushed, ask, settle} = mountHook(t, {fetchResults: [ok(buffer)]})
  // Mounting starts the download.
  assert.deepEqual(fetched, ['/analysis/weights/team4-aa.bin'])

  const plan = [{net: 'play', base: [0], cands: [[1], [2]]}]
  ask({id: 1, weights: '/analysis/weights/team4-aa.bin', plans: [plan]})
  ask({id: 2, weights: '/analysis/weights/team4-aa.bin', plans: [plan, plan]})
  await settle()

  assert.equal(fetched.length, 1)
  assert.deepEqual(pushed.map(([name, p]) => [name, p.id, p.values.length]), [
    ['analysis:values', 1, 1],
    ['analysis:values', 2, 2],
  ])
  assert.deepEqual(pushed[0][1].values[0], evalPlan(parseWeights(buffer), plan))
})

test('a failed download is an error answer, and the next question tries again', async t => {
  const {buffer} = weightFile()
  const {fetched, pushed, ask, settle} = mountHook(t, {
    weights: null,
    fetchResults: [{ok: false, status: 404}, ok(buffer)],
  })
  assert.deepEqual(fetched, [])

  const plan = [{net: 'bid', base: [], cands: [[0]]}]
  ask({id: 1, weights: '/w.bin', plans: [plan]})
  await settle()
  assert.deepEqual(pushed[0], ['analysis:values', {id: 1, error: 'weights 404'}])

  ask({id: 2, weights: '/w.bin', plans: [plan]})
  await settle()
  assert.equal(fetched.length, 2)
  assert.equal(pushed[1][1].id, 2)
  assert.equal(pushed[1][1].values[0][0].length, 1)
})

test('a question the weights cannot answer is an error answer, and the next one is still answered', async t => {
  const {buffer} = weightFile()
  const {pushed, ask, settle} = mountHook(t, {fetchResults: [ok(buffer)]})
  ask({id: 1, weights: '/analysis/weights/team4-aa.bin', plans: [[{net: 'bid', base: [99], cands: [[]]}]]})
  ask({id: 2, weights: '/analysis/weights/team4-aa.bin', plans: [[{net: 'bid', base: [], cands: [[1]]}]]})
  await settle()
  assert.equal(pushed[0][1].id, 1)
  assert.match(pushed[0][1].error, /bad input 99/)
  assert.equal(pushed[1][1].id, 2)
  assert.ok(Array.isArray(pushed[1][1].values))
})

test('mounting starts both downloads, the bots\' weights and the board\'s values, once each', async t => {
  const {buffer} = weightFile()
  const {fetched, pushed, ask, settle} = mountHook(t, {
    values: '/analysis/weights/team4_values-bb.bin',
    fetchResults: [ok(buffer), ok(buffer)],
  })
  assert.deepEqual(fetched, ['/analysis/weights/team4-aa.bin', '/analysis/weights/team4_values-bb.bin'])

  const plan = [{net: 'play', base: [0], cands: [[1]]}]
  ask({id: 1, weights: '/analysis/weights/team4_values-bb.bin', plans: [plan]})
  ask({id: 2, weights: '/analysis/weights/team4-aa.bin', plans: [plan]})
  await settle()
  assert.equal(fetched.length, 2)
  assert.deepEqual(pushed.map(([, p]) => p.id), [1, 2])
})

test('when the values are the bots\' own file, it is fetched once', async t => {
  const {buffer} = weightFile()
  const {fetched} = mountHook(t, {values: '/analysis/weights/team4-aa.bin', fetchResults: [ok(buffer)]})
  assert.deepEqual(fetched, ['/analysis/weights/team4-aa.bin'])
})
