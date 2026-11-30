defmodule BezgelorWorld.Spell.Caster do
  @moduledoc """
  One unit's casting state and the cast lifecycle, as pure functions.

  Mirrors NexusForever `Spell` (Cast -> CheckCast -> SpellStart -> after CastTime
  Execute -> cooldown + SpellGo) and the cooldown parts of `SpellManager`. The
  zone instance owns a `Caster` per player and performs the returned actions:

    * `{:to_caster, opcode, payload}` - send to the casting player
    * `{:to_all, opcode, payload}` - send to every player in the zone (including the caster)
    * `{:to_others, opcode, payload}` - send to every player but the caster (the
      ServerSpellStart beside the caster's own ServerSpellConfirmCast)
    * `{:schedule, delay_ms, cast_id}` - call `execute/5` for `cast_id` after the delay
    * `{:schedule_finish, delay_ms, cast_id}` - call `finish_due/4` for `cast_id` after the
      delay (ServerSpellFinish once the cast's effects, auras and proxied casts are done)
    * `{:damage, target_guid, amount}` - take `amount` health from a unit (a
      creature, or a player hit by a creature); the zone applies it and tells
      whoever sees it (health update, death)
    * `{:schedule_queued, delay_ms, channel}` - call `cast_queued/4` for that
      global cooldown channel after the delay
    * `{:schedule_threshold, delay_ms, spell4_id}` - call `threshold_expired/4` after the delay
    * `{:apply_aura, target_guid, aura}` - a lasting effect (crowd control,
      property modifier, fluff) lands on a unit for `aura.duration` ms
    * `{:spell_success, spell4_id, target_guids}` - the spell executed, hitting
      those units (besides the caster): quest SpellSuccess objectives
    * `{:spell_completed, spell4_id, target_guids}` - a creature's cast ran to its end
      (its last execution just ran: a single cast, the last channel pulse, the last
      multiphase phase) and was not interrupted; `target_guids` are the units that last
      execution hit. Sent after the `:spell_success` of that execution, only for
      creature casters (encounter scripts: `on_cast_completed`)
    * `{:unit_activated, player_guid, unit_guid}` - an Activate effect (0x07) of a
      player's spell hit a creature: the activation succeeded, so it counts (quest,
      path and activity objectives, scripts, lore). Once per activation cast: a cast
      started by ClientActivateUnitCast (`activate_unit` in the request) whose spell has
      Activate row naming the unit emits it at the cast's first execution instead.
    * `{:set_busy, guid, busy?, duration_ms}` / `{:despawn_unit, guid, delay_ms}` - a SetBusy
      (0x6B) or DespawnUnit (0x61) effect hit a creature (`Spell.UnitEffects`)
    * `{:quest_advance_by_unit, target_guid, quest_id, objective_index, amount, unit_guid}` -
      `:quest_advance_step` of an activation cast (below) that hits the player: the step
      counts the activated unit once, as the activation's own credit does
    * `{:quest_advance_step, target_guid, quest_id, objective_index, amount}` - a
      QuestAdvanceObjective effect (0x2A) hit a unit: that player's quest objective at
      that index of the quest advances
    * `{:summon_mount, player_guid, effect}` - a SummonMount effect: the zone
      summons the player's mount (`BezgelorWorld.Zone.Mounts`), after ServerSpellGo
    * `{:give_schematic, player_guid, schematic_id}` - a GiveSchematic effect:
      the player learns a TradeskillSchematic2 (BezgelorWorld.Tradeskills).
    * `{:unlock_mount, player_guid, spell4_id}` - an UnlockMount effect: the
      mount spell joins the player's spells
    * `{:spec_grant, player_guid, grant}` - an UnlockActionBar (0x14),
      GiveAbilityPointsToPlayer (0x4E) or UnlockInlaidAugment (0x7F) effect:
      `grant` is `{:unlock_spec, n}`, `{:tier_points, n}` or `{:unlock_amp, id}`.
    * `{:appearance_effect, player_guid, kind, id}` - LearnDyeColor, UnlockPetFlair,
      UnlockVanityPet or SummonVanityPet (`:learn_dye | :unlock_pet_flair |
      :unlock_vanity_pet | :summon_vanity_pet`): `BezgelorWorld.Zone.AppearanceHooks`
    * `{:title_grant, player_guid, title_id}` - a TitleGrant effect (0x42,
      dataBits00 the CharacterTitle): the title joins the player's titles
    * `{:schedule_recharge, delay_ms, spell4_id}` - call `recharge/3` after the delay
    * `{:modify_vital, guid, vital, delta}` - change a player's class resource
    * `{:heal, guid, amount}` - restore a player's health
    * `{:absorb, guid, amount, duration_ms}` - give a player an absorb shield
    * `{:consume_absorb, guid, amount}` - damage the absorb shield took
    * `{:forced_move, guid, position}` - move a unit (Gate's blink)
    * `{:delayed_cast, delay_ms, request}` - call `cast/4` with `request` after the
      delay: a Proxy effect with its own delayTime (Leap's landing hit 700 ms after
      the jump), for players and for creatures that opt in (`delay_proxies`)
    * `{:impact, delay_ms, target_guid, actions, blocked}` - a hit the client times by the
      spell's missile or the caster's animation (`BezgelorWorld.Spell.HitTiming`): perform
      `actions` (the damage or heal, its combat log, the threat) after the delay, when the
      missile reaches `target_guid` or the swing connects, and only if that unit is still there
      and alive. `blocked` is nil, or, for a targeted hit (`targeted_hit?/2`), what to perform
      instead when the terrain covers the line between the caster and the target as it lands
      (`BezgelorWorld.Sight.clear?/3`): the player caster's Caster_Needs_LoS result
    * `{:spawn_field_unit, field}` / `{:despawn_field_unit, guid}` - a ground-targeted cast's
      invisible unit at its point (`BezgelorWorld.Spell.FieldUnit`): create it before the
      cast's ServerSpellStart goes out (it is the cast's primary target), remove it when the
      cast ends
    * `{:summon_trap, owner_guid, trap}` - a SummonTrap effect (`BezgelorWorld.Spell.Traps`):
      the zone places the trap unit and casts its spell for the owner when a foe comes near
    * `{:summon_creature, owner_guid, summon}` - a SummonCreature effect (`BezgelorWorld.Spell.Summons`):
      the zone puts the creatures for the owner until the row's duration runs out

  Threshold (multi-tap) spells, castMethod 6 with a `thresholdTime` and
  Spell4Thresholds rows (e.g. Relentless Strikes 32078 -> 32079 -> 32080): the
  first press casts the spell and opens a window (ServerSpellThresholdStart);
  each further press inside it casts the next row's spell (parented to the
  first) and advances it (ServerSpellThresholdUpdate); after the last row, or
  when the window expires, it closes (ServerSpellThresholdClear with
  ProcessCooldown) and the first spell's cooldown starts. NexusForever has the
  packets but no logic; the flow follows the client's handlers (see
  docs/research/2026-10-10-spell-thresholds.md).

  A player cast blocked only by the global cooldown is queued (one slot per
  global cooldown channel, the latest press wins) and cast when the global
  cooldown ends, instead of being rejected. The client expects this: it sends casts its own check reports as
  Queued (CastResult 0x13D), and with continuous casting it resends a held key
  every ~100 ms. NexusForever rejects them (SpellGlobalCooldown), which the
  client shows as "You can't do that yet".

  All times are monotonic milliseconds supplied by the caller.

  Execution (NexusForever `Spell.Execute`): place the telegraphs, select targets
  (the caster, the primary target, units inside each telegraph), run each
  Spell4Effects row on the targets its TargetFlags select, then send the combat
  logs and ServerSpellGo with the per-target effect results. Handled effects:
  Damage (8) and Proxy (26, the target casts another spell; only the caster can
  cast so far). Other effect types are skipped, as NexusForever skips effects it
  has no handler for.

  Cast methods beyond Normal and RapidTap (see `BezgelorWorld.Spell.CastMethod`):
  Channeled casts execute once per pulse and Multiphase casts once per phase
  (each with its ServerSpellGo, Multiphase ones with the phase index and the
  effects of that phase), then send ServerSpellFinish. ChargeRelease spells
  (Charged Shot) open a threshold window on the press whose stage advances
  with time (Spell4Thresholds thresholdDuration, ServerSpellThresholdUpdate);
  the release (`release/4`) or the window's end casts the stage's spell.

  Costs: Spell4 innate costs (`Vital.costs/1`) are checked when the cast starts
  and spent when it executes (each pulse of a channel, each phase of a
  multiphase cast that runs an effect); an EMM cost spends extra and picks the
  effects (Mind Burst). A ChargeRelease stage's Spell4Thresholds row also
  carries vital costs (`Vital.threshold_costs/1`), checked when the press
  opens the window and spent as each stage is reached. Ability charges
  (`BezgelorWorld.Spell.Charges`) are used when a player starts the cast.
  Heal, Absorption, ForcedMove, ProxyRandomExclusive, ModifySpellCooldown and
  Fluff effects are in `BezgelorWorld.Spell.SupportEffects`.

  Not yet modelled: PressHold, auras (buffs, DoTs, HoTs, crowd control),
  cast prerequisites.
  """

  alias BezgelorCore.Telegraph
  alias BezgelorData.Store
  alias BezgelorProtocol.{PacketWriter, Teleport}
  alias BezgelorWorld.Faction
  alias BezgelorWorld.Zone.ClientSideInteractions

  alias BezgelorWorld.Spell.{
    AoeTargets,
    AuraEffects,
    CastMethod,
    Charges,
    CooldownModifier,
    DamageCalculator,
    DesignedLinks,
    EffectCoverage,
    FieldUnit,
    HitTiming,
    Prerequisite,
    Summons,
    SupportEffects,
    TelegraphRows,
    Tether,
    Traps,
    Unit,
    UnitEffects,
    Vital
  }

  require Logger

  alias BezgelorProtocol.Packets.World.{
    ServerCombatLog,
    ServerSpellCastResult,
    ServerSpellConfirmCast,
    ServerSpellCooldownStart,
    ServerSpellFinish,
    ServerSpellGo,
    ServerSpellInterrupted1,
    ServerSpellThresholdClear,
    ServerSpellThresholdStart,
    ServerSpellThresholdUpdate,
    ServerSpellStart
  }

  # CastResult (NexusForever Game.Static/Spell/CastResult.cs)
  @cast_result_spell_unknown 0x04
  @cast_result_spell_cancelled 0x06
  @cast_result_spell_already_casting 0x0D
  @cast_result_spell_global_cooldown 0x0E
  @cast_result_spell_cooldown 0x0F
  # CasterMovement is 0x22 (WildStar64.exe 0x14053e1b0 removes all of a spell's telegraphs
  # for this result only; 0x16 is ItemBad in the client's and NexusForever's lists).
  @cast_result_caster_movement 0x22
  # TargetUnknown (NexusForever CastResult 0x5A): the unit the cast names is not in the world.
  @cast_result_target_unknown 0x5A
  @cast_result_spell_no_charges 0xB6
  # Caster_Needs_LoS (Spell4CastResult 166, NexusForever CasterNeedsLoS): the client shows
  # "Your target must be within line of sight" (Spell4CastResult localizedTextIdDisplayText
  # 484592) through its cast-failure display (0x1405a5010 -> 0x1403a12a0).
  @cast_result_caster_needs_los 0xA6
  # CastResult ClientSideInteractionFail (NexusForever CastResult 0x92)
  @cast_result_csi_fail 0x92
  # Spell4Base castMethod ClientSideInteraction: the cast waits for the
  # client's ClientSpellClientSideInteraction. Designed: a window that has not
  # started (no answer 3; the client keeps no time limit before its start) fails
  # after this long, as does a started one whose row has no time limit
  # (`ClientSideInteractions.time_limit/1`).
  @client_side_interaction 5
  @csi_open_limit_ms 120_000

  # SpellEffectTargetFlags
  @target_caster 0x01
  @target_primary 0x02
  @target_telegraph 0x04

  # SpellEffectType
  @effect_vital_modifier 0x01
  @effect_damage 0x08
  # Heal (Spell.SupportEffects): a cast's damage or heal effect that selected no target is logged.
  @effect_heal 0x0A
  @effect_transference 0x05
  @effect_proxy 0x1A
  # Resurrect (NexusForever HandleEffectResurrect): the dead player it hits is
  # offered a resurrection by the caster; dataBits00 is the health fraction as
  # a float (0.25 for the class resurrection spells 30330, 42838-42840).
  @effect_resurrect 0x10
  @effect_quest_advance_objective 0x2A
  # Activate: on every activate spell of a unit (Spell4IdActivate00..03 of
  # Creature2: 8,194 of 8,658 spells have the row, always on the primary target,
  # targetFlags 2). When the spell succeeds on the unit, the unit was used.
  @effect_activate 0x07
  @effect_teleport 0x41
  @effect_rapid_transport 0x8B
  # HousingTeleport (NexusForever SpellEffectType 0x16, no handler): Recall -
  # House (Spell4 49882 / 38408) takes the caster to its residence.
  @effect_housing_teleport 0x16
  # HousingEscape (0x74, no handler in NexusForever): EscapeHouse (Spell4 41323,
  # the housing bar's Escape) takes the caster out of the residence.
  @effect_housing_escape 0x74
  # SupportStuck (130): the unstuck kills its caster; dataBits00 (a float) is 1.0 for the free one.
  @effect_support_stuck 130
  @effect_summon_mount 0x24
  @effect_unlock_mount 0x7D
  # GiveSchematic (NexusForever SpellEffectType 0x26): dataBits00 the TradeskillSchematic2
  @effect_give_schematic 0x26
  @effect_title_grant 0x42
  # Limited Action Set progress: UnlockActionBar (dataBits00 the action set; the
  # "Class - Action Set N Unlock" spells), GiveAbilityPointsToPlayer (dataBits00
  # tier points), UnlockInlaidAugment (dataBits00 the AMP).
  @effect_unlock_action_bar 0x14
  @effect_give_ability_points 0x4E
  @effect_unlock_inlaid_augment 0x7F
  # Appearance effects (BezgelorWorld.Zone.AppearanceHooks): dyes, pet flair, vanity pets.
  @effect_learn_dye_color 0x6E
  @effect_unlock_pet_flair 0x7B
  @effect_unlock_vanity_pet 0x88
  @effect_summon_vanity_pet 0x89
  @appearance_effects %{
    @effect_learn_dye_color => :learn_dye,
    @effect_unlock_pet_flair => :unlock_pet_flair,
    @effect_unlock_vanity_pet => :unlock_vanity_pet,
    @effect_summon_vanity_pet => :summon_vanity_pet
  }

  # CombatResult
  @combat_result_avoid 0
  @combat_result_critical 1
  @combat_result_hit 2

  # Units are searched this far beyond a telegraph's own radius (hit radii and
  # the 3D distance used by the creature search).
  @search_margin 20.0

  # Times are monotonic ms, which are usually negative on the BEAM: "no cooldown"
  # is nil / absent, never 0.
  defstruct global_cooldowns: %{},
            cooldowns: %{},
            pending: %{},
            queued: %{},
            thresholds: %{},
            charges: %{},
            finishing: %{},
            activated: []

  @type t :: %__MODULE__{
          global_cooldowns: %{channel() => integer()},
          cooldowns: %{non_neg_integer() => integer()},
          pending: %{pos_integer() => map()},
          queued: %{channel() => request()},
          thresholds: %{non_neg_integer() => map()},
          charges: %{non_neg_integer() => map()},
          finishing: %{pos_integer() => finishing()},
          activated: [{pos_integer(), non_neg_integer()}]
        }

  @typedoc """
  A single cast whose last execution ran (or that opened a threshold window) and that
  hasn't had its ServerSpellFinish yet: `due` once its effects have run their course and
  its auras are gone, `held` while a threshold window it opened is open, `children` the
  casts it proxied that haven't finished, `parent` the cast that proxied it, `aura_targets`
  the units its execution put auras on.
  """
  @type finishing :: %{
          required(:due) => boolean(),
          required(:held) => boolean(),
          required(:children) => non_neg_integer(),
          required(:parent) => pos_integer() | nil,
          optional(:aura_targets) => [non_neg_integer()]
        }

  @typedoc """
  A movement for `moved/3`: the time (monotonic ms) and where the caster stood before
  and after it.
  """
  @type motion :: {integer(), {number(), number(), number()}, {number(), number(), number()}}

  @typedoc "A global cooldown channel (GlobalCooldownEnum)."
  @type channel :: non_neg_integer()

  @type request :: %{
          required(:spell4_base_id) => non_neg_integer(),
          optional(:tier) => pos_integer(),
          optional(:target_id) => non_neg_integer(),
          optional(:client_cast_id) => non_neg_integer(),
          optional(:confirm_cast) => boolean(),
          optional(:spell4_id) => non_neg_integer(),
          optional(:refuse_on_global_cooldown) => boolean(),
          optional(:ground_position) => {number(), number(), number()},
          optional(:origin_unit) => %{
            guid: non_neg_integer(),
            position: {number(), number(), number()}
          }
        }

  @type action ::
          {:to_caster, atom(), binary()}
          | {:to_all, atom(), binary()}
          | {:to_others, atom(), binary()}
          | {:schedule, non_neg_integer(), pos_integer()}
          | {:schedule_finish, non_neg_integer(), pos_integer()}
          | {:hold_facing, float()}
          | {:damage, non_neg_integer(), non_neg_integer()}
          | {:modify_vital, non_neg_integer(), non_neg_integer(), integer()}
          | {:schedule_queued, non_neg_integer(), channel()}
          | {:schedule_threshold, non_neg_integer(), non_neg_integer()}
          | {:spell_success, non_neg_integer(), [non_neg_integer()]}
          | {:spell_completed, non_neg_integer(), [non_neg_integer()]}
          | {:quest_advance_step, non_neg_integer(), non_neg_integer(), non_neg_integer(), pos_integer()}
          | {:quest_advance_by_unit, non_neg_integer(), non_neg_integer(), non_neg_integer(), pos_integer(),
             non_neg_integer()}
          | {:unit_activated, non_neg_integer(), non_neg_integer()}
          | {:set_busy, non_neg_integer(), boolean(), non_neg_integer()}
          | {:despawn_unit, non_neg_integer(), non_neg_integer()}
          | {:title_grant, non_neg_integer(), non_neg_integer()}
          | {:appearance_effect, non_neg_integer(), atom(), non_neg_integer()}
          | {:schedule_recharge, non_neg_integer(), non_neg_integer()}
          | {:heal, non_neg_integer(), non_neg_integer()}
          | {:absorb, non_neg_integer(), non_neg_integer(), non_neg_integer()}
          | {:consume_absorb, non_neg_integer(), non_neg_integer()}
          | {:forced_move, non_neg_integer(), tuple()}
          | {:delayed_cast, non_neg_integer(), map()}
          | {:impact, pos_integer(), non_neg_integer(), [tuple()], [tuple()] | nil}
          | {:spawn_field_unit, FieldUnit.t()}
          | {:despawn_field_unit, non_neg_integer()}
          | {:summon_trap, non_neg_integer(), map()}
          | {:summon_creature, non_neg_integer(), map()}
          | {:item_used, map()}

  @typedoc """
  How execution sees the world: `units_near.(position, radius)` returns candidate
  units (`BezgelorWorld.Spell.Unit` maps) and `unit.(guid)` one unit or nil.
  `random` (C# `Random.Next` semantics) and `effect_id` let tests fix the
  damage rolls and effect ids.
  """
  @type world :: %{
          optional(:units_near) => (tuple(), float() -> [map()]),
          optional(:unit) => (non_neg_integer() -> map() | nil),
          optional(:random) => (integer(), integer() -> integer()),
          optional(:effect_id) => (-> non_neg_integer())
        }

  @doc "New, idle caster."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  A caster with spell cooldowns carried over from another zone instance
  (`%{spell4_id => remaining_ms}`): NexusForever's SpellManager belongs to the
  player, so cooldowns survive a teleport.
  """
  @spec with_cooldowns(t(), %{non_neg_integer() => non_neg_integer()}, integer()) :: t()
  def with_cooldowns(%__MODULE__{} = caster, remaining, now) do
    cooldowns = for {id, ms} <- remaining, ms > 0, into: caster.cooldowns, do: {id, now + ms}
    %{caster | cooldowns: cooldowns}
  end

  @doc "Spell cooldowns still running at `now`: `%{spell4_id => remaining_ms}`."
  @spec remaining_cooldowns(t(), integer()) :: %{non_neg_integer() => pos_integer()}
  def remaining_cooldowns(%__MODULE__{cooldowns: cooldowns}, now) do
    for {id, until} <- cooldowns, until > now, into: %{}, do: {id, until - now}
  end

  @doc "Is a cast for the item use `key` (`%{guid: item guid, ...}`) still waiting to execute?"
  @spec item_use_pending?(t(), term()) :: boolean()
  def item_use_pending?(%__MODULE__{pending: pending}, key) do
    Enum.any?(pending, fn {_id, cast} -> match?(%{guid: ^key}, Map.get(cast, :item_use)) end)
  end

  @doc "CastResult codes used by this module."
  def cast_results do
    %{
      spell_unknown: @cast_result_spell_unknown,
      spell_cancelled: @cast_result_spell_cancelled,
      spell_already_casting: @cast_result_spell_already_casting,
      spell_global_cooldown: @cast_result_spell_global_cooldown,
      spell_cooldown: @cast_result_spell_cooldown,
      caster_movement: @cast_result_caster_movement,
      spell_no_charges: @cast_result_spell_no_charges
    }
  end

  @doc """
  Start casting. `unit` is the caster's entity (guid, position, rotation).
  Returns the new state and the actions to perform.
  """
  @spec cast(t(), request(), map(), integer()) :: {t(), [action()]}
  def cast(%__MODULE__{} = caster, request, unit, now) do
    tier = Map.get(request, :tier, 1)
    client_cast_id = Map.get(request, :client_cast_id, 0)

    with {:ok, pressed} <- fetch_spell4(request, tier),
         {:ok, spell4} <- mechanic_alternate(pressed, unit, request),
         {:ok, spell4, cast_request, threshold} <- threshold_step(caster, spell4, request, now),
         :ok <- check_threshold_costs(threshold, unit),
         :ok <- check_not_casting(caster, spell4, cast_request, threshold, now),
         :ok <- check_cast(caster, spell4, cast_request, unit, now) do
      cast_request = Map.put(cast_request, :confirm_cast, confirm_cast?(cast_request, pressed, spell4))

      {caster, cancel_actions} =
        if not user_initiated?(cast_request) and is_integer(Map.get(cast_request, :activate_unit)),
          do: cancel_pending_activation(caster, cast_request.activate_unit, unit),
          else: {caster, []}

      cast_id = next_cast_id()
      {caster, actions} = start(caster, spell4, cast_request, unit, now, cast_id)
      {caster, charge_actions} = use_charge(caster, spell4, cast_request)
      threshold = with {:open_charge, s, rows} <- threshold, do: {:open_charge, s, rows, cast_request}
      {caster, threshold_actions} = advance_threshold(caster, threshold, cast_id, unit, now)
      {caster, cancel_actions ++ actions ++ charge_actions ++ threshold_actions}
    else
      # A press while a ChargeRelease spell charges (continuous casting resends
      # the held key): it keeps charging, and a release just before it (a
      # resent press/release pair) is called off.
      {:ignore, spell4_id} ->
        {cancel_release(caster, spell4_id), []}

      # A press of a spell the player is still casting (a double-tap of its key):
      # the cast goes on. The client's object for the press, if it made one, is
      # dropped by the refusal; a continuous-casting resend (no client id) is
      # ignored without a word.
      {:already_casting, spell4_id} when client_cast_id > 0 ->
        result = cast_result(client_cast_id, spell4_id, @cast_result_spell_already_casting)
        release_parents(caster, [request], [result])

      {:already_casting, spell4_id} ->
        log_refused(unit, request, "already casting spell4 #{spell4_id}")
        {caster, []}

      :error ->
        log_refused(unit, request, "unknown spell")
        release_parents(caster, [request], [cast_result(client_cast_id, 0, @cast_result_spell_unknown)])

      # An item use is refused on the global cooldown, not queued: the item is
      # consumed when the cast executes (BezgelorWorld.ItemUse).
      {:error, @cast_result_spell_global_cooldown, channel} ->
        log_refused(unit, request, "global cooldown (channel #{inspect(channel)})")

        if Map.get(request, :refuse_on_global_cooldown, false) do
          spell4_id = Map.get(request, :spell4_id, 0)
          release_parents(caster, [request], [cast_result(client_cast_id, spell4_id, @cast_result_spell_global_cooldown)])
        else
          queue(caster, channel, request, now)
        end

      {:error, result, spell4_id} ->
        log_refused(unit, request, "CastResult 0x#{Integer.to_string(result, 16)} for spell4 #{spell4_id}")
        release_parents(caster, [request], [cast_result(client_cast_id, spell4_id, result)])
    end
  end

  # A creature's own cast (a script's, its Moment of Opportunity proxy, a self cast)
  # that is refused or dropped says why at debug, since nothing else shows it.
  defp log_refused(%{type: :creature} = unit, request, why) do
    Logger.debug(
      "[Cast] creature #{Map.get(unit, :guid)} cast of #{inspect(Map.get(request, :spell4_id) || Map.get(request, :spell4_base_id))} refused: #{why}"
    )
  end

  defp log_refused(_unit, _request, _why), do: :ok

  @doc """
  A threshold spell's window may have expired: close it (ServerSpellThresholdClear)
  and start the spell's cooldown. Ignored if it was closed or reopened since.
  """
  @spec threshold_expired(t(), non_neg_integer(), integer()) :: {t(), [action()]}
  def threshold_expired(%__MODULE__{} = caster, spell4_id, now),
    do: threshold_expired(caster, spell4_id, nil, now)

  @doc """
  A threshold timer fired (`{:schedule_threshold, ...}`). A RapidTap window
  that expired closes. A ChargeRelease window advances to the stages it has
  reached (ServerSpellThresholdUpdate) and, at its end, is released at its
  current stage as if the key were let go (`unit` is the caster; without it
  the window just closes).
  """
  @spec threshold_expired(t(), non_neg_integer(), map() | nil, integer()) :: {t(), [action()]}
  def threshold_expired(%__MODULE__{} = caster, spell4_id, unit, now) do
    case Map.get(caster.thresholds, spell4_id) do
      %{kind: :charge, expires_at: expires_at} = open when expires_at <= now ->
        if unit, do: fire_charge(caster, open, unit, now), else: close_threshold(caster, open, now)

      %{kind: :charge, release_at: release_at} = open when is_integer(release_at) and release_at <= now ->
        if unit, do: fire_charge(caster, open, unit, now), else: close_threshold(caster, open, now)

      %{kind: :charge} = open ->
        charge_tick(caster, open, unit, now)

      %{expires_at: expires_at} = open when expires_at <= now ->
        close_threshold(caster, open, now)

      _ ->
        {caster, []}
    end
  end

  @release_grace 200

  @doc """
  The player let go of an ability's key (a cast packet with ButtonPressed
  false). A charging ChargeRelease spell of that Spell4Base fires at its
  current stage `@release_grace` ms later, unless a press of it comes first;
  anything else ignores it (NexusForever ignores releases). The base is the
  one the press named (the action bar's, which a Spell Surge alternate does
  not change), falling back to the cast spell's own base.

  The grace is a guard: with continuous casting the client resends a held key
  as press/release pairs about 100 ms apart (seen for Relentless Strikes,
  2026-10-10); if it does that for ChargeRelease spells too, the presses call
  each release off and the spell keeps charging until the key is really let go.
  """
  @spec release(t(), non_neg_integer(), map(), integer()) :: {t(), [action()]}
  def release(%__MODULE__{} = caster, spell4_base_id, _unit, now) do
    case Enum.find(caster.thresholds, fn {_id, open} ->
           Map.get(open, :kind) == :charge and charge_base(open) == spell4_base_id
         end) do
      {id, open} ->
        open = Map.put(open, :release_at, now + @release_grace)

        {%{caster | thresholds: Map.put(caster.thresholds, id, open)},
         [{:schedule_threshold, @release_grace, id}]}

      nil ->
        {caster, []}
    end
  end

  # The Spell4Base a charge was pressed with (the bar's): a Spell Surge
  # alternate has a base of its own, but the release names the pressed one.
  defp charge_base(open) do
    Map.get(open, :base_spell4_id) || Map.get(open.spell4, :base_spell_id)
  end

  defp cancel_release(caster, spell4_id) do
    case Map.get(caster.thresholds, spell4_id) do
      %{kind: :charge} = open ->
        %{caster | thresholds: Map.put(caster.thresholds, spell4_id, Map.put(open, :release_at, nil))}

      _ ->
        caster
    end
  end

  @doc "An ability charge's recharge timer fired (`{:schedule_recharge, ...}`)."
  @spec recharge(t(), non_neg_integer(), integer()) :: {t(), [action()]}
  def recharge(%__MODULE__{} = caster, spell4_id, _now) do
    case Store.get(:spells, spell4_id) do
      {:ok, spell4} ->
        {charges, actions} = Charges.recharge(caster.charges, spell4)
        {%{caster | charges: charges}, actions}

      :error ->
        {caster, []}
    end
  end

  @doc "Charges left on an ability (its maximum when unused, 0 without charges)."
  @spec charges_left(t(), map()) :: non_neg_integer()
  def charges_left(%__MODULE__{charges: charges}, spell4), do: Charges.count(charges, spell4)

  @doc """
  The global cooldown `channel` a queued cast was waiting for has ended: cast it
  (it's queued again if the global cooldown was extended meanwhile).
  """
  @spec cast_queued(t(), channel(), map(), integer()) :: {t(), [action()]}
  def cast_queued(%__MODULE__{} = caster, channel, unit, now) do
    case Map.pop(caster.queued, channel) do
      {nil, _} -> {caster, []}
      {request, queued} -> cast(%{caster | queued: queued}, request, unit, now)
    end
  end

  @doc "When global cooldown `channel` ends (nil if it isn't running)."
  @spec global_cooldown_until(t(), channel()) :: integer() | nil
  def global_cooldown_until(%__MODULE__{} = caster, channel \\ 0),
    do: Map.get(caster.global_cooldowns, channel)

  # -- thresholds ----------------------------------------------------------------

  # What a press of `spell4` casts: with its threshold window open, the next
  # Spell4Thresholds row's spell (parented to it); otherwise the spell itself,
  # opening a window if it's a threshold spell. Returns the threshold step to
  # apply once the cast starts.
  defp threshold_step(caster, spell4, request, now) do
    case Map.get(caster.thresholds, spell4.id) do
      %{kind: :charge} ->
        {:ignore, spell4.id}

      %{expires_at: expires_at, index: index, rows: rows} = open when expires_at > now ->
        row = Enum.at(rows, index)

        case Store.get(:spells, row.spell4IdToCast) do
          {:ok, next} ->
            tap =
              Map.merge(request, %{
                spell4_id: next.id,
                parent_spell4_id: spell4.id,
                root_spell4_id: spell4.id
              })

            {:ok, next, tap, {:advance, open}}

          :error ->
            :error
        end

      _ ->
        case thresholds(spell4) do
          [] ->
            {:ok, spell4, request, nil}

          rows ->
            if CastMethod.of(spell4) == CastMethod.charge_release(),
              do: {:ok, spell4, request, {:open_charge, spell4, rows}},
              else: {:ok, spell4, request, {:open, spell4, rows}}
        end
    end
  end

  defp thresholds(%{threshold_time: time} = spell4) when is_integer(time) and time > 0,
    do: Store.get_spell4_thresholds(spell4.id)

  defp thresholds(_spell4), do: []

  # A ChargeRelease press spends its first stage's Spell4Thresholds costs, so it
  # can't open a window it can't pay for (an innate cost's refusal).
  defp check_threshold_costs({:open_charge, spell4, [row | _]}, unit) do
    case Vital.check_costs(unit, Vital.threshold_costs(row)) do
      :ok -> :ok
      {:error, vital} -> {:error, Vital.cast_result(vital, Map.get(unit, :class)), spell4.id}
    end
  end

  defp check_threshold_costs(_threshold, _unit), do: :ok

  # What reaching a threshold stage costs its caster (nothing without the
  # caster: a window closed by a timer alone spends no costs).
  defp spend_threshold_row(nil, _row), do: []

  defp spend_threshold_row(unit, row) do
    for %{vital: vital, amount: amount} <- Vital.threshold_costs(row),
        do: {:modify_vital, unit.guid, vital, -amount}
  end

  defp advance_threshold(caster, nil, _cast_id, _unit, _now), do: {caster, []}

  # ChargeRelease (Charged Shot 34718: stages after 0, 1000 and 1400 ms more,
  # 8200 ms at most): the window opens at stage 0 and a timer runs for each
  # later stage and for its end. The client counts the rows as its stages for
  # castMethod 7 and restarts its stage timer on each Update (0x1403bea90).
  defp advance_threshold(caster, {:open_charge, spell4, rows, request}, cast_id, unit, now) do
    open = %{
      kind: :charge,
      spell4: spell4,
      rows: rows,
      index: 0,
      opened_at: now,
      expires_at: now + spell4.threshold_time,
      request: Map.take(request, [:target_id, :client_cast_id]),
      base_spell4_id: Map.get(request, :spell4_base_id),
      cast_id: cast_id,
      caster_guid: Map.get(unit, :guid)
    }

    caster = hold(caster, cast_id)

    cost_actions = spend_threshold_row(unit, hd(rows))

    next_stage =
      case stage_at(open, 1) do
        nil -> []
        at -> [{:schedule_threshold, at - now, spell4.id}]
      end

    {%{caster | thresholds: Map.put(caster.thresholds, spell4.id, open)},
     cost_actions ++
       [
         {:to_caster, :server_spell_threshold_start,
          encode(%ServerSpellThresholdStart{
            spell4_id: spell4.id,
            root_spell4_id: spell4.id,
            server_unique_id: cast_id
          })}
       ] ++ next_stage ++ [{:schedule_threshold, spell4.threshold_time, spell4.id}]}
  end

  defp advance_threshold(caster, {:open, spell4, rows}, cast_id, unit, now) do
    open = %{
      kind: :tap,
      spell4: spell4,
      rows: rows,
      index: 0,
      expires_at: now + spell4.threshold_time,
      cast_id: cast_id,
      caster_guid: Map.get(unit, :guid)
    }

    caster = hold(caster, cast_id)

    {%{caster | thresholds: Map.put(caster.thresholds, spell4.id, open)},
     [
       {:to_caster, :server_spell_threshold_start,
        encode(%ServerSpellThresholdStart{
          spell4_id: spell4.id,
          root_spell4_id: spell4.id,
          server_unique_id: cast_id
        })},
       {:schedule_threshold, spell4.threshold_time, spell4.id}
     ]}
  end

  # The client shows threshold `index + 1` (stage 2 after the first tap).
  defp advance_threshold(caster, {:advance, open}, _cast_id, _unit, now) do
    index = open.index + 1

    update =
      {:to_caster, :server_spell_threshold_update,
       encode(%ServerSpellThresholdUpdate{spell4_id: open.spell4.id, current_threshold: index})}

    if index >= length(open.rows) do
      {caster, clear} = close_threshold(caster, open, now)
      {caster, [update | clear]}
    else
      open = %{open | index: index}
      {%{caster | thresholds: Map.put(caster.thresholds, open.spell4.id, open)}, [update]}
    end
  end

  # When a ChargeRelease window reaches stage `index`: each row's
  # thresholdDuration is the time from the previous stage (nil past the last).
  defp stage_at(%{rows: rows, opened_at: opened_at}, index) do
    if index < length(rows) do
      opened_at +
        (rows |> Enum.take(index + 1) |> Enum.map(&(Map.get(&1, :thresholdDuration, 0) || 0)) |> Enum.sum())
    end
  end

  # Advance a charging window to the stages it has reached by `now`
  # (ServerSpellThresholdUpdate with the stage index; the client shows index + 1).
  # Each stage it passes spends that row's costs.
  defp charge_tick(caster, open, unit, now) do
    index =
      Enum.reduce_while((open.index + 1)..(length(open.rows) - 1)//1, open.index, fn i, acc ->
        case stage_at(open, i) do
          at when is_integer(at) and at <= now -> {:cont, i}
          _ -> {:halt, acc}
        end
      end)

    if index == open.index do
      {caster, []}
    else
      cost_actions =
        for i <- (open.index + 1)..index,
            row = Enum.at(open.rows, i),
            action <- spend_threshold_row(unit, row),
            do: action

      open = %{open | index: index}

      next =
        case stage_at(open, index + 1) do
          nil -> []
          at -> [{:schedule_threshold, max(at - now, 0), open.spell4.id}]
        end

      {%{caster | thresholds: Map.put(caster.thresholds, open.spell4.id, open)},
       cost_actions ++
         [
           {:to_caster, :server_spell_threshold_update,
            encode(%ServerSpellThresholdUpdate{spell4_id: open.spell4.id, current_threshold: index})}
         ] ++ next}
    end
  end

  # Release a ChargeRelease spell: cast the current stage's spell (parented to
  # the root, without a global cooldown of its own: the press had it), then
  # close the window (ThresholdClear + the root's cooldown).
  defp fire_charge(caster, open, unit, now) do
    {caster, stage_actions} = charge_tick(caster, open, unit, now)
    open = Map.get(caster.thresholds, open.spell4.id, open)
    row = Enum.at(open.rows, open.index)

    # Closed first, so the stage cast isn't taken for another press.
    {caster, close_actions} = close_threshold(caster, open, now, unit)

    request =
      Map.merge(open.request, %{
        spell4_id: row.spell4IdToCast,
        parent_spell4_id: open.spell4.id,
        root_spell4_id: open.spell4.id,
        ignore_global_cooldown: true
      })

    {caster, cast_actions} = cast(caster, request, unit, now)
    {caster, stage_actions ++ cast_actions ++ close_actions}
  end

  # Close a window: ThresholdClear (ProcessCooldown) and the spell's cooldown,
  # which threshold spells start here rather than on their first execution.
  # The root cast's own auras last while the window is open: Charged Shot's
  # until-removed Fluff on the caster (34718, flag 0x2, no duration) would
  # otherwise hold its Finish for good, and the client stays in the charge
  # pose until the Finish (which ends the buffs its ServerSpellGo listed).
  defp close_threshold(caster, open, now, unit \\ nil) do
    spell4 = open.spell4
    caster = %{caster | thresholds: Map.delete(caster.thresholds, spell4.id)}

    clear =
      {:to_caster, :server_spell_threshold_clear,
       encode(%ServerSpellThresholdClear{spell4_id: spell4.id, process_cooldown: true})}

    {caster, cooldown_actions} = start_cooldown(caster, spell4, now, unit)
    {caster, finish} = release_hold(caster, Map.get(open, :cast_id))
    {caster, [clear | cooldown_actions] ++ end_window_auras(caster, open) ++ finish}
  end

  # Remove the root cast's auras from the caster and check its Finish at once
  # (otherwise the next check is up to @aura_recheck_ms away).
  defp end_window_auras(caster, %{cast_id: cast_id, caster_guid: guid})
       when is_integer(cast_id) and is_integer(guid) do
    case Map.get(caster.finishing, cast_id) do
      %{aura_targets: [_ | _]} ->
        [{:remove_auras, guid, {:cast_id, cast_id}, :removed, []}, {:schedule_finish, 0, cast_id}]

      _ ->
        []
    end
  end

  defp end_window_auras(_caster, _open), do: []

  # The spell's own cooldown, scaled by the caster's CooldownReductionModifier (UnitProperty2 136,
  # default 1.0: a multiplier on the cooldown time; the 18 AMPs that carry it add -0.05 per rank).
  # Only the Spell4 cooldown follows it, not the global cooldown. A cooldown scaled to nothing
  # starts none. Without the unit (a threshold window closed by the clock) the table value stands.
  @property_cooldown_reduction 136

  defp start_cooldown(caster, %{cooldown: cooldown} = spell4, now, unit)
       when is_integer(cooldown) and cooldown > 0 do
    cooldown =
      if unit, do: round(cooldown * Vital.property_factor(unit, @property_cooldown_reduction)), else: cooldown

    if cooldown > 0 do
      {%{caster | cooldowns: Map.put(caster.cooldowns, spell4.id, now + cooldown)},
       [
         {:to_caster, :server_spell_cooldown_start,
          encode(%ServerSpellCooldownStart{spell4_id: spell4.id, time_remaining_ms: cooldown})}
       ]}
    else
      {caster, []}
    end
  end

  defp start_cooldown(caster, _spell4, _now, _unit), do: {caster, []}

  # Queue a cast blocked by global cooldown `channel`. Only the first queued
  # cast schedules the wake-up; later presses replace the request.
  defp queue(caster, channel, request, now) do
    actions =
      if Map.has_key?(caster.queued, channel),
        do: [],
        else: [{:schedule_queued, max(caster.global_cooldowns[channel] - now, 0), channel}]

    {%{caster | queued: Map.put(caster.queued, channel, request)}, actions}
  end

  @doc """
  Run the next execution of a pending cast (its cast time, pulse or phase
  came). `unit` is the caster (a `BezgelorWorld.Spell.Unit` map, or at least
  guid, position and rotation); `world` supplies the units it can hit.

  A single execution ends the cast. A channel pulse or a multiphase phase
  schedules the next one; the last sends ServerSpellFinish. A pulse whose
  cost the caster can't pay ends the cast (ServerSpellInterrupted1 with the
  vital's CastResult).
  """
  @spec execute(t(), pos_integer(), map(), integer(), world()) :: {t(), [action()]}
  def execute(%__MODULE__{} = caster, cast_id, unit, now, world \\ %{}) do
    case Map.get(caster.pending, cast_id) do
      # Cancelled or already executed.
      nil ->
        {caster, []}

      # A client-side interaction nobody answered by its time limit: it fails. (The
      # open window's timer, when the client's start answer moved the limit, changes nothing.)
      %{csi: :waiting} = cast ->
        if now >= Map.get(cast, :csi_deadline, 0) do
          log_ended(unit, cast_id, cast, "its client-side interaction got no answer in time")
          drop(caster, cast_id, cast, [interrupted(cast_id, @cast_result_csi_fail)])
        else
          {caster, []}
        end

      # A creature that died or gave up the fight (evading) while casting:
      # the cast goes with it, rather than landing from a corpse or on a
      # player it has leashed away from.
      cast ->
        if Map.get(unit, :type) == :creature and
             (Map.get(unit, :alive?) == false or Map.get(unit, :evading?) == true),
           do: drop(caster, cast_id, cast, []),
           else: execute_step(caster, cast_id, cast, unit, now, world)
    end
  end

  # A cast that ends without running to its end (failed, cancelled, interrupted, its
  # creature gone): out of the pending casts, and no longer keeping the cast that
  # proxied it from its ServerSpellFinish.
  defp drop(caster, cast_id, cast, actions) do
    {caster, release} = release_child(%{caster | pending: Map.delete(caster.pending, cast_id)}, Map.get(cast, :parent_cast_id))
    {caster, actions ++ release ++ field_unit_gone(cast)}
  end

  # A cast that placed its own field unit (Spell.FieldUnit) takes it away when it ends: at its
  # ServerSpellFinish, or when it ends without running to its end. (`entry` is a cast or its
  # `finishing` entry.)
  defp field_unit_gone(%{owns_field_unit: true, field_unit: %{guid: guid}}),
    do: [{:despawn_field_unit, guid}]

  defp field_unit_gone(%{field_unit: guid}) when is_integer(guid),
    do: [{:despawn_field_unit, guid}]

  defp field_unit_gone(_entry), do: []

  defp owned_field_unit(%{owns_field_unit: true, field_unit: %{guid: guid}}), do: guid
  defp owned_field_unit(_cast), do: nil

  # A player's press of a spell (Spell4Base) whose cast bar is still running
  # doesn't cast it again, and never cancels the cast under way: a cast can't
  # interrupt itself (bez-ykw, and the owner's double-tapped Telekinetic Strike
  # and hoverboard summon). The client refuses such a press itself with
  # SpellAlreadyCasting (WildStar64.exe 0x1403afb10: while the caster's current
  # cast has more time left than the queue window, else Queued), so a press
  # that reaches us mid-cast is refused the same way. Checked before the global
  # cooldown, which the cast started: a press queued behind it would replay
  # later and cast the spell a second time.
  #
  # Once the bar has run (an instant cast at once; a cast waiting only for its
  # effect delay) the client counts the cast as done, and so does this check:
  # the press goes on to the usual checks (the auto-attack's held-button
  # resends queue behind its own global cooldown channel) and the earlier cast
  # still lands.
  #
  # Not for the cast methods whose presses belong to the cast
  # (`CastMethod.repress_belongs_to_cast?/1`: RapidTap's next tap, ChargeRelease's
  # held key), a press that threshold_step/4 turned into a threshold step, or
  # casts the player didn't start (proxies, procs, activations).
  defp check_not_casting(caster, spell4, request, threshold, now) do
    base = Map.get(spell4, :base_spell_id)

    casting? =
      user_initiated?(request) and is_nil(threshold) and is_integer(base) and
        not CastMethod.repress_belongs_to_cast?(spell4) and
        Enum.any?(caster.pending, fn {_id, cast} ->
          Map.get(cast.spell4, :base_spell_id) == base and
            Map.get(cast, :started_at, now) + CastMethod.duration(cast.spell4) > now
        end)

    if casting?, do: {:already_casting, spell4.id}, else: :ok
  end

  # A new activation replaces the activation cast still in flight (or CSI window open),
  # whatever its unit: one press can't count twice, a unit's effects (a summoned mount)
  # can't run twice, and clicking five survivors doesn't start five casts that all finish.
  defp cancel_pending_activation(%__MODULE__{pending: pending} = caster, _unit_id, unit) do
    {cancelled, kept} =
      Enum.split_with(pending, fn {_id, cast} ->
        # (An instant cast only waits for its own scheduling: a click right after it is
        # another click, not a replacement.)
        is_integer(Map.get(cast, :activate_unit)) and
          (cast.spell4.cast_time > 0 or Map.get(cast, :csi) == :waiting)
      end)

    for {id, cast} <- cancelled, do: log_ended(unit, id, cast, "a new activation replaced it")

    actions = for {id, _cast} <- cancelled, do: interrupted(id, @cast_result_spell_cancelled)
    {%{caster | pending: Map.new(kept)}, actions}
  end

  @doc """
  The client answered a ClientSideInteraction cast (castMethod 5:
  ClientSpellClientSideInteraction after the yes/no or minigame window that
  ServerSpellStart opened, client 0x14053dd00; `answer` is
  `BezgelorWorld.Zone.ClientSideInteractions.answer/1`'s):

    * `:started` (3): the interaction is under way and its result follows. The
      cast keeps waiting, now within the interaction's own time limit
      (`ClientSideInteractions.time_limit/1`: the row's duration and a grace),
      or the designed open-window limit when the row has none;
    * `:succeeded` (1): the cast executes (ServerSpellGo, its effects; for a
      unit's activate spell its Activate effect makes the activation count,
      `{:unit_activated, player, unit}`);
    * `:failed` (0): it ends with ServerSpellInterrupted1 (ClientSideInteractionFail);
    * `:cancelled` (2, before it started): it ends with ServerSpellInterrupted1
      (SpellCancelled: our choice of result; the client has closed its window).
  """
  @spec client_side_interaction(
          t(),
          pos_integer(),
          ClientSideInteractions.answer(),
          map(),
          integer(),
          world()
        ) :: {t(), [action()]}
  def client_side_interaction(%__MODULE__{} = caster, cast_id, answer, unit, now, world \\ %{}) do
    case {Map.get(caster.pending, cast_id), answer} do
      # The client starts an interaction once (0x140779a70).
      {%{csi: :waiting, csi_started_at: _}, :started} ->
        {caster, []}

      {%{csi: :waiting} = cast, :started} ->
        limit = ClientSideInteractions.time_limit(cast.spell4) || @csi_open_limit_ms
        cast = Map.merge(cast, %{csi_started_at: now, csi_deadline: now + limit})

        Logger.debug(
          "[Cast] #{player_guid(unit)} cast #{cast_id} (spell4 #{cast.spell4.id}): its client-side " <>
            "interaction started, the result is due within #{limit} ms"
        )

        {%{caster | pending: Map.put(caster.pending, cast_id, cast)}, [{:schedule, limit, cast_id}]}

      {%{csi: :waiting} = cast, :succeeded} ->
        cast = %{cast | csi: :done}
        caster = %{caster | pending: Map.put(caster.pending, cast_id, cast)}
        execute_step(caster, cast_id, cast, unit, now, world)

      {%{csi: :waiting} = cast, :cancelled} ->
        log_ended(unit, cast_id, cast, "its client-side interaction was cancelled before it started")
        drop(caster, cast_id, cast, [interrupted(cast_id, @cast_result_spell_cancelled)])

      {%{csi: :waiting} = cast, :failed} ->
        log_ended(unit, cast_id, cast, "its client-side interaction failed")
        drop(caster, cast_id, cast, [interrupted(cast_id, @cast_result_csi_fail)])

      _ ->
        {caster, []}
    end
  end

  defp execute_step(caster, cast_id, cast, unit, now, world) do
    spell4 = cast.spell4
    steps = Map.get(cast, :steps, [%{at: 0, phase: -1}])
    index = Map.get(cast, :step, 0)
    step = Enum.at(steps, index)
    last? = index >= length(steps) - 1

    cond do
      index == 0 and target_gone?(cast, unit, world) ->
        log_ended(unit, cast_id, cast, "its target #{cast.target_id} is gone")
        drop(caster, cast_id, cast, [interrupted(cast_id, @cast_result_target_unknown)])

      true ->
        execute_paid_step(caster, cast_id, cast, unit, now, world, spell4, steps, index, step, last?)
    end
  end

  # The unit the cast was aimed at is no longer in the world (it despawned, left or was removed
  # while the cast went off): the cast fails with TargetUnknown and none of its effects run, not
  # even those aimed at the caster (a quest item's QuestAdvanceObjective on the player counted a
  # Dominion Analyst the railgun had already despawned, Q3769). Without a world lookup (pure
  # tests) the target is taken as there.
  # (A cast's field unit is never gone while the cast runs: Spell.FieldUnit.)
  defp target_gone?(%{field_unit: %{guid: id}, target_id: id}, _unit, _world), do: false

  defp target_gone?(cast, unit, world) do
    with id when is_integer(id) and id != 0 <- Map.get(cast, :target_id),
         false <- id == unit.guid,
         lookup when is_function(lookup, 1) <- Map.get(world, :unit) do
      lookup.(id) == nil
    else
      _ -> false
    end
  end

  defp execute_paid_step(caster, cast_id, cast, unit, now, world, spell4, steps, index, step, last?) do
    case pay(cast, step, unit) do
      {:error, vital} ->
        log_ended(unit, cast_id, cast, "the caster can't pay vital #{vital}")
        drop(caster, cast_id, cast, [interrupted(cast_id, Vital.cast_result(vital, Map.get(unit, :class)))])

      {:ok, cost_actions, emm} ->
        pending =
          if last?,
            do: Map.delete(caster.pending, cast_id),
            else: Map.put(caster.pending, cast_id, %{cast | step: index + 1})

        caster = %{caster | pending: pending}

        # An item's cast uses the item up when it executes, not when it starts:
        # a cast that is cancelled or interrupted first costs nothing.
        item_actions =
          if index == 0 and Map.get(cast, :item_use), do: [{:item_used, cast.item_use}], else: []

        # Threshold spells start their cooldown when their window closes;
        # others on their first execution.
        {caster, cooldown_actions} =
          if index == 0 and thresholds(spell4) == [],
            do: start_cooldown(caster, spell4, now, unit),
            else: {caster, []}

        # Player telegraphs are placed at execution, at the caster's current
        # position and facing (NexusForever SelectTargets -> InitialiseTelegraphs);
        # a creature's were placed when its cast started.
        telegraphs =
          Map.get(cast, :telegraphs) || telegraphs(spell4, unit, Map.get(cast, :ground_position))

        # A multiphase spell's telegraphs, like its effects, belong to phases
        # (TelegraphDamage.phaseFlags: Static Wave's ring closing in a step per
        # second, Thunder Cross's X growing outwards).
        telegraphs = Enum.filter(telegraphs, &CastMethod.in_phase?(&1.telegraph_damage, step.phase))
        {targets, missed} = select_targets(cast, unit, telegraphs, world)

        if Map.get(cast, :telegraphs) && Map.get(unit, :type) == :creature,
          do: log_telegraph_hit(unit, cast_id, cast, telegraphs, targets, world)

        log_zero_targets(spell4, unit, targets, step.phase, emm, {telegraphs, world})

        params = %{
          taxi_node: Map.get(cast, :taxi_node),
          phase: step.phase,
          emm: emm,
          root_spell4_id: root_spell4_id(cast, spell4)
        }
        {targets, effect_actions, proxies} = execute_effects(spell4, unit, targets, world, params)
        proxies = proxies ++ ground_proxies(spell4, cast, targets, unit, params)

        effect_actions =
          Enum.map(effect_actions, fn
            {:apply_aura, target, aura} ->
              {:apply_aura, target,
               aura |> Map.put(:cast_id, cast_id) |> Tether.anchored(Map.get(cast, :origin_unit))}

            action ->
              action
          end)

        effect_actions = activation_actions(effect_actions, cast, spell4, unit, index)
        {caster, effect_actions} = dedupe_activations(caster, cast_id, cast, effect_actions)

        # ModifySpellCooldown effects change the caster's own cooldowns. The
        # client applies the effect itself when ServerSpellGo lists it
        # (Spell.CooldownModifier), so the new cooldowns are sent after the Go:
        # sent before, the client would apply a reduction twice.
        {cooldown_mods, effect_actions} =
          Enum.split_with(effect_actions, &match?({:modify_cooldown, _, _, _, _}, &1))

        {caster, cooldown_changes} = modify_cooldowns(caster, cooldown_mods, now)

        # ModifyAbilityCharges effects change the caster's own charges.
        {charge_mods, effect_actions} =
          Enum.split_with(effect_actions, &match?({:modify_charges, _, _}, &1))

        {caster, charge_actions} =
          Enum.reduce(charge_mods, {caster, []}, fn {:modify_charges, base, delta}, {caster, acc} ->
            case Store.get_spell4_for_tier(base, 1) do
              {:ok, spell4} ->
                {charges, actions} = Charges.add(caster.charges, spell4, delta)
                {%{caster | charges: charges}, acc ++ actions}

              :error ->
                {caster, acc}
            end
          end)

        modify_actions = charge_actions

        # Teleports go after ServerSpellGo: NexusForever's TeleportTo only
        # queues the map change, which happens after the cast has finished;
        # so does a summoned mount (added to the map at its next update).
        {teleports, effect_actions} =
          Enum.split_with(effect_actions, fn
            {tag, _, _} when tag in [:teleport, :summon_mount] -> true
            {:recall, _} -> true
            {:house_recall, _} -> true
            {:housing_escape, _} -> true
            _ -> false
          end)

        # Spells the tables don't link but the ability's tooltip does
        # (Spell.DesignedLinks: Pulse Blast's Volatility), at the last execution.
        designed = if last?, do: Enum.map(DesignedLinks.on_finish(spell4), &%{spell4_id: &1}), else: []

        # A single cast's last execution keeps its ServerSpellFinish until the casts it
        # proxies have finished (`schedule_finish/6`): they carry its cast id.
        tracked? = last? and Map.get(cast, :kind, :single) == :single
        parent = if tracked?, do: %{parent_cast_id: cast_id}, else: %{}

        # Proxy effects: the caster casts the proxied spell (at the target the
        # proxy hit, if not itself), which runs through the same loop (not
        # user-initiated, parented to this spell).
        {caster, proxy_actions, children} =
          Enum.reduce(proxies ++ designed, {caster, [], 0}, fn proxied, {caster, acc, children} ->
            delay = Map.get(proxied, :proxy_delay_ms, 0)

            request =
              proxied
              |> Map.drop([:proxy_effect_id, :proxy_delay_ms])
              |> Map.merge(%{
                user_initiated: false,
                parent_spell4_id: spell4.id,
                root_spell4_id: root_spell4_id(cast, spell4),
                activate_root: Map.get(cast, :activate_root) || cast_id
              })
              |> Map.merge(parent)
              |> with_target_position(unit, world)
              |> with_ground_position(cast, unit)
              |> with_origin_unit(cast)

            if delay > 0 and delays_proxies?(unit) do
              {caster, acc ++ [{:delayed_cast, delay, request}], children + 1}
            else
              {caster, actions} = cast(caster, request, unit, now)
              started = if Enum.any?(actions, &match?({:schedule, _, _}, &1)), do: 1, else: 0
              {caster, acc ++ actions, children + started}
            end
          end)

        go =
          encode(%ServerSpellGo{
            server_unique_id: cast_id,
            primary_destination: Map.get(cast, :ground_position) || unit.position,
            target_infos: target_infos(targets, spell4, unit.guid),
            initial_positions: [initial_position(unit)],
            telegraph_positions: Enum.map(telegraphs, &telegraph_position(&1, unit)),
            phase: step.phase
          })

        # (A ground cast's field unit is its point, not a unit it hit: Spell.FieldUnit.)
        hit =
          for t <- targets,
              t.unit.guid != unit.guid,
              not FieldUnit.field_unit?(t.unit),
              uniq: true,
              do: t.unit.guid

        {caster, next} =
          cond do
            not last? ->
              {caster, [{:schedule, max(Enum.at(steps, index + 1).at - step.at, 0), cast_id}]}

            Map.get(cast, :kind, :single) != :single ->
              {caster, release} = release_child(caster, Map.get(cast, :parent_cast_id))
              {caster, [finish_packet(cast_id) | release] ++ field_unit_gone(cast)}

            true ->
              schedule_finish(caster, cast_id, cast, spell4, effect_actions, children)
          end

        {caster,
         cost_actions ++
           item_actions ++
           cooldown_actions ++
           modify_actions ++
           effect_actions ++
           [{:to_all, :server_spell_go, go}] ++
           out_of_sight(missed, unit, root_spell4_id(cast, spell4)) ++
           cooldown_changes ++
           [{:spell_success, spell4.id, hit}] ++
           completed_action(last?, unit, spell4, hit) ++ teleports ++ proxy_actions ++ next}
    end
  end

  # The cast of a unit's activate spell (ClientActivateUnitCast, `activate_unit`): the
  # activation counts when the spell executes, not when the client asked. The quest steps
  # it takes count the unit once (`:quest_advance_by_unit`); a spell with no Activate
  # effect row (464 of the 8,658) credits the unit at its first execution instead.
  defp activation_actions(actions, %{activate_unit: unit_id}, _spell4, unit, index)
       when is_integer(unit_id) and unit_id > 0 do
    actions =
      Enum.map(actions, fn
        {:quest_advance_step, target, quest_id, objective, amount} when target == unit.guid ->
          {:quest_advance_by_unit, target, quest_id, objective, amount, unit_id}

        action ->
          action
      end)

    # The Activate row did not name the unit: the spell has none (464 of 8,658), or it
    # targets "yourself or an ally" (169; the unit named by the client is not the
    # spell's target then, `select_targets/4`).
    if index == 0 and not Enum.any?(actions, &match?({:unit_activated, _, ^unit_id}, &1)),
      do: actions ++ [{:unit_activated, unit.guid, unit_id}],
      else: actions
  end

  # A quest-gated item (Item2 quest2IdActivationRequired) used on a unit, the way "Use the Roll Call
  # Sheet to muster recruits" (4944, objective 7038) has the player use the item on each recruit: the
  # item's spell often has no Activate row (27237 of Item2 12573 has only a RavelSignal), so nothing
  # would ever say the unit was used. The item stands in for the unit's own activation: the unit is
  # credited at the cast's first execution, once, unless the spell's Activate row already named it.
  defp activation_actions(actions, %{item_use: %{item_id: item_id}, target_id: unit_id}, _spell4, unit, index)
       when is_integer(item_id) and is_integer(unit_id) and unit_id > 0 do
    if index == 0 and Map.get(unit, :type) == :player and Store.item_quest_activation_required(item_id) > 0 and
         not Enum.any?(actions, &match?({:unit_activated, _, ^unit_id}, &1)),
       do: actions ++ [{:unit_activated, unit.guid, unit_id}],
       else: actions
  end

  defp activation_actions(actions, _cast, _spell4, _unit, _index), do: actions

  # One cast credits a unit once: the casts a spell proxies (`activate_root`) and a
  # channel's or multiphase cast's later executions repeat the Activate row (15 spells
  # have it only in a proxied child while the parent falls back; 78980 has it in both).
  @activated_kept 64

  defp dedupe_activations(caster, cast_id, cast, actions) do
    root = Map.get(cast, :activate_root) || cast_id

    {kept, activated} =
      Enum.reduce(actions, {[], caster.activated}, fn
        {:unit_activated, _player, unit} = action, {acc, seen} ->
          if {root, unit} in seen,
            do: {acc, seen},
            else: {[action | acc], [{root, unit} | seen]}

        action, {acc, seen} ->
          {[action | acc], seen}
      end)

    {%{caster | activated: Enum.take(activated, @activated_kept)}, Enum.reverse(kept)}
  end

  # -- ServerSpellFinish (#392) -------------------------------------------------------

  # The client drops a spell object only on ServerSpellFinish (0x1403ee438 -> 0x14053e1b0
  # reason 8 -> 0x140561ad0), ServerSpellInterrupted, the last target's
  # ServerSpellBuffRemove, a failed ServerSpellCastResult or the caster's removal; it never
  # times one out. A Finish ends the spell on the client: reason 8 detaches its visual
  # effects without stopping them (0x14053ff40; only other reasons stop them, 0x14053fd20),
  # ends its flagged telegraphs and drops every target entry, and with them the buffs its
  # ServerSpellGo listed (the same 0x1407177b0 that ServerSpellBuffRemove runs per unit).
  # So a single cast gets its Finish after its last execution once its effects have run their
  # course (`finish_hold/1`), none of its auras is left on any unit, no threshold window it
  # opened is still open and the casts its Proxy effects started have finished (a precaution:
  # Leap's press, 0x4000000, keeps the caster's movement-controller flag set while it lasts,
  # 0x14053dd00 / 0x14053ff40, so the chain ends together after the landing). Channels and
  # multiphase casts keep theirs at their last execution.

  # Effects longer than this (ForcedMove dataBits03 reaches 180,000,000 ms in the tables)
  # don't keep a cast open; an aura of the cast still does (`finish_due/4`).
  @max_finish_hold 60_000
  # Re-check a cast's auras this long after the latest of them should have run out, and
  # this often while one lasts until removed.
  @aura_margin 100
  @aura_recheck_ms 30_000

  @doc """
  How long after its last execution a single cast's effects run (ms): the longest
  Spell4Effects delayTime + durationTime of its rows (for ForcedMove, delayTime + the move's
  time, dataBits03: Leap's jump 500 ms; its landing Proxy's delayTime 700 ms; for a row that
  lands as an aura only its delayTime, as `finish_due/4` waits for the aura), less the delay
  the execution already waited, at most #{@max_finish_hold} ms. 0 for an instant hit.
  """
  @spec finish_hold(map()) :: non_neg_integer()
  def finish_hold(spell4) do
    longest =
      spell4.id
      |> Store.get_spell4_effects()
      |> Enum.map(&effect_span/1)
      |> Enum.max(fn -> 0 end)

    (longest - effect_delay(spell4)) |> max(0) |> min(@max_finish_hold)
  end

  @effect_forced_move 0x03

  defp effect_span(effect) do
    delay = Map.get(effect, :delayTime) || 0

    # A row that lands as an aura (crowd control, a buff, a DoT) is waited for through the
    # aura itself (`finish_due/4`), so a Knockdown the target resisted doesn't hold the cast.
    duration =
      if aura_row?(effect) or Map.get(effect, :effectType) in [Traps.type() | UnitEffects.types()],
        do: 0,
        else: Map.get(effect, :durationTime) || 0

    move =
      if Map.get(effect, :effectType) == @effect_forced_move,
        do: Map.get(effect, :dataBits03) || 0,
        else: 0

    delay + max(duration, move)
  end

  defp aura_row?(effect) do
    AuraEffects.handles?(effect) or
      (Map.get(effect, :effectType) in [@effect_damage, @effect_transference] and (Map.get(effect, :tickTime) || 0) > 0)
  end

  defp schedule_finish(caster, cast_id, cast, spell4, effect_actions, children) do
    aura_targets = for {:apply_aura, target, _aura} <- effect_actions, uniq: true, do: target

    entry =
      caster.finishing
      |> Map.get(cast_id, new_finishing())
      |> Map.merge(%{
        due: false,
        aura_targets: aura_targets,
        children: children,
        parent: Map.get(cast, :parent_cast_id),
        field_unit: owned_field_unit(cast)
      })

    # A missile still in flight or a swing still on its way (Spell.HitTiming) holds the cast until
    # it lands.
    hold = Enum.max([finish_hold(spell4) | for({:impact, ms, _, _, _} <- effect_actions, do: min(ms, @max_finish_hold))])

    {%{caster | finishing: Map.put(caster.finishing, cast_id, entry)}, [{:schedule_finish, hold, cast_id}]}
  end

  defp new_finishing, do: %{due: false, held: false, children: 0, parent: nil}

  @doc """
  A cast's `{:schedule_finish, ...}` timer fired. `auras_left.(guids)` says whether those
  units still hold an aura of this cast (the zone looks them up by the caster's guid and
  the cast id): `:none`, `{:until, monotonic_ms}` (the latest expiry) or `:indefinite`.
  With none left the cast is due: ServerSpellFinish to everyone, unless a threshold window
  it opened is still open (then when the window closes). Otherwise the timer is set again
  for when the auras should be gone.
  """
  @spec finish_due(t(), pos_integer(), ([non_neg_integer()] -> :none | {:until, integer()} | :indefinite), integer()) ::
          {t(), [action()]}
  def finish_due(%__MODULE__{} = caster, cast_id, auras_left, now) do
    case Map.get(caster.finishing, cast_id) do
      %{aura_targets: targets} = entry ->
        case if(targets == [], do: :none, else: auras_left.(targets)) do
          :none -> finish_if_released(caster, cast_id, %{entry | due: true})
          {:until, at} -> {caster, [{:schedule_finish, max(at - now, 0) + @aura_margin, cast_id}]}
          :indefinite -> {caster, [{:schedule_finish, @aura_recheck_ms, cast_id}]}
        end

      _ ->
        {caster, []}
    end
  end

  @doc "Casts waiting for their ServerSpellFinish (cast id => state), for diagnostics and tests."
  @spec finishing(t()) :: %{pos_integer() => finishing()}
  def finishing(%__MODULE__{finishing: finishing}), do: finishing

  # A due cast finishes unless a threshold window it opened is open or a cast it proxied is
  # still going; its Finish may release the cast that proxied it in turn.
  defp finish_if_released(caster, cast_id, %{due: true, held: false, children: 0} = entry) do
    caster = %{caster | finishing: Map.delete(caster.finishing, cast_id)}
    {caster, release} = release_child(caster, Map.get(entry, :parent))
    {caster, [finish_packet(cast_id) | release] ++ field_unit_gone(entry)}
  end

  defp finish_if_released(caster, cast_id, entry),
    do: {%{caster | finishing: Map.put(caster.finishing, cast_id, entry)}, []}

  # A cast proxied by `parent` (a single cast's last execution) finished or was dropped.
  defp release_child(caster, nil), do: {caster, []}

  defp release_child(caster, parent) do
    case Map.get(caster.finishing, parent) do
      %{children: n} = entry -> finish_if_released(caster, parent, %{entry | children: max(n - 1, 0)})
      _ -> {caster, []}
    end
  end

  # A threshold window opened by `cast_id` (ServerSpellThresholdStart names the cast): the
  # cast stays until the window closes.
  defp hold(caster, cast_id) do
    entry = caster.finishing |> Map.get(cast_id, new_finishing()) |> Map.put(:held, true)
    %{caster | finishing: Map.put(caster.finishing, cast_id, entry)}
  end

  # The window closed: a cast that was due finishes now; one still running or waiting for
  # its auras goes on without the hold; one that never ran (cancelled) is forgotten.
  defp release_hold(caster, nil), do: {caster, []}

  defp release_hold(caster, cast_id) do
    case Map.get(caster.finishing, cast_id) do
      %{due: true} = entry ->
        finish_if_released(caster, cast_id, %{entry | held: false})

      # (a cast still running or waiting for its auras or proxies goes on)
      %{} = entry when is_map_key(entry, :aura_targets) or is_map_key(caster.pending, cast_id) ->
        {%{caster | finishing: Map.put(caster.finishing, cast_id, %{entry | held: false})}, []}

      _ ->
        {%{caster | finishing: Map.delete(caster.finishing, cast_id)}, []}
    end
  end

  defp finish_packet(cast_id),
    do: {:to_all, :server_spell_finish, encode(%ServerSpellFinish{server_unique_id: cast_id})}

  # A creature's cast ran to its end: its last execution (the one cast time, the last
  # channel pulse or the last multiphase phase) has run and nothing is pending. Scripts
  # hear it as `on_cast_completed`; a cast that was interrupted, cancelled or dropped
  # (the caster died or evaded) never gets here. Players' casts have no such listener.
  defp completed_action(true, %{type: :creature}, spell4, hit), do: [{:spell_completed, spell4.id, hit}]
  defp completed_action(_last?, _unit, _spell4, _hit), do: []

  # What an execution costs: a single execution pays the spell's innate costs;
  # each channel pulse pays them again ("per tick", the client's channel cost
  # tooltip); a multiphase phase pays them when it runs an effect (Runic
  # Healing's four heals, 16 Focus each). Returns the vital changes and the
  # EMM extra spent (nil without an EMM cost).
  defp pay(cast, step, unit) do
    costs = Map.get(cast, :costs, [])

    cond do
      costs == [] ->
        {:ok, [], nil}

      Map.get(cast, :kind, :single) == :multiphase and not phase_has_effects?(cast.spell4, step.phase) ->
        {:ok, [], nil}

      true ->
        case Vital.check_costs(unit, costs) do
          :ok ->
            {spent, emm} = Vital.spend(unit, costs)
            {:ok, for({vital, amount} <- spent, amount > 0, do: {:modify_vital, unit.guid, vital, -amount}), emm}

          {:error, vital} ->
            {:error, vital}
        end
    end
  end

  @fluff 0x11

  defp phase_has_effects?(spell4, phase) do
    spell4.id
    |> Store.get_spell4_effects()
    |> Enum.any?(&(Map.get(&1, :effectType, 0) != @fluff and CastMethod.in_phase?(&1, phase)))
  end

  # ModifySpellCooldown (SupportEffects, Spell.CooldownModifier): each of the
  # caster's running cooldowns the selector matches, whatever tier it was
  # cast at, gets the mode's new remaining time.
  defp modify_cooldowns(caster, mods, now) do
    Enum.reduce(mods, {caster, []}, fn {:modify_cooldown, selector, id, mode, value}, {caster, acc} ->
      changes =
        for {spell4_id, until} <- Enum.sort(caster.cooldowns),
            until > now,
            CooldownModifier.matches?(selector, id, spell4_id),
            do: {spell4_id, CooldownModifier.remaining(mode, until - now, value)}

      cooldowns =
        Enum.reduce(changes, caster.cooldowns, fn
          {spell4_id, 0}, cooldowns -> Map.delete(cooldowns, spell4_id)
          {spell4_id, remaining}, cooldowns -> Map.put(cooldowns, spell4_id, now + remaining)
        end)

      packets =
        for {spell4_id, remaining} <- changes,
            do:
              {:to_caster, :server_spell_cooldown_start,
               encode(%ServerSpellCooldownStart{spell4_id: spell4_id, time_remaining_ms: remaining})}

      {%{caster | cooldowns: cooldowns}, acc ++ packets}
    end)
  end

  @doc """
  The caster moved. Only a cast whose spell is interrupted by movement (Spell4
  propertyFlags 0x40, the client's Spell:IsMovingInterrupted) is cancelled, with
  ServerSpellInterrupted1 CasterMovement: a single cast still in its cast time,
  or a channel or multiphase cast. That is the client's own label: its tooltip
  calls such a spell "Stationary" and every other spell with a cast time
  "Mobile" (ToolTips.lua, "Mobility"), so a Mobile cast goes on while the caster
  moves (bez-i8x, the owner's decision; NexusForever cancels every cast with a
  cast time). A unit's activate spell follows its own flag (the unit's Creature2
  overrides carry no movement rule); a ClientSideInteraction window keeps its
  own rules (the client fails it).

  With `motion` (`{now, from, to}`), a Stationary cast is kept through movement
  in its first `stationary_grace_ms/0` and through drift within
  `stationary_drift_m/0` (horizontal) of where the caster stood when the grace
  ended: a press made while running goes off (bez-vzd). Without `motion` any
  movement cancels it.
  """
  @spec moved(t(), non_neg_integer() | nil, motion() | nil) :: {t(), [action()]}
  def moved(%__MODULE__{} = caster, guid \\ nil, motion \\ nil) do
    {cancelled, kept} =
      caster.pending
      |> Enum.map(fn {id, cast} ->
        if interrupted_by_movement?(cast), do: grace_moved(id, cast, motion), else: {:keep, id, cast}
      end)
      |> Enum.split_with(&(elem(&1, 0) == :cancel))

    cancelled = for {_, id, cast} <- cancelled, do: {id, cast}
    kept = for {_, id, cast} <- kept, do: {id, cast}

    for {id, cast} <- cancelled,
        do: log_ended(guid, id, cast, "the caster moved and the spell is interrupted by movement (propertyFlags 0x40)")

    actions =
      Enum.map(cancelled, fn {id, _cast} -> interrupted(id, @cast_result_caster_movement) end)

    release_parents(%{caster | pending: Map.new(kept)}, Enum.map(cancelled, &elem(&1, 1)), actions)
  end

  # Which pending casts movement interrupts: those whose spell has propertyFlags 0x40
  # ("Stationary"), a single cast only while it is still in its cast time (the wait for an
  # instant's effect delay is not a cast bar). A unit's activate spell (its cast time may be
  # the unit's) reads the spell's flag: the client's per-unit record (0x140561040) has the
  # cast time, text, ranges and visual group, no movement rule. A ClientSideInteraction
  # window still open waits for the client's answer, which fails it when the player strays.
  defp interrupted_by_movement?(cast) do
    cond do
      Map.get(cast, :csi) == :waiting -> false
      not CastMethod.moving_interrupted?(cast.spell4) -> false
      Map.get(cast, :kind, :single) == :single -> cast.spell4.cast_time > 0
      true -> true
    end
  end

  # A Stationary cast pressed while running goes off (bez-vzd, the owner's call): movement
  # in the first `stationary_grace_ms` of the cast doesn't cancel it (the run the player was
  # in and its stopping), nor does drift that keeps the caster within `stationary_drift_m`
  # (horizontally) of where it stood when the grace ended. Without `motion` (no clock or
  # positions) any movement cancels, as before.
  defp grace_moved(id, cast, nil), do: {:cancel, id, cast}

  defp grace_moved(id, cast, {now, from, to}) do
    if now - Map.get(cast, :started_at, now) < stationary_grace_ms() do
      {:keep, id, cast}
    else
      # Positions are known per movement packet: where the caster stood until this one is
      # where it stood when the grace ended, the first time a packet arrives past it.
      anchor = Map.get(cast, :stood_at) || from

      if horizontal_distance(anchor, to) <= stationary_drift_m(),
        do: {:keep, id, Map.put(cast, :stood_at, anchor)},
        else: {:cancel, id, cast}
    end
  end

  defp horizontal_distance({x1, _, z1}, {x2, _, z2}), do: :math.sqrt((x2 - x1) ** 2 + (z2 - z1) ** 2)

  @stationary_grace_ms 1_000
  @stationary_drift_m 1.0

  @doc "Ms after a Stationary (0x40) cast starts during which movement doesn't cancel it."
  @spec stationary_grace_ms() :: non_neg_integer()
  def stationary_grace_ms,
    do: Application.get_env(:bezgelor_world, :stationary_cast_grace_ms, @stationary_grace_ms)

  @doc "Horizontal metres a Stationary (0x40) cast's caster may drift after the grace."
  @spec stationary_drift_m() :: number()
  def stationary_drift_m,
    do: Application.get_env(:bezgelor_world, :stationary_cast_drift_m, @stationary_drift_m)

  # Casts that were cancelled no longer keep the casts that proxied them.
  defp release_parents(caster, casts, actions) do
    Enum.reduce(casts, {caster, actions}, fn cast, {caster, acc} ->
      {caster, release} = release_child(caster, Map.get(cast, :parent_cast_id))
      {caster, acc ++ release ++ field_unit_gone(cast)}
    end)
  end

  @doc """
  The player cancelled a cast (ClientSpellStopCast): NexusForever
  `UnitEntity.CancelSpellCast` cancels it with SpellCancelled. Casts that already
  executed (or don't exist) are ignored.
  """
  @spec stop(t(), non_neg_integer(), non_neg_integer() | nil) :: {t(), [action()]}
  def stop(%__MODULE__{} = caster, cast_id, guid \\ nil) do
    case Map.pop(caster.pending, cast_id) do
      {nil, _} ->
        {caster, []}

      {cast, pending} ->
        log_ended(guid, cast_id, cast, "the client cancelled it (ClientSpellStopCast)")
        release_parents(%{caster | pending: pending}, [cast], [interrupted(cast_id, @cast_result_spell_cancelled)])
    end
  end

  @doc """
  An interrupting crowd control landed on the caster: every pending cast is
  cancelled with `cast_result` (CCInterrupt) and ServerSpellInterrupted1.
  """
  @spec interrupt(t(), non_neg_integer(), non_neg_integer() | nil) :: {t(), [action()]}
  def interrupt(%__MODULE__{pending: pending} = caster, cast_result, guid \\ nil) do
    why = "interrupted (CastResult 0x#{Integer.to_string(cast_result, 16)})"
    for {id, cast} <- pending, do: log_ended(guid, id, cast, why)

    actions = Enum.map(pending, fn {id, _cast} -> interrupted(id, cast_result) end)
    release_parents(%{caster | pending: %{}}, Map.values(pending), actions)
  end

  @doc """
  An interrupting crowd control landed on a creature: the casts it has under way (a cast
  bar or a channel, `CastMethod.duration/1` above 0) are interrupted as by `interrupt/3`;
  instant casts that only wait for their execution go on, since there is nothing left to
  interrupt. Returns the casts stopped (`%{cast_id => cast}`) as well.

  That keeps the Moment of Opportunity an interrupt starts (an instant self cast, executed
  a moment later) from being cancelled by the next interrupting effect of the same
  execution: a unit inside two hit areas of a spell is hit twice (`select_targets/4`), so
  the Medic's Paralytic Surge stunned the second NPE Sim-Turret twice and the second stun
  dropped its Moment of Opportunity (bug report 54).
  """
  @spec interrupt_under_way(t(), non_neg_integer(), non_neg_integer() | nil) :: {t(), [action()], map()}
  def interrupt_under_way(%__MODULE__{pending: pending} = caster, cast_result, guid \\ nil) do
    {stopped, kept} = Map.split_with(pending, fn {_id, cast} -> CastMethod.duration(cast.spell4) > 0 end)
    {caster, actions} = interrupt(%{caster | pending: stopped}, cast_result, guid)
    {%{caster | pending: Map.merge(caster.pending, kept)}, actions, stopped}
  end

  @doc "Is anything being cast?"
  @spec casting?(t()) :: boolean()
  def casting?(%__MODULE__{pending: pending}), do: map_size(pending) > 0

  # NexusForever Spell.CheckCast (cooldown and global cooldown parts), plus the
  # caster's vital requirements (Spell4 casterInnateRequirement, which
  # NexusForever doesn't check). Vitals come before the global cooldown so a
  # cast that can't be afforded isn't queued.
  #
  # Also: ability charges (NexusForever CheckCast: SpellNoCharges) and the
  # innate costs (affordable when the cast starts; spent when it executes).
  defp check_cast(caster, spell4, request, unit, now) do
    requirements = Map.get(spell4, :caster_innate_requirements, [])

    with false <- active?(Map.get(caster.cooldowns, spell4.id), now),
         true <- Charges.available?(caster.charges, spell4) || :no_charges,
         :ok <- Vital.check_requirements(unit, requirements),
         :ok <- Vital.check_costs(unit, Vital.scale_costs(Vital.costs(spell4), unit)) do
      check_global_cooldown(caster, spell4, request, now)
    else
      true -> {:error, @cast_result_spell_cooldown, spell4.id}
      :no_charges -> {:error, @cast_result_spell_no_charges, spell4.id}
      {:error, vital} -> {:error, Vital.cast_result(vital, Map.get(unit, :class)), spell4.id}
    end
  end

  # A player-started cast of an ability with charges uses one.
  defp use_charge(caster, spell4, request) do
    if user_initiated?(request) do
      {charges, actions} = Charges.use(caster.charges, spell4)
      {%{caster | charges: charges}, actions}
    else
      {caster, []}
    end
  end

  # A global cooldown block reports its channel (the cast is queued on it).
  # Unlike NexusForever, casts proxied by another spell aren't blocked: the
  # global cooldown belongs to the cast the player started (the Warrior
  # auto-attack, paced by its own channel, proxies Relentless Strikes, which is
  # paced by the abilities' channel).
  defp check_global_cooldown(caster, spell4, request, now) do
    channel = blocking_channel(spell4)

    if user_initiated?(request) and not ignores_global_cooldown?(request) and channel != nil and
         active?(Map.get(caster.global_cooldowns, channel), now),
       do: {:error, @cast_result_spell_global_cooldown, channel},
       else: :ok
  end

  # GlobalCooldownEnum ("this isn't entirely correct, research
  # GlobalCooldownEnum", NexusForever, which only applies enum 0). Read from
  # the tables: 0 is the abilities' shared global cooldown; 2 is a channel of
  # its own, used by every class's auto-attack (spell4IdAttackPrimary00, e.g.
  # Sword Strike 55543 with a 1000 ms "global" cooldown: the unarmed punch
  # it replaces is literally "Punch - 1 Sec GCD", enum 0) and by quest items
  # and portals. Its own channel paces the auto-attack, which the client
  # resends about every 380 ms while the button is held, without blocking
  # abilities. Enums 1 and 3 aren't blocked (NexusForever).
  @gcd_abilities 0
  @gcd_own 2

  defp blocking_channel(%{global_cooldown_enum: @gcd_own}), do: @gcd_own
  defp blocking_channel(%{global_cooldown_enum: @gcd_abilities}), do: @gcd_abilities
  defp blocking_channel(_spell4), do: nil

  # The channel a cast's global cooldown starts on.
  defp starting_channel(%{global_cooldown_enum: @gcd_own}), do: @gcd_own
  defp starting_channel(_spell4), do: @gcd_abilities

  defp start(caster, spell4, request, unit, now, cast_id) do
    spell4 = with_activate_cast_time(spell4, request)

    global_cooldown =
      case user_initiated?(request) && not ignores_global_cooldown?(request) &&
             Store.get_spell_cooldown_time(spell4.global_cooldown_id) do
        ms when is_integer(ms) and ms > 0 -> ms
        _ -> 0
      end

    schedule = CastMethod.schedule(spell4, spell4.cast_time + effect_delay(spell4))
    csi? = CastMethod.of(spell4) == @client_side_interaction

    # NexusForever Spell.Cast: a non-player caster's telegraphs are placed when
    # the cast starts ("non-player entities will be stood still to cast") and
    # shown with ServerSpellStart, so players see where a boss ability will land
    # and can leave it; execution hits whoever is inside them then. Players'
    # telegraphs are placed at execution.
    start_telegraphs =
      if Map.get(unit, :type) == :creature, do: telegraphs(spell4, unit, Map.get(request, :target_position)), else: []

    ground = ground_position(spell4, request, unit)
    {request, field, own_field?} = field_unit(spell4, request, ground, unit)

    cast = %{
      spell4: spell4,
      client_cast_id: Map.get(request, :client_cast_id, 0),
      target_id: Map.get(request, :target_id, 0),
      # The point a ground-targeted cast is aimed at (`ground_position/3`), or nil.
      ground_position: ground,
      # Its invisible unit at the point (Spell.FieldUnit), and whether this cast placed it.
      field_unit: field,
      owns_field_unit: own_field?,
      root_spell4_id: Map.get(request, :root_spell4_id, 0),
      # SpellParameters.TaxiNode (Rapid Transport), for the RapidTransport effect.
      taxi_node: Map.get(request, :taxi_node),
      started_at: now,
      # Executions (CastMethod.schedule/2) and the innate costs each pays.
      kind: schedule.kind,
      steps: schedule.steps,
      step: 0,
      costs: Vital.scale_costs(Vital.costs(spell4), unit),
      telegraphs: if(start_telegraphs == [], do: nil, else: start_telegraphs),
      # ClientSideInteraction casts (castMethod 5): waiting for the client's answer
      # until `csi_deadline` (the client's start answer moves it).
      csi: if(csi?, do: :waiting),
      csi_deadline: if(csi?, do: now + @csi_open_limit_ms),
      # The unit a ClientActivateUnitCast named: the activation counts when this cast succeeds.
      activate_unit: Map.get(request, :activate_unit),
      # The cast that started the chain of casts this one proxies from (one credit per unit per chain).
      activate_root: Map.get(request, :activate_root),
      # An item use (BezgelorWorld.ItemUse): the item is used up when the cast executes.
      item_use: Map.get(request, :item_use),
      # The single cast that proxied this one (its ServerSpellFinish waits for this cast).
      parent_cast_id: Map.get(request, :parent_cast_id),
      # The unit the cast comes from when that is not the caster (`%{guid, position}`): the trap
      # that set it off (Zone.Traps). A Tether it lands is anchored there (Spell.Tether).
      origin_unit: Map.get(request, :origin_unit)
    }

    channel = starting_channel(spell4)

    global_cooldowns =
      if global_cooldown > 0,
        do:
          Map.put(
            caster.global_cooldowns,
            channel,
            later(Map.get(caster.global_cooldowns, channel), now + global_cooldown)
          ),
        else: caster.global_cooldowns

    caster = %{
      caster
      | global_cooldowns: global_cooldowns,
        pending: Map.put(caster.pending, cast_id, cast)
    }

    start_packet =
      encode(%ServerSpellStart{
        server_unique_id: cast_id,
        spell4_id: spell4.id,
        root_spell4_id: Map.get(request, :root_spell4_id, 0),
        parent_spell4_id: Map.get(request, :parent_spell4_id, 0),
        caster_id: unit.guid,
        # NexusForever sends the caster as primary target for player casts; a
        # creature's attack names its victim (the client animates it at them).
        primary_target_id: primary_target(unit, request),
        field_position: ground || unit.position,
        yaw: yaw(unit),
        initial_positions: [initial_position(unit)],
        telegraph_positions: Enum.map(start_telegraphs, &telegraph_position(&1, unit)),
        user_initiated_spell_cast: user_initiated?(request),
        use_creature_overrides: activation?(request)
      })

    # A stealthed caster's cast may break its stealth (the zone checks
    # Spell4.spellCastStealthChange): `{:cast_started, guid, spell4_id, user_initiated}`.
    started =
      if Map.get(unit, :stealthed?, false),
        do: [{:cast_started, unit.guid, spell4.id, user_initiated?(request)}],
        else: []

    # A unit's activate spell from ClientActivateUnitCast: the client built its own object for
    # it as for a pressed ability (0x14039c430 casts through the press path 0x1403988d0, which
    # keeps the object pending, and sends that object's id), with the unit's overrides and the
    # unit as its primary target. ServerSpellConfirmCast binds and starts that object, so the
    # player plays the unit's activate animation. A ClientSideInteraction keeps
    # ServerSpellStart, which opens its window (`Zone.ClientSideInteractions`).
    request =
      if activation?(request) and Map.get(request, :client_cast_id, 0) > 0 and not csi?,
        do: Map.put(request, :confirm_cast, true),
        else: request

    start_request = Map.put(request, :field_position, ground || unit.position)

    # The field unit is created first: the client looks the primary target up as the start arrives.
    spawn = if own_field?, do: [{:spawn_field_unit, field}], else: []

    # A creature's telegraphed cast: it turns to the facing its telegraphs were placed with, and
    # holds it until the cast is done (`Zone.CreatureCombat.hold_facing/2`). The client draws a
    # caster-placed row (TelegraphDamage targetTypeFlags 0x1) on the caster each frame along its
    # current heading (0x140546e60 -> 0x14054b1b0 -> 0x1405b42d0), so the turn goes out first and
    # holds; without it the client drew it along whatever way it saw the creature face, while the
    # hit was tested along the yaw sent. A turret is not turned: the client aims it itself
    # (`Zone.CreatureCombat` `unturned/2`).
    hold = if start_telegraphs != [], do: [{:hold_facing, yaw(unit)}], else: []
    if start_telegraphs != [], do: log_telegraph_start(unit, cast_id, spell4, request, start_telegraphs)

    {caster,
     hold ++
       spawn ++
       start_packets(start_request, cast_id, unit, start_telegraphs, start_packet) ++
       started ++ [{:schedule, if(csi?, do: @csi_open_limit_ms, else: hd(schedule.steps).at), cast_id}]}
  end

  # A ground-targeted cast the player placed (`ground_position/3` took the client's point) whose
  # spell names a positional unit gets its own field unit at the point, as its primary target
  # (Spell.FieldUnit). A cast it proxies at that unit carries the unit on (`with_ground_position/3`).
  defp field_unit(_spell4, %{field_unit: %{guid: _} = field} = request, _ground, _unit),
    do: {request, field, false}

  defp field_unit(spell4, request, {_, _, _} = ground, unit) do
    with true <- user_initiated?(request),
         %{} = field <- FieldUnit.new(spell4, ground, unit) do
      {Map.merge(request, %{target_id: field.guid, field_unit: field}), field, true}
    else
      _ -> {request, nil, false}
    end
  end

  defp field_unit(_spell4, request, _ground, _unit), do: {request, nil, false}

  # Spell4TargetMechanics targetType 4: the player places the spell on the ground and the client
  # sends that point (ClientMoveToCast for an ability, ClientCastObjectiveAbility for a quest
  # ability). The client draws such a spell's target-placed telegraphs (TelegraphDamage
  # targetTypeFlags 0x2) at the cast's field position, ServerSpellStart's FieldPosition or
  # ServerSpellConfirmCast's Position (spell +0x160; 0x140541130 -> 0x140543630 in mode 1 keeps
  # +0x160 as the shape's position for targetType 4). See
  # docs/research/2026-10-21-ground-targeted-casts.md.
  @target_type_ground 4

  # A ground point beyond the spell's range by more than this is pulled back onto that circle
  # (designed: the client checks the range itself; this only bounds a point sent from afar).
  @ground_reach_margin 5.0

  # The point a cast is aimed at on the ground: a user-initiated cast's client-given point when its
  # spell is ground-targeted (pulled back within reach), and the point a ground cast passed to the
  # casts it proxies at its caster. nil for every other cast (the caster's position stands).
  defp ground_position(spell4, %{ground_position: {_, _, _} = point} = request, unit) do
    cond do
      not user_initiated?(request) -> point
      Store.spell4_target_type(spell4) == @target_type_ground -> within_reach(point, unit, spell4)
      true -> nil
    end
  end

  defp ground_position(_spell4, _request, _unit), do: nil

  defp within_reach({x, y, z} = point, %{position: {cx, _cy, cz}}, spell4) do
    range = Map.get(spell4, :max_range) || 0.0
    reach = range + @ground_reach_margin
    distance = :math.sqrt((x - cx) ** 2 + (z - cz) ** 2)

    if range > 0 and distance > reach,
      do: {cx + (x - cx) * reach / distance, y / 1, cz + (z - cz) * reach / distance},
      else: point
  end

  defp within_reach(point, _unit, _spell4), do: point

  # The player's own client made a spell object when it sent the cast (#393): it gets
  # ServerSpellConfirmCast, which binds that object to the cast id and starts it, and
  # everyone else ServerSpellStart. Answering it with ServerSpellStart too (NexusForever)
  # gives the client a second object for the cast and leaves its own one in its pending
  # list for the session (WildStar64.exe 0x1405a4e60 / 0x14055de80 against 0x1405a51a0).
  defp start_packets(%{confirm_cast: true} = request, cast_id, unit, start_telegraphs, start_packet) do
    confirm =
      encode(%ServerSpellConfirmCast{
        client_spell_cast_unique_id: request.client_cast_id,
        server_unique_id: cast_id,
        primary_target_id: primary_target(unit, request),
        position: Map.get(request, :field_position, unit.position),
        yaw: yaw(unit),
        initial_positions: [initial_position(unit)],
        telegraph_positions: Enum.map(start_telegraphs, &telegraph_position(&1, unit))
      })

    [{:to_caster, :server_spell_confirm_cast, confirm}, {:to_others, :server_spell_start, start_packet}]
  end

  defp start_packets(_request, _cast_id, _unit, _start_telegraphs, start_packet),
    do: [{:to_all, :server_spell_start, start_packet}]

  # A cast the player's client predicted, as the server casts it: from a ClientCastSpell
  # with a client cast id (the handler sets `confirm_cast`), user-initiated, and the very
  # spell pressed or its class mechanic's alternate (a Spell Surge press casts the surged
  # spell, but the client's object is still the one it made for the press). A threshold
  # tap, a ChargeRelease stage or a proxy is another spell than that one: those get
  # ServerSpellStart, as before. A ClientCastObjectiveAbility names its spell by id (`spell4_id`)
  # and its handler sets `confirm_cast` too: the client made the same object for that press
  # (0x14039b7a5 calls 0x1403988d0).
  defp confirm_cast?(request, pressed, spell4) do
    Map.get(request, :confirm_cast, false) == true and Map.get(request, :client_cast_id, 0) > 0 and
      user_initiated?(request) and
      (pressed.id == spell4.id or spell4.id == mechanic_alternate_id(pressed))
  end

  # Spell4.spell4IdMechanicAlternateSpell: the spell a class mechanic (Spell
  # Surge) turns a press into.
  defp mechanic_alternate_id(spell4) do
    case Map.get(Store.get_spell4_aura(spell4.id), :spell4IdMechanicAlternateSpell) do
      id when is_integer(id) and id > 0 -> id
      _ -> nil
    end
  end

  # Spell4Effects delayTime: the effects land that long after the cast goes off
  # (Kick 166 ms, Relentless Strikes' strike 266 ms), when the animation's blow
  # connects. NexusForever ignores it, so damage showed at the start of the
  # swing (2026-10-10 client test). Execution, and with it ServerSpellGo and
  # the effects, waits for the earliest effect's delay; effects with later
  # delays aren't staggered further.
  defp effect_delay(spell4) do
    spell4.id
    |> Store.get_spell4_effects()
    |> Enum.map(&(Map.get(&1, :delayTime) || 0))
    |> Enum.min(fn -> 0 end)
  end

  # A ground cast's field unit (Spell.FieldUnit): the client sends its missiles there (0x140545760)
  # and takes the target-placed telegraphs' rotation from it.
  defp primary_target(_unit, %{field_unit: %{guid: guid}, target_id: guid}), do: guid

  defp primary_target(%{type: :creature}, %{target_id: target}) when is_integer(target) and target > 0,
    do: target

  # A unit's activate spell names the unit: the client looks up the unit's overrides (its
  # activate cast time, text and visual group) by the primary target (0x14053d1f0).
  defp primary_target(_unit, %{activate_unit: unit_id}) when is_integer(unit_id) and unit_id > 0,
    do: unit_id

  # A cast the server makes at a unit other than the caster (a proxy row's spell cast at each unit
  # the proxy hit, a periodic proxy's tick on its holder) names that unit as its primary target. The
  # client sends a spell's missiles of `originUnitEnum` 0 and `targetFlags` 0x2 from the caster to
  # the primary target (0x140545760): with the caster named, Mending Probes' HoT (41334, missile
  # 5333, a revolver) flew from the Medic to the Medic on every ally's cast, so the probes only
  # circled the Medic. docs/research/2026-10-23-mending-probes.md.
  defp primary_target(%{guid: guid}, %{user_initiated: false, target_id: target})
       when is_integer(target) and target > 0 and target != guid,
       do: target

  defp primary_target(unit, _request), do: unit.guid

  # The class mechanic's alternate spell (Spell4.spell4IdMechanicAlternateSpell):
  # a Spellslinger under Spell Surge (a spell of spell group 615, its buff)
  # casts the surged version of an ability it presses (Quick Draw 43468 ->
  # 76002), whose innate cost is the 25 Spell Power (vital 19, Spell Surge).
  @spell_surge_group 615

  defp mechanic_alternate(spell4, unit, %{spell4_base_id: _} = request) do
    with true <- user_initiated?(request),
         alt when is_integer(alt) and alt > 0 <- mechanic_alternate_id(spell4),
         true <- Enum.any?(Map.get(unit, :auras, []), &(@spell_surge_group in Store.get_spell4_groups(&1))),
         {:ok, surged} <- Store.get(:spells, alt) do
      {:ok, surged}
    else
      _ -> {:ok, spell4}
    end
  end

  defp mechanic_alternate(spell4, _unit, _request), do: {:ok, spell4}

  defp fetch_spell4(%{spell4_id: id}, _tier), do: Store.get(:spells, id)
  defp fetch_spell4(request, tier), do: Store.get_spell4_for_tier(request.spell4_base_id, tier)

  defp active?(until, now), do: is_integer(until) and until > now

  defp user_initiated?(request), do: Map.get(request, :user_initiated, true)

  # The cast of a unit's activate spell (ClientActivateUnitCast, a ClientSideInteraction's
  # follow-up): ServerSpellStart sets "use creature overrides".
  defp activation?(request), do: is_integer(Map.get(request, :activate_unit)) and request.activate_unit > 0

  # The unit's Creature2 activateSpellCastTime replaces the spell's cast time, as in the
  # client (`Zone.ClientSideInteractions.activate_cast_time/3`).
  defp with_activate_cast_time(spell4, %{activate_cast_time: ms}) when is_integer(ms) and ms > 0,
    do: %{spell4 | cast_time: ms}

  defp with_activate_cast_time(spell4, _request), do: spell4

  # A ChargeRelease stage's cast: its press had the global cooldown.
  defp ignores_global_cooldown?(request), do: Map.get(request, :ignore_global_cooldown, false)

  defp root_spell4_id(%{root_spell4_id: root}, _spell4) when is_integer(root) and root > 0,
    do: root

  defp root_spell4_id(_cast, spell4), do: spell4.id

  # -- targets and effects (NexusForever SelectTargets / ExecuteEffects) --------

  # Targets in selection order: %{flags, unit, effects: []}, and why the cast's primary target
  # was not hit (nil when it was, or there was none): `BezgelorWorld.Sight.reaches/4`.
  defp select_targets(cast, unit, telegraphs, world) do
    {primary, missed} =
      case cast do
        # A ground cast's field unit stands where it was placed (Spell.FieldUnit).
        %{field_unit: %{guid: id} = field, target_id: id} ->
          {[target(@target_primary, FieldUnit.unit(field))], nil}

        _ ->
          with id when is_integer(id) and id != 0 <- cast.target_id,
               false <- id == unit.guid,
               lookup when is_function(lookup, 1) <- Map.get(world, :unit),
               %{} = target <- lookup.(id) do
            case primary_reach(cast, unit, target, world) do
              :ok -> {[target(@target_primary, target)], nil}
              why -> {[], why}
            end
          else
            _ -> {[], nil}
          end
      end

    # A spell often has several Spell4Telegraph rows: hit areas and decals for the client to draw.
    # Rows with TelegraphDamageFlags 0x40 are never drawn by the client; when an execution has any,
    # they are its hit areas and the rest are decals (Telekinetic Strike: one hidden row, two decals,
    # one hit). Without one, every row is a hit area, and rows of identical geometry are one target
    # (a stop-gap: two preview decals, a placement reticle and its decal). See
    # BezgelorWorld.Spell.TelegraphRows and docs/research/2026-10-13-telegraph-rows.md.
    hit_areas = TelegraphRows.hit_areas(telegraphs)

    telegraphed =
      for t <- hit_areas,
          candidate <- units_near(world, t.position, Telegraph.search_radius(t) + @search_margin),
          candidate.guid != unit.guid,
          not FieldUnit.field_unit?(candidate),
          Telegraph.inside?(t, candidate.position, Map.get(candidate, :hit_radius, 1.0)),
          do: {t, candidate.guid, target(@target_telegraph, candidate)}

    # A unit inside two different hit areas is selected twice, as in NexusForever.
    telegraphed =
      if TelegraphRows.merge_identical?(hit_areas),
        do: Enum.uniq_by(telegraphed, fn {t, guid, _target} -> {TelegraphRows.geometry_key(t), guid} end),
        else: telegraphed

    telegraphed = Enum.map(telegraphed, fn {_t, _guid, target} -> target end)

    # An area spell takes at most its AoE target count of the units in its hit areas (Mending
    # Probes: "yourself and 4 allies"), the ones it is for, by its selection rule (Spell.AoeTargets).
    taken =
      cast
      |> AoeTargets.limit(unit, Enum.map(telegraphed, & &1.unit), &can_damage?/2)
      |> MapSet.new(& &1.guid)

    telegraphed = Enum.filter(telegraphed, &MapSet.member?(taken, &1.unit.guid))

    # A cast placed at a point with no telegraph takes its "telegraph" targets by the spell's AoE
    # target constraints round the point (Spell.AoeTargets).
    telegraphed =
      if telegraphs == [],
        do:
          Enum.map(
            AoeTargets.select(cast, unit, world, &can_damage?/2),
            &target(@target_telegraph, &1)
          ),
        else: telegraphed

    # A creature's spell with no telegraph at all whose effects aim at
    # "telegraph" targets (the Bruiser Bot's Crush: a channel proxying its hit,
    # targetFlags 4, no Spell4Telegraph row) hits its primary target: with no
    # shape there is nothing else it could mean. Designed (NexusForever would
    # hit nothing); players' spells keep the strict reading.
    primary =
      if telegraphs == [] and Map.get(unit, :type) == :creature,
        do: Enum.map(primary, &%{&1 | flags: Bitwise.bor(@target_primary, @target_telegraph)}),
        else: primary

    # Spells for "yourself or an ally" (Spell4TargetMechanic 4: Mind Over Body,
    # Phantasmal Armor) land on the caster unless an ally is targeted.
    {caster_flags, primary} =
      if self_or_ally?(cast.spell4) and
           not Enum.any?(primary, &SupportEffects.healable?(&1.unit, unit)),
         do: {Bitwise.bor(@target_caster, @target_primary), []},
         else: {@target_caster, primary}

    # A cast that names its own caster as the primary target (a pad's boost cast
    # on the rider, a self-buff the client aimed at itself): the caster is also
    # the primary target, so effect rows aimed at the primary target (the pad
    # boosts' UnitPropertyModifier with targetFlags 2) land on it. Without the
    # flag those rows had no target and were dropped. The flag only selects
    # rows: the client names its own guid on nearly every press (a Discharge
    # at a mob too), so it must not reach the wire, where 0x4 plays the
    # spell's hit reactions on the caster (`target_info_flags/3`).
    caster_target =
      if Map.get(cast, :target_id) == unit.guid and Bitwise.band(caster_flags, @target_primary) == 0,
        do: Map.put(target(Bitwise.bor(caster_flags, @target_primary), unit), :self_named, true),
        else: target(caster_flags, unit)

    {[caster_target | primary] ++ telegraphed, missed}
  end

  # A hostile primary target between a player and a creature, either way, is hit only within
  # the spell's reach, in the player's view of the creature and in line of sight (BezgelorWorld.Sight):
  # a creature does not hit a player who can't see it, and a player's cast doesn't land on a
  # creature out of its range. Checked at each execution; a hit the client times (a missile, a
  # swing) checks the line again when it lands (`on_impact/6`). Other pairs (allies, pets,
  # players in a duel) are as before. `:ok`, or why not.
  defp primary_reach(cast, unit, target, world) do
    with true <- player_creature_pair?(unit, target),
         why when why != :ok <- BezgelorWorld.Sight.reaches(unit, target, cast.spell4, Map.get(world, :world_id)),
         true <- can_damage?(target, unit) do
      Logger.debug(
        "[Spell] #{unit.type} #{unit.guid} spell4 #{cast.spell4.id}: primary target #{target.guid} not hit (#{inspect(why)})"
      )

      why
    else
      _ -> :ok
    end
  end

  # A player and a creature, either way round.
  defp player_creature_pair?(unit, target),
    do: {Map.get(unit, :type), Map.get(target, :type)} in [{:creature, :player}, {:player, :creature}]

  @doc """
  Is target `t` (`%{flags, unit}`) of a cast by `caster_unit` a targeted hit, one that lands only
  in line of sight (`BezgelorWorld.Sight`): the cast's primary target, a player and a creature
  hostile to each other? A telegraph's targets are not.
  """
  @spec targeted_hit?(map(), map()) :: boolean()
  def targeted_hit?(%{flags: flags, unit: target}, caster_unit),
    do:
      Bitwise.band(flags, @target_primary) != 0 and target.guid != caster_unit.guid and
        player_creature_pair?(caster_unit, target) and can_damage?(target, caster_unit)

  # A player whose targeted hit the terrain kept from its target is told so: Caster_Needs_LoS,
  # which the client shows as "Your target must be within line of sight". No client cast id:
  # the cast was confirmed already, and an id would drop the pending cast it names
  # (0x1405a5010). A creature's caster has no one to tell.
  defp out_of_sight(:no_line_of_sight, unit, spell4_id), do: line_of_sight_result(unit, spell4_id)
  defp out_of_sight(_why, _unit, _spell4_id), do: []

  defp line_of_sight_result(%{type: :player}, spell4_id),
    do: [cast_result(0, spell4_id, @cast_result_caster_needs_los)]

  defp line_of_sight_result(_unit, _spell4_id), do: []

  @target_mechanic_self_or_ally 4

  defp self_or_ally?(%{base_spell_id: base}) do
    case Store.get_spell4_base(base) do
      {:ok, entry} -> Map.get(entry, :spell4TargetMechanicId) == @target_mechanic_self_or_ally
      :error -> false
    end
  end

  defp self_or_ally?(_spell4), do: false

  defp target(flags, unit), do: %{flags: flags, unit: unit, effects: []}

  defp units_near(world, position, radius) do
    case Map.get(world, :units_near) do
      fun when is_function(fun, 2) -> fun.(position, radius)
      _ -> []
    end
  end

  # A player's cast that selected no target for one of its damage or heal effects: the debug log
  # then says the spell4 id and how many targets each effect of that execution selected (0
  # included), which tells a cast that went off at nothing from one whose damage was dropped
  # later.
  defp log_zero_targets(spell4, unit, targets, phase, emm, {telegraphs, world}) do
    if Map.get(unit, :type) == :player and Logger.compare_levels(Logger.level(), :debug) != :gt do
      counts =
        spell4.id
        |> Store.get_spell4_effects()
        |> Enum.filter(&(CastMethod.in_phase?(&1, phase) and Vital.emm_applies?(&1, emm)))
        |> Enum.map(fn effect ->
          selected =
            Enum.count(targets, &(Bitwise.band(&1.flags, Map.get(effect, :targetFlags, 0)) != 0))

          {effect, selected}
        end)

      if Enum.any?(counts, fn {effect, selected} ->
           selected == 0 and Map.get(effect, :effectType) in [@effect_damage, @effect_heal]
         end) do
        per_effect =
          Enum.map_join(counts, ", ", fn {effect, selected} ->
            "#{Map.get(effect, :id, 0)}:#{Map.get(effect, :effectType, 0)}:#{selected}"
          end)

        Logger.debug(
          "[Spell] spell4 #{spell4.id} selected no target for a damage or heal effect " <>
            "(effect:id:type:targets #{per_effect}); #{aim_note(unit, telegraphs, world)}"
        )
      end
    end
  end

  # Where the caster stood and faced, and the nearest unit it could have hurt within
  # the search radius of the execution's shapes, with its distance and its angle off
  # the caster's facing (bez-vnq: a cone that missed because the server's yaw was stale).
  defp aim_note(unit, telegraphs, world) do
    {x, y, z} = unit.position
    yaw = yaw(unit)
    radius = Enum.reduce(telegraphs, 0.0, &max(&2, Telegraph.search_radius(&1))) + @search_margin

    nearest =
      world
      |> units_near(unit.position, radius)
      |> Enum.filter(&(&1.guid != unit.guid and can_damage?(&1, unit)))
      |> Enum.min_by(&Telegraph.distance(unit.position, &1.position), fn -> nil end)

    where = "caster at (#{fmt(x)}, #{fmt(y)}, #{fmt(z)}) yaw #{fmt(yaw)}"

    case nearest do
      nil ->
        where <> ", no hostile unit within #{fmt(radius)} m"

      target ->
        off = Telegraph.angle_to(unit.position, target.position) - yaw
        degrees = :math.atan2(:math.sin(off), :math.cos(off)) * 180 / :math.pi()

        where <>
          ", nearest hostile #{target.guid} at #{fmt(Telegraph.distance(unit.position, target.position))} m, " <>
          "#{fmt(degrees)} deg off facing"
    end
  end

  defp fmt(n), do: :erlang.float_to_binary(n / 1, decimals: 1)

  # Run every effect row on its targets. Returns the targets with their effect
  # results, the actions (combat logs, damage) and the spells proxied to the caster.
  defp execute_effects(spell4, caster_unit, targets, world, params) do
    phase = Map.get(params, :phase, -1)
    emm = Map.get(params, :emm)

    spell4.id
    |> Store.get_spell4_effects()
    # A multiphase execution runs its phase's effects; an EMM spend picks
    # among the effects by how much it spent.
    |> Enum.filter(&(CastMethod.in_phase?(&1, phase) and Vital.emm_applies?(&1, emm)))
    |> Enum.reduce({targets, [], []}, &run_effect(&1, spell4, caster_unit, &2, world, params))
  end

  # Damage, DistanceDependentDamage and Transference: what a damage immunity (SpellEffectImmunity
  # dataBits00 8, "Immune to Damage") is shown for.
  @damage_types [@effect_damage, 0x0C, @effect_transference]

  @doc """
  Run one Spell4Effects row of `spell4` on the selected `targets` (as
  `execute/5` does for each row): the effect dispatch, without a zone.
  `acc` is `{targets, actions, proxies}`: the targets (`%{flags, unit,
  effects}`, the flags saying which of the row's targetFlags each matches),
  the actions so far and the proxied casts so far; returns it updated. A row
  no handler takes returns `acc` unchanged (the semantic registry's
  generalisation test, `test/semantics/generalisation_test.exs`, runs every
  row through this).
  """
  @spec run_effect(map(), map(), map(), {list(), list(), list()}, world(), map()) :: {list(), list(), list()}
  def run_effect(effect, spell4, caster_unit, {targets, actions, proxies} = acc, world \\ %{}, params \\ %{}) do
    flags = Map.get(effect, :targetFlags, 0)
    type = Map.get(effect, :effectType, 0)

    # SpellEffectImmunity (Spell.AuraEffects): a target immune to the row's effect type is
    # left out of it (its flags cleared for this row only); a damage row shows it immune.
    case for({t, i} <- Enum.with_index(targets), Bitwise.band(t.flags, flags) != 0, immune?(t.unit, type, caster_unit), do: i) do
      [] ->
        dispatch_effect(effect, spell4, caster_unit, acc, world, params)

      immune ->
        masked = Enum.reduce(immune, targets, fn i, ts -> List.update_at(ts, i, &%{&1 | flags: 0}) end)
        logs = if type in @damage_types, do: for(i <- immune, do: immune_log(caster_unit, Enum.at(targets, i).unit, spell4)), else: []

        {after_targets, actions, proxies} =
          dispatch_effect(effect, spell4, caster_unit, {masked, actions ++ logs, proxies}, world, params)

        restored =
          Enum.reduce(immune, after_targets, fn i, ts -> List.update_at(ts, i, &%{&1 | flags: Enum.at(targets, i).flags}) end)

        {restored, actions, proxies}
    end
  end

  # Immune to the effect type: an aura of SpellEffectImmunity on the unit (`:effect_immunities`,
  # Spell.Unit), against effects from anyone but the unit itself (designed: a boss's
  # "Immune to CCStates" does not stop its own Moment of Opportunity).
  defp immune?(unit, type, caster_unit),
    do: unit.guid != caster_unit.guid and MapSet.member?(Map.get(unit, :effect_immunities) || MapSet.new(), type)

  # CombatLogImmune: the client shows the hit as immune.
  defp immune_log(caster_unit, victim, spell4) do
    log =
      encode(%ServerCombatLog{
        entry:
          {:immune,
           %{
             cast_data: %{
               caster_id: caster_unit.guid,
               target_id: victim.guid,
               spell4_id: spell4.id,
               combat_result: @combat_result_avoid
             }
           }}
      })

    {:to_all, :server_combat_log, log}
  end

  defp dispatch_effect(effect, spell4, caster_unit, {targets, actions, proxies}, world, params) do
    random = Map.get(world, :random)
    calc_opts = if random, do: [random: random], else: []
    support_effects = SupportEffects.types()
    flags = Map.get(effect, :targetFlags, 0)
    type = Map.get(effect, :effectType, 0)
    EffectCoverage.record(effect)

      cond do
        type == @effect_support_stuck ->
          free? = Map.get(effect, :dataBits00, 0) != 0

          stuck =
            for %{unit: %{type: :player, guid: guid}} <- targets, do: {:support_stuck, guid, free?}

          {targets, actions ++ stuck, proxies}

        type in [@effect_teleport, @effect_rapid_transport, @effect_housing_teleport, @effect_housing_escape] ->
          effect_id = next_effect_id(world)

          targets
          |> Enum.with_index()
          |> Enum.reduce({targets, actions, proxies}, fn {t, index}, acc ->
            if Bitwise.band(t.flags, flags) != 0,
              do: apply_travel_effect(type, effect, effect_id, t, index, params, acc),
              else: acc
          end)

        type in [@effect_summon_mount, @effect_unlock_mount, @effect_give_schematic] ->
          effect_id = next_effect_id(world)

          targets
          |> Enum.with_index()
          |> Enum.reduce({targets, actions, proxies}, fn {t, index}, acc ->
            if Bitwise.band(t.flags, flags) != 0,
              do: apply_mount_effect(type, effect, effect_id, t, index, spell4, acc),
              else: acc
          end)

        # Lasting effects (auras) and the effects that act on them
        # (Spell.AuraEffects): crowd control, property modifiers, fluff, HoTs,
        # periodic proxies, procs, interrupt armor, stealth, dispels.
        AuraEffects.handles?(effect) and
            Prerequisite.met?(Map.get(effect, :prerequisiteIdCasterApply, 0), caster_unit) ->
          effect_id = next_effect_id(world)

          targets
          |> Enum.with_index()
          |> Enum.reduce({targets, actions, proxies}, fn {t, index}, acc ->
            if Bitwise.band(t.flags, flags) != 0,
              do: AuraEffects.apply(effect, effect_id, current_target(acc, index), index, spell4, caster_unit, acc),
              else: acc
          end)

        # Activate (NexusForever has no handler): the player's spell succeeded on a
        # unit, so the unit was used: `{:unit_activated, player, unit}` credits its
        # quest, path and activity objectives (Zone.Instance.unit_activated/3). Only a
        # player's cast on a creature counts; a creature's cast with the row does not.
        type == @effect_activate and Map.get(caster_unit, :type) == :player ->
          activations =
            for t <- targets,
                Bitwise.band(t.flags, flags) != 0 and Map.get(t.unit, :type) == :creature,
                do: {:unit_activated, caster_unit.guid, t.unit.guid}

          {targets, actions ++ activations, proxies}

        # SetBusy and DespawnUnit (NexusForever has no handler): the unit a creature spell lands on
        # is marked busy / leaves (Spell.UnitEffects has the evidence; Zone.Instance applies them).
        type in UnitEffects.types() ->
          {targets, actions ++ UnitEffects.actions(effect, targets), proxies}

        # SummonTrap (NexusForever has no handler): a trap unit where the row lands (Tether Mine at
        # its field unit) that casts its spell for the caster when a foe comes near (Spell.Traps).
        type == Traps.type() ->
          {targets, actions ++ Traps.actions(effect, targets, caster_unit, spell4), proxies}

        # SummonCreature (NexusForever has no handler): creatures put where the row lands, for the
        # caster, for the row's duration (Spell.Summons: Fear Fetish Mojo's Moodie Fear Fetish).
        type == Summons.type() ->
          {targets, actions ++ Summons.actions(effect, targets, caster_unit, spell4), proxies}

        # QuestAdvanceObjective (NexusForever has no handler): dataBits00 the Quest2 id,
        # dataBits01 the 0-based index of the objective in the quest, dataBits02 the amount, for
        # each player it hits (PlayerQuests.objective_advanced/4 has the evidence).
        type == @effect_quest_advance_objective and
            Prerequisite.met?(Map.get(effect, :prerequisiteIdCasterApply, 0), caster_unit) ->
          quest_id = Map.get(effect, :dataBits00, 0)
          index = Map.get(effect, :dataBits01, 0)
          amount = max(Map.get(effect, :dataBits02, 1), 1)

          advances =
            for t <- targets,
                Bitwise.band(t.flags, flags) != 0 and quest_id != 0 and
                  Prerequisite.met?(Map.get(effect, :prerequisiteIdTargetApply, 0), t.unit),
                do: {:quest_advance_step, t.unit.guid, quest_id, index, amount}

          {targets, actions ++ advances, proxies}

        # Resurrect: `{:resurrect_request, target, caster, fraction, spell4_id}`
        # for each player it hits (BezgelorWorld.Zone.DeathHooks.rez_request/5).
        type == @effect_resurrect ->
          fraction =
            case <<(Map.get(effect, :dataBits00, 0) || 0)::unsigned-32>> do
              <<f::float-32>> when f > 0 and f <= 1 -> f
              _ -> 0.25
            end

          requests =
            for t <- targets,
                Bitwise.band(t.flags, flags) != 0 and Map.get(t.unit, :type) == :player and t.unit.guid != caster_unit.guid,
                do: {:resurrect_request, t.unit.guid, caster_unit.guid, fraction, Map.get(spell4, :id, 0)}

          {targets, actions ++ requests, proxies}

        # TitleGrant (NexusForever HandleEffectTitleGrant): dataBits00 is the
        # CharacterTitle, granted to each player it hits.
        type == @effect_title_grant and
            Prerequisite.met?(Map.get(effect, :prerequisiteIdCasterApply, 0), caster_unit) ->
          title_id = Map.get(effect, :dataBits00, 0)

          grants =
            for t <- targets,
                Bitwise.band(t.flags, flags) != 0 and title_id != 0 and Map.get(t.unit, :type) == :player,
                do: {:title_grant, t.unit.guid, title_id}

          {targets, actions ++ grants, proxies}

        # Action set progress (BezgelorWorld.Zone.SpecHooks.grant/3), for each
        # player the effect hits.
        type in [@effect_unlock_action_bar, @effect_give_ability_points, @effect_unlock_inlaid_augment] and
            Prerequisite.met?(Map.get(effect, :prerequisiteIdCasterApply, 0), caster_unit) ->
          value = Map.get(effect, :dataBits00, 0)

          grant =
            case type do
              @effect_unlock_action_bar -> {:unlock_spec, value}
              @effect_give_ability_points -> {:tier_points, value}
              @effect_unlock_inlaid_augment -> {:unlock_amp, value}
            end

          grants =
            for t <- targets,
                Bitwise.band(t.flags, flags) != 0 and Map.get(t.unit, :type) == :player,
                do: {:spec_grant, t.unit.guid, grant}

          {targets, actions ++ grants, proxies}
        # LearnDyeColor, UnlockPetFlair, UnlockVanityPet and SummonVanityPet
        # (NexusForever SpellEffectHandler): dataBits00 is the GenericUnlockEntry,
        # PetFlair, Spell4 (the pet's spell) or Creature2 respectively, applied to
        # each player the effect hits (`{:appearance_effect, guid, kind, id}`).
        is_map_key(@appearance_effects, type) ->
          kind = Map.fetch!(@appearance_effects, type)
          id = Map.get(effect, :dataBits00, 0)

          hits =
            for t <- targets,
                Bitwise.band(t.flags, flags) != 0 and id != 0 and Map.get(t.unit, :type) == :player,
                do: {:appearance_effect, t.unit.guid, kind, id}

          {targets, actions ++ hits, proxies}

        # Effects gated on the caster (e.g. the Warrior auto-attack's proxies)
        # only run when it meets their prerequisite.
        type in [@effect_vital_modifier, @effect_damage, @effect_proxy, @effect_transference] and
            Prerequisite.met?(Map.get(effect, :prerequisiteIdCasterApply, 0), caster_unit) ->
          effect_id = next_effect_id(world)
          timing = HitTiming.timing(effect, spell4, caster_unit)

          targets
          |> Enum.with_index()
          |> Enum.reduce({targets, actions, proxies}, fn {t, index}, acc ->
            if Bitwise.band(t.flags, flags) != 0,
              do:
                on_impact(
                  acc,
                  apply_effect(
                    type,
                    effect,
                    effect_id,
                    t,
                    index,
                    spell4,
                    caster_unit,
                    calc_opts,
                    acc
                  ),
                  timing,
                  t,
                  caster_unit,
                  params
                ),
              else: acc
          end)

        type in support_effects and
            Prerequisite.met?(Map.get(effect, :prerequisiteIdCasterApply, 0), caster_unit) ->
          effect_id = next_effect_id(world)
          timing = HitTiming.timing(effect, spell4, caster_unit) || move_delay(effect, spell4)

          targets
          |> Enum.with_index()
          |> Enum.reduce({targets, actions, proxies}, fn {t, index}, acc ->
            if Bitwise.band(t.flags, flags) != 0,
              do:
                on_impact(
                  acc,
                  SupportEffects.apply(
                    type,
                    effect,
                    effect_id,
                    current_target(acc, index),
                    index,
                    spell4,
                    caster_unit,
                    calc_opts,
                    acc
                  ),
                  timing,
                  t,
                  caster_unit,
                  params
                ),
              else: acc
          end)

        true ->
          {targets, actions, proxies}
      end
  end

  # A hit the client times by the spell's missile or the caster's animation (Spell.HitTiming)
  # lands when the missile arrives or the swing connects: what the row did to the unit (the health
  # it took or gained, its combat log, the threat) waits in `{:impact, ms, unit_guid, actions}`.
  # ServerSpellGo lists the result at once, as the client expects (it holds the number back
  # itself). `before` is the accumulator the row started from. A targeted hit lands only if the
  # terrain does not cover the line when it lands (the zone checks, `BezgelorWorld.Sight`); if it
  # does, the player caster is told why instead (`out_of_sight/3`).
  # A ForcedMove row moves its unit at its own delayTime, not with the rows the execution waited
  # for (`effect_delay/1`): the move changes where the casts proxied before it put their
  # telegraphs. Gate (34355) stuns along its path (Proxy 30436 at 140 ms, a 4 by 19 m rectangle
  # ahead of the caster) and blinks 20 m forward at 200 ms; moved at 140 ms, the stun was placed
  # at the landing point and hit nothing the Spellslinger passed through (bez-h1e7: no Spellslinger
  # could interrupt the Sim-Turret in front of them). The move lands as a timed hit does
  # (`{:impact, ms, unit, actions}`), on a unit still there and alive.
  defp move_delay(effect, spell4) do
    with @effect_forced_move <- Map.get(effect, :effectType),
         ms when ms > 0 <- (Map.get(effect, :delayTime) || 0) - effect_delay(spell4) do
      %{missile: nil, animation_ms: ms}
    else
      _ -> nil
    end
  end

  defp on_impact(_before, acc, nil, _t, _caster_unit, _params), do: acc

  defp on_impact({_, before, _}, {targets, actions, proxies} = acc, timing, t, caster_unit, params) do
    landed = Enum.drop(actions, length(before))
    ms = HitTiming.impact_ms(timing, caster_unit.position, impact_position(targets, t, caster_unit))

    blocked =
      if targeted_hit?(t, caster_unit),
        do: line_of_sight_result(caster_unit, Map.get(params, :root_spell4_id, 0))

    if landed == [] or ms == 0,
      do: acc,
      else: {targets, before ++ [{:impact, ms, t.unit.guid, landed, blocked}], proxies}
  end

  # Where the missile flies to: the unit hit, or the spell's primary target when the unit hit is
  # the caster (0x140543460).
  defp impact_position(targets, %{unit: %{guid: guid}}, %{guid: guid} = caster_unit) do
    case Enum.find(targets, &(&1.unit.guid != guid and Bitwise.band(&1.flags, @target_primary) != 0)) do
      %{unit: unit} -> unit.position
      nil -> caster_unit.position
    end
  end

  defp impact_position(_targets, t, _caster_unit), do: t.unit.position

  # The target at `index` as the effects so far left it.
  defp current_target({targets, _actions, _proxies}, index), do: Enum.at(targets, index)

  # Teleport (dataBits00 = WorldLocation2, facing unchanged) and RapidTransport
  # (the cast's TaxiNode -> its WorldLocation2, facing as the entry) on a player
  # target: NexusForever SpellEffectHandler.HandleEffectTeleport /
  # HandleEffectRapidTransport call Player.TeleportTo; the zone has the
  # target's connection do it (`{:teleport, guid, location}`). NexusForever's
  # RapidTransport builds the facing quaternion from Facing0 twice (always yaw
  # 0 for these entries); the entry's real facing is used here.
  defp apply_travel_effect(type, effect, effect_id, t, index, params, acc) do
    {targets, actions, proxies} = acc

    location =
      case type do
        # A Teleport without a WorldLocation is the Recall spell: to the bind
        # point (the zone resolves it, BezgelorWorld.Zone.ServiceHooks.recall/2).
        @effect_teleport ->
          case Map.get(effect, :dataBits00, 0) do
            0 ->
              {:ok, :recall}

            world_location ->
              with {:ok, location} <- Teleport.world_location(world_location),
                   do: {:ok, %{location | rotation: nil}}
          end

        # The residence: the zone resolves it (BezgelorWorld.Zone.HousingHooks.recall/2).
        @effect_housing_teleport ->
          {:ok, :house}

        @effect_housing_escape ->
          {:ok, :escape}

        @effect_rapid_transport ->
          with node_id when is_integer(node_id) <- params[:taxi_node],
               {:ok, node} <- Store.get_taxi_node(node_id),
               do: Teleport.world_location(node.worldLocation2Id)
      end

    case {Map.get(t.unit, :type), location} do
      {:player, {:ok, :recall}} ->
        info = %{entry: effect, effect_unique_id: effect_id}
        targets = List.replace_at(targets, index, %{t | effects: t.effects ++ [info]})
        {targets, actions ++ [{:recall, t.unit.guid}], proxies}

      {:player, {:ok, :house}} ->
        info = %{entry: effect, effect_unique_id: effect_id}
        targets = List.replace_at(targets, index, %{t | effects: t.effects ++ [info]})
        {targets, actions ++ [{:house_recall, t.unit.guid}], proxies}

      {:player, {:ok, :escape}} ->
        info = %{entry: effect, effect_unique_id: effect_id}
        targets = List.replace_at(targets, index, %{t | effects: t.effects ++ [info]})
        {targets, actions ++ [{:housing_escape, t.unit.guid}], proxies}

      {:player, {:ok, location}} ->
        info = %{entry: effect, effect_unique_id: effect_id}
        targets = List.replace_at(targets, index, %{t | effects: t.effects ++ [info]})
        {targets, actions ++ [{:teleport, t.unit.guid, location}], proxies}

      _ ->
        acc
    end
  end

  # SummonMount (NexusForever HandleEffectSummonMount: dataBits00 Creature2,
  # dataBits01 UnitVehicle, dataBits04 the pilot's ItemDisplay) and UnlockMount
  # (HandleEffectUnlockMount: dataBits00 the mount's Spell4) on a player: the
  # zone summons the mount (`{:summon_mount, guid, effect}`) or adds the mount
  # spell to the player's spells (`{:unlock_mount, guid, spell4_id}`).
  defp apply_mount_effect(type, effect, effect_id, t, index, spell4, acc) do
    {targets, actions, proxies} = acc

    if Map.get(t.unit, :type) == :player do
      info = %{entry: effect, effect_unique_id: effect_id}
      targets = List.replace_at(targets, index, %{t | effects: t.effects ++ [info]})

      action =
        case type do
          @effect_summon_mount ->
            {:summon_mount, t.unit.guid,
             %{
               spell4_id: spell4.id,
               creature_id: Map.get(effect, :dataBits00, 0),
               vehicle_id: Map.get(effect, :dataBits01, 0),
               item_display_id: Map.get(effect, :dataBits04, 0)
             }}

          @effect_unlock_mount ->
            {:unlock_mount, t.unit.guid, Map.get(effect, :dataBits00, 0)}

          # A schematic item or recipe (BezgelorWorld.Zone.TradeskillHooks)
          @effect_give_schematic ->
            {:give_schematic, t.unit.guid, Map.get(effect, :dataBits00, 0)}
        end

      {targets, actions ++ [action], proxies}
    else
      acc
    end
  end

  # A proxy makes the caster cast another spell (NexusForever has the *target*
  # cast it; the tables disagree: spells proxied from telegraph targets put
  # their effects on the primary target or the caster, as Relentless Strikes'
  # hit does with its Kinetic Energy grant, Vital on the caster). On a target
  # other than the caster, that target is the proxied cast's primary target.
  #
  # dataBits04 caps the proxied casts per execution (1, or 0xFFFFFFFF for one
  # per target) and dataBits06 is a caster prerequisite (all 470 non-zero
  # values are Prerequisite ids).
  defp apply_effect(@effect_proxy, effect, effect_id, t, index, spell4, caster_unit, _opts, acc) do
    {targets, actions, proxies} = acc
    info = %{entry: effect, effect_unique_id: effect_id, proxy: true}
    targets = List.replace_at(targets, index, %{t | effects: t.effects ++ [info]})

    fired = Enum.count(proxies, &(&1.proxy_effect_id == effect_id))

    proxies =
      if fired < proxy_limit(effect) and
           Prerequisite.met?(Map.get(effect, :dataBits06, 0), caster_unit) do
        target =
          cond do
            t.unit.guid != caster_unit.guid -> %{target_id: t.unit.guid}
            # A creature's cast that named itself as its target (a script's self cast, its
            # Moment of Opportunity) whose Proxy row aims at the primary target (not the
            # caster) and meets its target prerequisite proxies a spell that names itself
            # too, so the proxied spell's rows aimed at the primary target land on it (the
            # tutorial turret's Moment of Opportunity 85472 proxies Turret Immune, targetFlags
            # 2, after 15 s). Other proxies keep no target, as before.
            self_proxy?(effect, t, caster_unit) -> %{target_id: caster_unit.guid}
            true -> %{}
          end

        proxies ++
          [
            effect
            |> proxied_spell()
            |> Map.merge(target)
            |> Map.put(:proxy_effect_id, effect_id)
            |> Map.put(:proxy_delay_ms, proxy_delay(effect, spell4))
          ]
      else
        proxies
      end

    {targets, actions, proxies}
  end

  # VitalModifier: change the target's Vital dataBits00 by dataBits01 (signed).
  # The zone applies it (players only) and tells the client the new value.
  defp apply_effect(
         @effect_vital_modifier,
         effect,
         effect_id,
         t,
         index,
         _spell4,
         _caster,
         _opts,
         acc
       ) do
    {targets, actions, proxies} = acc
    info = %{entry: effect, effect_unique_id: effect_id}
    targets = List.replace_at(targets, index, %{t | effects: t.effects ++ [info]})

    action =
      {:modify_vital, t.unit.guid, Map.get(effect, :dataBits00, 0),
       Vital.signed(Map.get(effect, :dataBits01, 0))}

    {targets, actions ++ [action], proxies}
  end

  # Damage over time (a tickTime and a duration): an aura on the target that
  # deals the effect's damage every tick for the duration (`periodic_tick/3`,
  # driven by the zone). The SpellGo entry shows it as a debuff.
  defp apply_effect(@effect_damage, effect, effect_id, t, index, spell4, caster_unit, _opts, acc)
       when is_map_key(effect, :tickTime) and
              :erlang.map_get(:tickTime, effect) > 0 and
              is_map_key(effect, :durationTime) and
              :erlang.map_get(:durationTime, effect) > 0 do
    {targets, actions, proxies} = acc

    if can_damage?(t.unit, caster_unit) do
      info = %{entry: effect, effect_unique_id: effect_id, time_remaining: effect.durationTime}
      targets = List.replace_at(targets, index, %{t | effects: t.effects ++ [info]})

      aura = %{
        effect_unique_id: effect_id,
        effect_id: effect.id,
        spell4_id: spell4.id,
        type: @effect_damage,
        cc_state: nil,
        caster_guid: caster_unit.guid,
        duration: effect.durationTime,
        periodic: %{effect: effect, spell4: spell4, caster: attacker(caster_unit), tick_ms: effect.tickTime}
      }

      {targets, actions ++ [{:apply_aura, t.unit.guid, aura}], proxies}
    else
      acc
    end
  end

  # Transference (5, the Stalker's Nano Virus): Damage that heals the caster
  # by the damage dealt times dataBits05 (a float, 1.0); periodic rows too (the
  # DoT's ticks heal, see periodic_tick/3). Designed: NexusForever has no
  # handler; the combat log's Transference entry isn't sent (a Damage one is).
  defp apply_effect(@effect_transference, effect, effect_id, t, index, spell4, caster_unit, opts, acc) do
    {_targets, before, _proxies} = acc
    {targets, actions, proxies} = apply_effect(@effect_damage, effect, effect_id, t, index, spell4, caster_unit, opts, acc)
    dealt = actions |> Enum.drop(length(before)) |> Enum.map(fn {:damage, _, n} -> n; _ -> 0 end) |> Enum.sum()
    {targets, actions ++ transfer_heal(caster_unit, effect, dealt), proxies}
  end

  defp apply_effect(@effect_damage, effect, effect_id, t, index, spell4, caster_unit, opts, acc) do
    {targets, actions, proxies} = acc
    victim = current_unit(targets, t.unit)
    info = %{entry: effect, effect_unique_id: effect_id}

    {info, new_actions} =
      cond do
        can_damage?(victim, caster_unit) ->
          damage_target(victim, caster_unit, effect, spell4, info, opts)

        # An evading creature (leashed, running home) is immune: the client
        # shows it (CombatLogImmune) and nothing lands.
        Map.get(victim, :evading?, false) and victim.alive? ->
          log =
            encode(%ServerCombatLog{
              entry:
                {:immune,
                 %{
                   cast_data: %{
                     caster_id: caster_unit.guid,
                     target_id: victim.guid,
                     spell4_id: spell4.id,
                     combat_result: @combat_result_avoid
                   }
                 }}
            })

          {Map.put(info, :dropped, true), [{:to_all, :server_combat_log, log}]}

        true ->
          {info, []}
      end

    targets = List.replace_at(targets, index, %{t | effects: t.effects ++ [info]})
    targets = track_health(targets, victim.guid, Map.get(info, :damage))
    {targets, actions ++ new_actions, proxies}
  end

  # dataBits00 is the Spell4 to cast, or with dataBits08 = 1 a Spell4Base cast at
  # the caster's tier (the Warrior auto-attack proxies Relentless Strikes, base
  # 18309, this way; read as a Spell4 id, 18309 is an unrelated Brawler stun).
  # The proxy effect's own delayTime beyond the delay the whole execution already waited
  # (`effect_delay/1`): the proxied spell is cast that much later (`{:delayed_cast, ms, request}`)
  # by a player, and by a creature that opts in (`delay_proxies` in its script flags, #303);
  # other creatures cast it at once.
  defp proxy_delay(effect, spell4), do: max((Map.get(effect, :delayTime) || 0) - effect_delay(spell4), 0)

  # Players always wait: Leap's ForcedMove (43051) proxies its landing hit (43046, 700 ms) and
  # the landing has to happen where and when the jump ends, not at take-off. Creatures keep
  # the opt-in because the older encounter scripts sequence such chains themselves (#303).
  defp delays_proxies?(%{type: :player}), do: true
  defp delays_proxies?(unit), do: Map.get(unit, :delay_proxies, false)

  # A Proxy row of a creature's self-named cast that passes the creature on as the target
  # (apply_effect/9 for the Proxy effect).
  defp self_proxy?(effect, t, caster_unit) do
    flags = Map.get(effect, :targetFlags, 0) || 0

    Map.get(caster_unit, :type) == :creature and Map.get(t, :self_named, false) and
      Bitwise.band(flags, @target_primary) != 0 and Bitwise.band(flags, @target_caster) == 0 and
      Prerequisite.met?(Map.get(effect, :prerequisiteIdTargetApply, 0), caster_unit)
  end

  # A ground-targeted cast aimed at no unit: its Proxy rows aimed at the primary target cast their
  # spell once, at the point (`with_ground_position/3` passes it on): GOOP Cannon 36528's row 176863
  # casts 69964, whose 5 m circle lands there. Designed: retail put an invisible unit at the point
  # (Spell4Base creature2IdPositionalAoe, Creature2 "Invisible Unit for Field Spell Visuals") as the
  # cast's primary target; until that unit exists, the point stands in for it for Proxy rows only.
  defp ground_proxies(spell4, %{ground_position: {_, _, _}}, targets, unit, params) do
    if Enum.any?(targets, &(Bitwise.band(&1.flags, @target_primary) != 0)) do
      []
    else
      for effect <- Store.get_spell4_effects(spell4.id),
          Map.get(effect, :effectType) == @effect_proxy,
          CastMethod.in_phase?(effect, Map.get(params, :phase, -1)),
          Vital.emm_applies?(effect, Map.get(params, :emm)),
          flags = Map.get(effect, :targetFlags, 0) || 0,
          Bitwise.band(flags, @target_primary) != 0 and Bitwise.band(flags, @target_caster) == 0,
          Prerequisite.met?(Map.get(effect, :dataBits06, 0), unit),
          do: effect |> proxied_spell() |> Map.put(:proxy_delay_ms, proxy_delay(effect, spell4))
    end
  end

  defp ground_proxies(_spell4, _cast, _targets, _unit, _params), do: []

  defp proxy_limit(effect) do
    case Map.get(effect, :dataBits04, 0) do
      n when is_integer(n) and n > 0 and n < 0xFFFF_FFFF -> n
      _ -> :infinity
    end
  end

  defp proxied_spell(effect) do
    case Map.get(effect, :dataBits08, 0) do
      1 -> %{spell4_base_id: Map.get(effect, :dataBits00, 0), tier: 1}
      _ -> %{spell4_id: Map.get(effect, :dataBits00, 0)}
    end
  end

  # NexusForever HandleEffectDamage: target.CanAttack(caster); between a player
  # and a creature, the player's view of the creature's faction (the client's
  # rule, Faction.units_hostile?/2). Players can't be attacked by players
  # (NexusForever Player.CanAttack is always false), except by their opponent
  # in an active duel (Zone.Duels.hostile?/2), whatever their factions.
  defp can_damage?(victim, caster_unit) do
    Unit.attackable?(victim) and victim.alive? and victim.health > 0 and
      not Map.get(victim, :evading?, false) and
      (BezgelorWorld.Zone.Duels.hostile?(victim, caster_unit) or
         BezgelorWorld.Pvp.Combat.hostile?(victim, caster_unit) or
         (not (Map.get(victim, :type) == :player and Map.get(caster_unit, :type) == :player) and
            Faction.units_hostile?(caster_unit, victim)))
  end

  @doc "May `caster_unit`'s spells hurt `victim` (Spell.Unit snapshots)? (`Zone.Traps`.)"
  @spec damageable?(map(), map()) :: boolean()
  def damageable?(victim, caster_unit), do: can_damage?(victim, caster_unit)

  # A hit between players of a running battleground: PvP Power / Defense.
  defp pvp_scale(d, caster_unit, victim) do
    case BezgelorWorld.Pvp.Combat.damage_factor(caster_unit, victim) do
      factor when factor == 1.0 -> d
      factor -> %{d | adjusted_damage: max(round(d.adjusted_damage * factor), 0)}
    end
  end

  defp damage_target(victim, caster_unit, effect, spell4, info, opts) do
    cast_data = fn result ->
      %{
        caster_id: caster_unit.guid,
        target_id: victim.guid,
        spell4_id: spell4.id,
        combat_result: result
      }
    end

    case DamageCalculator.calculate(attacker(caster_unit), victim, effect, opts) do
      :deflect ->
        log =
          encode(%ServerCombatLog{
            entry: {:deflect, %{multi_hit: false, cast_data: cast_data.(@combat_result_avoid)}}
          })

        {Map.put(info, :dropped, true), [{:to_all, :server_combat_log, log}, {:avoided, victim.guid, caster_unit.guid}]}

      {:hit, d} ->
        # PvP Power and Defense between players of a battleground (Pvp.Combat).
        d = pvp_scale(d, caster_unit, victim)
        # An absorb shield (SupportEffects' Absorption) takes the damage
        # first, then health (DamageCalculator.land/2).
        {d, dealt} = DamageCalculator.land(victim, d)
        absorbed = d.absorbed_amount
        killed = d.killed_target

        log =
          encode(%ServerCombatLog{
            entry:
              {:damage,
               %{
                 mitigated_damage: d.adjusted_damage,
                 raw_damage: d.raw_damage,
                 shield: d.shield_absorb_amount,
                 absorption: d.absorbed_amount,
                 overkill: d.overkill_amount,
                 glance: d.glance_amount,
                 target_vulnerable: Map.get(d, :target_vulnerable, false),
                 killed: killed,
                 damage_type: d.damage_type,
                 effect_type: @effect_damage,
                 cast_data: cast_data.(d.combat_result)
               }}
          })

        consumed = if absorbed > 0, do: [{:consume_absorb, victim.guid, absorbed}], else: []

        log_creature_hit(caster_unit, victim, d, dealt)

        # The shield took its part (DamageCalculator: ShieldMitigationMax).
        consumed =
          if d.shield_absorb_amount > 0,
            do: consumed ++ [{:consume_shield, victim.guid, d.shield_absorb_amount}],
            else: consumed

        {Map.put(info, :damage, d),
         [{:to_all, :server_combat_log, log} | consumed] ++
           [{:damage, victim.guid, dealt}] ++ threat(victim, caster_unit, effect, dealt)}
    end
  end

  # A creature's hit on a player, at debug: the numbers the combat log carries (dealt after the
  # absorb and shield, absorbed, shield-mitigated) and where the player was left, so a report of
  # "the mob isn't damaging me" can be read against what the server actually applied.
  defp log_creature_hit(caster_unit, victim, d, dealt) do
    if Map.get(caster_unit, :type) == :creature and Map.get(victim, :type) == :player do
      health = max((Map.get(victim, :health, 0) || 0) - dealt, 0)
      shield = max((Map.get(victim, :shield, 0) || 0) - Map.get(d, :shield_absorb_amount, 0), 0)
      absorb = max((Map.get(victim, :absorb, 0) || 0) - Map.get(d, :absorbed_amount, 0), 0)

      Logger.debug(
        "[Combat] creature #{caster_unit.guid} hit player #{victim.guid} for #{dealt} " <>
          "(absorbed #{Map.get(d, :absorbed_amount, 0)}, " <>
          "shield-mitigated #{Map.get(d, :shield_absorb_amount, 0)}, " <>
          "mitigated #{Map.get(d, :adjusted_damage, 0)}); " <>
          "player health #{health}/#{Map.get(victim, :max_health, 0)}, shield #{shield}, absorb #{absorb}"
      )
    end
  end

  # Threat from damage to a creature: the damage (Zone.Creatures.damage/5)
  # times the effect's threatMultiplier and the caster's ThreatMultiplier
  # property (132, the Warrior's Juggernaut stance x2.75); the difference goes
  # as `{:threat, creature, attacker, {:add, amount}}`. NexusForever counts
  # damage only.
  @property_threat_multiplier 132

  defp threat(%{type: :creature} = victim, caster, effect, dealt) when dealt > 0 do
    multiplier =
      (Map.get(effect, :threatMultiplier, 1.0) || 1.0) *
        (Map.get(Map.get(caster, :properties, %{}), @property_threat_multiplier, 1.0) || 1.0)

    case round(dealt * multiplier) - dealt do
      0 -> []
      extra -> [{:threat, victim.guid, caster.guid, {:add, extra}}]
    end
  end

  defp threat(_victim, _caster, _effect, _dealt), do: []

  defp transfer_heal(%{type: :player} = caster, effect, dealt) when dealt > 0 do
    ratio =
      case <<(Map.get(effect, :dataBits05, 0) || 0)::unsigned-32>> do
        <<f::float-32>> when f > 0 -> f
        _ -> 1.0
      end

    [{:heal, caster.guid, round(dealt * ratio)}]
  end

  defp transfer_heal(_caster, _effect, _dealt), do: []

  @doc """
  One tick of a periodic aura on `victim` (a unit map), from the caster as it
  was when the aura landed (`periodic.caster`):

    * damage over time (kind `:damage`, the default): the combat log and
      `{:damage, guid, amount}`;
    * heal over time (`:heal`, Mending Probes): the combat log and
      `{:heal, guid, amount}` (`SupportEffects.heal_target/6`);
    * periodic proxy (`:proxy`): `{:proxy_tick, caster_guid, request}`, the
      aura's caster casting `periodic.spell4_id` (at the holder when that is
      another unit), which the zone runs.
  """
  @spec periodic_tick(map(), map(), keyword()) :: [action()]
  def periodic_tick(aura, victim, opts \\ [])

  def periodic_tick(%{periodic: %{kind: :proxy} = p} = aura, victim, _opts) do
    target = if victim.guid == aura.caster_guid, do: %{}, else: %{target_id: victim.guid}

    if Map.get(victim, :alive?, true),
      do: [{:proxy_tick, aura.caster_guid, Map.merge(%{spell4_id: p.spell4_id, user_initiated: false}, target)}],
      else: []
  end

  def periodic_tick(%{periodic: %{kind: :vital, effect: effect}}, victim, _opts) do
    if Map.get(victim, :alive?, true),
      do: [{:modify_vital, victim.guid, Map.get(effect, :dataBits00, 0), Vital.signed(Map.get(effect, :dataBits01, 0))}],
      else: []
  end

  def periodic_tick(%{periodic: %{kind: :heal_shield} = p} = aura, victim, opts) do
    if victim.alive? and victim.health > 0 do
      {_info, actions} =
        SupportEffects.heal_shield_target(p.effect, aura.effect_unique_id, victim, p.spell4, p.caster, opts)

      actions
    else
      []
    end
  end

  def periodic_tick(%{periodic: %{kind: :heal} = p} = aura, victim, opts) do
    if victim.alive? and victim.health > 0 do
      {_info, actions} =
        SupportEffects.heal_target(p.effect, aura.effect_unique_id, victim, p.spell4, p.caster, opts)

      actions
    else
      []
    end
  end

  def periodic_tick(%{periodic: p} = aura, victim, opts) do
    if victim.alive? and victim.health > 0 do
      info = %{entry: p.effect, effect_unique_id: aura.effect_unique_id}
      {_info, actions} = damage_target(victim, p.caster, p.effect, p.spell4, info, opts)

      if Map.get(p.effect, :effectType) == @effect_transference do
        dealt = actions |> Enum.map(fn {:damage, _, n} -> n; _ -> 0 end) |> Enum.sum()
        actions ++ transfer_heal(p.caster, p.effect, dealt)
      else
        actions
      end
    else
      []
    end
  end

  defp attacker(unit) do
    Map.merge(
      %{level: 1, health: 0, max_health: 0, shield: 0, max_shield: 0, properties: %{}},
      unit
    )
  end

  # The latest health of a unit hit earlier in this execution.
  defp current_unit(targets, unit) do
    Enum.find_value(targets, unit, fn t ->
      if t.unit.guid == unit.guid and Map.has_key?(t.unit, :health_after), do: t.unit
    end)
    |> case do
      %{health_after: h} = u -> %{u | health: h}
      u -> u
    end
  end

  defp track_health(targets, _guid, nil), do: targets

  defp track_health(targets, guid, damage) do
    Enum.map(targets, fn t ->
      if t.unit.guid == guid do
        health = Map.get(t.unit, :health_after, t.unit.health)
        absorb = max((Map.get(t.unit, :absorb, 0) || 0) - Map.get(damage, :absorbed_amount, 0), 0)

        unit =
          t.unit
          |> Map.put(:health_after, max(health - damage.adjusted_damage, 0))
          |> Map.put(:absorb, absorb)

        %{t | unit: unit}
      else
        t
      end
    end)
  end

  # NexusForever SendSpellGo: targets with effects; targets whose every effect
  # was dropped (deflected) are left out; proxy effects aren't listed.
  defp target_infos(targets, spell4, caster_guid) do
    self_target? = self_target?(spell4)

    targets
    |> Enum.filter(fn t ->
      t.effects != [] and Enum.any?(t.effects, &(not Map.get(&1, :dropped, false)))
    end)
    |> Enum.map(fn t ->
      %{
        unit_id: t.unit.guid,
        target_flags: target_info_flags(t, caster_guid, self_target?),
        instance_count: 1,
        combat_result: target_combat_result(t.effects),
        effects:
          t.effects
          |> Enum.reject(&(Map.get(&1, :dropped, false) or Map.get(&1, :proxy, false)))
          |> Enum.map(fn e ->
            %{
              spell4_effect_id: e.entry.id,
              effect_unique_id: e.effect_unique_id,
              time_remaining: Map.get(e, :time_remaining, -1),
              damage: Map.get(e, :damage)
            }
          end)
      }
    end)
  end

  @doc """
  A ServerSpellGo TargetInfo's TargetFlags: the unit's selection flags (caster 0x1,
  primary target 0x2, telegraph 0x4) with 0x4 set on every unit that is a target of the
  spell. The client plays a spell's target visuals (Spell4Visual targetTypeFlags 2: hit
  reactions such as Default_Wound_U2D, impact models) on a TargetInfo's unit only when its
  flags have 0x4 (WildStar64.exe 0x140541130, `(entry[5] & 4) != 0` in each target loop),
  and 16,218 of the spells with such visuals reach their target only as the primary target
  (no telegraph: the Yeti auto-attack 33251), so 0x4 can't mean "found by a telegraph" on the
  wire. The caster's own entry gets it only when it is the spell's target: a self-or-ally
  spell landing on the caster, or a spell whose every effect row aims at the caster (Absorption
  Shield, Tactical Retreat: target visuals and no other target). A spell that hits a unit and
  also gives the caster something (Brawler Rush, Relentless Strikes' Kinetic Energy) leaves the
  caster's entry at 0x1, so the hit reactions don't play on the caster. Designed (#394):
  NexusForever writes 1 for every entry, which the client never plays target visuals for.
  """
  @spec target_info_flags(map(), non_neg_integer(), boolean()) :: non_neg_integer()
  def target_info_flags(%{flags: role, unit: %{guid: guid}} = t, caster_guid, self_target?) do
    # A caster that is primary only because the press named it (`self_named`) isn't the
    # spell's target on the wire.
    role = if Map.get(t, :self_named, false), do: Bitwise.band(role, Bitwise.bnot(@target_primary)), else: role

    cond do
      guid != caster_guid -> Bitwise.bor(role, @target_telegraph)
      self_target? or Bitwise.band(role, @target_primary) != 0 -> Bitwise.bor(role, @target_primary + @target_telegraph)
      true -> role
    end
  end

  # Every effect row of the spell aims at the caster alone (targetFlags 0x1).
  defp self_target?(%{id: id}) do
    case Store.get_spell4_effects(id) do
      [] -> false
      rows -> Enum.all?(rows, &(Bitwise.band(Map.get(&1, :targetFlags, 0) || 0, Bitwise.bnot(@target_caster)) == 0))
    end
  end

  defp self_target?(_spell4), do: false

  # A TargetInfo's CombatResult: Critical (1) when a hit on the unit was critical, else Hit.
  # The client plays a spell's critical target visuals (Default_Wound_Critical) for a critical
  # entry on the cast's primary target (0x14053e5a0 picks visual stage 4 for it; 0x140541130).
  defp target_combat_result(effects) do
    if Enum.any?(effects, &(match?(%{damage: %{combat_result: @combat_result_critical}}, &1) and not Map.get(&1, :dropped, false))),
      do: @combat_result_critical,
      else: @combat_result_hit
  end

  # NexusForever GlobalSpellManager.NextEffectId: unique per server.
  defp next_effect_id(%{effect_id: fun}) when is_function(fun, 0), do: fun.()

  defp next_effect_id(_world),
    do: Bitwise.band(System.unique_integer([:positive, :monotonic]), 0xFFFFFFFF)

  # A cast's ServerUniqueId, unique across every caster on the server (players and
  # creatures alike), as NexusForever's GlobalSpellManager.NextCastingId. The client
  # keeps all spell objects in one map keyed by this id (0x140561c30) and drops none
  # until ServerSpellFinish; a ServerSpellStart whose id it already holds re-uses that
  # object (0x140561780 -> 0x14053fbf0) and replays the OLD spell's start visuals on
  # the OLD caster (0x14053dd00). Per-caster counters starting at 1 made a creature's
  # swing replay one of the player's earlier abilities on the player, which cut
  # Leap's landing (docs/research/2026-10-14-leap-landing-cut.md). Kept in 1..2^32-1
  # (the field is a uint32; 0 means "no cast" to the client).
  defp next_cast_id, do: rem(System.unique_integer([:positive, :monotonic]) - 1, 0xFFFFFFFF) + 1

  defp later(nil, time), do: time
  defp later(current, time), do: max(current, time)

  defp cast_result(client_cast_id, spell4_id, result) do
    {:to_caster, :server_spell_cast_result,
     encode(%ServerSpellCastResult{
       client_spell_cast_unique_id: client_cast_id,
       spell4_id: spell4_id,
       cast_result: result
     })}
  end

  # NexusForever Spell.CancelCast: to the caster only, CasterUnitId left 0.
  # A player's cast that ends before its last execution has run, logged at debug with
  # why: a Discharge pressed while running died on the next movement packet and the
  # log only said it had started (bez-vzd). `who` is the player's guid or the caster's
  # unit (nothing is logged for a creature, or with nil).
  defp log_ended(nil, _cast_id, _cast, _why), do: :ok

  defp log_ended(%{} = unit, cast_id, cast, why),
    do: log_ended(player_guid(unit), cast_id, cast, why)

  defp log_ended(guid, cast_id, cast, why) do
    ran = Map.get(cast, :step, 0)
    steps = length(Map.get(cast, :steps, [nil]))

    Logger.debug(
      "[Cast] #{guid} cast #{cast_id} (spell4 #{cast.spell4.id}) ended after #{ran} of " <>
        "#{steps} execution(s): #{why}"
    )
  end

  defp player_guid(%{type: :player, guid: guid}), do: guid
  defp player_guid(_unit), do: nil

  # One line when a creature's telegraphed cast starts and one when it goes off, at info level, for
  # reading a playtest from the server log: where the telegraphs were placed and sent (position,
  # yaw: the yaw the creature is turned to, unless it is a turret, which is never turned), where
  # the target stood, and at the end where the target stood in each hit area's frame (`along` its
  # facing, `across` it, `up`) and whether it was inside.
  defp log_telegraph_start(unit, cast_id, spell4, request, telegraphs) do
    shapes = Enum.map_join(telegraphs, " ", &"#{&1.telegraph_damage.id}@#{tfmt(&1.position)}/yaw #{tfmt(&1.yaw)}")

    Logger.info(
      "[Telegraph] start creature #{unit.guid} (#{Map.get(unit, :creature_id)}, entity type #{Map.get(unit, :entity_type)}) " <>
        "cast #{cast_id} spell4 #{spell4.id} at #{tfmt(unit.position)} yaw #{tfmt(yaw(unit))}" <>
        if(Map.get(unit, :entity_type) == 13, do: " (turret: not turned, aims itself)", else: " (turned)") <>
        " target #{Map.get(request, :target_id, 0)} at #{tfmt(Map.get(request, :target_position))}; telegraphs #{shapes}"
    )
  end

  defp log_telegraph_hit(unit, cast_id, cast, telegraphs, targets, world) do
    target_id = Map.get(cast, :target_id, 0)

    target =
      with id when is_integer(id) and id > 0 <- target_id,
           lookup when is_function(lookup, 1) <- Map.get(world || %{}, :unit),
           %{position: {_, _, _}} = t <- lookup.(id),
           do: t,
           else: (_ -> nil)

    frames =
      for t <- TelegraphRows.hit_areas(telegraphs), target != nil do
        {tx, ty, tz} = t.position
        {px, py, pz} = target.position
        {dx, dz} = {px - tx, pz - tz}
        # Forward is (-sin yaw, -cos yaw); across is perpendicular to it.
        along = -dx * :math.sin(t.yaw) - dz * :math.cos(t.yaw)
        across = -dx * :math.cos(t.yaw) + dz * :math.sin(t.yaw)
        inside = Telegraph.inside?(t, target.position, Map.get(target, :hit_radius, 1.0))
        "#{t.telegraph_damage.id}: along #{tfmt(along)} across #{tfmt(across)} up #{tfmt(py - ty)} inside #{inside}"
      end

    hit = Enum.uniq(for %{unit: %{guid: g}} <- targets, g != unit.guid, do: g)

    Logger.info(
      "[Telegraph] fire creature #{unit.guid} cast #{cast_id} spell4 #{cast.spell4.id} at #{tfmt(unit.position)}: " <>
        "targets #{inspect(hit)}; target #{target_id} at #{tfmt(target && target.position)} #{Enum.join(frames, "; ")}"
    )
  end

  defp tfmt(nil), do: "-"
  defp tfmt({x, y, z}), do: "(#{tfmt(x)}, #{tfmt(y)}, #{tfmt(z)})"
  defp tfmt(n) when is_float(n), do: :erlang.float_to_binary(n, decimals: 2)
  defp tfmt(n), do: to_string(n)

  defp interrupted(cast_id, result) do
    {:to_caster, :server_spell_interrupted1,
     encode(%ServerSpellInterrupted1{
       server_unique_id: cast_id,
       cast_result: result,
       cancel_cast: true
     })}
  end

  defp initial_position(unit), do: %{unit_id: unit.guid, position: unit.position, yaw: yaw(unit)}

  # TelegraphDamage.targetTypeFlags 0x2: the shape is placed on the spell's
  # target, not its caster (designed reading of the client table: 1 on cones
  # and rings around a boss, 2 on the circles that land under a player -
  # Lightning Strike 38751/39596, Torrent 36042, Lightning Rod 39796). A
  # creature's cast with a known target position uses it, and a ground-targeted
  # cast its ground point (`ground_position/3`).
  @telegraph_at_target 0x2

  @doc """
  The spell's telegraphs placed for `unit` (position and yaw), as
  `BezgelorCore.Telegraph`s; those whose TelegraphDamage targets the spell's
  target (targetTypeFlags 0x2) at `target_position` when it is given (a
  creature's target, or the point a ground-targeted cast was placed at).
  """
  @spec telegraphs(map(), map()) :: [BezgelorCore.Telegraph.t()]
  def telegraphs(spell4, unit, target_position \\ nil) do
    # The caster's own hit radius comes off a cone's start and goes onto its radius
    # (NexusForever Telegraph.casterHitRadius): a unit against the caster's body is in the cone.
    opts = [caster_hit_radius: Map.get(unit, :hit_radius) || 0.0]

    spell4.id
    |> Store.get_spell4_telegraphs()
    |> Enum.map(fn td ->
      if target_position != nil and Bitwise.band(Map.get(td, :targetTypeFlags) || 0, @telegraph_at_target) != 0,
        do: BezgelorCore.Telegraph.new(td, target_position, yaw(unit), opts),
        else: BezgelorCore.Telegraph.new(td, unit.position, yaw(unit), opts)
    end)
  end

  # A proxy a creature casts at a unit its spell hit: where that unit stands
  # (for telegraphs placed on the target).
  defp with_target_position(%{target_id: id} = request, %{type: :creature} = unit, world)
       when is_integer(id) and id != 0 do
    with false <- id == unit.guid,
         lookup when is_function(lookup, 1) <- Map.get(world || %{}, :unit),
         %{position: {_, _, _} = position} <- lookup.(id) do
      Map.put(request, :target_position, position)
    else
      _ -> request
    end
  end

  defp with_target_position(request, _unit, _world), do: request

  # A ground cast's proxy at its caster or at no unit lands at the same point (its own
  # target-placed telegraphs are drawn and hit there); one at a unit is aimed at that unit.
  # A proxy at the cast's field unit (Spell.FieldUnit) lands at its point too, and names the unit as
  # its own primary target.
  defp with_ground_position(request, %{field_unit: %{guid: guid} = field}, _unit)
       when :erlang.map_get(:target_id, request) == guid,
       do: Map.merge(request, %{ground_position: field.position, field_unit: field})

  defp with_ground_position(request, %{ground_position: {_, _, _} = point}, unit) do
    if Map.get(request, :target_id, 0) in [0, unit.guid],
      do: Map.put(request, :ground_position, point),
      else: request
  end

  defp with_ground_position(request, _cast, _unit), do: request

  # The unit a cast comes from (a trap, Zone.Traps) is passed on to the casts it proxies.
  defp with_origin_unit(request, %{origin_unit: %{} = origin}),
    do: Map.put_new(request, :origin_unit, origin)

  defp with_origin_unit(request, _cast), do: request

  defp telegraph_position(%BezgelorCore.Telegraph{} = t, unit) do
    %{
      telegraph_id: t.telegraph_damage.id,
      attached_unit_id: unit.guid,
      position: t.position,
      yaw: t.yaw
    }
  end

  # Yaw is the first rotation component (as the client sends it in SetRotation).
  defp yaw(%{rotation: {yaw, _, _}}) when is_number(yaw), do: yaw / 1
  defp yaw(_), do: 0.0

  defp encode(%module{} = packet) do
    {:ok, writer} = module.write(packet, PacketWriter.new())
    PacketWriter.to_binary(writer)
  end
end
