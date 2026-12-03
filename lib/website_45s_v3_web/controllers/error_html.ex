defmodule Website45sV3Web.ErrorHTML do
  @moduledoc """
  Renders the HTML error pages.

  The endpoint is configured with `render_errors: [layout: false]`, so the
  404 and 500 templates in `error_html/` are complete documents built by
  `error_page/1`. Any other status falls back to its plain status message.
  """
  use Website45sV3Web, :html

  embed_templates "error_html/*"

  def render(template, _assigns) do
    Phoenix.Controller.status_message_from_template(template)
  end

  @doc """
  A self-contained error document in the site's navy palette, with the logo
  and links back home and to the lobby. Only inline styles are used because
  the app layout (and stylesheet) is not applied to error responses.
  """
  attr :status, :string, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true

  def error_page(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="robots" content="noindex" />
        <title>{@title} | Forty Fives</title>
        <link rel="icon" type="image/svg+xml" href="/images/favicon.svg" />
        <style>
          @font-face {
            font-family: 'Roboto';
            font-style: normal;
            font-weight: 400 700;
            font-display: swap;
            src: url("/fonts/roboto-latin-v51.woff2?vsn=d") format("woff2");
            unicode-range: U+0000-00FF, U+0131, U+0152-0153, U+02BB-02BC, U+02C6, U+02DA, U+02DC, U+0304, U+0308, U+0329, U+2000-206F, U+20AC, U+2122, U+2191, U+2193, U+2212, U+2215, U+FEFF, U+FFFD;
          }
          @font-face {
            font-family: 'Roboto';
            font-style: normal;
            font-weight: 400 700;
            font-display: swap;
            src: url("/fonts/roboto-latin-ext-v51.woff2?vsn=d") format("woff2");
            unicode-range: U+0100-02BA, U+02BD-02C5, U+02C7-02CC, U+02CE-02D7, U+02DD-02FF, U+0304, U+0308, U+0329, U+1D00-1DBF, U+1E00-1E9F, U+1EF2-1EFF, U+2020, U+20A0-20AB, U+20AD-20C4, U+2113, U+2C60-2C7F, U+A720-A7FF;
          }
          * { box-sizing: border-box; }
          html, body { margin: 0; min-height: 100%; }
          body {
            display: flex;
            flex-direction: column;
            min-height: 100vh;
            background: #041624;
            color: #d2e8f9;
            font-family: 'Roboto', 'Helvetica', 'Arial', sans-serif;
          }
          /* The site header's own size: the logo flush in the corner,
             140px wide (112px on a phone). */
          .error-header {
            background: #071f31;
            border-bottom: 2px solid #d2e8f9;
          }
          .error-header a { display: inline-block; vertical-align: top; }
          .error-header img { display: block; width: 140px; height: auto; }
          @media (max-width: 600px) { .error-header img { width: 112px; } }
          main {
            flex: 1;
            display: flex;
            flex-direction: column;
            align-items: center;
            justify-content: center;
            text-align: center;
            padding: 2rem 1rem;
          }
          .error-status {
            margin: 0;
            font-size: clamp(4rem, 15vw, 7rem);
            font-weight: 700;
            line-height: 1;
            color: #81cbf8;
          }
          h1 { margin: 0.75rem 0 1rem; font-size: clamp(1.5rem, 5vw, 2.25rem); font-weight: 500; }
          .error-message { max-width: 32rem; margin: 0 0 1.5rem; font-size: 1.1rem; line-height: 1.5; }
          .error-actions { display: flex; flex-wrap: wrap; justify-content: center; gap: 1rem; }
          .error-actions a {
            display: inline-flex;
            align-items: center;
            gap: 0.5rem;
            min-height: 48px;
            padding: 0 1.4rem 0 1.15rem;
            border: 2px solid #49677b;
            border-radius: 10px;
            background: #102c40;
            color: #d2e8f9;
            font-size: 1.05rem;
            font-weight: 500;
            text-decoration: none;
            transition: background-color 0.15s ease, border-color 0.15s ease;
          }
          .error-actions svg { width: 20px; height: 20px; flex: none; fill: currentColor; }
          .error-actions a:hover { background: #1b3d54; border-color: #81cbf8; }
          .error-actions a.primary { background: #81cbf8; border-color: #81cbf8; color: #040b12; }
          .error-actions a.primary:hover { background: #a3d9fa; border-color: #a3d9fa; }
          .error-actions a:focus-visible { outline: 3px solid #81cbf8; outline-offset: 3px; }
          @media (prefers-reduced-motion: reduce) { .error-actions a { transition: none; } }
        </style>
      </head>
      <body>
        <header class="error-header">
          <a href="/"><img src="/images/noBlue.png" alt="Forty Fives" /></a>
        </header>
        <main>
          <p class="error-status" aria-hidden="true">{@status}</p>
          <h1>{@title}</h1>
          <p class="error-message">{render_slot(@inner_block)}</p>
          <nav class="error-actions" aria-label="Error page">
            <a href="/">
              <svg viewBox="0 0 20 20" aria-hidden="true">
                <path
                  fill-rule="evenodd"
                  clip-rule="evenodd"
                  d="M9.293 2.293a1 1 0 0 1 1.414 0l7 7A1 1 0 0 1 17 11h-1v6a1 1 0 0 1-1 1h-2a1 1 0 0 1-1-1v-3a1 1 0 0 0-1-1H9a1 1 0 0 0-1 1v3a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1v-6H3a1 1 0 0 1-.707-1.707l7-7Z"
                />
              </svg>
              Home
            </a>
            <a class="primary" href="/play">
              <svg viewBox="0 0 24 24" aria-hidden="true">
                <path d="M12 1.5C9.4 5.2 3.5 8.6 3.5 13.6c0 2.7 2.1 4.8 4.7 4.8 1.4 0 2.6-.6 3.3-1.4-.2 2-1.2 3.6-2.8 4.5h6.6c-1.6-.9-2.6-2.5-2.8-4.5.7.8 1.9 1.4 3.3 1.4 2.6 0 4.7-2.1 4.7-4.8 0-5-5.9-8.4-8.5-12.1Z" />
              </svg>
              Play 45s
            </a>
          </nav>
        </main>
      </body>
    </html>
    """
  end
end
