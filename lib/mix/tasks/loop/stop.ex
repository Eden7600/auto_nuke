defmodule Mix.Tasks.AutoNuke.Loop.Stop do
  @moduledoc "Stop a single loop in a running reactor"
  @shortdoc "Stop a loop"

  use Mix.Task
  alias AutoNuke.API
  alias AutoNuke.API.SteamGen
  alias AutoNuke.TaskUI, as: UI
  alias AutoNuke.Operator.{CoreTemp, ResistorBanks, SteamFlow}
  alias Mix.Tasks.AutoNuke.Startup

  def run([loop]) do
    loop
    |> UI.parse_loop()
    |> stop()
  end

  @loop_emoji "\u{1F501}"

  def stop(loop) do
    remote_node = AutoNuke.PlantNode.find("auto_nuke.loop.stop <loop>")
    steam_flow_pid = {SteamFlow, remote_node}
    core_temp_pid = {CoreTemp, remote_node}
    steam_gen = SteamGen.for_loop(loop)

    UI.init()
    IO.puts("#{@loop_emoji} Stopping loop #{loop} #{@loop_emoji}")
    UI.log_to_file("startup.log")

    UI.tablet("AutoNuke Remote Control")
    UI.Operators.resistor_banks_hold({ResistorBanks, remote_node})

    Startup.enable_resistor_bank()

    UI.tablet("AutoNuke Remote Control")

    UI.set_wait(
      "Steam Flow Operator",
      "REMOVE LOOP #{loop}",
      fn -> loop not in SteamFlow.get_loops(steam_flow_pid) end,
      fn -> SteamFlow.remove_loop(loop, steam_flow_pid) end
    )

    UI.set_wait(
      "Core Temperature Operator",
      "REMOVE LOOP #{loop}",
      fn -> loop not in CoreTemp.get_loops(core_temp_pid) end,
      fn -> CoreTemp.remove_loop(loop, core_temp_pid) end
    )

    UI.wait("Turbine 0#{loop} Circuit Breaker", "OPEN", fn ->
      API.get_boolean("GENERATOR_#{loop - 1}_BREAKER")
    end)

    UI.console("Generation & Distribution")

    UI.console("Generation & Distribution")
    steam_gen.bypass |> UI.Valves.set(100, wait: false)

    UI.console("Steam Generator")
    steam_gen.mscv |> UI.Valves.set(0, wait: false)

    UI.console("Coolant System")
    API.Pumps.primary(loop) |> UI.Pumps.stop()

    UI.console("Steam Generator")

    UI.set_wait(
      "Pressure Relief Vent 0#{loop}",
      "OPEN",
      fn -> SteamGen.get_vent_open?(steam_gen) end,
      fn -> SteamGen.set_vent_open(steam_gen, true) end
    )

    temp = SteamGen.get_temperature(steam_gen)

    UI.ProgressBar.wait(
      config: UI.ProgressBar.Config.target(max(temp, 100), 60, "°C", 1),
      label: "Temperature",
      current_fn: fn -> SteamGen.get_temperature(steam_gen) end,
      done_fn: &(&1 <= 60 || SteamGen.dry?(steam_gen))
    )

    UI.ProgressBar.wait(
      config: UI.ProgressBar.Config.target(70, 1, " bar", 1),
      label: "Pressure",
      current_fn: fn -> SteamGen.get_pressure(steam_gen) end,
      done_fn: &(&1 < 1.01)
    )

    UI.set_wait(
      "Pressure Relief Vent 0#{loop}",
      "SHUT",
      fn -> !SteamGen.get_vent_open?(steam_gen) end,
      fn -> SteamGen.set_vent_open(steam_gen, false) end
    )

    UI.console("Coolant System")
    API.Pumps.secondary(loop) |> UI.Pumps.stop()
    API.Valves.loop_isolation_valves(loop) |> UI.Valves.bulk_close()

    UI.tablet("AutoNuke Remote Control")
    UI.Operators.resistor_banks_release({ResistorBanks, remote_node})
  end
end
