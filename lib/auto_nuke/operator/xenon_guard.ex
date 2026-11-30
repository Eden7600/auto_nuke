defmodule AutoNuke.Operator.XenonGuard do
  @moduledoc """
  Xenon poisoning watchdog. It never commands the plant.

  The game's xenon model is documented in `AutoNuke.CoreModel` (read
  out of the decompiled game). The parts this operator relies on:

    * Xenon costs reactivity in direct proportion: fission is multiplied
      by 1 − W·xenon/100, W = 1.6 on Advanced, 1.25 otherwise. So the
      thresholds here are *costs* (fraction of fission lost), converted
      to a xenon level per difficulty: 25% is xenon 20 on Normal but
      15.6 on Advanced.
    * Iodine on hand becomes xenon later (6 h on Normal; a random 4-10 h
      per batch on Advanced), about 1:1 on the API's scale. So
      `xenon + yield × iodine` — the *committed* xenon — is a forecast
      of the coming peak (an upper bound: it ignores decay and, on
      Advanced, power-proportional burn-off in the meantime). This
      replaces the old iodine-*production* line (3.5), which on Advanced
      would have needed CORE_FACTOR ≈ 1200 to ever fire.
    * Burning xenon with extra power is a trap on Normal (no burn term
      there; the extra iodine lands 6 h later). On Advanced burn does
      scale with power, so the trap is the opposite one: a big power
      *reduction* stops the burn while iodine keeps converting, and
      xenon builds afterwards [inferred]. Change power gently.

  Watches:

    * **Wave**: current cost over 25% → warn; all-clear under 19%.
    * **Building**: committed cost over 25% → warn that it lands within
      hours; all-clear under 19%.
    * **Spiral**: rods all the way out, boron reserve gone, CORE_FACTOR
      (the game's true fission rate — CORE_STATE_CRITICALITY is only a
      temperature trend) falling and xenon still rising — nothing left.
  """

  use GenServer
  use AutoNuke.Operator
  require Logger

  alias AutoNuke.API
  alias AutoNuke.CoreModel
  alias AutoNuke.Smoother

  @log_prefix "[#{inspect(__MODULE__)}] " |> String.replace("AutoNuke.Operator.", "")

  # Net-trend detection: total change across the sample window (~30s).
  @trend_window 30

  # Reactivity cost (fraction of fission lost to xenon) that counts as a
  # wave, and the all-clear below it (hysteresis so the watch doesn't
  # flap). 0.25 / 0.19 are xenon 20 / 15 on Normal — the old thresholds.
  @cost_high 0.25
  @cost_ok 0.19

  # Below this % inserted there is no rod travel left to give.
  @min_rod_margin 10.0
  # With rods out, boron this low means no chemical reserve either.
  @min_boron 100.0

  # Re-issue the spiral alarm at most every N ticks (~2 game-minutes):
  @spiral_alarm_interval 120

  defmodule State do
    defstruct advanced?: false,
              xenon_history: nil,
              factor_history: nil,
              building: false,
              wave: false,
              next_spiral_alarm: 0
  end

  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, nil, opts)
  end

  @doc "Is a xenon wave (cost over the ceiling) in progress?"
  def wave?(pid \\ __MODULE__), do: GenServer.call(pid, :wave?)

  @doc "CORE_XENON_CUMULATIVE level at which xenon costs @cost_high of fission."
  def xenon_ceiling(advanced? \\ API.Misc.advanced?()),
    do: @cost_high * 100 / CoreModel.xenon_weight(advanced?)

  @doc """
  Xenon already on its way: current plus what the iodine on hand turns
  into. Boron is ignored (worst case on simplified, exact on Advanced).
  """
  def committed(xenon, iodine, advanced? \\ API.Misc.advanced?()),
    do: CoreModel.committed_xenon(xenon, iodine, advanced?, 0)

  @impl true
  def init(nil) do
    PubSub.subscribe(self(), :ticker)
    advanced? = API.Misc.advanced?()
    xenon = API.get_float("CORE_XENON_CUMULATIVE")
    iodine = API.get_float("CORE_IODINE_CUMULATIVE")
    factor = API.get_float("CORE_FACTOR")

    Logger.info(
      @log_prefix <>
        "Started with xenon at #{Float.round(xenon, 1)} " <>
        "(#{committed(xenon, iodine, advanced?) |> Float.round(1)} committed, " <>
        "ceiling #{xenon_ceiling(advanced?) |> Float.round(1)})."
    )

    {:ok,
     %State{
       advanced?: advanced?,
       xenon_history: Smoother.new(@trend_window) |> Smoother.add(xenon),
       factor_history: Smoother.new(@trend_window) |> Smoother.add(factor)
     }}
  end

  @impl true
  def handle_call(:wave?, _from, %State{} = state) do
    {:reply, state.wave, state}
  end

  @impl true
  def handle_info({:tick, t}, state) when not is_my_tick(t), do: {:noreply, state}

  @impl true
  def handle_info({:tick, t}, %State{} = state) do
    xenon = API.get_float("CORE_XENON_CUMULATIVE")
    iodine = API.get_float("CORE_IODINE_CUMULATIVE")
    factor = API.get_float("CORE_FACTOR")
    rods = API.get_float("RODS_POS_ACTUAL")

    state = %State{
      state
      | xenon_history: Smoother.add(state.xenon_history, xenon),
        factor_history: Smoother.add(state.factor_history, factor)
    }

    state
    |> check_spiral(xenon, rods, t)
    |> check_wave(xenon)
    |> check_building(xenon, iodine)
    |> then(&{:noreply, &1})
  end

  @doc false
  def cost(xenon, advanced?), do: 1.0 - CoreModel.xenon_factor(xenon, advanced?)

  defp trend_ready?(%Smoother{size: size, max: max}), do: size >= max

  defp pct(cost), do: "#{round(cost * 100)}%"

  # -- Spiral alarm -----------------------------------------------------------

  # `rate_of_change` extrapolates from a partial window, so a small wiggle
  # during warmup reads as a steep slope. Wait for a full window before
  # trusting the trend.
  defp check_spiral(%State{} = state, xenon, rods, t) do
    with true <- trend_ready?(state.xenon_history),
         true <- trend_ready?(state.factor_history),
         true <-
           spiral?(
             rods,
             Smoother.rate_of_change(state.xenon_history),
             Smoother.rate_of_change(state.factor_history)
           ) do
      spiral_alarm(state, xenon, t)
    else
      _ -> state
    end
  end

  # No rods left to withdraw, no boron left to filter, fission falling,
  # and xenon still climbing.
  defp spiral?(rods, xenon_slope, factor_slope) do
    rods < @min_rod_margin and xenon_slope > 0 and factor_slope < 0 and
      API.get_float("CHEM_BORON_PPM") < @min_boron
  end

  defp spiral_alarm(%State{next_spiral_alarm: next} = state, xenon, t) when t >= next do
    Logger.error(
      @log_prefix <>
        "XENON SPIRAL: xenon #{Float.round(xenon, 1)} " <>
        "(costing #{pct(cost(xenon, state.advanced?))} of fission) rising with no " <>
        "rod margin or boron left and fission falling. SCRAM and wait out the decay, " <>
        "or shed load immediately."
    )

    %State{state | next_spiral_alarm: t + @spiral_alarm_interval}
  end

  defp spiral_alarm(state, _xenon, _t), do: state

  # -- Xenon wave watch -------------------------------------------------------

  defp check_wave(%State{wave: false, advanced?: adv} = state, xenon) do
    if cost(xenon, adv) > @cost_high do
      Logger.warning(
        @log_prefix <>
          "Xenon at #{Float.round(xenon, 1)} — costing #{pct(cost(xenon, adv))} of fission. " <>
          "A wave is in progress; riding it out on rod travel and boron reserve."
      )

      %State{state | wave: true}
    else
      state
    end
  end

  defp check_wave(%State{wave: true, advanced?: adv} = state, xenon) do
    if cost(xenon, adv) < @cost_ok do
      Logger.notice(@log_prefix <> "Xenon down to #{Float.round(xenon, 1)} — wave passed.")
      %State{state | wave: false}
    else
      state
    end
  end

  # -- Committed xenon (forecast) ---------------------------------------------

  defp check_building(%State{advanced?: adv} = state, xenon, iodine) do
    coming = committed(xenon, iodine, adv)
    coming_cost = cost(coming, adv)

    cond do
      # During a wave the wave warning already says it; this is the early one.
      not state.building and not state.wave and coming_cost > @cost_high ->
        Logger.warning(
          @log_prefix <>
            "Xenon building: #{Float.round(iodine, 1)} iodine on hand brings xenon " <>
            "toward #{Float.round(coming, 1)} (#{pct(coming_cost)} of fission) " <>
            "within #{arrival(adv)}. " <> advice(adv)
        )

        %State{state | building: true}

      state.building and coming_cost < @cost_ok ->
        Logger.notice(@log_prefix <> "Committed xenon back down to #{Float.round(coming, 1)}.")
        %State{state | building: false}

      true ->
        state
    end
  end

  defp advice(true = _advanced?),
    do: "Hold power steady — don't cut it hard; on Advanced that stops the burn-off."

  defp advice(false), do: "Hold power steady; more boron cuts the conversion."

  defp arrival(true = _advanced?), do: "4-10 game hours"
  defp arrival(false), do: "~6 game hours"
end
