defmodule Website45sV3Web.LearnLive do
  use Website45sV3Web, :live_view

  alias Website45sV3Web.PageHTML
  alias Website45sV3Web.PlayAlong
  alias Website45sV3Web.RulesGuide
  alias Website45sV3Web.SiteTracking

  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> SiteTracking.put_data(%{layout: RulesGuide.layout()})
     |> assign(
       rules_layout: RulesGuide.layout(),
       page_title: "45s Card Game Rules - Forty Fives",
       meta_description:
         "Forty Fives (45s) is played by four people in two teams. Each player gets five cards, the high bidder names trump, and the first team to 120 points wins.",
       json_ld: RulesGuide.questions_json_ld(),
       sections: RulesGuide.sections(),
       questions: RulesGuide.questions(),
       glance: RulesGuide.glance(),
       trump_rows: RulesGuide.trump_rows(),
       off_suit_rows: RulesGuide.off_suit_rows(),
       top_trumps: RulesGuide.top_trumps(),
       renege_cases: RulesGuide.renege_cases(),
       score_rows: RulesGuide.score_rows(),
       example: RulesGuide.example(),
       replay: RulesGuide.replay(),
       play_along: PlayAlong.new(),
       play_open: nil,
       play_why: MapSet.new(),
       play_tracked: MapSet.new()
     )}
  end

  # Opening one exercise closes the other, while keeping its progress. The
  # page then moves to show the one opened (rules_nav.mjs).
  def handle_event("play_along_show", %{"scene" => name}, socket) do
    case scene(name) do
      nil ->
        {:noreply, socket}

      scene when scene == socket.assigns.play_open ->
        {:noreply, assign(socket, play_open: nil)}

      scene ->
        {:noreply,
         socket
         |> assign(play_open: scene)
         |> push_event("rules:play-along-shown", %{id: "play-#{scene}"})}
    end
  end

  # The "Why ..." row under an exercise's button opens and closes its reasons.
  def handle_event("play_along_why", %{"scene" => name}, socket) do
    case scene(name) do
      nil ->
        {:noreply, socket}

      scene ->
        why = socket.assigns.play_why
        toggle = if scene in why, do: &MapSet.delete/2, else: &MapSet.put/2
        {:noreply, assign(socket, play_why: toggle.(why, scene))}
    end
  end

  # A link to an exercise, or the page opened at one (rules_nav.mjs), opens
  # it; it never closes the one already open, unlike the toggle.
  def handle_event("play_along_open", %{"scene" => name}, socket) do
    case scene(name) do
      nil -> {:noreply, socket}
      scene -> {:noreply, assign(socket, play_open: scene)}
    end
  end

  # Keep the outcome visible until the player asks to continue. The way on
  # goes to the heading of the next exercise's section, so its rules are read
  # before it. Scroll only after the next exercise has replaced the open one
  # in the layout.
  def handle_event("play_along_next", %{"scene" => name}, socket) do
    with scene when not is_nil(scene) <- scene(name),
         true <- scene == socket.assigns.play_open,
         %{stage: :done} <- socket.assigns.play_along[scene],
         next when not is_nil(next) <- PlayAlong.next_scene(scene) do
      {:noreply,
       socket
       |> assign(play_open: next)
       |> push_event("rules:play-along-next", %{id: PlayAlong.section(next)})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("play_along", params, socket) do
    scene = scene(params["scene"])

    if scene && scene == socket.assigns.play_open do
      scenes = PlayAlong.handle(socket.assigns.play_along, params)
      {:noreply, socket |> assign(play_along: scenes) |> track_play(scene, scenes)}
    else
      {:noreply, socket}
    end
  end

  # For the site analytics: the first tap in a scene, and finishing it, once
  # each per page load.
  defp track_play(socket, scene, scenes) do
    stages = if scenes[scene].stage == :done, do: ["started", "done"], else: ["started"]

    Enum.reduce(stages, socket, fn stage, socket ->
      if {scene, stage} in socket.assigns.play_tracked do
        socket
      else
        SiteTracking.track(socket, "play_along", %{
          path: "/rules",
          data: %{scene: Atom.to_string(scene), stage: stage}
        })

        assign(socket, play_tracked: MapSet.put(socket.assigns.play_tracked, {scene, stage}))
      end
    end)
  end

  defp scene(name), do: Enum.find(PlayAlong.scenes(), &(Atom.to_string(&1) == name))

  def render(assigns), do: PageHTML.learn(assigns)
end
