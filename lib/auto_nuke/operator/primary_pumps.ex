defmodule AutoNuke.Operator.PrimaryPumps do
  use GenServer
  use AutoNuke.Operator
  require Logger

  defmodule State do
    @enforce_keys [:pump_speed, :target_temp, :scram_speed]
    defstruct(@enforce_keys)
  end

  alias AutoNuke.API
  alias AutoNuke.CoreModel
  alias AutoNuke.LoopIntent
  alias AutoNuke.Tolerance

  @log_prefix "[#{inspect(__MODULE__)}] " |> String.replace("AutoNuke.Operator.", "")
  @core API.Vessels.core_vessel()

  # Allowed ordered pump speeds.  Above 50% is NOT useless physically —
  # heat into the steam generators keeps rising with primary flow
  # (game GeneradorVaporTermodinamica.cs:48-66; the "optimum" falloff
  # curve in Tubo.cs:207 is dead code).  The 49 cap is for the in-game
  # "keep pumps below 50%" challenge (EN.dat:841).
  @pump_speeds 15..49
  # The real floor is the game's SCRAM line (CoreModel.primary_scram_speed/1:
  # 15%, or 20% on Advanced), measured on *effective* speed — see
  # floor_for/2.  Stay this far clear of it:
  @scram_margin 0.5
  # An effective/ordered ratio below this means the pump is still
  # spinning up (or wrecked) — don't chase it with a higher order.
  @min_trusted_ratio 0.8
  def speed_range, do: @pump_speeds
  # Scale pumps from min speed at @temp_min, to max speed at @temp_max.
  @temp_min 300
  @temp_max 400
  # Apply a deadband to limit oscillation (Tolerance-scaled; zero in
  # :exact mode). Calculated speed needs to differ from current speed by
  # at least this much for any change to occur.
  @speed_deadband 1.4

  @pumps API.Pumps.all_primary()
  @core API.Vessels.core_vessel()

  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, nil, opts)
  end

  @doc """
  Speed to start the primary pumps at before fission: just over the
  SCRAM line (no operator is running yet to correct for wear).
  """
  def startup_speed do
    (CoreModel.primary_scram_speed(API.Misc.advanced?()) + 1) |> ceil()
  end

  def get_speed(pid \\ __MODULE__) do
    GenServer.call(pid, :get_speed)
  end

  @impl true
  def init(_) do
    speed = get_average_pump_speed()
    temp = get_temperature()

    state =
      %State{
        pump_speed: speed,
        target_temp: temp,
        scram_speed: CoreModel.primary_scram_speed(API.Misc.advanced?())
      }

    PubSub.subscribe(self(), :ticker)
    PubSub.subscribe(self(), :core_temp)
    Logger.info(@log_prefix <> "Started with temperature #{temp}°C, pumps at #{speed}.")
    {:ok, state}
  end

  @impl true
  def handle_call(:get_speed, _from, %State{pump_speed: speed} = state) do
    {:reply, speed, state}
  end

  @impl true
  def handle_info({:core_temp, t}, %State{} = state) do
    {:noreply, %State{state | target_temp: t}}
  end

  @impl true
  def handle_info({:tick, t}, state) when not is_my_tick(t), do: {:noreply, state}

  @impl true
  def handle_info({:tick, _}, %State{} = state) do
    temp = state.target_temp
    old = state.pump_speed
    new = temp_to_speed(temp, old) |> max(floor_for(state.scram_speed, pump_readings()))

    if new != old do
      Logger.info(@log_prefix <> "Changing pump speeds from #{old} to #{new}.")
      set_pump_speeds(new)
    end

    {:noreply, %State{state | pump_speed: new}}
  end

  @doc """
  Lowest order that keeps the fastest in-service pump's *effective*
  speed (actual × integrity, game BombaDeAgua.cs:1063) clear of the
  SCRAM line.  `readings` are `{effective, ordered}` per pump; a worn
  pump reads below its order, so the order is scaled up to match.
  """
  def floor_for(scram_speed, readings) do
    ratio =
      readings
      |> Enum.filter(fn {_effective, ordered} -> ordered > 0 end)
      |> Enum.map(fn {effective, ordered} -> effective / ordered end)
      |> Enum.max(fn -> 1.0 end)

    ratio = if ratio < @min_trusted_ratio, do: 1.0, else: min(ratio, 1.0)

    ((scram_speed + @scram_margin) / ratio)
    |> ceil()
    |> clamp(@pump_speeds)
  end

  defp pump_readings do
    in_service_pumps()
    |> Enum.map(&{API.Pumps.get_actual_speed(&1), API.Pumps.get_ordered_speed(&1)})
  end

  defp in_service_pumps do
    intents = LoopIntent.intents()

    1..3
    |> Enum.reject(&(intents[&1] == :stopped))
    |> Enum.map(&API.Pumps.primary/1)
  end

  defp get_average_pump_speed do
    @pumps
    |> Enum.map(&API.Pumps.get_ordered_speed/1)
    |> Enum.reject(&(&1 not in @pump_speeds))
    |> then(fn
      # If all pumps are out of range, assume minimum.
      [] -> [@pump_speeds.first]
      speeds when is_list(speeds) -> speeds
    end)
    |> Statistex.average()
  end

  # Never drive the pump of a loop that's out of service — restarting a
  # stopped pump against a vented loop is exactly what maintenance
  # doesn't want.
  defp set_pump_speeds(speed) when speed in @pump_speeds do
    in_service_pumps() |> Enum.each(&API.Pumps.set_speed(&1, speed))
  end

  defp get_temperature(), do: API.Vessels.get_temperature(@core)

  @temp_span @temp_max - @temp_min
  @pump_span @pump_speeds.last - @pump_speeds.first

  defp temp_to_speed(temp, _) when temp <= @temp_min, do: @pump_speeds.first
  defp temp_to_speed(temp, _) when temp >= @temp_max, do: @pump_speeds.last

  defp temp_to_speed(temp, old_speed) do
    percent_in_range = (temp - @temp_min) / @temp_span
    new_speed = @pump_speeds.first + @pump_span * percent_in_range

    # Apply a deadband around the prior value.
    deadband = Tolerance.hysteresis(@speed_deadband)
    upper = old_speed + deadband
    lower = old_speed - deadband

    if new_speed >= upper || new_speed <= lower do
      new_speed
      |> round()
      |> clamp(@pump_speeds)
    else
      old_speed
    end
  end

  defp clamp(value, min..max//1) do
    value
    |> max(min)
    |> min(max)
  end
end
