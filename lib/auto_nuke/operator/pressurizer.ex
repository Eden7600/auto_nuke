defmodule AutoNuke.Operator.Pressurizer do
  use GenServer
  use AutoNuke.Operator
  require Logger

  defmodule Valve do
    @moduledoc false
    # Drives one actuated valve fully open or fully closed, tracking the
    # actuator so orders aren't re-issued every tick.  Closing is
    # two-step: drive CLOSE, then OFF once the valve reports shut.
    @enforce_keys [:valve, :open, :actuator]
    defstruct(@enforce_keys)

    alias __MODULE__, as: V
    alias AutoNuke.API.Valves

    def new(valve) do
      %V{
        valve: valve,
        open: Valves.get_opened?(valve),
        actuator: valve |> Valves.get_actuator() |> actuator_to_atom()
      }
    end

    defp actuator_to_atom("OPEN"), do: :open
    defp actuator_to_atom("CLOSE"), do: :close
    defp actuator_to_atom("OFF"), do: :off

    def opening?(%V{actuator: a}), do: a == :open

    def open(%V{actuator: :open} = v), do: v

    def open(%V{valve: valve} = v) do
      Valves.set_actuator(valve, "OPEN")
      %V{v | open: true, actuator: :open}
    end

    def close(%V{open: false} = v), do: v

    def close(%V{actuator: :close, valve: valve} = v) do
      if Valves.get_opened?(valve) do
        v
      else
        Valves.set_actuator(valve, "OFF")
        %V{v | open: false, actuator: :off}
      end
    end

    def close(%V{valve: valve} = v) do
      Valves.set_actuator(valve, "CLOSE")
      %V{v | open: true, actuator: :close}
    end

    # Progress a pending close; otherwise leave the valve as it is.
    def settle(%V{actuator: :close} = v), do: close(v)
    def settle(%V{} = v), do: v
  end

  defmodule State do
    @enforce_keys [:target, :spray, :vent]
    defstruct(@enforce_keys ++ [heater_warned: false])
  end

  alias AutoNuke.API

  @log_prefix "[#{inspect(__MODULE__)}] " |> String.replace("AutoNuke.Operator.", "")

  # Hold pressurizer pressure near the target.  The heaters have no API
  # (the game-side thermostat owns them), so pressure is raised for us —
  # this operator relieves overpressure with the spray valve, falls back
  # to the vent when the spray can't keep up, and can only warn when
  # pressure sags with the heaters off.
  @default_target 180.0
  # Spray opens this far over target and closes within this much of it:
  @spray_open_over 5.0
  @spray_close_over 1.0
  # The vent dumps steam into the relief tank — emergency relief only.
  @vent_open_over 15.0
  @vent_close_over 5.0
  # Warn this far under target if the heaters are off:
  @heaters_warn_under 10.0

  def start_link(opts \\ []) do
    {target, opts} = Keyword.pop(opts, :target, @default_target)
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, target, opts)
  end

  def get_target(pid \\ __MODULE__), do: GenServer.call(pid, :get_target)

  def set_target(bar, pid \\ __MODULE__) when is_number(bar) and bar >= 100 and bar <= 190 do
    GenServer.call(pid, {:set_target, bar + 0.0})
  end

  @impl true
  def init(target) when is_number(target) do
    pressure = API.Pzr.get_pressure()

    state = %State{
      target: target + 0.0,
      spray: Valve.new(API.Valves.pzr_cooling()),
      vent: Valve.new(API.Valves.pzr_vent())
    }

    PubSub.subscribe(self(), :ticker)

    Logger.info([
      @log_prefix,
      "Started with pressure #{fmt(pressure)} bar,",
      " target #{fmt(state.target)} bar."
    ])

    {:ok, state}
  end

  @impl true
  def handle_call(:get_target, _from, %State{} = state) do
    {:reply, state.target, state}
  end

  @impl true
  def handle_call({:set_target, bar}, _from, %State{} = state) do
    Logger.notice(@log_prefix <> "Target changed from #{fmt(state.target)} to #{fmt(bar)} bar.")
    {:reply, :ok, %State{state | target: bar}}
  end

  @impl true
  def handle_info({:tick, t}, state) when not is_my_tick(t), do: {:noreply, state}

  @impl true
  def handle_info({:tick, _}, %State{} = state) do
    pressure = API.Pzr.get_pressure()

    state
    |> control_spray(pressure)
    |> control_vent(pressure)
    |> check_heaters(pressure)
    |> then(&{:noreply, &1})
  end

  defp control_spray(%State{target: t, spray: spray} = state, p) do
    cond do
      p >= t + @spray_open_over ->
        unless Valve.opening?(spray) do
          Logger.notice(
            @log_prefix <> "#{fmt(p)} bar, #{fmt(p - t)} over target — opening the spray valve."
          )
        end

        %State{state | spray: Valve.open(spray)}

      p <= t + @spray_close_over ->
        if Valve.opening?(spray) do
          Logger.notice(@log_prefix <> "Pressure back to #{fmt(p)} bar — closing the spray valve.")
        end

        %State{state | spray: Valve.close(spray)}

      true ->
        # Inside the hysteresis band: hold whatever the spray is doing.
        %State{state | spray: Valve.settle(spray)}
    end
  end

  defp control_vent(%State{target: t, vent: vent} = state, p) do
    cond do
      p >= t + @vent_open_over ->
        unless Valve.opening?(vent) do
          Logger.warning(
            @log_prefix <>
              "#{fmt(p)} bar, #{fmt(p - t)} over target and the spray isn't keeping up — " <>
              "VENTING to the relief tank."
          )
        end

        %State{state | vent: Valve.open(vent)}

      p <= t + @vent_close_over ->
        if Valve.opening?(vent) do
          Logger.notice(@log_prefix <> "Pressure back to #{fmt(p)} bar — closing the vent.")
        end

        %State{state | vent: Valve.close(vent)}

      true ->
        %State{state | vent: Valve.settle(vent)}
    end
  end

  # Pressure sagging with the heaters off is the one condition we can't
  # correct from here — say so, once per episode.
  defp check_heaters(%State{target: t} = state, p) do
    cond do
      p > t - @heaters_warn_under ->
        %State{state | heater_warned: false}

      state.heater_warned ->
        state

      API.Pzr.get_heat_enabled?() ->
        state

      true ->
        Logger.warning(
          @log_prefix <>
            "#{fmt(p)} bar, #{fmt(t - p)} under target with the heaters OFF. " <>
            "There is no API control over them — check the thermostat on the pressurizer panel."
        )

        %State{state | heater_warned: true}
    end
  end

  defp fmt(bar), do: :erlang.float_to_binary(bar + 0.0, decimals: 1)
end
