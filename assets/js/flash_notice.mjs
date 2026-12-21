// Clicks a flash message away when its bar has drained. The bar is a CSS
// animation (smooth, and paused while the pointer is over the notice), so
// the notice closes on its animationend. A notice that arrives while one of
// its kind is up takes over the same element: the bar starts again, so the
// new words get their full time.
export const AutoDismissFlash = {
  mounted() {
    this.message = this.words()
    this.bar = this.el.querySelector(".progress-bar")
    this.bar?.addEventListener("animationend", () => this.el.click())
  },
  updated() {
    if (this.words() === this.message) return
    this.message = this.words()
    if (!this.bar) return
    this.bar.style.animation = "none"
    void this.bar.offsetWidth
    this.bar.style.animation = ""
  },
  words() { return this.el.querySelector(".flash-message")?.textContent },
}
