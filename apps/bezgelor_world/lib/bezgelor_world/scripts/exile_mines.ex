defmodule BezgelorWorld.Scripts.ExileMines do
  @moduledoc """
  The Exile Mines of "Beware of Mines and Scrabions" (quest 5593, and 5595): Creature2 24251, disarmed with
  its activate spell 42303 (2 s, Activate, QuestAdvanceObjective for both quests, SetBusy 6 s). A disarmed
  mine then goes off: as the activation ends it casts, at itself and together, "Detonate Mine Fluff" 26537 (the
  mine's visual) and "Q5593 - Mine Disarm Explosion" 30675, whose 5 s cast shows the red
  circle the player has to step out of, then knocks back (ForcedMove), damages and knocks down (CCStateSet
  3.5 s) the units in it and despawns the mine (DespawnUnit), which comes back by its spawn's respawn.

  Nothing in the tables casts 26537 or 30675 (no effect row names them): the mine's own script did, both 2.0 s
  after the disarm began (three disarms on record). Logs `[ExileMine]`.
  """
  use BezgelorWorld.Script, creature: [24_251]

  require Logger

  @fluff 26_537
  @disarm_explosion 30_675

  @doc "The spell a disarmed mine casts at itself."
  def disarm_explosion, do: @disarm_explosion

  @impl true
  def on_activate(player, _unit, :activate, _ctx) do
    Logger.info("[ExileMine] #{Map.get(player, :name)} disarms an Exile Mine")
    [{:cast, :self, @fluff, :self}, {:cast, :self, @disarm_explosion, :self}]
  end

  def on_activate(_player, _unit, _kind, _ctx), do: :ok
end
