defmodule AutoNuke.Operator.SecondaryFill do
  use GenServer
  use AutoNuke.Operator
  require Logger

  defmodule State do
    @enforce_keys [:loop, :steam_gen, :speed, :pump_capacity]
    defstruct(
      loop: nil,
      steam_gen: nil,
      speed: nil,
      pump_capacity: nil,
      steam: nil,
      boost_mode: nil
    )
  end

  alias AutoNuke.API
  alias AutoNuke.API.{SteamGen, Pumps, Vessels}
  alias AutoNuke.Smoother
  alias AutoNuke.Time, as: ANTime

  # Feedwater has to match steam draw, so the outlet reading is our
  # feedforward term — averaged over this many ticks (one per in-game
  # second).  The turbine's MSCV and bypass move every tick and the raw
  # reading swings with them; chasing it 1:1 walked the pump through its
  # whole range on an otherwise steady plant.
  @steam_window 10

  # Fill level to hold.
  @fill_target 0.50
  # Keep fill between 30% and 70%.
  @fill_limit_min 0.30
  @fill_limit_max 0.70
  # Speed units of trim per unit of fill error, inside the limits and
  # outside them.  In-band the trim is gentle — the feedforward is doing
  # the work and this only corrects drift — but it's worth ±10 speed at
  # the limits, where it used to be a ±1 nudge that the feedforward
  # simply swamped.  Both directions share the outer gain: the old ramps
  # scaled towards 100 going down but towards 0 going up, so a low level
  # was fought about four times harder than a high one and the level
  # drifted up until the generator flooded.
  @fill_band_gain 50
  @fill_limit_gain 700

  defp process_name(loop_id) when is_integer(loop_id),
    do: __MODULE__ |> Module.concat("L#{loop_id}")

  defp process_name(loop_id) when is_pid(loop_id) or is_atom(loop_id), do: loop_id

  defp process_name({loop_id, node})
       when (is_integer(loop_id) or is_atom(loop_id)) and is_atom(node),
       do: {process_name(loop_id), node}

  def child_spec(opts) do
    loop = Keyword.fetch!(opts, :loop)

    %{
      id: process_name(loop),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  def start_link(opts) do
    {loop, opts} = Keyword.pop!(opts, :loop)
    opts = Keyword.put_new(opts, :name, process_name(loop))
    GenServer.start_link(__MODULE__, loop, opts)
  end

  def stop(loop_id) do
    process_name(loop_id)
    |> GenServer.stop()
  end

  def is_active?(loop_id) do
    process_name(loop_id)
    |> GenServer.call(:is_active?)
  end

  def set_boost_mode(loop_id, expiry \\ :next_hour) do
    process_name(loop_id)
    |> GenServer.call({:boost_mode, ANTime.parse_expiry(expiry)})
  end

  def clear_boost_mode(loop_id) do
    process_name(loop_id)
    |> GenServer.call({:boost_mode, nil})
  end

  def get_boost_mode(loop_id) do
    process_name(loop_id)
    |> GenServer.call(:get_boost_mode)
  end

  def boost_mode_active?(loop_id) do
    process_name(loop_id)
    |> GenServer.call(:boost_mode_active?)
  end

  @impl true
  def init(loop) when loop in 1..3 do
    if is_installed?(loop) do
      do_init(loop)
    else
      Logger.info(log_prefix(loop) <> "Loop is not operational.")
      {:ok, nil}
    end
  end

  defp do_init(loop) do
    steam_gen = SteamGen.for_loop(loop)
    pump = steam_gen.pump
    capacity = Pumps.get_capacity(pump)
    speed = Pumps.get_ordered_speed(pump)

    state = %State{
      loop: loop,
      steam_gen: steam_gen,
      speed: speed,
      pump_capacity: capacity,
      steam: Smoother.new(@steam_window)
    }

    PubSub.subscribe(self(), :ticker)

    Logger.info([
      log_prefix(loop),
      "Started with pump capacity #{capacity}",
      " and fill level of ",
      steam_gen.vessel
      |> Vessels.get_fill_percent()
      |> Float.round(2)
      |> Float.to_string(),
      "%."
    ])

    {:ok, state}
  end

  @impl true
  def handle_call(:is_active?, _from, nil), do: {:reply, false, nil}
  def handle_call(:is_active?, _from, %State{} = state), do: {:reply, true, state}

  def handle_call(:get_boost_mode, _from, nil), do: {:reply, nil, nil}

  def handle_call(:get_boost_mode, _from, %State{boost_mode: boost} = state),
    do: {:reply, boost, state}

  def handle_call(:boost_mode_active?, _from, %State{boost_mode: boost} = state),
    do: {:reply, !is_nil(boost), state}

  @impl true
  def handle_call({:boost_mode, expiry}, _from, %State{loop: loop} = state) do
    desc =
      case expiry do
        nil -> "disabled"
        :never -> "enabled, no expiry"
        ts -> "enabled until #{ANTime.timestamp_to_string(ts)}"
      end

    Logger.notice(log_prefix(loop) <> "Boost mode #{desc}.")
    {:reply, :ok, %State{state | boost_mode: expiry}}
  end

  def handle_call({:boost_mode, _expiry}, _from, nil) do
    {:reply, {:error, :not_running}, nil}
  end

  @impl true
  def handle_info({:tick, t}, state) when not is_my_tick(t), do: {:noreply, state}

  @impl true
  def handle_info({:tick, _}, %State{loop: loop} = state) do
    # An out-of-service loop has its isolation valves shut — leave its
    # pump alone. (Survives a supervisor restart, unlike being stopped.)
    if AutoNuke.LoopIntent.intents()[loop] == :stopped do
      {:noreply, state}
    else
      do_tick(state)
    end
  end

  defp do_tick(%State{loop: loop, speed: old_speed} = state) do
    state = maybe_expire_boost_mode(state)

    steam_gen = state.steam_gen
    fill_level = Vessels.get_fill_ratio(steam_gen.vessel)
    steam = state.steam |> Smoother.add(SteamGen.get_outlet(steam_gen))

    new_speed =
      steam
      |> Smoother.average()
      |> maybe_boost(state.pump_capacity, state.boost_mode)
      |> calculate_speed(state.pump_capacity, fill_level)
      |> apply_min_speed(loop)

    if new_speed != old_speed do
      Logger.info(log_prefix(loop) <> "Changing speed from #{old_speed} to #{new_speed}.")
      Pumps.set_speed(steam_gen.pump, new_speed)
    end

    {:noreply, %State{state | speed: new_speed, steam: steam}}
  end

  # Boost mode asks for the pump flat out, by claiming a steam draw the
  # pump can only just keep up with.  The level trim still applies, so it
  # backs off as the generator fills instead of pinning it at the brim.
  defp maybe_boost(steam_out, _capacity, nil), do: steam_out
  defp maybe_boost(_, capacity, _), do: capacity

  defp calculate_speed(steam_outlet, pump_capacity, fill_level) do
    ideal = steam_outlet / pump_capacity * 100

    (ideal + level_trim(fill_level))
    |> round()
    |> max(0)
    |> min(100)
  end

  # Speed to add to (or, negative, take off) the feedforward to bring the
  # fill level back to target.  Continuous across the limits: the in-band
  # term saturates at whichever limit was crossed, and the outer term
  # takes over from there.
  defp level_trim(fill_level) do
    banded = fill_level |> max(@fill_limit_min) |> min(@fill_limit_max)
    (@fill_target - banded) * @fill_band_gain + limit_trim(fill_level)
  end

  defp limit_trim(f) when f < @fill_limit_min, do: (@fill_limit_min - f) * @fill_limit_gain
  defp limit_trim(f) when f > @fill_limit_max, do: (@fill_limit_max - f) * @fill_limit_gain
  defp limit_trim(_), do: 0.0

  defp maybe_expire_boost_mode(%State{boost_mode: nil} = state), do: state
  defp maybe_expire_boost_mode(%State{boost_mode: :never} = state), do: state

  defp maybe_expire_boost_mode(%State{loop: loop, boost_mode: ts} = state) when is_integer(ts) do
    if ANTime.get_current_time() >= ts do
      Logger.notice(log_prefix(loop) <> "Boost mode has expired.")
      %State{state | boost_mode: nil}
    else
      state
    end
  end

  # Never fully stop feedwater to a loop that's still making power.  The
  # level trim can legitimately ask for zero on an overfilled generator,
  # so this is a floor rather than a veto: vetoing the command left the
  # pump latched at whatever it happened to be running at, because the
  # refused speed was still recorded as the current one.
  defp apply_min_speed(0, loop) do
    if API.Generator.get_power_kw(loop) > 0.1, do: 1, else: 0
  end

  defp apply_min_speed(speed, _loop), do: speed

  defp is_installed?(loop) do
    API.get_json("INSTALLED_LOOPS_JSON")
    |> Map.fetch!("Loop_#{loop - 1}")
    |> Map.values()
    |> Enum.all?()
  end

  def axis_to_speed(output), do: round(50 + output * 50)
  def speed_to_axis(speed), do: (speed - 50) / 50

  @log_module inspect(__MODULE__) |> String.replace("AutoNuke.Operator.", "")
  defp log_prefix(loop), do: "[#{@log_module}.L#{loop}] "
end
