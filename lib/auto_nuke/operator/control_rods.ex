defmodule AutoNuke.Operator.ControlRods do
  use GenServer
  use AutoNuke.Operator
  require Logger

  defmodule State do
    @enforce_keys [:banks, :target, :axis, :mode, :last_temp, :last_rods, :temp_history]
    defstruct(@enforce_keys ++ [governed: false, advanced?: false, profile: nil])
  end

  alias AutoNuke.ControlAxis
  alias AutoNuke.API
  alias AutoNuke.CoreModel
  alias AutoNuke.Smoother
  alias AutoNuke.Tolerance

  # Gain scheduling — the main defence against rod hunting.
  #
  # In the game, a 1% rod move changes the fission rate (CORE_FACTOR) by
  # an amount proportional to the chemistry multiplier B·X·I: boron
  # (1 − ppm/3500), xenon and iodine (CoreModel.plant_gain/4, game
  # CMotorReactor.cs:2490-2495). That multiplier swings ~5x between 1000
  # and 3000 ppm and drops further as xenon builds, so a PID with fixed
  # gains is too hot at low boron (overshoot → hunt) and too sluggish at
  # high boron. Each tick the gains are rescaled by gain_ref / gain_now,
  # keeping the loop's effective gain where it was tuned.
  #
  # Profiles are {kp, ki, gain the kp/ki were tuned at}. The boron profile
  # was tuned on the boron-heavy plant around 3000 ppm with little xenon.
  @boron_profile {0.05, 0.005, 1.0 - 3000 / 3500}
  @no_boron_profile {0.0005, 0.00005, 1.0}
  # Never rescale beyond this factor either way (guards a near-zero gain
  # — e.g. boron near 3500 — from producing absurd gains).
  @max_gain_scale 10.0

  @log_prefix "[#{inspect(__MODULE__)}] " |> String.replace("AutoNuke.Operator.", "")
  @core API.Vessels.core_vessel()
  @all_banks 1..9

  # Rods take time to move.  Try to keep our ordered rod height close to
  # actual.  Measured rod slew is ~2.2%/tick when orders run ahead
  # (tui.log 6+23:57), so 2.5 lets the rods use their real speed where
  # 1.0 was silently halving it.
  @rods_clamping 2.5

  # Slew governor: the hard ceiling on how fast core temperature may
  # rise or fall.  Chasing a distant target (or a boron transient) the
  # PID will happily leave the core slewing hard and then fight the
  # overshoot.  The governor steps in first: past the cap, rod moves
  # that would speed the slew up are refused and the excess is braked
  # out, never more than @rods_clamping per tick (ordering faster than
  # the rods physically move is wasted anyway).  Two triggers:
  #
  #   * Temperature rate over ±@max_temp_rate °C/tick, braked at
  #     @rate_brake_gain rod-% per °C/tick of excess.  This is the
  #     everyday limit: the 6+23:54–58 boron swing slewed ~2.7°C/tick.
  #   * CORE_STATE_CRITICALITY over ±@max_reactivity — despite the name
  #     it is not reactivity: the game computes it as a 20-sample average
  #     of core-temperature change, clamped ±5 and pinned at -5 before
  #     critical mass (CMotorReactor.cs:3933). It never left ±1 during
  #     that same 50°C swing, so it serves only as a smoothed-rate
  #     backstop, braked at @brake_gain rod-% per unit. (The true fission
  #     rate is CORE_FACTOR — see AutoNuke.CoreModel.)
  #
  # Not Tolerance-scaled: this is a safety limit, not command comfort.
  @max_temp_rate 0.5
  @rate_brake_gain 2.0
  @max_reactivity 1.0
  @brake_gain 1.0
  # The governor's rate limits are tuned for a 3-bay plant.  Fission rate
  # (and thus the legitimate heating rate) is linear in the number of loaded
  # bays (CoreModel: particles_i summed over bays), so scale the limits by
  # the actual bay count — a 9-bay plant heats ~3x faster and must not be
  # read as a runaway.
  @tuned_fuel_cells 3

  # Command gating, all scaled by the global Tolerance mode (:exact
  # zeroes them — hunt freely): a 1°C variance is harmless (and the game
  # only resolves 0.1 anyway), so ignore published target changes
  # smaller than this...
  @target_hysteresis 1.0
  # ...and while within a degree of target, don't issue rod commands
  # smaller than @min_move — let the intent accumulate into one real move.
  @calm_zone 1.0
  @min_move 0.5
  # PID deadzone on the temperature error (also Tolerance-scaled):
  @deadzone 1.0

  # Keep the last 10 temperature readings:
  @temp_history_size 10
  # Look ahead 5 more readings during control loop:
  @temp_lookahead 5

  @modes [:predictive, :direct]
  @default_mode Enum.at(@modes, 0)

  def start_link(opts \\ []) do
    {target, opts} = Keyword.pop(opts, :target)
    {mode, opts} = Keyword.pop(opts, :mode, @default_mode)
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, {target, mode}, opts)
  end

  def get_target(pid \\ __MODULE__), do: GenServer.call(pid, :get_target)

  def get_mode(pid \\ __MODULE__) do
    GenServer.call(pid, :get_mode)
  end

  def set_mode(mode, pid \\ __MODULE__) when mode in @modes do
    GenServer.call(pid, {:set_mode, mode})
  end

  def get_rods(pid \\ __MODULE__), do: GenServer.call(pid, :get_rods)

  def add_bank(bank, pid \\ __MODULE__) when bank in @all_banks,
    do: GenServer.call(pid, {:add_bank, bank})

  def remove_bank(bank, pid \\ __MODULE__) when bank in @all_banks,
    do: GenServer.call(pid, {:remove_bank, bank})

  @impl true
  def init({target, mode}) when (is_number(target) or is_nil(target)) and mode in @modes do
    {banks, rods} = get_installed_banks_and_rods()

    temp = get_verified_core_temp([])
    target = target || temp
    profile = if using_boron?(), do: @boron_profile, else: @no_boron_profile
    {kp, ki, _gain_ref} = profile

    axis =
      ControlAxis.new(
        kp: kp,
        ki: ki,
        deadzone: @deadzone,
        to_value_fn: &Function.identity/1,
        offset: rods |> rods_to_axis(),
        initial_value: rods |> rods_to_axis()
      )

    state =
      %State{
        banks: banks,
        target: target,
        axis: axis,
        mode: mode,
        last_temp: temp,
        last_rods: rods,
        temp_history: Smoother.new(@temp_history_size) |> Smoother.add(temp),
        advanced?: API.Misc.advanced?(),
        profile: profile
      }

    PubSub.subscribe(self(), :ticker)
    PubSub.subscribe(self(), :core_temp)

    Logger.info([
      @log_prefix,
      "Started in #{mode} mode",
      " with core at #{temp}°C,",
      " target #{target}°C,",
      " rods at #{inspect(rods)}."
    ])

    {:ok, state}
  end

  @impl true
  def handle_call(:get_target, _from, %State{} = state) do
    {:reply, state.target, state}
  end

  @impl true
  def handle_call(:get_mode, _from, %State{} = state) do
    {:reply, state.mode, state}
  end

  @impl true
  def handle_call({:set_mode, mode}, _from, %State{} = state) when mode in @modes do
    Logger.info(@log_prefix <> "Mode changed from '#{state.mode}' to '#{mode}'.")
    {:reply, :ok, %State{state | mode: mode}}
  end

  @impl true
  def handle_call(:get_rods, _from, %State{} = state) do
    banks_and_rods = Enum.zip(state.banks, state.last_rods)
    {:reply, banks_and_rods, state}
  end

  @impl true
  def handle_call({:add_bank, bank}, _from, %State{} = state) do
    bank_rods = maybe_get_bank_rods(bank)

    cond do
      bank in state.banks ->
        {:reply, {:error, :already_managed}, state}

      is_nil(bank_rods) ->
        {:reply, {:error, :not_installed}, state}

      true ->
        {banks, rods} =
          Enum.zip(
            [bank | state.banks],
            [bank_rods | state.last_rods]
          )
          |> Enum.sort()
          |> Enum.unzip()

        axis = state.axis |> ControlAxis.clamp(rods_to_axis(rods))

        {:reply, :ok, %State{state | banks: banks, last_rods: rods, axis: axis}}
    end
  end

  @impl true
  def handle_call({:remove_bank, bank}, _from, %State{} = state) do
    if bank in state.banks do
      {banks, rods} =
        Enum.zip(state.banks, state.last_rods)
        |> Enum.reject(fn {b, _} -> b == bank end)
        |> Enum.unzip()

      {:reply, :ok, %State{state | banks: banks, last_rods: rods}}
    else
      {:reply, {:error, :not_managed}, state}
    end
  end

  @impl true
  def handle_info({:core_temp, t}, %State{} = state) do
    if abs(t - state.target) >= Tolerance.hysteresis(@target_hysteresis) do
      {:noreply, %State{state | target: t}}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:tick, t}, state) when not is_my_tick(t), do: {:noreply, state}

  @impl true
  def handle_info({:tick, _}, %State{} = state) do
    current_temp = get_verified_core_temp([state.last_temp])
    history = state.temp_history |> Smoother.add(current_temp)

    measurement =
      case state.mode do
        :predictive -> Smoother.extrapolate(history, @temp_lookahead)
        :direct -> current_temp
      end

    %ControlAxis{} = axis = state.axis
    {kp, ki} = scheduled_gains(state.profile, current_plant_gain(state.advanced?))

    axis =
      %ControlAxis{axis | deadzone: Tolerance.deadzone(@deadzone)}
      |> ControlAxis.set_gains(kp, ki)

    {value, axis} =
      case ControlAxis.step(axis, state.target, measurement) do
        {:changed, axis, new, _old} -> {new, axis}
        {:unchanged, axis, old} -> {old, axis}
      end

    {value, axis, over_cap?, governed?} = govern_slew(state, history, value, axis)

    new_rods = axis_to_rods(value, Enum.count(state.banks))

    {applied_rods, changes} =
      case over_cap? do
        # Over the cap every move is worth making — never hold one back.
        true -> {new_rods, calculate_rod_changes(state.banks, state.last_rods, new_rods)}
        false -> gate_rod_command(state, measurement, new_rods)
      end

    changes
    |> log_rod_changes(current_temp, state.target)
    |> set_bank_rods()

    {:noreply,
     %State{
       state
       | axis: maybe_clamp(axis, state.banks, applied_rods),
         last_temp: current_temp,
         last_rods: applied_rods,
         temp_history: history,
         governed: governed?
     }}
  end

  # Command gate (Tolerance-scaled; off entirely in :exact mode): near
  # the target, sub-min-move commands are held — the axis keeps its
  # intent (bounded by @rods_clamping), and only a move worth making is
  # issued. Real deviations always pass straight through.
  defp gate_rod_command(%State{} = state, measurement, new_rods) do
    calm_zone = Tolerance.hysteresis(@calm_zone)
    min_move = Tolerance.hysteresis(@min_move)

    calm? = calm_zone > 0 and abs(state.target - measurement) <= calm_zone

    small? =
      state.last_rods != [] and new_rods != [] and
        abs(Statistex.average(new_rods) - Statistex.average(state.last_rods)) < min_move

    if calm? and small? and new_rods != state.last_rods do
      Logger.debug(@log_prefix <> "Holding rods (calm zone, move under #{min_move}%).")
      {state.last_rods, []}
    else
      {new_rods, calculate_rod_changes(state.banks, state.last_rods, new_rods)}
    end
  end

  # Slew governor (see @max_temp_rate above).  Returns
  # {value, axis, over_cap?, governed?}: `over_cap?` disables command
  # gating for the tick, `governed?` records an actual intervention.
  defp govern_slew(%State{banks: []}, _history, value, axis), do: {value, axis, false, false}

  defp govern_slew(%State{} = state, history, value, axis) do
    # During startup (:direct mode) the temperature is being deliberately
    # ramped by the CoreTemp override, so the slew governor must not fight
    # it — bracing the rods here only slows the climb and, right after
    # critical mass, slams them back in and kills the reaction.  Only govern
    # once the mode flips to :predictive (normal operation).
    if state.mode == :direct do
      {value, axis, false, false}
    else
      reactivity = API.get_float("CORE_STATE_CRITICALITY")
      temp_rate = Smoother.average_rate(history)

      scale = fuel_cell_count() / @tuned_fuel_cells
      max_reactivity = @max_reactivity * scale
      max_temp_rate = @max_temp_rate * scale

      react_brake = (abs(reactivity) - max_reactivity) * @brake_gain
      rate_brake = (abs(temp_rate) - max_temp_rate) * @rate_brake_gain

      # Whichever trigger asks for the stronger brake sets the direction
      # and gets named in the log.
      {excess, rising?, cause} =
        if rate_brake >= react_brake do
          {rate_brake, temp_rate > 0,
           "temperature slewing #{format_temp(temp_rate)}°C/tick past ±#{format_temp(max_temp_rate)}"}
        else
          {react_brake, reactivity > 0,
           "reactivity #{format_temp(reactivity)} outside ±#{format_temp(max_reactivity)}"}
        end

      if excess <= 0 do
        {value, axis, false, false}
      else
        brake = min(excess, @rods_clamping)
        last_avg = Statistex.average(state.last_rods)

        bound_rods =
          case rising? do
            # Heating too fast: rods may only go deeper.
            true -> (last_avg + brake) |> min(100.0)
            # Cooling too fast: rods may only come out.
            false -> (last_avg - brake) |> max(0.0)
          end

        bound = rods_to_axis(bound_rods)

        case rising? do
          # The PID correcting harder than the brake asks for passes as-is.
          true when value <= bound -> {value, axis, true, false}
          false when value >= bound -> {value, axis, true, false}
          _ -> {bound, ControlAxis.clamp(axis, bound), true, {true, cause, bound_rods}}
        end
      end
      |> log_governor_transition(state.governed)
    end
  end

  defp log_governor_transition({value, axis, over?, {true, cause, bound_rods}}, was?) do
    describe = cause <> " — bracing rods to #{Float.round(bound_rods, 1)}%."

    case was? do
      false -> Logger.notice(@log_prefix <> "Slew governor engaged: " <> describe)
      true -> Logger.debug(@log_prefix <> "Slew governor: " <> describe)
    end

    {value, axis, over?, true}
  end

  defp log_governor_transition({value, axis, over?, false}, true) do
    Logger.notice(@log_prefix <> "Slew governor released.")
    {value, axis, over?, false}
  end

  defp log_governor_transition(result, false), do: result

  def get_core_temp, do: API.Vessels.get_temperature(@core)

  # Avoid transients:
  defp get_verified_core_temp(seen) do
    temp = get_core_temp()

    if temp in seen do
      temp
    else
      Process.sleep(20)
      get_verified_core_temp([temp | seen])
    end
  end

  defp get_installed_banks_and_rods do
    @all_banks
    |> Enum.map(fn b ->
      {b, maybe_get_bank_rods(b)}
    end)
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
    |> Enum.unzip()
  end

  defp get_bank_rods(n), do: API.get_float("ROD_BANK_POS_#{n - 1}_ACTUAL")
  defp maybe_get_bank_rods(n), do: API.get_float_or_nil("ROD_BANK_POS_#{n - 1}_ACTUAL")

  defp calculate_rod_changes(banks, old_rods, new_rods) do
    Enum.zip([banks, old_rods, new_rods])
    |> Enum.filter(fn
      {_bank, same, same} -> false
      {_bank, _old, _new} -> true
    end)
  end

  defp log_rod_changes([], _, _), do: []

  defp log_rod_changes(rod_changes, current_temp, target_temp) do
    rod_changes
    |> Enum.group_by(fn {_bank, _old, new} -> new end)
    |> Enum.map(fn {value, pairs} ->
      {value,
       pairs
       |> Enum.map(fn {bank, _old, _new} -> bank end)}
    end)
    |> Enum.sort_by(fn {_key, [first | _rest]} -> first end)
    |> Enum.map(fn {rods, banks} ->
      "#{rods}% (#{Enum.join(banks, "+")})"
    end)
    |> Enum.join(", ")
    |> then(fn desc ->
      Logger.info([
        @log_prefix,
        "Target #{format_temp(target_temp)}°C",
        " (#{format_delta(current_temp, target_temp)}°C).  Set ",
        desc,
        "."
      ])
    end)

    rod_changes
  end

  defp set_bank_rods(rod_changes) do
    rod_changes
    |> Enum.each(fn {bank, _old, new} ->
      API.put("ROD_BANK_POS_#{bank - 1}_ORDERED", new)
    end)
  end

  def axis_to_rods(output, bank_count) do
    # Map -1.0 to 100% rods and +1.0 to 0% rods.
    raw = 50 - output * 50

    # Every bank will receive this base value at 0.1 precision,
    # but some may receive +0.1.
    base = Float.floor(raw, 1)
    remain = raw - base
    span = 0.1 / bank_count

    1..bank_count
    |> Enum.map(fn bank ->
      case bank * span < remain do
        true -> (base + 0.1) |> Float.round(1)
        false -> base
      end
    end)
  end

  defp maybe_clamp(axis, banks, new_rods) do
    ordered = new_rods |> Statistex.average()
    actual = banks |> Enum.map(&get_bank_rods/1) |> Statistex.average()

    min_rods = actual - @rods_clamping
    max_rods = actual + @rods_clamping

    cond do
      # We're asking for too much rods at once, clamp down.
      ordered > max_rods -> {:down, max_rods}
      # We're asking for too little rods at once, clamp up.
      ordered < min_rods -> {:up, min_rods}
      true -> :as_is
    end
    |> then(fn
      {direction, bounds} ->
        Logger.debug(@log_prefix <> "Clamping #{direction} to #{Float.round(bounds, 1)}%.")
        output = bounds |> rods_to_axis()
        axis |> ControlAxis.clamp(output)

      :as_is ->
        axis
    end)
  end

  defp rods_to_axis(rods) when is_list(rods) do
    rods
    |> Statistex.average()
    |> rods_to_axis()
  end

  defp rods_to_axis(avg) when is_float(avg) do
    (50 - avg) / 50
  end

  defp format_delta(a, b) do
    delta = b - a
    str = format_temp(delta)
    if delta >= 0, do: "+#{str}", else: str
  end

  defp format_temp(temp), do: :erlang.float_to_binary(temp, decimals: 2)

  defp using_boron?, do: API.get_float("CHEM_BORON_PPM") > 0.0

  # Number of loaded fuel bays.  A bay reads exactly 0 while empty or with
  # its piston up; once loaded it reads the fuel's own temperature, which
  # never drops below ambient (startup.ex uses the same "not exactly 0" test).
  defp fuel_cell_count do
    1..9
    |> Enum.count(fn bay -> API.get_float("CORE_FUEL_#{bay}_TEMPERATURE") != 0.0 end)
  end

  defp current_plant_gain(advanced?) do
    CoreModel.plant_gain(
      API.get_float("CHEM_BORON_PPM"),
      API.get_float("CORE_XENON_CUMULATIVE"),
      API.get_float("CORE_IODINE_CUMULATIVE"),
      advanced?
    )
  end

  @doc """
  {kp, ki} for the current plant gain: the profile's tuned gains scaled
  by tuned_gain / gain_now (see "Gain scheduling" above), bounded to
  1/@max_gain_scale .. @max_gain_scale.
  """
  def scheduled_gains({kp, ki, gain_ref}, gain_now) do
    scale = (gain_ref / max(gain_now, 1.0e-6)) |> max(1 / @max_gain_scale) |> min(@max_gain_scale)
    {kp * scale, ki * scale}
  end
end
