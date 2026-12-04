defmodule AutoNuke.LoopIntent do
  @moduledoc """
  The plant-wide understanding of which loops are *meant* to be in
  service.

  Tasks and operators that bring loops in or out of service record their
  intent here, and every loop-aware operator reconciles its own loop list
  against it each tick. Without this, a task that informs one operator
  but not another leaves the plant half-informed — the failure mode where
  stopping a loop left CoreTemp holding core temperature against the
  stopped loop's vented steam generator, driving the target to 400°C.

  Intent is only tracked for loops something has explicitly claimed;
  operators leave unknown loops alone. All calls tolerate the registry
  not running at all (legacy task VMs): writes report `:not_running` and
  reads fall back to "no opinion".

  A `:starting` loop is mid-way into service: a start task has claimed
  it, so the fill operators (which only stand down on `:stopped`) tend
  it already, while the control operators (which only adopt on
  `:active`) leave it alone until the task formally adds it.
  """

  use GenServer

  @loops 1..3

  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, nil, opts)
  end

  def set_active(loop, server \\ __MODULE__) when loop in @loops,
    do: set_intent(server, loop, :active)

  def set_starting(loop, server \\ __MODULE__) when loop in @loops,
    do: set_intent(server, loop, :starting)

  def set_stopped(loop, server \\ __MODULE__) when loop in @loops,
    do: set_intent(server, loop, :stopped)

  @doc "Known intents, as a map of loop => :active | :starting | :stopped."
  def intents(server \\ __MODULE__) do
    GenServer.call(server, :intents)
  catch
    :exit, _ -> %{}
  end

  @doc """
  Records `:stopped` for every loop that has no intent yet and whose
  isolation valves (1, 2, 3, 5, 6) are all closed — i.e. loops left shut
  down by a previous shutdown. Operators then leave them alone instead of
  driving pumps against closed valves. Loops with an explicit intent are
  never touched. Returns the loops that were marked stopped.
  """
  def seed_from_plant(server \\ __MODULE__) do
    known = intents(server)

    @loops
    |> Enum.reject(&Map.has_key?(known, &1))
    |> Enum.filter(&isolated?/1)
    |> Enum.each(&set_stopped(&1, server))
    |> then(fn _ -> :ok end)
  end

  defp isolated?(loop) do
    loop
    |> AutoNuke.API.Valves.loop_isolation_valves()
    |> Enum.all?(&(AutoNuke.API.Valves.get_open_percent(&1) == 0))
  end

  defp set_intent(server, loop, intent) do
    GenServer.call(server, {:set_intent, loop, intent})
  catch
    :exit, _ -> {:error, :not_running}
  end

  @impl true
  def init(nil), do: {:ok, %{}}

  @impl true
  def handle_call({:set_intent, loop, intent}, _from, intents),
    do: {:reply, :ok, Map.put(intents, loop, intent)}

  @impl true
  def handle_call(:intents, _from, intents), do: {:reply, intents, intents}
end
