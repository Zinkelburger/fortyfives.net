// The analysis board's value networks, evaluated in the browser.
//
// The server works out the positions and their network inputs
// (Website45sV3.Analysis.Advisor.plan/2); this file only does the arithmetic,
// so the board's CPU cost is the visitor's. A weight file is the one the
// server loads (Website45sV3.Analysis.Net): four nets, bid, pass, keep, play,
// each sparse binary input -> h1 -> h2 -> 1 with ReLU. Sums are taken in the
// same order as Net.eval on the server, in doubles, so both give the same
// numbers.

const CT_MAGIC = 0x43543435
const NETS = ['bid', 'pass', 'keep', 'play']

// Parses a weight file (an ArrayBuffer) into {bid, pass, keep, play}.
export function parseWeights(buffer) {
  const view = new DataView(buffer)
  // Partnership: int use_score. Cutthroat: magic, int players.
  let off = view.getUint32(0, true) === CT_MAGIC ? 8 : 4
  const nets = {}

  const floats = n => {
    if (off + n * 4 > buffer.byteLength) throw new Error('weight file is short')
    const out = new Float32Array(n)
    for (let i = 0; i < n; i++) out[i] = view.getFloat32(off + i * 4, true)
    off += n * 4
    return out
  }

  for (const name of NETS) {
    if (off + 12 > buffer.byteLength) throw new Error('weight file is short')
    const inputs = view.getInt32(off, true)
    const h1 = view.getInt32(off + 4, true)
    const h2 = view.getInt32(off + 8, true)
    off += 12
    const w1 = floats(inputs * h1)
    const b1 = floats(h1)
    const w2 = floats(h1 * h2)
    const b2 = floats(h2)
    const w3 = floats(h2)
    const b3 = floats(1)[0]
    nets[name] = {inputs, h1, h2, w1, b1, w2, b2, w3, b3}
  }

  if (off !== buffer.byteLength) throw new Error('weight file is long')
  return nets
}

function addRows(acc, net, active) {
  const h1 = net.h1
  for (const i of active) {
    if (!Number.isInteger(i) || i < 0 || i >= net.inputs) throw new Error(`bad input ${i}`)
    const row = i * h1
    for (let j = 0; j < h1; j++) acc[j] += net.w1[row + j]
  }
  return acc
}

function tail(net, a1) {
  const {h1, h2, w2, w3} = net
  const a2 = Float64Array.from(net.b2)
  for (let j = 0; j < h1; j++) {
    const x = a1[j]
    if (x <= 0) continue
    const row = j * h2
    for (let k = 0; k < h2; k++) a2[k] += x * w2[row + k]
  }
  let out = net.b3
  for (let k = 0; k < h2; k++) if (a2[k] > 0) out += a2[k] * w3[k]
  return out
}

// One group: the inputs every candidate shares (`base`), then each
// candidate's own. Returns a value per candidate.
export function evalGroup(nets, {net: name, base, cands}) {
  const net = nets[name]
  if (!net) throw new Error(`no ${name} net`)
  const shared = addRows(Float64Array.from(net.b1), net, base)
  return cands.map(extra => tail(net, addRows(Float64Array.from(shared), net, extra)))
}

// A plan is a list of groups; returns a list of value lists.
export function evalPlan(nets, plan) {
  return plan.map(group => evalGroup(nets, group))
}

// The hook: answers "analysis:eval" with "analysis:values". Weight files are
// fetched once per URL (the URL names the file's contents, so the browser and
// any cache in front can keep it) and requests are answered in order.
export function createAnalysisNet(fetchImpl = (...args) => fetch(...args)) {
  const loaded = new Map()

  const load = url => {
    if (!loaded.has(url)) {
      const promise = fetchImpl(url)
        .then(res => {
          if (!res.ok) throw new Error(`weights ${res.status}`)
          return res.arrayBuffer()
        })
        .then(parseWeights)
      // A failed download is tried again on the next request.
      promise.catch(() => loaded.delete(url))
      loaded.set(url, promise)
    }
    return loaded.get(url)
  }

  return {
    mounted() {
      this.queue = Promise.resolve()
      this.warm()
      this.handleEvent('analysis:eval', ({id, weights, plans}) => {
        this.queue = this.queue.then(async () => {
          try {
            const nets = await load(weights)
            this.pushEvent('analysis:values', {id, values: plans.map(plan => evalPlan(nets, plan))})
          } catch (error) {
            this.pushEvent('analysis:values', {id, error: String(error && error.message || error)})
          }
        })
      })
    },
    updated() { this.warm() },
    // Starts the downloads for the game's variant (the bots' weights and the
    // board's values, which may be the same file) before the first hint is asked for.
    warm() {
      for (const url of new Set([this.el.dataset.weights, this.el.dataset.values])) {
        if (url) load(url).catch(() => {})
      }
    },
  }
}
