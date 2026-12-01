defmodule AutoNuke.Operator.ResistorBanks do
  @moduledoc """
  Resistor bank management.

  Resistor banks burn surplus power, but with them enabled the plant only
  targets 100% of demand — power fed to resistors is power not sold. So:
  keep them OFF while supply tracks demand, and switch them ON when
  supply overshoots 100% of demand by a sustained margin. Back OFF once
  supply is back at/below 100% of demand for a sustained stretch.

  The trigger is measured against 100% of demand (the supply/demand
  parity), not SteamFlow's *budget* target — that target shifts with the
  hour's energy pacing and drops while the plant is ahead, which would
  otherwise keep the banks stuck on until the hour rolls over.
  Undersupply never enables them — burning power while short only digs
  the hole deeper.
  """

  use GenServer
  use AutoNuke.Operator
  require Logger

  alias AutoNuke.API

  @log_prefix "[#{inspect(__MODULE__)}] " |> String.replace("AutoNuke.Operator.", "")

  # The supply/demand parity the banks protect: 100% of demand. Deviations
  # are measured against this fixed reference, not SteamFlow's pacing
  # target, whose value drifts with the hour's energy budget.
  @demand_parity 1.0

  # Enable when supply overshoots demand beyond this. The plant
  # gets in trouble at 10% over — act before that, not at it.
  @on_deviation 0.08
  # Disable when it sustains at or below this (the gap is the hysteresis):
  @off_deviation 0.06

  # Sustain requirements, in this operator's ticks (≈1 game-second each):
  @on_after 3
  @off_after 30

  defmodule State do
    defstruct high: 0, low: 0, hold: false
  end

  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, nil, opts)
  end

  @doc """
  For tasks that drive the banks by hand (loop start/stop): suspend
  automatic control, and `release/1` afterwards to resume it.
  Tolerates the operator not running at all.
  """
  def hold(server \\ __MODULE__), do: set_hold(server, true)
  def release(server \\ __MODULE__), do: set_hold(server, false)

  defp set_hold(server, enabled) do
    GenServer.call(server, {:set_hold, enabled})
  catch
    :exit, _ -> {:error, :not_running}
  end

  @impl true
  def init(nil) do
    PubSub.subscribe(self(), :ticker)
    Logger.info(@log_prefix <> "Watching for overproduction.")
    {:ok, %State{}}
  end

  @impl true
  def handle_call({:set_hold, hold}, _from, %State{} = state) do
    if hold != state.hold do
      Logger.notice(
        @log_prefix <>
          if(hold,
            do: "Holding for manual bank control.",
            else: "Resuming automatic control."
          )
      )
    end

    {:reply, :ok, %State{state | hold: hold, high: 0, low: 0}}
  end

  @impl true
  def handle_info({:tick, t}, state) when not is_my_tick(t), do: {:noreply, state}

  @impl true
  def handle_info({:tick, _}, %State{hold: true} = state), do: {:noreply, state}

  @impl true
  def handle_info({:tick, _}, %State{} = state) do
    state =
      case supply_ratio() do
        nil -> %State{state | high: 0, low: 0}
        ratio -> track(state, ratio, ratio - @demand_parity)
      end

    {:noreply, state}
  end

  defp track(%State{} = state, ratio, deviation) do
    state =
      cond do
        deviation > @on_deviation -> %State{state | high: state.high + 1, low: 0}
        # On demand or undersupplying — either way, no place for resistors:
        deviation <= @off_deviation -> %State{state | low: state.low + 1, high: 0}
        # In the hysteresis margin: hold both streaks.
        true -> %State{state | high: 0, low: 0}
      end

    cond do
      state.high == @on_after and not enabled?() ->
        Logger.warning(
          @log_prefix <>
            "Supply at #{round(ratio * 100)}% of demand, " <>
            "#{round(deviation * 100)}% over — enabling resistor banks."
        )

        enable_banks()
        state

      state.low == @off_after and enabled?() ->
        Logger.notice(@log_prefix <> "Supply back on demand — disabling resistor banks.")
        disable_banks()
        state

      true ->
        state
    end
  end

  defp supply_ratio do
    demand = API.Power.get_demand_kw()

    if demand > 0 do
      supply() / demand
    else
      nil
    end
  end

  # Net export: generator output minus the plant's own draw.
  defp supply do
    generated =
      1..3
      |> Enum.map(fn loop -> API.get_float_or_nil("GENERATOR_#{loop - 1}_KW", 0.0) end)
      |> Enum.sum()

    generated - API.Power.get_used_kw()
  end

  def enabled?, do: API.get_boolean("RESISTOR_BANKS_MAIN_SWITCH")

  def enable_banks do
    API.put("RESISTOR_BANKS_MAIN_SWITCH", true)

    API.get_json("RESISTOR_BANKS_JSON")
    |> Map.fetch!("resistors")
    |> Enum.each(fn {"Resistor_Bank_" <> num, bank} ->
      if Map.fetch!(bank, "IsInstalled") != 0 do
        API.put("RESISTOR_BANK_#{num}_SWITCH", true)
      end
    end)
  end

  def disable_banks do
    1..4 |> Enum.each(&API.put("RESISTOR_BANK_0#{&1}_SWITCH", false))
    API.put("RESISTOR_BANKS_MAIN_SWITCH", false)
  end
end
