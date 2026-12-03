defmodule Website45sV3Web.LearnLive do
  use Website45sV3Web, :live_view

  alias Website45sV3Web.PageHTML
  alias Website45sV3Web.PlayAlong
  alias Website45sV3Web.RulesGuide
  alias Website45sV3Web.SiteTracking

  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "45s Rules: How to Play the 45s Card Game (Forty Fives)",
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
       play_open: MapSet.new(PlayAlong.scenes()),
       play_tracked: MapSet.new()
     )}
  end

  # A play-along scene is open under its section until its row is closed.
  def handle_event("play_along_show", %{"scene" => name}, socket) do
    open = socket.assigns.play_open

    open =
      case scene(name) do
        nil -> open
        scene -> if scene in open, do: MapSet.delete(open, scene), else: MapSet.put(open, scene)
      end

    {:noreply, assign(socket, play_open: open)}
  end

  # A tap in one of the play-along scenes (see `PlayAlong`). Finishing a
  # scene opens the next, which its "Next" link jumps to.
  def handle_event("play_along", params, socket) do
    scenes = PlayAlong.handle(socket.assigns.play_along, params)
    scene = scene(params["scene"])

    open =
      with %{stage: :done} <- scenes[scene],
           next when next != nil <- PlayAlong.next_scene(scene) do
        MapSet.put(socket.assigns.play_open, next)
      else
        _ -> socket.assigns.play_open
      end

    {:noreply, socket |> assign(play_along: scenes, play_open: open) |> track_play(scene, scenes)}
  end

  # For the site analytics: the first tap in a scene, and finishing it, once
  # each per page load.
  defp track_play(socket, nil, _scenes), do: socket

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
