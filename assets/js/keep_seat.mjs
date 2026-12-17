// Renews the seat cookie each time a game table opens. A table's next game
// opens over the socket, where the server cannot set a cookie, so the page
// asks for it with a request of its own (the server's
// Website45sV3Web.SeatCookieController). One that fails is dropped: the
// cookie then lasts as long as it did.

export const SEAT_PATH = '/site/seat'

export function renewSeat(doc, fetch) {
  const token = doc.querySelector("meta[name='csrf-token']")?.getAttribute('content')
  if (!token || typeof fetch !== 'function') return Promise.resolve()
  try {
    return fetch(SEAT_PATH, {
      method: 'POST',
      headers: {'x-csrf-token': token},
      credentials: 'same-origin',
    }).then(() => {}, () => {})
  } catch (_error) {
    return Promise.resolve()
  }
}

export const KeepSeat = {
  mounted() { renewSeat(document, window.fetch?.bind(window)) },
}
