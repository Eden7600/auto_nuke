defmodule AutoNuke.Operator.BoronLevel do
  @moduledoc """
  Manages boron, with a strategy chosen by difficulty because the game
  runs a different core model on Advanced (see `AutoNuke.CoreModel`).

  ## `:boron_heavy` (Apprentice/Easy/Normal)

  Dose until the rods sit mostly out (~25-40% inserted) and let boron
  carry the absorption. On the simplified model boron really does fight
  xenon, twice over: it subtracts ppm/7200 from iodine made every cycle,
  and cuts the xenon each iodine batch becomes by 1% per 100 ppm
  (game CalibracionNucleo.cs:103-117). It costs no extra wear there up to
  ~2600 ppm (`CoreModel.chemistry_wear_factor/2`). The boron is also a
  reserve: when xenon drives the rods to the bottom, filtering it out is
  the "big extra control rod" that keeps the reaction alive.

  ## `:trim` (Advanced)

  On Advanced boron has **no** effect on iodine or xenon (both functions
  above return early when not simplified), and core wear is lowest at
  the operative 1000 ppm, doubling by 0 or 2000 ppm
  (CalibracionNucleo.cs:131, CConfiguracion.cs:4925). So boron is only a
  slow trim: home on 1000 ppm while the rods have room to absorb the
  change, dose only when the rods are nearly bottomed in
  (`@trim_dose_engage`), filter only when they're nearly all the way out.

  Boron's reactivity effect is linear and multiplicative: fission × (1 −
  ppm/3500), zero at 3500 — it doesn't saturate (CMotorReactor.cs:9294).
  It also scales the rods' leverage, which is why ControlRods
  gain-schedules on it.

  ## Lag

  Boron is the plant's strongest and slowest actuator: it keeps acting
  for minutes after the pumps stop, long after the rods have run out of
  travel chasing it. Three things keep that lag from turning into a
  dose → overshoot → filter → overshoot limit cycle (seen in the wild
  as ±25°C temperature swings, tui.log 6+23:45–59):

    * The rod bands have hysteresis: dosing engages past `@dose_engage`
      and keeps working until the rods are back out past
      `@dose_release`; filtering likewise between `@filter_engage` and
      `@filter_release`. Lag-driven overshoot lands in a band, not on
      the opposite trigger.
    * Rates are gentle: dosing tops out at `@dosing_max_rate` and the
      filter ramps up no faster than `@filter_slew` per tick (shutting
      it down is always immediate).
    * Both pumps are gated on temperature: never dose while the core is
      already below its target, never filter while it's above. The gate
      breaks the cycle at both reversal points.
  """

  use GenServer
  use AutoNuke.Operator
  require Logger

  defmodule State do
    @enforce_keys [:dosing_rate, :filter_rate]
    defstruct(
      strategy: :boron_heavy,
      dosing_rate: nil,
      filter_rate: nil,
      dosing: false,
      filtering: false,
      temp_target: nil,
      filter_ready: false,
      next_ready_check: 0,
      next_pump_check: nil
    )
  end

  alias AutoNuke.API
  alias AutoNuke.CoreModel

  @log_prefix "[#{inspect(__MODULE__)}] " |> String.replace("AutoNuke.Operator.", "")

  # At 3500 ppm boron absorbs *everything* — fission stops (game
  # CConfiguracion.cs:4923). Never dose up to it.
  @dosing_max_ppm 3500

  # Rod-position bands, with hysteresis (see the moduledoc): dosing
  # engages when rods sink past @dose_engage and works until they're
  # back out past @dose_release...
  @dose_engage 40
  @dose_release 30
  # ...and filtering engages when a xenon wave pushes rods under
  # @filter_engage, spending the reserve until they're back past
  # @filter_release.
  @filter_engage 5
  @filter_release 15

  # :trim (Advanced) bands.  1000 ppm puts fresh fuel's rods around 84%
  # (fitted from live readings), so dosing waits until they're nearly
  # bottomed — a bay is dead at ~96% (13 per % × 8 rods vs 100 particles).
  @trim_dose_engage 92
  @trim_dose_release 88
  # Homing on 1000 ppm runs only while the rods can take up the change:
  # filtering adds reactivity (rods go deeper) — stop before the dose
  # band; dosing removes it (rods come out) — stop before the filter band.
  @homing_filter_max_rods 85
  @homing_dose_min_rods 20
  # Within this of 1000 ppm, leave boron alone.
  @homing_deadband 100
  # Deliberately slow: homing is a wear optimisation, not control.
  @homing_dose_rate 1
  @homing_filter_rate 5

  # Boron trims on a tens-of-minutes timescale; anything faster than
  # this outruns the temperature loop (rods slew ~2%/tick at best).
  @dosing_max_rate 10
  # Filtration may ramp up at most this many %-points per tick.
  @filter_slew 5

  # The temperature gate (moduledoc): how far past the core target the
  # temperature may sit before dosing (below) or filtering (above) is
  # held off.
  @temp_gate 1.0

  # Peform ready check once every 10 in-game seconds:
  tps = AutoNuke.Ticker.ticks_per_second()
  @ready_check_interval 10 * tps
  # If filter pump does not turn on within 10 seconds, begin issuing warnings:
  @pump_check_interval 10 * tps

  @dosing_pump API.Pumps.boron_dosing()
  @filter_pump API.Pumps.boron_filter()

  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, nil, opts)
  end

  def get_dosing_rate, do: GenServer.call(__MODULE__, :get_dosing_rate)
  def get_filter_rate, do: GenServer.call(__MODULE__, :get_filter_rate)

  @impl true
  def init(nil) do
    using_chemicals?()
    |> maybe_init()
  end

  defp maybe_init(false) do
    Logger.info(@log_prefix <> "Chemicals not enabled (or no pumps installed).  Going to sleep.")
    {:ok, nil, :hibernate}
  end

  defp maybe_init(true) do
    boron = get_boron_ppm()
    filter_rate = @filter_pump |> API.Pumps.get_ordered_speed()
    dose_rate = @dosing_pump |> API.Pumps.get_ordered_speed()

    # A pump already running (e.g. across a handoff) means its band is
    # already engaged.
    strategy = if API.Misc.advanced?(), do: :trim, else: :boron_heavy

    state = %State{
      strategy: strategy,
      dosing_rate: dose_rate,
      filter_rate: filter_rate,
      dosing: dose_rate > 0,
      filtering: filter_rate > 0
    }

    PubSub.subscribe(self(), :ticker)
    PubSub.subscribe(self(), :core_temp)

    Logger.info([
      @log_prefix,
      "Started (#{strategy} strategy) with boron at #{boron} ppm,",
      " dosing at #{dose_rate} g/min,",
      " and filtration at #{filter_rate}%."
    ])

    {:ok, state}
  end

  @impl true
  def handle_call(:get_dosing_rate, _from, %State{dosing_rate: rate} = state) do
    {:reply, rate, state}
  end

  @impl true
  def handle_call(:get_filter_rate, _from, %State{filter_rate: rate} = state) do
    {:reply, rate, state}
  end

  @impl true
  def handle_info({:core_temp, t}, %State{} = state) do
    {:noreply, %State{state | temp_target: t}}
  end

  @impl true
  def handle_info({:tick, t}, state) when not is_my_tick(t), do: {:noreply, state}

  @impl true
  def handle_info({:tick, t}, %State{} = state) do
    rods = API.get_float("RODS_POS_ACTUAL")
    temp_error = get_temp_error(state)

    {:noreply,
     state
     |> tick_dosing(rods, temp_error)
     |> tick_filter(rods, temp_error, t)}
  end

  # How far the core sits above (+) or below (-) its published target,
  # or nil when no target has been published to gate on.
  defp get_temp_error(%State{temp_target: nil}), do: nil

  defp get_temp_error(%State{temp_target: target}) do
    API.Vessels.core_vessel()
    |> API.Vessels.get_temperature()
    |> Kernel.-(target)
  end

  defp tick_dosing(%State{dosing_rate: old, strategy: strategy} = state, rods, temp_error) do
    ppm = get_boron_ppm()
    engaged = dosing_engaged?(rods, state.dosing, strategy)

    wanted =
      if engaged,
        do: dosing_rate_for(rods, ppm, strategy),
        else: homing_rate(:dose, strategy, rods, ppm)

    gated = wanted > 0 and dosing_gated?(temp_error)
    new = if gated, do: 0, else: wanted

    state = %State{state | dosing: engaged}

    if new != old do
      why = if gated, do: " (holding: core under target)", else: ""
      Logger.info(@log_prefix <> "Changing dosing rate from #{old} to #{new} g/min#{why}.")
      @dosing_pump |> API.Pumps.set_speed(new)
      %State{state | dosing_rate: new}
    else
      state
    end
  end

  defp tick_filter(%State{filter_rate: old} = state, rods, temp_error, t) do
    state = ready_check(state, t)
    ppm = get_boron_ppm()
    engaged = filtering_engaged?(rods, state.filtering)

    wanted =
      if engaged,
        do: filter_rate_for(rods, ppm),
        else: homing_rate(:filter, state.strategy, rods, ppm)

    gated = wanted > 0 and filter_gated?(temp_error)
    wanted = if gated, do: 0, else: wanted

    # Ramp up gently; shutting down is always immediate.
    new = min(wanted, old + @filter_slew)
    state = %State{state | filtering: engaged}

    if new != old do
      cond do
        state.filter_ready || new == 0 ->
          why = if gated, do: " (holding: core over target)", else: ""
          Logger.info(@log_prefix <> "Changing filter speed from #{old}% to #{new}%#{why}.")
          @filter_pump |> API.Pumps.set_speed(new)

        true ->
          Logger.error(@log_prefix <> "Filtration not ready!  Cannot change speed to #{new}%.")
          @filter_pump |> API.Pumps.set_speed(0)
      end

      %State{state | filter_rate: new}
    else
      state
    end
    |> pump_check(t, new)
  end

  defp using_chemicals? do
    [@dosing_pump, @filter_pump] |> Enum.any?(&API.Pumps.installed?/1)
  end

  def get_boron_ppm, do: API.get_float("CHEM_BORON_PPM")

  # Band hysteresis: the threshold that applies depends on whether the
  # band is currently engaged.
  @doc false
  def dosing_engaged?(rods, engaged, strategy \\ :boron_heavy)
  def dosing_engaged?(rods, false, :boron_heavy), do: rods > @dose_engage
  def dosing_engaged?(rods, true, :boron_heavy), do: rods > @dose_release
  def dosing_engaged?(rods, false, :trim), do: rods > @trim_dose_engage
  def dosing_engaged?(rods, true, :trim), do: rods > @trim_dose_release

  @doc false
  def filtering_engaged?(rods, false), do: rods < @filter_engage
  def filtering_engaged?(rods, true), do: rods < @filter_release

  # The temperature gate: boron cools, so dosing while already under
  # target digs the hole deeper — and filtering heats, so the converse.
  # With no published target (nil) there is nothing to gate on.
  @doc false
  def dosing_gated?(nil), do: false
  def dosing_gated?(temp_error), do: temp_error < -@temp_gate

  @doc false
  def filter_gated?(nil), do: false
  def filter_gated?(temp_error), do: temp_error > @temp_gate

  @doc false
  def dosing_rate_for(rods, ppm, strategy \\ :boron_heavy) do
    release = if strategy == :trim, do: @trim_dose_release, else: @dose_release
    dosing_rate_from(rods, ppm, release)
  end

  defp dosing_rate_from(rods, _ppm, release) when rods <= release, do: 0

  defp dosing_rate_from(rods, ppm, release) do
    # Square curve from 0 g/min at the release line up to max at 100%:
    (@dosing_max_rate * ((rods - release) / (100 - release)) ** 2)
    |> ceil()
    # Limit our rate to whatever rate will get us to 3500 ppm.
    |> min((@dosing_max_ppm - ppm) |> floor())
    |> max(0)
  end

  @doc false
  def filter_rate_for(rods, _ppm) when rods >= @filter_release, do: 0

  def filter_rate_for(rods, ppm) do
    # Square curve from 0% at the release line up to 100% at 0% rods:
    (100 * ((@filter_release - rods) / @filter_release) ** 2)
    |> ceil()
    # Below 100 ppm, start throttling back.
    |> min(ppm |> floor())
    |> max(0)
    |> min(100)
  end

  @doc """
  :trim strategy only: slow drift toward the wear-neutral 1000 ppm
  (CoreModel.boron_operative/0), only while the rods have room to absorb
  the reactivity change. Returns a rate for `action` (:dose or :filter), or 0.
  """
  def homing_rate(action, strategy, rods, ppm)

  def homing_rate(:filter, :trim, rods, ppm)
      when rods < @homing_filter_max_rods do
    if ppm > CoreModel.boron_operative() + @homing_deadband,
      do: @homing_filter_rate,
      else: 0
  end

  def homing_rate(:dose, :trim, rods, ppm)
      when rods > @homing_dose_min_rods do
    if ppm < CoreModel.boron_operative() - @homing_deadband,
      do: @homing_dose_rate,
      else: 0
  end

  def homing_rate(_action, _strategy, _rods, _ppm), do: 0

  defp ready_check(%State{next_ready_check: next} = state, curr) when curr < next, do: state

  @filter_valves [
    API.Valves.ion_inlet(),
    API.Valves.ion_outlet()
  ]
  defp ready_check(%State{} = state, t) do
    not_ready = fn vs, is_are ->
      Logger.warning("Ion filtration not ready: #{vs} valve #{is_are} closed.")
      false
    end

    case @filter_valves |> Enum.reject(&API.Valves.get_opened?/1) do
      [] ->
        true

      [v] ->
        not_ready.(v.short_name, "is")

      valves ->
        valves
        |> Enum.map(& &1.short_name)
        |> Enum.join(" and ")
        |> then(&not_ready.(&1, "are"))
    end
    |> then(fn r when is_boolean(r) ->
      %State{state | filter_ready: r, next_ready_check: t + @ready_check_interval}
    end)
  end

  # No filtration requested, disable checks if enabled:
  defp pump_check(%State{next_pump_check: t} = state, _, 0) do
    case t do
      nil -> state
      _ -> %State{state | next_pump_check: nil}
    end
  end

  # We just started asking for filtration, schedule the first check:
  defp pump_check(%State{next_pump_check: nil} = state, t, f) when f > 0 do
    %State{state | next_pump_check: t + @pump_check_interval}
  end

  # Not time for another check yet:
  defp pump_check(%State{next_pump_check: next} = state, curr, _)
       when is_integer(next) and curr < next, do: state

  # Filtration is requested, and it's time for a check:
  defp pump_check(%State{} = state, t, f) when f > 0 do
    if @filter_pump |> API.Pumps.get_actual_speed() < 1.0 do
      Logger.error("Filtration pump not activating.  Check ion exchange switch.")
    end

    %State{state | next_pump_check: t + @pump_check_interval}
  end
end
