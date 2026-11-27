// How long a paused game has before it ends, beside "Paused" (m:ss). The
// server renders the time left (data-ms-left) whenever the game state
// changes; as with TurnClock, only a new reading re-anchors the count, and
// every patch redraws what the hook wrote.

export function clockText(left) {
  if (!(left > 0)) return '0:00'
  const seconds = Math.ceil(left / 1000)
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`
}

export const PauseClock = {
  mounted() { this.start() },
  updated() {
    if (this.el.dataset.msLeft !== this.reading) this.start()
    else this.tick()
  },
  destroyed() { clearInterval(this.interval) },
  start() {
    clearInterval(this.interval)
    this.reading = this.el.dataset.msLeft
    const left = parseInt(this.reading || '', 10)
    this.endsAt = Number.isNaN(left) ? null : Date.now() + left
    this.tick()
    if (this.endsAt) this.interval = setInterval(() => this.tick(), 500)
  },
  tick() {
    const left = this.endsAt ? this.endsAt - Date.now() : 0
    const text = clockText(left)
    if (this.el.textContent !== text) this.el.textContent = text
    if (left <= 0) clearInterval(this.interval)
  },
}
