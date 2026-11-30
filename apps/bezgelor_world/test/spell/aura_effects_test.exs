defmodule BezgelorWorld.Spell.AuraEffectsTest do
  @moduledoc """
  The aura effects of the class kits in the Caster, with the client's tables:
  HoTs (Mending Probes), periodic proxies (Volatile Injection), periodic
  vitals (Energize), Spell Surge's toggle (Proxy / SpellForceRemove group
  615), stealth and its procs, absorbs as buffs, interrupt armor blocking
  crowd control, dispels and pets. Every packet is checked by the client's
  parser.
  """
  use ExUnit.Case, async: true

  alias BezgelorProtocol.ClientOracle
  alias BezgelorWorld.Spell.{Caster, PlayerProperties}

  @pos {100.0, 0.0, 100.0}
  @yaw 1.5

  defp player(class, opts \\ []) do
    %{
      guid: Keyword.get(opts, :guid, 0x2000_0001),
      type: :player,
      entity_type: 20,
      position: @pos,
      rotation: {@yaw, 0.0, 0.0},
      hit_radius: 1.0,
      faction: 166,
      level: 6,
      health: 300,
      max_health: 600,
      shield: 0,
      max_shield: 0,
      properties: PlayerProperties.base(class, 6) |> Map.put(36, 100.0) |> Map.put(35, 100.0),
      alive?: true,
      class: class,
      vitals: Keyword.get(opts, :vitals, %{15 => 1000.0, 9 => 100.0, 8 => 100.0}),
      abilities: [],
      action_set: [],
      auras: Keyword.get(opts, :auras, []),
      stealthed?: Keyword.get(opts, :stealthed?, false)
    }
  end

  defp creature(n, attrs \\ %{}) do
    Map.merge(
      %{
        guid: 0x4000_0000 + n,
        type: :creature,
        entity_type: 0,
        position: BezgelorCore.Telegraph.point_for_telegraph(@pos, @yaw + :math.pi() / 2, 3.0),
        rotation: {0.0, 0.0, 0.0},
        hit_radius: 1.0,
        faction: 171,
        level: 3,
        health: 5_000,
        max_health: 5_000,
        shield: 0,
        max_shield: 0,
        properties: %{},
        alive?: true,
        vitals: %{},
        interrupt_armor: 0
      },
      attrs
    )
  end

  defp world(units) do
    counter = :counters.new(1, [])

    %{
      units_near: fn _position, _radius -> units end,
      unit: fn guid -> Enum.find(units, &(&1.guid == guid)) end,
      random: fn
        95, 103 -> 100
        1, 10_000 -> 9_999
        low, _high -> low
      end,
      effect_id: fn ->
        :counters.add(counter, 1, 1)
        :counters.get(counter, 1)
      end
    }
  end

  # Cast and run every execution (proxied casts too); every packet checked.
  defp run(request, unit, units \\ []) do
    {caster, actions} = Caster.cast(Caster.new(), request, unit, 0)
    drain(caster, unit, actions, [], world([unit | units]))
  end

  defp drain(_caster, _unit, [], done, _world), do: Enum.reverse(done)

  defp drain(caster, unit, [action | rest], done, world) do
    check(action)

    case action do
      {:schedule, delay, id} ->
        {caster, more} = Caster.execute(caster, id, unit, delay, world)
        drain(caster, unit, rest ++ more, [action | done], world)

      {:delayed_cast, delay, request} ->
        {caster, more} = Caster.cast(caster, request, unit, delay)
        drain(caster, unit, rest ++ more, [action | done], world)

      _ ->
        drain(caster, unit, rest, [action | done], world)
    end
  end

  defp check({_, opcode, payload}) when is_binary(payload),
    do: assert({^opcode, :ok} = {opcode, ClientOracle.accepts?(opcode, payload)})

  defp check(_action), do: :ok

  defp auras(actions), do: for({:apply_aura, guid, aura} <- actions, do: {guid, aura})

  defp go_effects(actions) do
    for {:to_all, :server_spell_go, _bin} <- actions, do: :go
  end

  test "Mending Probes: its HoT row lands as a periodic heal on the target, and ticks heal" do
    medic = player(4, vitals: %{15 => 1000.0, 6 => 4.0})
    # 41334 is the HoT the base spell proxies; cast it directly at the medic.
    actions = run(%{spell4_id: 41334}, medic)
    assert [{guid, %{periodic: %{kind: :heal, tick_ms: 2_000}, duration: 12_000} = aura}] = auras(actions)
    assert guid == medic.guid

    hurt = %{medic | health: 100}
    [{:to_all, :server_combat_log, log}, {:heal, ^guid, amount}, {:heal_threat, ^guid, ^guid, threat}] =
      Caster.periodic_tick(aura, hurt)

    assert amount > 0
    if ClientOracle.available?(), do: assert(:ok = ClientOracle.accepts?(:server_combat_log, log))
    # Heal threat (issue #111, audit #37): the effective health restored times the multipliers.
    assert threat > 0 and threat <= amount * 4
  end

  test "a heal makes threat only for the health it restored, not the overheal" do
    medic = player(4, vitals: %{15 => 1000.0, 6 => 4.0})
    [{_, aura}] = auras(run(%{spell4_id: 41334}, medic))
    full = %{medic | health: medic.max_health}

    assert [{:to_all, :server_combat_log, _}] = Caster.periodic_tick(aura, full)

    nearly = %{medic | health: medic.max_health - 1}
    ticks = Caster.periodic_tick(aura, nearly)
    assert [{:heal, _, 1}, {:heal_threat, _, _, threat}] = Enum.drop(ticks, 1)
    assert threat <= 4
  end

  test "an absorb makes half the threat of a heal of the same size" do
    esper = player(3)
    actions = run(%{spell4_id: 32823}, esper)
    assert [{:absorb, guid, amount, _}] = Enum.filter(actions, &match?({:absorb, _, _, _}, &1))
    assert [{:heal_threat, ^guid, ^guid, threat}] = Enum.filter(actions, &match?({:heal_threat, _, _, _}, &1))

    effect = %{threatMultiplier: 1.0}
    assert BezgelorWorld.Zone.HealThreat.amount(esper, effect, amount, :absorb) * 2 in (amount - 1)..(amount + 1)
    assert threat <= amount
  end

  test "creatures do not make heal threat" do
    boss = Map.put(creature(1), :type, :creature)
    assert BezgelorWorld.Zone.HealThreat.action(boss, creature(2), %{}, 500, :heal) == []
  end

  test "Volatile Injection's Volatility gain ticks a proxy of +5 Volatility (dataBits01)" do
    engineer = player(2)
    actions = run(%{spell4_id: 78061}, engineer)
    assert [{_, %{periodic: %{kind: :proxy, spell4_id: 42145, tick_ms: 1_000}} = aura}] = auras(actions)
    assert [{:proxy_tick, 0x2000_0001, %{spell4_id: 42145, user_initiated: false}}] = Caster.periodic_tick(aura, engineer)
  end

  test "Energize: a VitalModifier with a tickTime adds an Actuator per tick" do
    # The periodic row needs Power Cadence (58999, prerequisite 43812).
    medic = player(4, vitals: %{15 => 1000.0, 6 => 0.0}, auras: [58999])
    actions = run(%{spell4_id: 69450}, medic)
    periodic = for {_, %{periodic: %{kind: :vital}} = a} <- auras(actions), do: a
    assert [aura] = periodic
    assert [{:modify_vital, _, 6, 1}] = Caster.periodic_tick(aura, medic)
  end

  test "Spell Surge toggles: on adds the buff (proxy), on again removes spell group 615" do
    slinger = player(7)
    on = run(%{spell4_id: 47273}, slinger)
    assert Enum.any?(auras(on), fn {_, a} -> a.spell4_id == 47439 and is_nil(a[:expires_at]) and a.duration == 0 end)
    refute Enum.any?(on, &match?({:remove_auras, _, {:spell_group, 615}, _, _}, &1))

    off = run(%{spell4_id: 47273}, %{slinger | auras: [47439]})
    assert Enum.any?(off, &match?({:remove_auras, _, {:spell_group, 615}, :removed, []}, &1))
    refute Enum.any?(auras(off), fn {_, a} -> a.spell4_id == 47439 end)
  end

  test "Spell Surge's buff persists only while Spell Power is above 25 (prerequisite 36425)" do
    [{_, buff} | _] = auras(run(%{spell4_id: 47439}, player(7)))
    assert 36425 in buff.persistence
    assert BezgelorWorld.Spell.Prerequisite.met?(36425, player(7, vitals: %{9 => 100.0}))
    refute BezgelorWorld.Spell.Prerequisite.met?(36425, player(7, vitals: %{9 => 20.0}))
  end

  # Damage cancels stealth only with the AMP 59389 ("Stalker - Utility - C7 -
  # T3": the proc's caster prerequisite 31325); casting breaks it per spell.
  test "Stealth On: a stealth aura until removed; the damage-cancel proc needs its AMP" do
    stalker = player(5)
    landed = for {_, a} <- auras(run(%{spell4_id: 38784}, stalker)), do: a
    assert Enum.any?(landed, &(&1[:stealth] == true and &1.duration == 0))
    refute Enum.any?(landed, &match?(%{proc: %{trigger: 16}}, &1))
  end

  test "a stealthed caster's cast reports itself (stealth may break)" do
    {_c, actions} = Caster.cast(Caster.new(), %{spell4_id: 38791}, player(5, stealthed?: true), 0)
    assert Enum.any?(actions, &match?({:cast_started, 0x2000_0001, 38791, true}, &1))
  end

  test "Phantasmal Armor: the absorb is a buff (TimeRemaining in SpellGo, an absorb aura)" do
    esper = player(3)
    actions = run(%{spell4_id: 32823}, esper)
    assert Enum.any?(auras(actions), fn {_, a} -> a[:absorb] == true and a.duration == 10_000 end)
    assert Enum.any?(actions, &match?({:absorb, _, _, 10_000}, &1))
    # Its proxy 76766 gives a point of interrupt armor for 5 s.
    assert Enum.any?(auras(actions), fn {_, a} -> a[:interrupt_armor] == 1 and a.duration == 5_000 end)
    assert go_effects(actions) != []
  end

  test "interrupt armor blocks Kick's knockdown; without armor it lands" do
    warrior = player(1, vitals: %{6 => 1000.0})
    armored = creature(1, %{interrupt_armor: 1})
    blocked = run(%{spell4_base_id: 38017}, warrior, [armored])
    assert Enum.any?(blocked, &match?({:interrupt_armor_hit, 0x4000_0001, _, _, 8}, &1))
    refute Enum.any?(auras(blocked), fn {_, a} -> a.cc_state == 8 end)

    plain = run(%{spell4_base_id: 38017}, warrior, [creature(1)])
    assert Enum.any?(auras(plain), fn {_, a} -> a.cc_state == 8 end)
  end

  test "Arcane Shock dispels a dispellable buff (spellClass 36) from its target" do
    actions = run(%{spell4_id: 46160}, player(7), [creature(1)])
    assert Enum.any?(actions, &match?({:remove_auras, 0x4000_0001, {:spell_class, 36}, :dispelled, [limit: 1]}, &1))
  end

  test "Artillerybot summons its pet (the Exile model, by faction prerequisite)" do
    actions = run(%{spell4_id: 42814}, player(2))
    assert [{0x2000_0001, %{effect: %{dataBits00: 59846}, spell4_id: 42814}}] =
             for({:summon_pet, owner, spec} <- actions, do: {owner, spec})
  end

  test "under Spell Surge a pressed ability casts its surged version (25 Spell Power)" do
    slinger = player(7, auras: [47439], vitals: %{15 => 1000.0, 9 => 100.0})
    {_c, actions} = Caster.cast(Caster.new(), %{spell4_base_id: 27638}, slinger, 0)
    assert [start] = for({:to_all, :server_spell_start, bin} <- actions, do: bin)
    assert <<_cast::little-32, 76002::little-32, _::binary>> = start

    {_c, plain} = Caster.cast(Caster.new(), %{spell4_base_id: 27638}, %{slinger | auras: []}, 0)
    assert [<<_::little-32, 43468::little-32, _::binary>>] = for({:to_all, :server_spell_start, bin} <- plain, do: bin)
  end

  test "a surged press is confirmed to the caster, as the press it made an object for" do
    slinger = player(7, auras: [47439], vitals: %{15 => 1000.0, 9 => 100.0})

    {_c, actions} =
      Caster.cast(Caster.new(), %{spell4_base_id: 27638, client_cast_id: 7, confirm_cast: true}, slinger, 0)

    # The client's object is the one it made when the player pressed (client id 7),
    # although the cast is the surged 76002: ConfirmCast binds that object instead of
    # leaving it pending in a ServerSpellStart's shadow.
    assert [{:to_caster, :server_spell_confirm_cast, confirm}] =
             for({:to_caster, :server_spell_confirm_cast, _} = action <- actions, do: action)

    assert <<7::little-32, _server_id::little-32, _::binary>> = confirm
    refute Enum.any?(actions, &match?({:to_all, :server_spell_start, _}, &1))
  end

  test "Volatile Injection casts its Volatility gain (designed link from its tooltip)" do
    actions = run(%{spell4_base_id: 25951}, player(2))
    assert Enum.any?(auras(actions), fn {_, a} -> a.spell4_id == 78061 and a.periodic.kind == :proxy end)
  end

  test "ForcedMove: a knockback pushes a hostile creature away; the caster blinks forward" do
    me = player(1)
    mob = creature(1)
    effect = %{id: 1, effectType: 3, dataBits00: 4, dataBits01: 1_090_519_040}
    t = %{flags: 4, unit: mob, effects: []}
    {_, [{:forced_move, guid, {x, _y, z}}], _} =
      BezgelorWorld.Spell.SupportEffects.apply(3, effect, 1, t, 0, %{id: 1}, me, [], {[t], [], []})

    assert guid == mob.guid
    {mx, _, mz} = mob.position
    {px, _, pz} = me.position
    assert :math.sqrt((x - px) ** 2 + (z - pz) ** 2) > :math.sqrt((mx - px) ** 2 + (mz - pz) ** 2) + 7.5

    # Players aren't pushed (no PvP).
    friend = %{mob | type: :player, guid: 0x2000_0005}
    t = %{flags: 4, unit: friend, effects: []}
    assert {_, [], _} = BezgelorWorld.Spell.SupportEffects.apply(3, effect, 1, t, 0, %{id: 1}, me, [], {[t], [], []})
  end

  test "threat: a damage effect's threatMultiplier and the caster's ThreatMultiplier property" do
    # Juggernaut's ThreatMultiplier (property 132) x2.75: extra threat on top of the damage.
    warrior = %{player(1, vitals: %{6 => 1000.0}) | properties: Map.put(player(1).properties, 132, 2.75)}
    actions = run(%{spell4_base_id: 38017}, warrior, [creature(1)])
    [{:damage, _, dealt}] = for {:damage, _, _} = d <- actions, do: d
    assert [{:threat, 0x4000_0001, _, {:add, extra}}] = for({:threat, _, _, _} = t <- actions, do: t)
    assert extra == round(dealt * 2.75) - dealt
  end

  # Found by the level 15 e2e run: the field's periodic proxy is flagged
  # "until removed" but the field (castMethod Aura) lasts its spellDuration;
  # read as forever, every field kept damaging forever.
  test "an until-removed effect of a spell with a duration lasts the spell's duration (Nullifier's field)" do
    actions = run(%{spell4_id: 58868}, player(4), [creature(1)])
    periodic = for {_, %{periodic: %{kind: :proxy}} = a} <- auras(actions), do: a
    assert periodic != []
    assert Enum.all?(periodic, &(&1.duration == 6_000))
  end

  test "the Geist lasts its 15 s" do
    actions = run(%{spell4_id: 36155}, player(3))
    assert [%{effect: %{dataBits00: 32944, durationTime: 15_000}}] = for({:summon_pet, _, spec} <- actions, do: spec)
  end

  # A pad's boost is cast by the rider on itself (Zone.SpeedPads): the spell's
  # modifier row aims at the primary target (targetFlags 2), so the cast has to
  # mark its own caster as the primary target.
  test "a cast that names its own caster as primary target lands a primary-target modifier on it" do
    rider = player(3)
    actions = run(%{spell4_id: 85_424, target_id: rider.guid, user_initiated: false}, rider)

    # 3000 ms: the designed duration (spell_effect_overrides.json; the client row says 1000).
    assert [{guid, %{modifier: %{property: 191, percentage: 1.5}, duration: 3_000}}] =
             for({g, %{spell4_id: 85_424} = aura} <- auras(actions), do: {g, aura})

    assert guid == rider.guid
  end

  test "the same spell without a target keeps its primary-target row off the caster" do
    # 85_424's modifier row is targetFlags 2; with no primary target there is
    # nothing for it to land on, so the rider is not boosted.
    rider = player(3)
    actions = run(%{spell4_id: 85_424, user_initiated: false}, rider)
    # Only the proxy's safe-fall (FallingDamageMultiplier, 134) lands, not the boost.
    assert [%{property: 134}] = for({_g, aura} <- auras(actions), do: aura.modifier)
  end

  test "the Stuck unstuck (SupportStuck) kills its caster: 52577 free, 53455 costing durability" do
    unit = player(1)

    assert Enum.any?(run(%{spell4_id: 52_577}, unit), &match?({:support_stuck, 0x2000_0001, true}, &1))
    assert Enum.any?(run(%{spell4_id: 53_455}, unit), &match?({:support_stuck, 0x2000_0001, false}, &1))
  end
end
