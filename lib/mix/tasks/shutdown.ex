defmodule Mix.Tasks.AutoNuke.Shutdown do
  @moduledoc "Stop the entire reactor"
  @shortdoc "Stop the reactor"

  use Mix.Task
  alias AutoNuke.API
  alias AutoNuke.API.SteamGen
  alias AutoNuke.TaskUI, as: UI
  alias AutoNuke.Operator, as: Op
  alias Mix.Tasks.AutoNuke.Startup

  @loops 1..3
  @steam_gens SteamGen.all()
  @primary_pumps @loops |> Enum.map(&API.Pumps.primary/1)
  @secondary_pumps @loops |> Enum.map(&API.Pumps.secondary/1)
  @condenser_cooling API.Pumps.condenser_cooling()
  @core API.Vessels.core_vessel()

  @remote_operators %{
    core_temp: {Op.CoreTemp, "Core Temperature Operator"},
    control_rods: {Op.ControlRods, "Control Rods Operator"},
    primary_pumps: {Op.PrimaryPumps, "Primary Pumps Operator"},
    steam_flow: {Op.SteamFlow, "Steam Flow Operator"},
    vacuum_tank: {Op.VacuumTank, "Vacuum Tank Operator"},
    condenser_cooling: {Op.CondenserCooling, "Condenser Cooling Operator"},
    boron_level: {Op.BoronLevel, "Boron Level Operator"},
    resistor_banks: {Op.ResistorBanks, "Resistor Banks Operator"},
    pressurizer: {Op.Pressurizer, "Pressurizer Operator"}
  }

  def run([]) do
    node = AutoNuke.PlantNode.find("auto_nuke.shutdown")

    UI.init()
    UI.log_to_file("startup.log")

    reduce_throttle(node)
    Startup.enable_resistor_bank()
    open_breakers()
    set_shutdown_mode()

    # ResistorBanks goes first — shutdown drives the banks itself and the
    # operator would fight it once the supply ratio collapses.
    disable_remotes(node, [
      :resistor_banks,
      :core_temp,
      :control_rods,
      :primary_pumps,
      :steam_flow,
      :boron_level
    ])

    stop_boron_changes()
    insert_control_rods()
    set_full_bypass()
    set_max_pump_speed()

    wait_for_low_steam()
    disable_remotes(node, [:vacuum_tank])
    stop_vacuum_pump()
    dump_steam_generator_pressure(node)

    wait_core_cooldown()

    # The pressurizer operator would fight the vent and spray we're
    # about to open to depressurise.
    disable_remotes(node, [:pressurizer])
    stop_pressurizer()

    disable_remotes(node, [:condenser_cooling])
    stop_all_pumps()
    isolate_all_loops()
    disable_resistor_banks()
  end

  @min_power_level Op.SteamFlow.Turbine.allowed_power_levels().first

  def reduce_throttle(node) do
    mscvs = @steam_gens |> Enum.map(& &1.mscv)

    if running?(node, Op.SteamFlow) do
      UI.tablet("AutoNuke Remote Control")
      steam_flow = {Op.SteamFlow, node}

      UI.set_wait(
        "Steam Flow Target Override",
        "SET TO 0%",
        fn -> Op.SteamFlow.get_target_override(steam_flow) == {{0.0, :ratio}, :never} end,
        fn -> Op.SteamFlow.set_target_override_percent(0, :never, steam_flow) end
      )
    else
      # Nobody is driving the valves — close them ourselves.
      UI.console("Steam Generator")
      UI.notice("Steam Flow operator is not running; closing MSCVs directly.")
      Enum.each(mscvs, &UI.Valves.set(&1, @min_power_level, wait: false))
    end

    UI.wait(
      "Main Steam Control Valves",
      "#{@min_power_level}% OR LOWER",
      fn ->
        mscvs
        |> Enum.map(&API.Valves.get_open_percent/1)
        |> Enum.all?(&(&1 <= @min_power_level))
      end
    )
  end

  # Operators are optional: the TUI starts them all off, and any of them
  # can be disabled by hand. Shutdown must cope with their absence.
  defp running?(node, module) do
    remote(node, fn -> is_pid(Process.whereis(module)) end)
  end

  defp open_breakers do
    UI.console("Generation & Distribution")

    @loops
    |> Enum.each(fn loop ->
      UI.wait("Turbine 0#{loop} Circuit Breaker", "OPEN", fn ->
        API.get_boolean("GENERATOR_#{loop - 1}_BREAKER")
      end)
    end)
  end

  defp set_shutdown_mode do
    UI.console("Fuel")

    UI.set_wait(
      "Operating Mode",
      "SHUTDOWN",
      fn -> API.get_string("CORE_OPERATION_MODE") == "SHUTDOWN" end,
      fn -> API.put("CORE_OPERATION_MODE", "SHUTDOWN") end
    )
  end

  defp disable_remotes(node, remotes) do
    UI.tablet("AutoNuke Remote Control")

    remotes
    |> Enum.each(fn key ->
      {module, name} = @remote_operators |> Map.fetch!(key)

      if running?(node, module) do
        UI.set_wait(
          name,
          "DISABLE",
          remote_fn(node, fn ->
            !(Process.whereis(module) in PubSub.subscribers(:ticker))
          end),
          remote_fn(node, fn ->
            PubSub.unsubscribe(module, :ticker)
          end)
        )
      else
        UI.set(name, "NOT RUNNING")
      end
    end)
  end

  defp stop_boron_changes do
    UI.console("Chemical Treatment")

    dosing_pump = API.Pumps.boron_dosing()
    filter_pump = API.Pumps.boron_filter()

    UI.set_wait(
      "Boron Dosing",
      "SET TO 0",
      fn -> API.Pumps.get_actual_speed(dosing_pump) < 0.1 end,
      fn -> API.Pumps.set_speed(dosing_pump, 0) end
    )

    UI.set_wait(
      "Ion Filter",
      "SET TO 0%",
      fn -> API.Pumps.get_actual_speed(filter_pump) < 0.1 end,
      fn -> API.Pumps.set_speed(filter_pump, 0) end
    )
  end

  defp insert_control_rods do
    UI.console("Reactor Core")

    # The min is in case they're already set to 100.
    initial = get_rods() |> min(99.9)

    UI.set_wait(
      "Control Rod Height",
      "SET TO 100.0",
      fn -> get_rods() != initial end,
      fn -> set_rods(100.0) end
    )
  end

  defp set_full_bypass do
    UI.console("Generation & Distribution")
    @steam_gens |> Enum.each(fn sg -> sg.bypass |> UI.Valves.set(100, wait: false) end)

    UI.console("Steam Generator")
    @steam_gens |> Enum.each(fn sg -> sg.mscv |> UI.Valves.set(0, wait: false) end)
  end

  defp set_max_pump_speed do
    UI.console("Coolant System")

    @primary_pumps
    |> Enum.each(fn pump ->
      if API.Pumps.get_active?(pump) do
        UI.Pumps.set_speed(pump, 100, wait: false)
      end
    end)
  end

  defp wait_for_low_steam do
    UI.console("Steam Generator")

    steam_out = SteamGen.get_total_outlet()

    UI.ProgressBar.wait(
      config: UI.ProgressBar.Config.target(max(steam_out, 50), min(steam_out, 50), " kg/min", 1),
      label: "Total Steam",
      current_fn: &SteamGen.get_total_outlet/0,
      done_fn: &(&1 <= 50)
    )
  end

  defp dump_steam_generator_pressure(node) do
    UI.tablet("AutoNuke Remote Control")

    @loops
    |> Enum.filter(&running?(node, Module.concat(Op.SecondaryFill, "L#{&1}")))
    |> Enum.filter(&Op.SecondaryFill.is_active?({&1, node}))
    |> Enum.each(fn loop ->
      UI.set_wait(
        "Secondary Fill Operator L#{loop}",
        "SET BOOST MODE",
        fn -> Op.SecondaryFill.boost_mode_active?({loop, node}) end,
        fn -> Op.SecondaryFill.set_boost_mode({loop, node}, :never) end
      )
    end)

    UI.console("Steam Generator")

    @steam_gens
    |> Enum.each(fn steam_gen ->
      UI.set_wait(
        "Pressure Relief Vent 0#{steam_gen.loop}",
        "OPEN",
        fn -> SteamGen.get_vent_open?(steam_gen) end,
        fn -> SteamGen.set_vent_open(steam_gen, true) end
      )
    end)

    # Cool down BEFORE draining — an empty steam generator has no water
    # left to read a temperature from (and one that IS already empty
    # counts as cool).
    @steam_gens
    |> Enum.each(fn steam_gen ->
      temp = SteamGen.get_temperature(steam_gen)

      UI.ProgressBar.wait(
        config: UI.ProgressBar.Config.target(max(temp, 100), 60, "°C", 1),
        label: "Temperature",
        current_fn: fn -> SteamGen.get_temperature(steam_gen) end,
        done_fn: &(&1 <= 60 || SteamGen.dry?(steam_gen))
      )
    end)

    @steam_gens
    |> Enum.each(fn steam_gen ->
      UI.ProgressBar.wait(
        config: UI.ProgressBar.Config.target(70, 1, " bar", 1),
        label: "Pressure",
        current_fn: fn -> SteamGen.get_pressure(steam_gen) end,
        done_fn: &(&1 < 1.01)
      )
    end)

    @steam_gens
    |> Enum.each(fn steam_gen ->
      UI.set_wait(
        "Pressure Relief Vent 0#{steam_gen.loop}",
        "SHUT",
        fn -> !SteamGen.get_vent_open?(steam_gen) end,
        fn -> SteamGen.set_vent_open(steam_gen, false) end
      )
    end)

    # Cold and depressurised — only now do the drains open, and since
    # the plant is going offline they STAY open.  That means the fill
    # operators must stand down and the feedwater must stop now, or
    # they'd pump the secondary inventory out of the drains.
    @steam_gens
    |> Enum.map(& &1.drain_valve)
    |> UI.Valves.bulk_open()

    @loops
    |> Enum.each(&AutoNuke.LoopIntent.set_stopped(&1, {AutoNuke.LoopIntent, node}))

    @secondary_pumps |> Enum.each(&UI.Pumps.stop/1)
  end

  defp stop_vacuum_pump do
    UI.console("Condenser")

    UI.set_wait(
      "Vacuum Pump",
      "OFF",
      fn -> !API.get_boolean("CONDENSER_VACUUM_PUMP_ACTIVE") end,
      fn -> API.put("CONDENSER_VACUUM_PUMP_START_STOP", "STOP") end
    )
  end

  defp wait_core_cooldown do
    UI.console("Reactor Core")

    initial = get_core_temp()
    target = 50

    # This is semi-redundant, since we already waited for
    # the steam generators to cool to 50°C.
    UI.set("Internal Temperature", "COOL TO #{target}°C")

    UI.ProgressBar.wait(
      config: UI.ProgressBar.Config.target(initial, target, "°C"),
      label: "Core Temp",
      current_fn: &get_core_temp/0,
      done_fn: &(&1 <= target)
    )

    UI.wait("Status", "WAIT FOR BELOW CRITICAL MASS", fn ->
      !API.get_boolean("CORE_CRITICAL_MASS_REACHED")
    end)
  end

  defp stop_pressurizer do
    UI.console("Pressurizer")

    UI.wait(
      "Heating Power",
      "OFF",
      fn -> !API.get_boolean("PRESSURIZER_HEATERS_ON") end
    )

    [
      API.Valves.pzr_cooling(),
      API.Valves.pzr_vent()
    ]
    |> UI.Valves.bulk_open()

    pzr = API.Vessels.pressurizer()
    start_temp = API.Vessels.get_temperature(pzr)

    UI.ProgressBar.wait(
      config: UI.ProgressBar.Config.target(max(start_temp, 101), 100, "°C"),
      label: "PZR Temp",
      current_fn: fn -> API.Vessels.get_temperature(pzr) end,
      done_fn: &(&1 < 100)
    )

    start_pressure = API.Vessels.get_pressure(pzr)

    UI.ProgressBar.wait(
      config: UI.ProgressBar.Config.target(max(start_pressure, 160), 1, "bar", 1),
      label: "PZR Pressure",
      current_fn: fn -> API.Vessels.get_pressure(pzr) end,
      done_fn: &(&1 <= 1.1)
    )
  end

  defp stop_all_pumps do
    UI.console("Coolant System")
    @primary_pumps |> Enum.each(&UI.Pumps.stop/1)

    UI.console("Steam Generator")
    @secondary_pumps |> Enum.each(&UI.Pumps.stop/1)

    UI.console("Condenser")
    @condenser_cooling |> UI.Pumps.stop()
  end

  # No loop is in service anymore: their isolation valves close, always.
  defp isolate_all_loops do
    UI.console("Coolant System")

    @loops
    |> Enum.flat_map(&API.Valves.loop_isolation_valves/1)
    |> Enum.filter(&(API.Valves.get_open_percent(&1) > 0))
    |> case do
      [] -> UI.success("All loop isolation valves are closed.")
      open -> UI.Valves.bulk_close(open)
    end
  end

  def disable_resistor_banks do
    UI.console("Generation & Distribution")

    UI.set_wait(
      "Resistor Bank Main Switch",
      "OFF",
      fn -> !API.get_boolean("RESISTOR_BANKS_MAIN_SWITCH") end,
      fn -> API.put("RESISTOR_BANKS_MAIN_SWITCH", false) end
    )

    1..4
    |> Enum.each(fn bank ->
      UI.set_wait(
        "Resistor Bank Switch 0#{bank}",
        "OFF",
        fn -> !API.get_boolean("RESISTOR_BANK_0#{bank}_SWITCH") end,
        fn -> API.put("RESISTOR_BANK_0#{bank}_SWITCH", false) end
      )
    end)

    UI.notice("Reminder: Transformers may need to be disabled for maintenance.")
  end

  defp remote_fn(node, fun), do: fn -> remote(node, fun) end

  defp remote(node, fun) do
    me = self()
    ref = make_ref()
    Node.spawn_link(node, fn -> send(me, {:remote, ref, fun.()}) end)

    receive do
      {:remote, ^ref, result} -> result
    end
  end

  defp get_core_temp, do: @core |> API.Vessels.get_temperature()

  defp get_rods, do: API.get_float("RODS_POS_ACTUAL")
  defp set_rods(value), do: API.put("RODS_ALL_POS_ORDERED", value)
end
