// Selection stays local for immediate touch feedback. Submission is followed
// by an authoritative refresh; a transport acknowledgement is not a game move.
export const CardSelection = {
  mounted() {
    this.selectedCards = new Set()
    this.pending = false
    this.connected = true
    this.version = this.el.dataset.selectionVersion
    this.onClick = event => {
      const action = event.target.closest('[data-hand-action]')
      if (action && this.el.contains(action)) return this.submit(action)
      const button = event.target.closest('button[data-card]')
      if (!button || !this.el.contains(button) || button.disabled || this.locked()) return
      this.notice = ''
      const value = button.dataset.card
      if (this.selectedCards.has(value)) {
        this.selectedCards.delete(value)
      } else if (this.el.dataset.phase === 'Discard' && this.selectedCards.size === 5) {
        this.notice = 'Up to 5. Deselect one first.'
      } else {
        if (this.el.dataset.phase === 'Playing') this.selectedCards.clear()
        this.selectedCards.add(value)
      }
      this.render()
    }
    this.el.addEventListener('click', this.onClick)
    this.render()
  },
  updated() {
    if (this.version !== this.el.dataset.selectionVersion) {
      this.version = this.el.dataset.selectionVersion
      this.selectedCards.clear()
      this.pending = false
      this.notice = ''
    }
    this.render()
  },
  disconnected() {
    this.connected = false
    this.pending = false
    this.selectedCards.clear()
    this.render()
  },
  reconnected() {
    this.pushEvent('refresh_hand', {}, () => {
      this.connected = true
      this.render()
    })
  },
  destroyed() {
    this.el.removeEventListener('click', this.onClick)
    clearTimeout(this.pendingTimer)
  },
  locked() {
    return !this.connected || this.pending || this.el.dataset.locked === 'true'
  },
  // How many cards the button needs: one, or with six players two to keep.
  needed() {
    return this.el.dataset.phase === 'Discard' ? Number(this.el.dataset.minKeep) || 1 : 1
  },
  submit(button) {
    if (button.disabled || this.locked() || this.selectedCards.size < this.needed()) return
    const cards = [...this.selectedCards]
    this.pending = true
    this.notice = ''
    this.render()
    const version = this.version
    const refresh = () => this.pushEvent('refresh_hand', {}, () => {
      if (this.version === version && this.pending) {
        this.pending = false
        this.notice = 'Move not applied. Try again.'
      }
      this.render()
    })
    this.pushEvent(button.dataset.handAction, {cards}, refresh)
    // If an acknowledgement is lost without a disconnect, fetch state before
    // allowing a retry. Never blindly resend an irreversible game action.
    clearTimeout(this.pendingTimer)
    this.pendingTimer = setTimeout(() => {
      if (this.pending && this.connected) refresh()
    }, 5000)
  },
  render() {
    this.el.dataset.selectedCards = JSON.stringify([...this.selectedCards])
    // The step marks point at the cards until the button works, then at it.
    this.el.dataset.picked = String(this.selectedCards.size >= this.needed())
    this.el.querySelectorAll('button[data-card]').forEach(button => {
      const selected = this.selectedCards.has(button.dataset.card)
      button.setAttribute('aria-pressed', String(selected))
      button.querySelector('img').classList.toggle('selected-card', selected)
    })
    const action = this.el.querySelector('[data-hand-action]')
    if (!action) return
    const confirmed = this.el.dataset.confirmed === 'true'
    const count = this.selectedCards.size
    const total = this.el.querySelectorAll('button[data-card]').length
    const short = count < this.needed()
    action.disabled = this.locked() || short
    action.textContent = this.pending ? 'Sending…' : confirmed ? 'Cards kept' :
      this.el.dataset.phase === 'Discard' ?
        (count && short ? `Keep at least ${this.needed()}` : count ? (count === total ? `Keep all ${count} cards` : `Keep ${count} · Discard ${total - count}`) : 'Choose cards to keep') : 'Play Card'
    const summary = this.el.querySelector('#selection-summary')
    if (!summary) return
    // The status line already says whose turn it is and when the table is
    // reconnecting, and the button what it will do: the summary only says
    // why a tap did nothing.
    summary.textContent = this.notice && this.connected && !this.pending ? this.notice : ''
  },
}
