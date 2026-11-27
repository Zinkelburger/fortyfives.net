// "Next hand in 6s" under the hand's scores, and "Leaving in" under the
// final ones. The count is a fixed number of seconds (data-seconds), not a
// server deadline. A pause (data-paused) stops it at the full time, because
// the game shows the scores for all of it again once it is unpaused; it
// then starts over. Patches put the server's number back in the element, so
// every one is redrawn with the count.
export const ScoringCountdown = {
  mounted() { this.sync() },
  updated() { this.sync() },
  destroyed() { this.halt() },
  sync() {
    const full = parseInt(this.el.dataset.seconds || '0', 10)
    const paused = this.el.dataset.paused === 'true'
    if (paused) {
      this.halt()
      this.seconds = full
    } else if (this.seconds === undefined || this.held) {
      this.start(full)
    }
    this.held = paused
    this.show()
  },
  start(full) {
    this.halt()
    this.seconds = full
    this.interval = setInterval(() => {
      this.seconds = Math.max(this.seconds - 1, 0)
      this.show()
      if (this.seconds === 0) this.halt()
    }, 1000)
  },
  halt() {
    clearInterval(this.interval)
    this.interval = null
  },
  show() {
    const text = String(this.seconds)
    if (this.el.textContent !== text) this.el.textContent = text
  },
}
