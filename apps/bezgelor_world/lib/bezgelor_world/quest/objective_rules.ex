defmodule BezgelorWorld.Quest.ObjectiveRules do
  @moduledoc """
  Which quest objectives a player's action advances.

  NexusForever updates objectives by `(QuestObjectiveType, data)` only, with
  `data` a Creature2 id (KillCreature, TalkTo, ActivateEntity, ...) or a
  TargetGroup id (KillTargetGroup(s), TalkToTargetGroup, ActivateTargetGroup).
  The client data has more shapes than that, so the rules here also cover:

    * **`data` 0 with `targetGroupIdRewardPane`**: the objective's creatures are
      that TargetGroup's (e.g. "Rescue Exile Prisoners", QuestObjective 4745:
      ActivateEntity, data 0, TargetGroup 7261 = Imprisoned Survivor 14124).
      In the starting zones 89 ActivateEntity objectives are like this; 27 of
      the groups are activatable objects, 62 are creatures to kill, escort or
      talk to, so activation, a kill and an interaction all count. Where the
      text names a creature it is in the group (42 of 54; the others name the
      quest giver).
    * **`data` a TargetGroup for a creature type** (QuestObjective 4880:
      ActivateEntity, data = targetGroupIdRewardPane = 2143, the Captive Exile
      Soldiers 12537/21015/21016; 8565, data = 2815 with no targetGroupIdRewardPane).
    * **VirtualCollect (32)**, data a VirtualItem: progresses when the player
      activates or kills a creature of the objective's TargetGroup ("Gather
      supplies from the Exile Supply Crates", TargetGroup 4372 = crate 12919;
      "collect ... by jumping into them or by destroying them", TargetGroup
      4985 = Frostbite / Crystal Guardian). The virtual item itself is only a
      name and an icon (VirtualItem.tbl); nothing is put in the inventory.
    * **Unknown10 (10)**, data a TargetGroup of activatable objects ("Overload
      the Dominion Cannons", TargetGroup 1322 = Dominion Cannon 11251, which
      has an activate spell): progresses on activation. With `data` 0 the
      objective's own TargetGroup names the units, which may be killed rather
      than used ("Caretaker Showdown" 6972: "Destroy the Power Core", data 0,
      TargetGroup 4021 = Power Core 33721): a kill or an activation counts.
    * **GatheResource (21)**, data a creature to harvest or destroy: on
      activation or kill.
    * **ClientSideInteraction (28)**, `data` a ClientSideInteraction id (217:
      interactionType 5, 5 taps in 3 s; 218: hold 8 s), TargetGroup the units
      to do it to ("Rescue Kidnapped Rustics from the cages in Deadstar
      Ravine": the Marauder Cages, whose activate spell is the generic
      instant activation 1817, not a CSI). What starts the interaction on the
      client is not in the client tables (the QuestObjective names the CSI,
      the cage's own spell doesn't), so activating a unit of the TargetGroup
      is the designed reading: it counts like ActivateEntity does.
    * **Unknown15 (15)**, "kill named creatures": like KillCreature, with data
      a creature or a TargetGroup. The objective's own TargetGroup counts as
      well: in 4 of the 9 objectives of this type that have one, `data` is a
      deleted creature or a "[TEMPLATE]" row and the group holds the named
      creatures ("What Must Be Done" 5922: data 32739, TargetGroup 7097 =
      Lord Venator 26124). Designed reading, as for ActivateEntity.

  `event` is `{:kill | :activate | :interact, creature_id}`; `groups` the
  TargetGroups the creature belongs to, directly or through a group of groups
  (`BezgelorWorld.Quest.Relations.target_groups/1`).

  CollectItem (4) with a TargetGroup is handled by the zone as a drop (see
  `BezgelorWorld.Zone.PlayerQuests.quest_drops/2`), not here.
  """

  alias BezgelorData.Store

  # QuestObjectiveType
  @kill_creature 2
  @talk_to 3
  @activate_entity 5
  @kill_target_groups 8
  @activate_entity2 9
  @unknown10 10
  @succeed_csi 12
  @activate_target_group_checklist 14
  @unknown15 15
  @kill_target_group 16
  # EnterZone (NexusForever: "data = ZoneId"): enter a WorldZone, often by riding something
  # ("Enter Exo-Lab 79 using the Eldan Teleporter", "Use a Taxi Kiosk in Gallow to fly to
  # Thayd"). Credited on arrival in `data` (`destination_zone/1`); its map marker counts only
  # when `data` names no WorldZone.
  @enter_zone 17
  @talk_to_target_group 18
  @gather_resource 21
  @enter_area 22
  @csi_objective 28
  @complete_event 25
  @activate_target_group 23
  @virtual_collect 32
  @kill_creature2 46

  # The Combat Training Room's dummies are credited by the room's script, not by
  # pressing F on or talking to them (BezgelorWorld.Scripts.CombatTrainingRoom.dummies/0).
  @scripted_dummies [70_966, 70_967, 70_968, 70_975, 71_382, 71_386]

  @doc """
  Is the creature used by pressing F with no activate spell (Creature2
  `spell4IdActivate00-03` all 0)? Such a unit is used with ClientActivateUnit rather than
  ClientActivateUnitCast. The client offers the press for

    * an activation prompt (`localizedTextIdActivateSpellText`, "Collecting");
    * a datacube or a journal volume (`datacubeId`, `datacubeVolumeId`): the "Datacube"
      activation, entry 38 of the client's table at 0x140c48150, which 0x140479560 sets while
      the character doesn't have that datacube (part) yet (0x1404a8180) and whose handler
      (0x14039d4a0) sends ClientActivateUnit for a unit without an activate spell. "Access the
      Eldan Datacube" (5907, QuestObjective 8884) names the datacube "Skeletal Catalyst"
      (40187, Datacube 230, whose WorldLocation2 48020 is the objective's marker 19452).

  Units with none of these (a quest giver, a training dummy) can't be activated at all.
  """
  @spec spell_less?(non_neg_integer()) :: boolean()
  def spell_less?(creature_id) do
    case Store.get_creature_full(creature_id) do
      {:ok, creature} ->
        no_activate_spell?(creature) and (prompt?(creature) or datacube?(creature))

      _ ->
        false
    end
  end

  defp no_activate_spell?(creature),
    do:
      Enum.all?(0..3, &((Map.get(creature, String.to_atom("spell4IdActivate0#{&1}")) || 0) == 0))

  defp prompt?(creature), do: (Map.get(creature, :localizedTextIdActivateSpellText) || 0) != 0

  defp datacube?(creature),
    do:
      (Map.get(creature, :datacubeId) || 0) != 0 or
        (Map.get(creature, :datacubeVolumeId) || 0) != 0

  # A vehicle the client offers to board (BezgelorWorld.Zone.VehicleSeats): boarding uses it.
  defp boardable?(creature),
    do:
      BezgelorWorld.Zone.VehicleSeats.vehicle(
        Map.get(creature, :ID) || Map.get(creature, :id) || 0
      ) != nil

  defp creature?(id), do: match?({:ok, _}, Store.get_creature_full(id))

  @doc "Whether `event` advances `objective` (a `BezgelorWorld.Quest.Info` objective)."
  @spec matches?(map(), {atom(), non_neg_integer()}, [non_neg_integer()] | MapSet.t()) ::
          boolean()
  def matches?(_objective, {kind, creature_id}, _groups)
      when kind in [:activate, :interact] and creature_id in @scripted_dummies,
      do: false

  # An escort or a watch is done when its unit arrives, a ride when the vehicle sets its rider down
  # (BezgelorWorld.Escorts, bez-yvb): talking to Calidor, killing the siege tank or using one of the
  # tour's sights does not count it.
  def matches?(%{id: objective_id} = objective, event, groups) do
    not BezgelorWorld.Escorts.on_arrival?(objective_id) and
      (unit_matches?(objective, event, groups) or boards?(objective_id, event))
  end

  def matches?(objective, event, groups), do: unit_matches?(objective, event, groups)

  # -- emotes -----------------------------------------------------------------------

  # Words that play an emote: `universalCommand00/01` of the Emotes table, which are the same in
  # every language ("shout", "kneel", "makeitrain").
  @emote_slash ~r/\/(\w+)/
  # "Shout at ...", "Kneel before ...", "Bow toward ...": the objective's first word names the emote.
  @emote_lead ~r/^\s*(\w+)\s+(?:at|before|toward|towards)\b/i

  @doc """
  Does the player's emote `emote_id` (ClientEmote, an Emotes id) aimed at creature `creature_id`
  advance `objective`? True when the objective's text names that emote and the creature is one
  the objective names (as an activation or a talk would: `matches?/3`).

  What marks an emote objective: nothing in the QuestObjective row ("Shout at Tempest Refuge
  Citizens", 7562: ActivateEntity, `data` a Prerequisite, TargetGroup 7619; "Perform a /kneel
  before the Spectre of Despair", 18563: ActivateEntity, TargetGroup 10997) says which emote it
  wants; the text does. `emote_ids/1` reads it: a "/command" in the full or short text, or a text
  that starts "<command> at|before|toward ...". Of the 1,556 ActivateEntity rows this finds 17
  objectives (the Tempest Refuge citizens, the Fate's Landing shrines, the Deadwind and
  Whitevale /makeitrain, /threaten and /fear targets), every one of them an emote by its text.
  An objective with neither `data` nor a TargetGroup names its unit only in its text
  (`$(creature=65412)`): that creature counts.
  Designed reading: docs/design/designed-values.md, Quests.
  """
  @spec emote_matches?(
          map(),
          non_neg_integer(),
          non_neg_integer(),
          [non_neg_integer()] | MapSet.t()
        ) ::
          boolean()
  def emote_matches?(objective, creature_id, emote_id, groups) do
    MapSet.member?(emote_ids(objective), emote_id) and
      (unit_matches?(objective, {:activate, creature_id}, groups) or
         unit_matches?(objective, {:interact, creature_id}, groups) or
         text_names?(objective, creature_id))
  end

  # An objective with neither `data` nor a TargetGroup names its unit only in its text
  # ("Perform a /drink before the $(creature=65412) ...", 18573, a repeat of 18564 with the
  # group dropped): the creature in the text is the target.
  defp text_names?(%{id: objective_id} = objective, creature_id) do
    Map.get(objective, :data, 0) in [0, nil] and Map.get(objective, :target_group, 0) in [0, nil] and
      case Store.get_quest_objective(objective_id) do
        {:ok, row} ->
          Enum.any?([:localizedTextIdFull, :localizedTextIdShort], fn key ->
            case BezgelorData.get_text(Map.get(row, key) || 0) do
              {:ok, text} when is_binary(text) ->
                Enum.any?(Regex.scan(~r/\$[mp]?\(creature=(\d+)\)/, text), fn [_, id] ->
                  String.to_integer(id) == creature_id
                end)

              _ ->
                false
            end
          end)

        _ ->
          false
      end
  end

  @doc "Is `objective` one that an emote credits (its text names an emote, `emote_matches?/4`)?"
  @spec emote_objective?(map()) :: boolean()
  def emote_objective?(objective), do: MapSet.size(emote_ids(objective)) > 0

  @doc """
  The Emotes ids that credit `objective` (see `emote_matches?/4`): empty for any objective whose
  text names no emote.
  """
  @spec emote_ids(map()) :: MapSet.t()
  def emote_ids(%{id: objective_id}) when is_integer(objective_id) do
    key = {__MODULE__, :emote_ids, objective_id}

    case :persistent_term.get(key, nil) do
      nil ->
        commands = emote_commands()
        ids = objective_emote_ids(objective_id, commands)
        # Static data not loaded yet (a test without the Store): don't cache.
        if map_size(commands) > 0, do: :persistent_term.put(key, ids)
        ids

      ids ->
        ids
    end
  end

  def emote_ids(_objective), do: MapSet.new()

  defp objective_emote_ids(objective_id, commands) when map_size(commands) > 0 do
    case Store.get_quest_objective(objective_id) do
      {:ok, row} ->
        [:localizedTextIdFull, :localizedTextIdShort]
        |> Enum.flat_map(fn key ->
          case BezgelorData.get_text(Map.get(row, key) || 0) do
            {:ok, text} when is_binary(text) -> emote_words(text)
            _ -> []
          end
        end)
        |> Enum.flat_map(&Map.get(commands, &1, []))
        |> MapSet.new()

      _ ->
        MapSet.new()
    end
  end

  defp objective_emote_ids(_objective_id, _commands), do: MapSet.new()

  defp emote_words(text) do
    slashed = for [_, word] <- Regex.scan(@emote_slash, text), do: String.downcase(word)

    lead =
      case Regex.run(@emote_lead, text) do
        [_, word] -> [String.downcase(word)]
        _ -> []
      end

    slashed ++ lead
  end

  # Command word => the Emotes ids it plays, from the Emotes table.
  defp emote_commands do
    case :persistent_term.get({__MODULE__, :emote_commands}, nil) do
      nil ->
        rows = Store.list(:emotes)

        commands =
          for row <- rows,
              key <- [:universalCommand00, :universalCommand01],
              word = Map.get(row, key),
              is_binary(word) and word != "",
              reduce: %{} do
            acc -> Map.update(acc, String.downcase(word), [row.id], &[row.id | &1])
          end

        if rows != [], do: :persistent_term.put({__MODULE__, :emote_commands}, commands)
        commands

      commands ->
        commands
    end
  end

  # Boarding a quest vehicle (an activation of it, BezgelorWorld.Zone.VehicleSeats) counts the
  # objective its route belongs to (vehicle_routes.json `objective_id`), whatever the objective's
  # TargetGroup holds: "Hop on $(creature=69791) for a tour of Illium" (18912) names Aexa's Tour Hot
  # Rod in its text, while its TargetGroup 12582 holds only the tour's sights (9898's 12558 holds its
  # Grinder too). bez-yvb.
  defp boards?(objective_id, {:activate, creature_id}),
    do: match?({:ok, %{objective_id: ^objective_id}}, Store.get_vehicle_route(creature_id))

  defp boards?(_objective_id, _event), do: false

  defp unit_matches?(objective, {kind, creature_id}, groups) do
    data = objective.data
    tg = Map.get(objective, :target_group, 0)
    in_group? = fn group -> group != 0 and group in groups end

    # A creature-typed objective names its creature by data, or by its
    # targetGroupIdRewardPane when data is 0 or that same group.
    names_creature? = data == creature_id or ((data == 0 or data == tg) and in_group?.(tg))

    # ActivateEntity: the client's marker matcher ignores `data` and matches the
    # TargetGroup, so a member of the group counts even when `data` names
    # something else ("Collect a Loftite Crystal by jumping through it", 5076:
    # data 6952, a deleted creature; TargetGroup 7534 = Loftite Crystal 13120).
    # ... and so does `data` when it names a TargetGroup rather than a creature (QuestObjective 8565,
    # "Into the Wild": ActivateEntity, data 2815 = a group of the A37 Augmentors, TargetGroup 0; 30
    # such rows). A creature id wins over a group id of the same number.
    activate_names? =
      names_creature? or in_group?.(tg) or (in_group?.(data) and not creature?(data))

    case {kind, objective.type} do
      {:kill, t} when t in [@kill_creature, @kill_creature2] ->
        data == creature_id

      # data can also be a FactionIdGroup (6577 "Unfortunate Force": 3513 = faction 1018).
      {:kill, t} when t in [@kill_target_group, @kill_target_groups] ->
        in_group?.(data) or
          (data != 0 and data in BezgelorWorld.Quest.Relations.faction_groups(creature_id))

      {:kill, @unknown15} ->
        data == creature_id or in_group?.(data) or in_group?.(tg)

      {:kill, @virtual_collect} ->
        in_group?.(tg)

      # data 0 + TargetGroup: escort/kill/talk targets as often as objects.
      {:kill, @activate_entity} ->
        data != creature_id and activate_names?

      {:kill, @gather_resource} ->
        data == creature_id

      {:activate, @activate_entity} ->
        activate_names?

      {:activate, t} when t in [@activate_entity2, @succeed_csi] ->
        names_creature?

      {:activate, t} when t in [@activate_target_group, @activate_target_group_checklist] ->
        in_group?.(data)

      {:activate, @unknown10} ->
        data == creature_id or in_group?.(data) or (data == 0 and in_group?.(tg))

      {:kill, @unknown10} ->
        data == 0 and in_group?.(tg)

      {:activate, @virtual_collect} ->
        in_group?.(tg)

      {:activate, @gather_resource} ->
        data == creature_id

      # SucceedCSI by group (28): see the moduledoc.
      {:activate, @csi_objective} ->
        in_group?.(tg)

      {:interact, @csi_objective} ->
        false

      # NexusForever ClientEntityInteractionHandler: ActivateEntity, TalkTo, TalkToTargetGroup.
      {:interact, @activate_entity} ->
        activate_names?

      {:interact, @talk_to} ->
        names_creature?

      {:interact, @talk_to_target_group} ->
        in_group?.(data)

      _ ->
        false
    end
  end

  # -- purchases -------------------------------------------------------------------

  @doc """
  Whether buying Item2 `item_id` from a vendor in `groups` (its TargetGroups) advances `objective`: a
  VirtualCollect (32) whose TargetGroup holds the vendor, for the item that is the virtual item's twin
  ("Buy a bottle of Oxian Oil from the Armor Shop", QuestObjective 10245: virtual item 181, TargetGroup
  4347 = Vern Virius, who sells Item2 17861).

  The client tables do not link the two: a VirtualItem is a name and an icon, and a vendor sells Item2
  rows. They are a pair when they share the Item2Type (170, the quest item type) and the name; two
  objectives are like this (the other is "Something Old, New, Eldan, and Blue", 8319, virtual item 288
  New Lopp Energy Rod, Item2 21416). A designed reading (docs/design/designed-values.md, Quests).
  """
  @spec purchase_matches?(map(), non_neg_integer(), [non_neg_integer()] | MapSet.t()) :: boolean()
  def purchase_matches?(%{type: @virtual_collect, data: virtual_id} = objective, item_id, groups) do
    tg = Map.get(objective, :target_group, 0)
    tg != 0 and tg in groups and virtual_twin?(virtual_id, item_id)
  end

  def purchase_matches?(_objective, _item_id, _groups), do: false

  defp virtual_twin?(virtual_id, item_id) do
    with {:ok, virtual} <- Store.get(:virtual_items, virtual_id),
         {:ok, item} <- Store.get(:items, item_id),
         true <- Map.get(item, :type_id) == Map.get(virtual, :item2TypeId),
         name when is_binary(name) <- plain_name(Map.get(virtual, :localizedTextIdName)) do
      plain_name(Map.get(item, :name_text_id)) == name
    else
      _ -> false
    end
  end

  # A text without its plural markup ("Oxian Oil{p:Oxian Oil}").
  defp plain_name(text_id) when is_integer(text_id) and text_id > 0 do
    case Store.get(:texts, text_id) do
      {:ok, text} when is_binary(text) ->
        text |> String.replace(~r/\{p:[^}]*\}/, "") |> String.trim()

      _ ->
        nil
    end
  end

  defp plain_name(_), do: nil

  # -- places ---------------------------------------------------------------------

  # Marker radii below this are points on the map, not the area itself.
  @min_radius 15.0
  # Height allowed when the location gives no maxVerticalDistance.
  @min_height 20.0

  @doc """
  An objective completed by going somewhere: EnterArea (22, data a trigger
  volume of the world's map files, which we don't have) and ActivateEntity
  with neither data nor TargetGroup ("Follow the power cables that lead north
  of the Ancient Tower", "Investigate ship wreckage"), when they have a map
  marker (worldLocationsIdIndicator, WorldLocation2). Being inside a marker
  completes them: see `at_location?/3`.

  An EnterZone (17) objective is one only when its `data` names no WorldZone
  (`destination_zone/1`): otherwise it is done by arriving in that zone, and its
  marker is often the way there, not the place itself ("Use the teleporter in
  Bloodfire Village to enter the Combat Training Room", QuestObjective 19137: marker
  WorldLocation2 50307 on the teleporter in Deradune, `data` WorldZone 4820, the
  room in world 3406).

  Neither is a step a tutorial credits from a unit (`BezgelorWorld.Tutorial.unit_objective?/1`: the
  NPE's Bigger Explosive Sim-Mine, 21340, a data-less ActivateEntity whose marker is the mine).
  """
  def location_objective?(objective) do
    # An escort ("Follow the Spatial Anomaly", 6165: no data, no TargetGroup, a 40 m marker where
    # it goes) is done when its unit arrives, not when the player is there (BezgelorWorld.Escorts).
    Map.get(objective, :locations, []) != [] and
      not BezgelorWorld.Escorts.on_arrival?(Map.get(objective, :id)) and
      not BezgelorWorld.Tutorial.unit_objective?(Map.get(objective, :id)) and
      (objective.type == @enter_area or
         (objective.type == @enter_zone and destination_zone(objective) == nil) or
         (objective.type == @activate_entity and
            (objective.data == 0 or Map.get(objective, :volume_area, false)) and
            Map.get(objective, :target_group, 0) == 0 and not reputation_objective?(objective)) or
         event_stand_in?(objective) or trail?(objective))
  end

  @doc """
  An ActivateEntity (5) whose `data` names no Creature2 and no TargetGroup of units, with no
  TargetGroup of its own: nothing to use, so `data` is a trigger volume (TriggerVolume2, a server
  table the client does not have), as EnterArea's `data` is. "Leave the Recombination Chamber"
  (Blinding Light 6882, QuestObjective 12845): `data` 3989, which as a TargetGroup would be the
  faction group of the Ravenous Mordesh (type 3), no unit to use; the objective has no map marker but
  a QuestDirection (133) whose first entry is in the Bio-Mech AH47 Complex. Such an objective without
  a marker is placed at that entry (`Quest.Info`) and done there, like a data-less ActivateEntity
  (a designed reading, docs/design/designed-values.md, Quests). Of the 1,556 ActivateEntity rows, 23
  have such `data`; 12845 is the one placed this way (the others have a marker of their own, which may be
  the unit the quest's script used, or neither marker nor direction).
  """
  @spec volume_data?(map()) :: boolean()
  def volume_data?(%{type: @activate_entity, data: data} = objective)
      when is_integer(data) and data > 0 do
    Map.get(objective, :target_group, 0) in [0, nil] and not creature?(data) and not unit_group?(data)
  end

  def volume_data?(_objective), do: false

  # A TargetGroup of units, as `Quest.Relations` reads them: creature lists (types 1 and 9) and groups of
  # groups (10 and 11).
  defp unit_group?(id), do: match?({:ok, %{type: type}} when type in [1, 9, 10, 11], Store.get(:target_groups, id))

  @doc """
  The WorldZone an EnterZone (17) objective is done in: its `data` when that is a
  WorldZone, else nil.

  NexusForever reads `data` as the zone id and credits it when the player's zone
  changes; every non-zero `data` of the 199 rows is a WorldZone but one (6389's 967, a
  row no quest uses, names none). The zone is the
  destination, wherever the marker is: of the 197 with a zone, 55 have their marker
  inside it and 129 outside, at the way in (a teleporter, a taxi kiosk, a ship's
  dock: "Use a Taxi Kiosk in Gallow to fly to Thayd", 7669, marker in Gallow, `data`
  122 Thayd). Being in the zone or one inside it completes the objective: on
  ClientZoneChange (`BezgelorWorld.Zone.PlayerQuests.zone_entered/4`), or at the next
  move of a player who is there already (`PlayerQuests.moved/3`).
  """
  @spec destination_zone(map()) :: non_neg_integer() | nil
  def destination_zone(%{type: @enter_zone, data: zone_id})
      when is_integer(zone_id) and zone_id > 0 do
    if match?({:ok, _}, Store.get(:zones, zone_id)), do: zone_id
  end

  def destination_zone(_objective), do: nil

  @show_target_markers 0x80
  # Faction2 219: friendly to everyone, the faction of the scenery units quests use.
  @scenery_faction 219

  @doc """
  A trail: a SucceedCSI (12) objective with target markers (flag 0x80) and a map marker whose creature nothing
  can use or fight: no activate spell (`spell4IdActivate00-03` all 0), no activation prompt, and Faction2 219
  (friendly to everyone). "Follow the mist trail" (Tracking Mistclaw, QuestObjective 14166, creature 32369
  "Mistclaw's Trail"; its Creature2ActionSet is "Q6584 Mistpaw's Ghosty Trail", a looping particle effect),
  "Follow the voice of the Wise One" (7372 to 7374, "Invis Soul Sprount Song Trail"), "Use the Sensor Array to
  locate ..." (7913). The unit cannot be activated by any message, so the only way left to reach it is to get
  there: being inside the objective's marker completes it, like the other location objectives
  (a designed reading, docs/design/designed-values.md, Quests).
  """
  @spec trail?(map()) :: boolean()
  def trail?(%{type: @succeed_csi, flags: flags, locations: [_ | _], data: data}) do
    Bitwise.band(flags, @show_target_markers) != 0 and
      case Store.get_creature_full(data) do
        {:ok, creature} -> inert?(creature) and Map.get(creature, :factionId) == @scenery_faction
        _ -> false
      end
  end

  def trail?(_objective), do: false

  # Nothing to press: no activate spell, no activation prompt, not a datacube (`spell_less?/1`)
  # and not a vehicle to board.
  defp inert?(creature) do
    no_activate_spell?(creature) and not prompt?(creature) and not datacube?(creature) and
      not boardable?(creature)
  end

  @doc """
  Is `creature_id` inert activatable scenery: no activate spell, no
  activation prompt, and no auto attack (nothing a live client can press or
  cast at)? Some such units are used by moving through them ("Jump through
  stasis fields to free the Dominion soldiers", 8855, the soldiers
  47687/47688; their Exile Stasis Fields 47684 are the same shape of unit),
  but so are emote targets, tour guides, escorts and many combatants whose
  model has no auto attack: `pass_through_unit?/1` is the narrower test the
  zone credits by (bez-6t8, bez-ie6).
  """
  @spec inert_scenery?(non_neg_integer()) :: boolean()
  def inert_scenery?(creature_id) do
    case Store.get_creature_full(creature_id) do
      {:ok, creature} ->
        inert?(creature) and
          (Store.get_creature_auto_attack(Map.get(creature, :creature2ModelInfoId) || 0) || 0) ==
            0

      _ ->
        false
    end
  end

  # -- passing through ------------------------------------------------------------

  # An objective text that has the player move through its target: "Jump through stasis
  # fields to free ..." (15897), "Free ... by jumping through stasis fields" (15898), "Collect
  # a Loftite Crystal from the Loftite Cliffs by jumping through it" (5076), "Jump through
  # Primal Manifestation" (21294, 21307), "Jump through Weave Knot" (16365), "Jump through
  # flying Whimfibers outside the East Gate to collect them" (7517), "Go through the
  # holorings" (19019), "falling through Primal Energy Balls" (18558). Other verbs before
  # "through" are not movement into a unit ("Read through the Datacube", "Dig through
  # Darkloam Graves", "Sneak through Ivory Hall", "Make your way through the Alpha Sanctum").
  @through ~r/\b(?:jump|jumping|move|moving|go|going|run|running|fly|flying|fall|falling)\s+through\b/i

  @doc """
  Does QuestObjective `objective_id` say, in its full or short text, that the player
  moves through its target ("Jump through ...", "... by jumping through it", "Move
  through ...", "Go through ...")? The client tables hold nothing else that marks a
  contact objective: the QuestObjective type is the plain ActivateEntity (5) or a
  checklist (14), its flags are those of any objective (15897: 4, 5076: 3, 16365: 0),
  and the targets' Creature2 rows are shared with units used in other ways (the Exile
  Stasis Field 47684, Simple entity, flags 17, uiFlags 175, is the same shape as the
  Strange Panel 32742 that an escort's script checks off in 6878). There is no trigger
  volume in the client tables; the map files would have them.
  """
  @spec pass_through_text?(non_neg_integer()) :: boolean()
  def pass_through_text?(objective_id) do
    case Store.get_quest_objective(objective_id) do
      {:ok, row} ->
        Enum.any?([:localizedTextIdFull, :localizedTextIdShort], fn key ->
          case BezgelorData.get_text(Map.get(row, key) || 0) do
            {:ok, text} when is_binary(text) -> Regex.match?(@through, text)
            _ -> false
          end
        end)

      _ ->
        false
    end
  end

  @doc """
  Is `creature_id` a unit used by passing through it: inert scenery
  (`inert_scenery?/1`: nothing to press, cast at or fight) whose activation advances an
  objective that says to move through it (`pass_through_text?/1`)? The Dominion Soldiers
  47687/47688 of "Stasis, Interrupted" (15897/15898, TargetGroup 6671), the Loftite
  Crystal 13120 of "By Leaps and Bounds" (5076, TargetGroup 7534), the Primal
  Manifestation 73500 (21294/21307), the Weave Knot 52989 (16365) and the Whimfibers
  20791/20870/20875 (7517, TargetGroup 7618). Only these are credited by moving through
  them (`BezgelorWorld.Zone.PassThrough`, `Zone.Instance` `inert_units_moved/4`): an emote target ("Kneel before
  the Spectre of Despair", 18563), a tour guide ("Hop on Belle Walker", 18895), an escort
  ("Escort Calidor as he explores", 12598) or a boss with no auto attack is not.
  """
  @spec pass_through_unit?(non_neg_integer()) :: boolean()
  def pass_through_unit?(creature_id), do: MapSet.member?(pass_through_units(), creature_id)

  @doc "Every `pass_through_unit?/1` creature, built once from the client tables."
  @spec pass_through_units() :: MapSet.t()
  def pass_through_units do
    case :persistent_term.get({__MODULE__, :pass_through_units}, nil) do
      nil ->
        objectives = Store.list(:quest_objectives)
        units = build_pass_through_units(objectives)
        # Static data not loaded yet (a test without the Store): don't cache.
        if objectives != [], do: :persistent_term.put({__MODULE__, :pass_through_units}, units)
        units

      units ->
        units
    end
  end

  defp build_pass_through_units(rows) do
    objectives =
      for row <- rows, pass_through_text?(row.id) do
        %{
          id: row.id,
          type: Map.get(row, :type, 0),
          data: Map.get(row, :data, 0),
          flags: Map.get(row, :flags, 0),
          target_group: Map.get(row, :targetGroupIdRewardPane, 0)
        }
      end

    named = MapSet.new(Enum.flat_map(objectives, &[&1.data, &1.target_group]))

    for creature <- Store.list(:creatures_full),
        id = Map.get(creature, :ID) || Map.get(creature, :id),
        groups = BezgelorWorld.Quest.Relations.target_groups(id),
        MapSet.member?(named, id) or Enum.any?(groups, &MapSet.member?(named, &1)),
        inert_scenery?(id),
        Enum.any?(objectives, &advanced_by_activation?(&1, id, groups)),
        into: MapSet.new(),
        do: id
  end

  # The objective an activation of the creature advances (as `matches?/3`), or the quest item
  # a CollectItem objective of the same TargetGroup takes from it
  # (`BezgelorWorld.Zone.PlayerQuests.quest_drops/2`).
  defp advanced_by_activation?(objective, creature_id, groups) do
    matches?(objective, {:activate, creature_id}, groups) or
      (objective.type == 4 and objective.target_group != 0 and objective.target_group in groups)
  end

  @doc """
  Is `creature_id` a scenery object: a Simple entity (Creature2 CreationTypeEnum 10) of
  Faction2 219, friendly to everyone, with no activate spell and no activation prompt?
  Such a unit is a thing in the world, not a person: an Exile Stasis Field projector
  (47684), an Exile Abduction Beam (47714, the hologram column a captive floats in), a
  Whimfiber of "Out on a Whim" (5183), the Protective Weaves of 9073. (Its model's auto
  attack, which `inert_scenery?/1` also checks, does not matter here: the beam's
  Creature2ModelInfo 619 is the humanoid one.) A quest target that is not one but has one
  at its own spot is its captive: the Dominion Soldiers 47687/47688 of "Stasis,
  Interrupted" (`Zone.Instance`, freed captives).
  """
  @simple_entity 10

  @spec scenery_object?(non_neg_integer()) :: boolean()
  def scenery_object?(creature_id) do
    case Store.get_creature_full(creature_id) do
      {:ok, creature} ->
        Map.get(creature, :CreationTypeEnum) == @simple_entity and
          Map.get(creature, :factionId) == @scenery_faction and inert?(creature)

      _ ->
        false
    end
  end

  @doc """
  CompleteEvent (25) objective whose public event the server doesn't run: the
  seven Exile 1-15 quests that name one ("Gallow's Departed" 4023 event 92,
  "Rowsdower at Stake" 316, "Ghost Intel" 314, "Coming in Hot!" 99, "The
  Lifeblood Pool" 319, "Ravenous Dusk" 334, "Primal Extraction" 336) point at
  events that are missing from PublicEvent.tbl (92, 316), have no objectives
  (99) or belong to housing-dungeon maps (314, 319, 334, 336), and their
  objectives' map markers are in Algoroc. With no event to run, being in the
  marker stands in for it (a designed stand-in, see designed-values.md); an
  event with a definition (`BezgelorWorld.PublicEvent.Definitions`) credits the
  objective when it ends in success (`Zone.PublicEvents`) instead, unless the
  definition does not serve the quest: its event is on another map than the
  quest's level is below its entry level (see `unserved?/1` below); the marker
  stands in then.
  """
  def event_stand_in?(objective) do
    objective.type == @complete_event and Map.get(objective, :locations, []) != [] and
      (not event_defined?(objective.data) or unserved?(objective))
  end

  @doc """
  CompleteEvent (25) objective that has neither an event the server runs for
  this quest nor a map marker: "Primal Extraction" (6995)'s three defences
  (336 and 337 are missing from PublicEvent.tbl; 338 is a Crimelords of
  Whitevale step). An event is run for a quest when it has a definition and
  is open-world, or instanced in one of the quest's worlds (`quest_worlds`,
  set by `BezgelorWorld.Quest.Info`). The objective completes with the one
  before it (`BezgelorWorld.Quest.QuestLog`), which is where the defence
  would begin. Objectives with a marker keep `event_stand_in?/1`, which asks
  only for a definition: a quest outside a dungeon that names the dungeon's
  event (20 of the 24 defined ones) is completed by the run, not by walking
  to its entrance.
  """
  def paired_event?(objective) do
    objective.type == @complete_event and Map.get(objective, :locations, []) == [] and
      not event_runs_for_quest?(objective)
  end

  @doc """
  A reputation threshold objective (see `BezgelorWorld.Quest.Info`): progress
  is the character's standing with `reputation_faction`
  (`BezgelorWorld.Zone.PlayerQuests.reputation_standing/3`), not a place.
  """
  def reputation_objective?(objective),
    do: Map.get(objective, :reputation_faction, 0) not in [nil, 0]

  # -- designed stand-ins: type 5 objectives no event completes ----------------------------
  #
  # The audit of the ActivateEntity objectives that name nothing to use (docs/design/quest-objective-coverage.md,
  # `tools/research/type5_objectives.py`) sorts them into classes. For `sole_step`, `follow_up` and `store`
  # nothing in the client data says what completed the row: retail's server script did. The rules below are our
  # design choice, not retail evidence (docs/design/designed-values.md, Quests). Each tests the class's shape;
  # where the class holds rows the stand-in would hand over for nothing, it is limited to the audited rows.

  # `sole_step`: "Look to the sky" (They're Back! 3766). The class's other 13 rows of levels 1 to 15 are a
  # puzzle (3156), a taxi ride (7543), gift components (9793, 9820-9827) and a five-player watch party
  # (10638, 10639), which accepting the quest must not complete. Re-evaluate: bez-8fzv.
  @sole_step_stand_ins [4855]

  # `follow_up`: "The cure worked!" (The New Plague 5618). The class's other rows of levels 1 to 15 wait for
  # steps nothing completes (Frontal Siege 3132, Combat Training 9879) or are holiday content left for
  # evidence (To the Lofty Outlet 9829, 9830); at every level the shape holds 129 rows, among them "Use the
  # Content Finder to complete a Prime Expedition", which the step before must not complete. Re-evaluate:
  # bez-83i0.
  @follow_up_stand_ins [13_062]

  # Nothing to use: an ActivateEntity with no `data`, no TargetGroup, no place (marker or direction) and no
  # reputation threshold.
  defp nothing_to_use?(objective) do
    Map.get(objective, :type) == @activate_entity and Map.get(objective, :data, 0) == 0 and
      Map.get(objective, :target_group, 0) in [0, nil] and
      Map.get(objective, :locations, []) == [] and
      not reputation_objective?(objective)
  end

  defp flag?(objective, flag), do: Bitwise.band(Map.get(objective, :flags, 0), flag) != 0

  @doc """
  A designed stand-in of class `sole_step`: the quest's only required objective, visible, with nothing to use
  ("Look to the sky", They're Back! 3766, objective 4855; the ship's arrival was a scripted scene). It is
  done when the quest is accepted, like a hidden objective nothing drives (`BezgelorWorld.Quest.Info.undriven?/1`).
  Limited to the audited row (see `@sole_step_stand_ins`). Our design, not retail evidence; bez-8fzv.
  """
  @spec sole_step_stand_in?(map()) :: boolean()
  def sole_step_stand_in?(%{id: id} = objective) when id in @sole_step_stand_ins,
    do: nothing_to_use?(objective) and not flag?(objective, 0x08) and not flag?(objective, 0x20)

  def sole_step_stand_in?(_objective), do: false

  @doc """
  A designed stand-in of class `follow_up`: a visible, required, sequential step with nothing to use after
  another required step ("The cure worked!", The New Plague 5618, objective 13062, after "Use I.V. units to
  cure prisoners"). It completes together with the step before it (`BezgelorWorld.Quest.QuestLog`), as a
  CompleteEvent with no event does (`paired_event?/1`). Limited to the audited row (see
  `@follow_up_stand_ins`). Our design, not retail evidence; bez-83i0.
  """
  @spec follow_up_stand_in?(map()) :: boolean()
  def follow_up_stand_in?(%{id: id} = objective) when id in @follow_up_stand_ins do
    nothing_to_use?(objective) and flag?(objective, 0x02) and not flag?(objective, 0x08) and
      not flag?(objective, 0x20)
  end

  def follow_up_stand_in?(_objective), do: false

  @doc """
  A designed stand-in of class `store`: an objective with nothing to use whose text sends the player to the
  In-Game Store for an item it names in quotes (`Purchase "Title: Smart Shopper" ... from the Beginner
  Basics section of the In-Game Store and redeem it to your character inventory`, Learning to Shop 10510,
  objective 21267). Taking that item from the account inventory into the character
  (`BezgelorWorld.Account.Items.take/2`, Item2 `item_id`) completes it. The rule reads the text, so it holds
  for every such row, not a list; the two other rows with that text (the optional 21371 and 21375 of Lots in
  Store! 10540 and 10541) have a map marker and are done there. Our design, not retail evidence; bez-5n9o.
  """
  @spec redeem_matches?(map(), non_neg_integer()) :: boolean()
  def redeem_matches?(objective, item_id) do
    nothing_to_use?(objective) and
      plain_name(item_name_id(item_id)) in store_item_names(objective)
  end

  @doc "Is `objective` one that redeeming a store item completes (`redeem_matches?/2` for the item it names)?"
  @spec store_stand_in?(map()) :: boolean()
  def store_stand_in?(objective),
    do: nothing_to_use?(objective) and store_item_names(objective) != []

  @doc "The item names a `store` objective's text quotes (see `redeem_matches?/2`); [] for any other objective."
  @spec store_item_names(map()) :: [String.t()]
  def store_item_names(%{id: objective_id}) when is_integer(objective_id) do
    case Store.get_quest_objective(objective_id) do
      {:ok, row} ->
        [:localizedTextIdFull, :localizedTextIdShort]
        |> Enum.flat_map(fn key ->
          case BezgelorData.get_text(Map.get(row, key) || 0) do
            {:ok, text} when is_binary(text) ->
              if String.contains?(text, "In-Game Store"),
                do: for([_, name] <- Regex.scan(~r/"([^"]+)"/, text), do: name),
                else: []

            _ ->
              []
          end
        end)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  def store_item_names(_objective), do: []

  # -- equip: the objective's own text names the item to equip -------------------------------

  @equip_text ~r/^\s*Equip the \$\(item=(\d+)\)/

  @doc """
  The Item2 an ActivateEntity objective asks the player to equip, or nil. The row names nothing to use (`data` 0,
  no TargetGroup) and its text starts `Equip the $(item=N)`: the second step of the tradeskill missions of the
  Tradeskill Hub ("Talk to <hub NPC> to get your Novice's Laser Pickaxe", "Equip the $(item=12631)", "Collect 5
  iron chunks"; Celestion Mining Expedition 9031 and its eleven siblings, docs/research/2026-10-12-gathering-tools.md)
  and "Equip the $(item=42223) from your inventory" (Attuning the Key 10500, 10501). Equipping that item completes it
  (`BezgelorWorld.Zone.PlayerQuests.equipped/2`). The item link is the objective's own text, the only place the
  row names it; the rule reads it for the whole family, not a list (audit class `equip`,
  docs/design/quest-objective-coverage.md; docs/design/designed-values.md, Quests). Two of the rows also have a map
  marker (16311, 16379), which keeps completing them too.
  """
  @spec equip_item(map()) :: non_neg_integer() | nil
  def equip_item(%{id: objective_id, type: @activate_entity, data: 0} = objective)
      when is_integer(objective_id) do
    if Map.get(objective, :target_group, 0) in [0, nil], do: equip_text_item(objective_id)
  end

  def equip_item(_objective), do: nil

  defp equip_text_item(objective_id) do
    with {:ok, row} <- Store.get_quest_objective(objective_id) do
      texts =
        for key <- [:localizedTextIdFull, :localizedTextIdShort],
            {:ok, text} when is_binary(text) <- [BezgelorData.get_text(Map.get(row, key) || 0)],
            do: text

      Enum.find_value(texts, fn text ->
        case Regex.run(@equip_text, text) do
          [_, id] -> String.to_integer(id)
          _ -> nil
        end
      end) || Enum.find_value(texts, &named_tool/1)
    else
      _ -> nil
    end
  end

  # A client whose texts are not English writes the item's name instead of its link ("S'équiper de
  # l'extracto-laser de novice"): the tradeskill tool (Item2 family 28) whose name, alone of its
  # kind, is in the text.
  @tool_family 28

  defp named_tool(text) do
    text = String.downcase(text)

    case for({name, ids} <- tool_names(), String.contains?(text, name), do: {name, ids})
         |> Enum.sort_by(fn {name, _ids} -> -String.length(name) end) do
      [{_name, [id]} | _] -> id
      _ -> nil
    end
  end

  defp tool_names do
    case :persistent_term.get({__MODULE__, :tool_names}, nil) do
      nil ->
        names =
          for item <- Store.list(:items),
              Map.get(item, :family_id) == @tool_family,
              {:ok, name} <- [BezgelorData.get_text(Map.get(item, :name_text_id) || 0)],
              name = name |> String.replace(~r/\{[pPsS]:[^}]*\}/, "") |> String.trim() |> String.downcase(),
              String.length(name) >= 8,
              reduce: %{} do
            acc -> Map.update(acc, name, [item.id], &Enum.uniq([item.id | &1]))
          end

        :persistent_term.put({__MODULE__, :tool_names}, names)
        names

      names ->
        names
    end
  end

  defp item_name_id(item_id) do
    case Store.get(:items, item_id) do
      {:ok, item} -> Map.get(item, :name_text_id)
      _ -> nil
    end
  end

  defp event_defined?(event_id),
    do: Map.has_key?(BezgelorWorld.PublicEvent.Definitions.all(), event_id)

  # Whether the server runs the objective's event where the quest is done: it has a definition and either is
  # an open-world event or an instanced one whose world (PublicEvent.tbl worldId) is one of the quest's worlds
  # (`quest_worlds`, see `BezgelorWorld.Quest.Info`). An instanced event of another world is started by a
  # run of that dungeon or adventure, which this quest's players never enter: PublicEvent 338 "Data
  # Distribution" is a Crimelords of Whitevale step (world 1323), but the third defence of "Primal Extraction"
  # (Algoroc, world 51) names it. A quest that names no world can't be told apart: a definition counts.
  defp event_runs_for_quest?(objective) do
    if unserved?(objective), do: false, else: event_runs_for_quest_in_reach?(objective)
  end

  # A quest never waits for content its level cannot enter. A CompleteEvent whose defined event has an entry level above
  # the quest's own is **unserved**, and the objective's marker stands in for it, as for an event the server does not
  # run. For an event of an adventure, dungeon or arena (an instanced definition in a world other than the quest's) the
  # entry level is the instance's: Dark Moodie Magic (level 8, Deradune) names the Skullcano dungeon (35) and
  # Recognition of Faith (level 6) a step of the Crimelords of Whitevale adventure (40), while their objective texts
  # describe open-world tasks at the objective's marker. For an open-world event it is the table's minimum level:
  # Sample the Brew (level 38, Wilderrun) names Aggregor the Dust Eater (45), a level 50 zone's event. A quest at or
  # above the entry level waits for the run. Designed, docs/design/designed-values.md, Quests; issue #343.
  defp unserved?(objective) do
    with %{} = definition <- Map.get(BezgelorWorld.PublicEvent.Definitions.all(), objective.data),
         %{world_id: world} = template <- BezgelorData.PublicEvents.template(objective.data),
         level when is_integer(level) <- Map.get(objective, :quest_level) do
      case definition do
        %{scope: :instance} ->
          worlds = Map.get(objective, :quest_worlds, [])

          worlds != [] and world not in worlds and
            below?(level, entry_level(BezgelorData.Instances.for_world(world)))

        _open_world ->
          below?(level, Map.get(template, :min_level))
      end
    else
      _ -> false
    end
  end

  defp below?(level, min) when is_integer(min) and min > 0, do: level < min
  defp below?(_level, _min), do: false

  defp entry_level(%{"level" => %{"queue_min" => min}}) when is_integer(min), do: min

  defp entry_level(%{"level" => %{"portal_level_range" => [min | _]}}) when is_integer(min),
    do: min

  defp entry_level(_), do: nil

  defp event_runs_for_quest_in_reach?(objective) do
    case Map.get(BezgelorWorld.PublicEvent.Definitions.all(), objective.data) do
      nil ->
        false

      %{scope: :instance} ->
        worlds = Map.get(objective, :quest_worlds, [])

        case BezgelorData.PublicEvents.template(objective.data) do
          %{world_id: world} when worlds != [] -> world in worlds
          _ -> true
        end

      _open_world ->
        true
    end
  end

  @doc """
  An EnterArea objective placed by zone (`Quest.DesignedAreas`, `zones`) that entering one of `zone_set`
  (a WorldZone id and its parents) completes.
  """
  @spec zone_area?(map(), Enumerable.t()) :: boolean()
  def zone_area?(%{type: @enter_area} = objective, zone_set),
    do: Enum.any?(Map.get(objective, :zones, []), &Enum.member?(zone_set, &1))

  def zone_area?(_objective, _zone_set), do: false

  @doc """
  Whether `position` in world `world_id` is inside one of the objective's map
  markers: within the WorldLocation2 radius (at least #{@min_radius}, since most
  markers are points with radius 1) horizontally, and within its
  maxVerticalDistance (or the radius, at least #{@min_height}) vertically.
  """
  def at_location?(objective, world_id, {x, y, z}) do
    Enum.any?(Map.get(objective, :locations, []), fn id ->
      case Store.get_world_location(id) do
        {:ok, %{worldId: ^world_id} = l} ->
          radius = max(l.radius || 0.0, @min_radius)
          vertical = Map.get(l, :maxVerticalDistance) || 0.0
          height = if vertical > 0, do: vertical, else: max(radius, @min_height)

          dx = x - l.position0
          dz = z - l.position2
          dx * dx + dz * dz <= radius * radius and abs(y - l.position1) <= height

        _ ->
          false
      end
    end)
  end
end
