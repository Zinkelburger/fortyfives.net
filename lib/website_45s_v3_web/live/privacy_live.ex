defmodule Website45sV3Web.PrivacyLive do
  @moduledoc """
  The privacy page. What it says has to stay true of the site: the
  retention periods (`config :website_45s_v3, Website45sV3.Analytics`,
  `scripts/pull-prod-logs.sh`, `scripts/pull-prod-backups.sh`, journald on
  the host via `deploy/contabo/host/apply.sh`), the cookies
  (`Website45sV3Web.VisitorId`, `Website45sV3Web.UserAuth`) and who is not
  tracked (`Website45sV3Web.TrackingRegion`). See `docs/privacy-plan.md`.
  """
  use Website45sV3Web, :live_view

  @contact "privacy@fortyfives.net"
  @updated "December 22, 2026"

  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Privacy | Forty Fives",
       meta_description:
         "What fortyfives.net collects, why, how long it is kept, and how to delete your account.",
       contact: @contact,
       updated: @updated
     )}
  end

  def render(assigns) do
    ~H"""
    <article
      id="privacy"
      class="mx-auto px-5 pt-8 pb-12"
      style="color: #d2e8f9; max-width: 31rem; font-size: 0.9rem; font-weight: 400; line-height: 1.65;"
    >
      <h1 class="font-bold" style="font-size: 2rem; letter-spacing: normal; line-height: 1.2;">
        Privacy
      </h1>
      <p class="mb-6" style="color: #a9c4dc;">Last updated {@updated}.</p>

      <p class="mb-3">
        fortyfives.net is a free site run by one person. It has no ads, and it does not sell or share
        your information.
      </p>

      <h2
        class="font-bold mt-8 mb-2"
        style="font-size: 1.1rem; letter-spacing: normal; line-height: 1.3;"
      >
        What is collected
      </h2>
      <ul class="list-disc pl-6 space-y-2">
        <li>
          <strong>Your account.</strong>
          If you sign up, your email address, username and password. The password is stored only as a hash.
          If you sign in with Google, Google tells the site your email address and account ID.
        </li>
        <li>
          <strong>Games.</strong> The moves in each game and the names at the table.
        </li>
        <li>
          <strong>Visits.</strong>
          The pages you open and what you do on them, the table codes you type, your browser, operating system and screen size,
          and the site you came from.
        </li>
        <li>
          <strong>Taps at the table.</strong>
          What you tap or click during a game and where on the screen, used to find problems with the game.
        </li>
        <li>
          <strong>Server logs.</strong>
          Every request to the site is logged with your IP address, the time, the page or file requested,
          the page you came from and your browser. This applies to all visitors, including visitors in
          Europe. The logs are used to block attacks and to find out what happened if someone breaks into
          the server. They are not used to count visits.
        </li>
      </ul>

      <h2
        class="font-bold mt-8 mb-2"
        style="font-size: 1.1rem; letter-spacing: normal; line-height: 1.3;"
      >
        Visitors in Europe
      </h2>
      <p class="mb-3">
        If you visit from the EU, the EEA, the UK or Switzerland, the site sets no visitor cookie and
        logs no taps at the table. Your visits are counted without linking one visit to the next.
      </p>

      <h2
        class="font-bold mt-8 mb-2"
        style="font-size: 1.1rem; letter-spacing: normal; line-height: 1.3;"
      >
        Cookies
      </h2>
      <ul class="list-disc pl-6 space-y-2">
        <li>
          <strong>Session.</strong> Holds your sign-in and seat until you close your browser.
        </li>
        <li>
          <strong>Seat (ff_seat).</strong>
          Keeps your seat at a table if your browser closes. It lasts 4 hours from the last page you load or game you start.
          Its ID is kept with your games and, outside Europe, with your visits.
        </li>
        <li>
          <strong>Sign-in.</strong>
          Keeps you signed in after you close your browser. It lasts 60 days, renewed when you visit, and is deleted when you log out.
        </li>
        <li>
          <strong>Visitor (ff_vid).</strong>
          Tells a returning browser from a new one. It lasts a year and is not set for visitors in Europe.
        </li>
      </ul>
      <p class="mb-3">
        Your browser also keeps your guest name, the help tips you have seen and your replay speed.
        These stay in your browser.
      </p>

      <h2
        class="font-bold mt-8 mb-2"
        style="font-size: 1.1rem; letter-spacing: normal; line-height: 1.3;"
      >
        How long it is kept
      </h2>
      <ul class="list-disc pl-6 space-y-2">
        <li>Taps at the table: 60 days.</li>
        <li>Recordings of the game table, which the site made until December 2026: 60 days.</li>
        <li>Visits: 1 year.</li>
        <li>The moves of each game: 1 year. Results (who played and the score) are kept.</li>
        <li>
          Server logs: 90 days on the server. A copy is kept for 180 days on an encrypted disk, for security.
        </li>
        <li>Backups: up to 1 year.</li>
        <li>Your account: until you delete it.</li>
      </ul>

      <h2
        class="font-bold mt-8 mb-2"
        style="font-size: 1.1rem; letter-spacing: normal; line-height: 1.3;"
      >
        Who else handles it
      </h2>
      <ul class="list-disc pl-6 space-y-2">
        <li>Contabo hosts the site in Germany.</li>
        <li>Cloudflare carries all traffic to the site.</li>
        <li>Amazon SES sends the sign-up and password emails.</li>
        <li>Google handles Sign in with Google.</li>
      </ul>

      <h2
        class="font-bold mt-8 mb-2"
        style="font-size: 1.1rem; letter-spacing: normal; line-height: 1.3;"
      >
        Deleting your account
      </h2>
      <p class="mb-3">
        In Settings, choose Delete account. Your account and email address are removed, and your name in
        past games becomes "Deleted player". Copies in backups are gone within a year.
      </p>

      <h2
        class="font-bold mt-8 mb-2"
        style="font-size: 1.1rem; letter-spacing: normal; line-height: 1.3;"
      >
        Contact
      </h2>
      <p class="mb-3">
        To ask what the site holds about you, or about anything on this page, email <a
          href={"mailto:#{@contact}"}
          class="underline"
        >{@contact}</a>.
      </p>
    </article>
    """
  end
end
