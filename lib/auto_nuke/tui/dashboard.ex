defmodule AutoNuke.Tui.Dashboard do
  @moduledoc """
  The main TUI app: a live plant dashboard plus a task launcher.

  Views:

    * `:dash` — the dashboard; `[t]` opens the task menu
    * `:menu` — pick a plant task (arrows + enter)
    * `:prompt` — collect the task's parameters, then confirm if needed
    * `:task` — watch the running task's output; `[b]` sends it to the
      background (dashboard stays live), `[x]` cancels it

  Data refreshes on `:ticker` PubSub events, at most every 500ms; reads are
  memoized per game tick, so refreshes share HTTP requests with running
  operators. Renders sensibly whether the plant is cold, running, or
  unreachable.
  """

  @behaviour AutoNuke.Tui

  require Logger

  alias AutoNuke.Tui.{Canvas, Data, Drills, LogBuffer, Menu, Operators, Runner}

  # Don't refetch plant data more often than this.
  @refresh_ms 500

  # -- App behaviour ----------------------------------------------------------

  # Consider a background fetch dead (and allow a new one) after this long.
  @fetch_stuck_ms 30_000

  @impl true
  def init(_opts) do
    PubSub.subscribe(self(), :ticker)

    %{
      # Filled in asynchronously — a fetch never blocks the UI, so the TUI
      # comes up (and stays responsive) with the game offline.
      # NB: monotonic time is negative; "long ago" must be relative to now.
      data: Data.empty(),
      fetched_at: now_ms() - @refresh_ms - 1,
      fetching_since: nil,
      ticked_at: now_ms(),
      view: :dash,
      menu: %{cursor: 0},
      prompt: nil,
      task: nil,
      notice: nil,
      ops: %{cursor: 0, list: [], actions: nil, action_cursor: 0, input: nil, flash: nil},
      drills: %{cursor: 0, input: nil, flash: nil},
      history: %{core_temp: [], net_mw: [], sg_pressure: [], rods: [], xenon: []},
      diag: %{data: :err, fetched_at: nil, fetching_since: nil},
      health_scroll: 0,
      # Flow-arrow animation phase: the game's tick counter, so pipes only
      # flow while the sim advances.
      anim: 0,
      # Session scorecard, integrated over game time from data refreshes.
      session: nil
    }
    |> start_fetch()
    |> start_diag_fetch()
  end

  @impl true
  def update({:key, key}, state), do: handle_key(state.view, key, %{state | notice: nil})

  def update({:tick, n}, state) do
    state = %{state | ticked_at: now_ms(), anim: n}

    state =
      if state.view in [:ops, :ops_actions] do
        put_in(state.ops.list, Operators.list())
      else
        state
      end

    {:ok, state |> maybe_fetch() |> maybe_fetch_diag()}
  end

  def update(:poll, state), do: {:ok, state |> maybe_fetch() |> maybe_fetch_diag()}

  def update({:tui_diag, diag}, state) do
    {:ok, %{state | diag: %{data: diag, fetched_at: now_ms(), fetching_since: nil}}}
  end

  # Keep this many history samples for sparklines (one per data refresh).
  @history_len 40

  def update({:tui_data, data}, state) do
    {:ok,
     %{
       state
       | data: data,
         fetched_at: now_ms(),
         fetching_since: nil,
         history: push_history(state.history, data),
         session: update_session(state.session, data)
     }}
  end

  def update({:task_output, lines}, %{task: %{} = task} = state) do
    {:ok, %{state | task: %{task | lines: lines}}}
  end

  def update({:DOWN, _, :process, _, reason} = down, %{task: %{} = task} = state) do
    if Runner.down?(task.runner, down) do
      {:ok, %{state | task: %{task | result: Runner.result(reason)}}}
    else
      {:ok, state}
    end
  end

  def update(_event, state), do: {:ok, state}

  # -- Session scorecard ------------------------------------------------------

  # Integrate generation over game time and count in-band vs out-of-band
  # demand samples. Game time can jump on reload; a weird delta counts as 0.
  defp update_session(session, %{time_ts: ts} = data) when is_integer(ts) do
    session = session || %{start_ts: ts, last_ts: ts, mwh: 0.0, in_band: 0, out_band: 0, peak_kw: nil}
    dt = if ts - session.last_ts in 0..240, do: ts - session.last_ts, else: 0

    mwh =
      case data.power.gen_kw do
        kw when is_number(kw) -> session.mwh + kw / 1000 * dt / 60
        _ -> session.mwh
      end

    peak =
      case {data.power.gen_kw, session.peak_kw} do
        {kw, nil} when is_number(kw) -> kw
        {kw, p} when is_number(kw) -> max(kw, p)
        {_, p} -> p
      end

    {in_band, out_band} =
      case data.demand do
        %{projected_ratio: r, band: {mn, mx}} when is_number(r) ->
          if r >= mn and r <= mx,
            do: {session.in_band + 1, session.out_band},
            else: {session.in_band, session.out_band + 1}

        _ ->
          {session.in_band, session.out_band}
      end

    %{session | last_ts: ts, mwh: mwh, in_band: in_band, out_band: out_band, peak_kw: peak}
  end

  defp update_session(session, _data), do: session

  defp push_history(history, data) do
    sg_avg =
      data.loops
      |> Enum.map(& &1.sg_pressure)
      |> Enum.filter(&is_number/1)
      |> case do
        [] -> :err
        ps -> Enum.sum(ps) / length(ps)
      end

    net_mw =
      case data.power.gen_kw do
        kw when is_number(kw) -> kw / 1000
        _ -> :err
      end

    rods_avg =
      data.core.rods
      |> Enum.map(fn {_bank, pos} -> pos end)
      |> Enum.filter(&is_number/1)
      |> case do
        [] -> :err
        positions -> Enum.sum(positions) / length(positions)
      end

    %{
      core_temp: Enum.take(history.core_temp ++ [data.core.temp], -@history_len),
      net_mw: Enum.take(history.net_mw ++ [net_mw], -@history_len),
      sg_pressure: Enum.take(history.sg_pressure ++ [sg_avg], -@history_len),
      rods: Enum.take(history.rods ++ [rods_avg], -@history_len),
      xenon: Enum.take(history.xenon ++ [data.core.xenon], -@history_len)
    }
  end

  # -- Background data fetching -----------------------------------------------

  defp maybe_fetch(state) do
    fetching? =
      state.fetching_since != nil and now_ms() - state.fetching_since < @fetch_stuck_ms

    if not fetching? and now_ms() - state.fetched_at >= @refresh_ms do
      start_fetch(state)
    else
      state
    end
  end

  defp start_fetch(state) do
    owner = self()
    # Unlinked on purpose: a crashing or hanging fetch must not take the
    # UI with it — a stuck one is simply superseded after @fetch_stuck_ms.
    spawn(fn -> send(owner, {:tui_data, Data.fetch()}) end)
    %{state | fetching_since: now_ms()}
  end

  # The diagnostics payload is large; refresh it on a slower cadence.
  @diag_refresh_ms 5_000

  defp maybe_fetch_diag(%{diag: diag} = state) do
    fetching? =
      diag.fetching_since != nil and now_ms() - diag.fetching_since < @fetch_stuck_ms

    due? = diag.fetched_at == nil or now_ms() - diag.fetched_at >= @diag_refresh_ms

    if not fetching? and due? do
      start_diag_fetch(state)
    else
      state
    end
  end

  defp start_diag_fetch(state) do
    owner = self()
    spawn(fn -> send(owner, {:tui_diag, Data.diagnostics()}) end)
    put_in(state.diag.fetching_since, now_ms())
  end

  # -- Key handling per view --------------------------------------------------

  # Ctrl-C is the hard quit; `q` asks first when quitting stops the plant
  # automation (operators die with this VM).
  defp handle_key(_view, {:ctrl, ?c}, state), do: {:stop, state}

  defp handle_key(:dash, {:char, "q"}, state) do
    if AutoNuke.Operator.Handoff.any_running?() do
      {:ok, %{state | view: :quit_confirm}}
    else
      {:stop, state}
    end
  end

  defp handle_key(:dash, {:char, c}, state) when c in ["S", "s"],
    do: {:ok, %{state | view: :scram_confirm}}

  defp handle_key(:dash, {:char, "l"}, state), do: {:ok, %{state | view: :log}}

  defp handle_key(:dash, {:char, "h"}, state),
    do: {:ok, %{state | view: :health, health_scroll: 0}}

  defp handle_key(:health, key, state) do
    case key do
      k when k in [:esc, :enter, {:char, "h"}] ->
        {:ok, %{state | view: :dash}}

      :down ->
        {:ok, %{state | health_scroll: state.health_scroll + 1}}

      :up ->
        {:ok, %{state | health_scroll: max(state.health_scroll - 1, 0)}}

      :pgdn ->
        {:ok, %{state | health_scroll: state.health_scroll + 10}}

      :pgup ->
        {:ok, %{state | health_scroll: max(state.health_scroll - 10, 0)}}

      _ ->
        {:ok, state}
    end
  end

  defp handle_key(:log, key, state) when key in [:esc, :enter, {:char, "l"}],
    do: {:ok, %{state | view: :dash}}

  defp handle_key(:log, _key, state), do: {:ok, state}

  defp handle_key(:dash, {:char, "d"}, state),
    do: {:ok, %{state | view: :drills, drills: %{state.drills | flash: nil}}}

  defp handle_key(:drills, key, %{drills: drills} = state) do
    items = Drills.items()

    case key do
      :up ->
        {:ok, put_in(state.drills.cursor, max(drills.cursor - 1, 0))}

      :down ->
        {:ok, put_in(state.drills.cursor, min(drills.cursor + 1, length(items) - 1))}

      :enter ->
        item = Enum.at(items, drills.cursor)

        case item.params do
          [] -> {:ok, %{state | view: :drill_confirm}}
          _ -> {:ok, %{state | view: :drill_prompt, drills: %{drills | input: %{item: item, text: ""}}}}
        end

      :esc ->
        {:ok, %{state | view: :dash}}

      _ ->
        {:ok, state}
    end
  end

  defp handle_key(:drill_confirm, key, %{drills: drills} = state) do
    item = Enum.at(Drills.items(), drills.cursor)

    case key do
      {:char, c} when c in ["y", "Y"] -> {:ok, run_drill(state, item, [])}
      {:char, c} when c in ["n", "N"] -> {:ok, %{state | view: :drills}}
      :esc -> {:ok, %{state | view: :drills}}
      _ -> {:ok, state}
    end
  end

  defp handle_key(:drill_prompt, key, %{drills: %{input: input} = drills} = state) do
    case key do
      :esc ->
        {:ok, %{state | view: :drills, drills: %{drills | input: nil}}}

      :enter ->
        state = %{state | view: :drills, drills: %{drills | input: nil}}
        {:ok, run_drill(state, input.item, [input.text])}

      :backspace ->
        {:ok, put_in(state.drills.input.text, String.slice(input.text, 0..-2//1))}

      {:char, c} ->
        {:ok, put_in(state.drills.input.text, input.text <> c)}

      _ ->
        {:ok, state}
    end
  end

  defp handle_key(:scram_confirm, {:char, c}, state) when c in ["y", "Y"],
    do: {:ok, do_scram(state)}

  defp handle_key(:scram_confirm, {:char, c}, state) when c in ["n", "N"],
    do: {:ok, %{state | view: :dash}}

  defp handle_key(:scram_confirm, :esc, state), do: {:ok, %{state | view: :dash}}
  defp handle_key(:scram_confirm, _key, state), do: {:ok, state}

  defp handle_key(:quit_confirm, {:char, c}, state) when c in ["y", "Y"], do: {:stop, state}
  defp handle_key(:quit_confirm, {:char, c}, state) when c in ["n", "N"], do: {:ok, %{state | view: :dash}}
  defp handle_key(:quit_confirm, :esc, state), do: {:ok, %{state | view: :dash}}
  defp handle_key(:quit_confirm, _key, state), do: {:ok, state}

  defp handle_key(:dash, {:char, "t"}, %{task: nil} = state),
    do: {:ok, %{state | view: :menu}}

  defp handle_key(:dash, {:char, "t"}, state), do: {:ok, %{state | view: :task}}

  defp handle_key(:dash, {:char, "o"}, state) do
    {:ok, %{state | view: :ops, ops: %{state.ops | list: Operators.list(), flash: nil}}}
  end

  defp handle_key(:ops, key, %{ops: ops} = state) do
    case key do
      :up ->
        {:ok, put_in(state.ops.cursor, max(ops.cursor - 1, 0))}

      :down ->
        {:ok, put_in(state.ops.cursor, min(ops.cursor + 1, length(ops.list) - 1))}

      :enter ->
        case Enum.at(ops.list, ops.cursor) do
          nil ->
            {:ok, state}

          entry ->
            ops = %{ops | actions: {entry, Operators.actions(entry.id)}, action_cursor: 0}
            {:ok, %{state | view: :ops_actions, ops: ops}}
        end

      {:char, "s"} ->
        flash =
          run_flashing("Supervise-all failed", fn ->
            AutoNuke.Operator.Handoff.adopt()
            {:ok, "Supervised operators started."}
          end)

        {:ok, %{state | ops: %{ops | list: Operators.list(), flash: flash}}}

      :esc ->
        {:ok, %{state | view: :dash}}

      _ ->
        {:ok, state}
    end
  end

  defp handle_key(:ops_actions, key, %{ops: %{actions: {entry, actions}} = ops} = state) do
    case key do
      :up ->
        {:ok, put_in(state.ops.action_cursor, max(ops.action_cursor - 1, 0))}

      :down ->
        {:ok, put_in(state.ops.action_cursor, min(ops.action_cursor + 1, length(actions) - 1))}

      :enter ->
        action = Enum.at(actions, ops.action_cursor)

        case action.params do
          [] -> {:ok, run_op_action(state, action, [])}
          _ -> {:ok, %{state | view: :ops_prompt, ops: %{ops | input: %{action: action, text: ""}}}}
        end

      :esc ->
        {:ok, %{state | view: :ops, ops: %{ops | actions: nil, flash: nil}}}

      _ ->
        {:ok, state}
    end
    |> then(fn {:ok, s} -> {:ok, refresh_op_actions(s, entry)} end)
  end

  defp handle_key(:ops_prompt, key, %{ops: %{input: input} = ops} = state) do
    case key do
      :esc ->
        {:ok, %{state | view: :ops_actions, ops: %{ops | input: nil}}}

      :enter ->
        state = %{state | view: :ops_actions, ops: %{ops | input: nil}}
        {:ok, run_op_action(state, input.action, [input.text])}

      :backspace ->
        {:ok, put_in(state.ops.input.text, String.slice(input.text, 0..-2//1))}

      {:char, c} ->
        {:ok, put_in(state.ops.input.text, input.text <> c)}

      _ ->
        {:ok, state}
    end
  end

  defp handle_key(:menu, key, state) do
    items = Menu.items()
    cursor = state.menu.cursor

    case key do
      :up -> {:ok, put_in(state.menu.cursor, max(cursor - 1, 0))}
      :down -> {:ok, put_in(state.menu.cursor, min(cursor + 1, length(items) - 1))}
      :enter -> {:ok, select_item(state, Enum.at(items, cursor))}
      :esc -> {:ok, %{state | view: :dash}}
      {:char, "q"} -> {:stop, state}
      _ -> {:ok, state}
    end
  end

  defp handle_key(:prompt, key, %{prompt: prompt} = state) do
    case {prompt.stage, key} do
      {_, :esc} ->
        {:ok, %{state | view: :menu, prompt: nil}}

      {:confirm, {:char, c}} when c in ["y", "Y"] ->
        {:ok, start_task(state)}

      {:confirm, {:char, c}} when c in ["n", "N"] ->
        {:ok, %{state | view: :menu, prompt: nil}}

      {:confirm, _} ->
        {:ok, state}

      {:input, :enter} ->
        {:ok, accept_input(state)}

      {:input, :backspace} ->
        {:ok, update_in(state.prompt.input, &String.slice(&1, 0..-2//1))}

      {:input, {:char, c}} ->
        {:ok, update_in(state.prompt.input, &(&1 <> c))}

      _ ->
        {:ok, state}
    end
  end

  # Scroll the task pane by this many lines per page key.
  @scroll_page 10

  defp handle_key(:task, key, %{task: task} = state) do
    running? = task != nil and task.result == nil

    case key do
      {:char, "x"} when running? ->
        Runner.cancel(task.runner)
        {:ok, state}

      {:char, "b"} when running? ->
        {:ok, %{state | view: :dash}}

      :esc when running? ->
        {:ok, %{state | view: :dash}}

      :pgup ->
        max_scroll = max(length(task.lines) - 1, 0)
        {:ok, put_in(state.task.scroll, min(task.scroll + @scroll_page, max_scroll))}

      :pgdn ->
        {:ok, put_in(state.task.scroll, max(task.scroll - @scroll_page, 0))}

      :end ->
        {:ok, put_in(state.task.scroll, 0)}

      key when key in [:enter, :esc] ->
        Runner.release(task.runner)
        {:ok, %{state | view: :dash, task: nil}}

      _ ->
        {:ok, state}
    end
  end

  defp handle_key(_view, _key, state), do: {:ok, state}

  # Run a UI action that may raise or exit (dead process, game API down).
  # The flash line gets clipped to the pane width, so the full error goes
  # to the log and the flash carries a pointer to it.
  defp run_flashing(context, fun) do
    fun.()
  rescue
    e -> logged_error(context, Exception.format(:error, e, __STACKTRACE__))
  catch
    :exit, reason -> logged_error(context, "exited: " <> inspect(reason, limit: :infinity))
  end

  defp logged_error(context, detail) do
    Logger.error("[Tui] #{context}: #{detail}")
    {:error, "#{context} (full error in log): #{detail}"}
  end

  defp run_drill(state, item, answers) do
    flash =
      run_flashing("#{item.label} failed", fn ->
        case item.run.(answers) do
          :ok -> {:ok, "#{item.label} ✓"}
          {:ok, game_reply} -> {:ok, game_reply}
          {:error, msg} -> {:error, msg}
        end
      end)

    %{state | view: :drills, drills: %{state.drills | flash: flash}}
  end

  # -- SCRAM ------------------------------------------------------------------

  defp do_scram(state) do
    # Stop the operators that command reactivity first, so they can't pull
    # the rods back out from under the scram. Cooling/fill operators keep
    # running — you want those during a scram.
    for id <- [AutoNuke.Operator.ControlRods, AutoNuke.Operator.CoreTemp] do
      Operators.disable(id)
    end

    notice =
      run_flashing("SCRAM press failed", fn ->
        AutoNuke.API.Misc.press_scram()
        {:ok, "SCRAM — rods dropping; ControlRods & CoreTemp disabled"}
      end)

    %{state | view: :dash, notice: notice, ops: %{state.ops | list: Operators.list()}}
  end

  # -- Operator actions -------------------------------------------------------

  defp run_op_action(state, action, answers) do
    flash =
      run_flashing("#{action.label} failed", fn ->
        case action.run.(answers) do
          :ok -> {:ok, "#{action.label} ✓"}
          {:ok, msg} -> {:ok, msg}
          {:error, msg} -> {:error, msg}
        end
      end)

    %{state | ops: %{state.ops | list: Operators.list(), flash: flash}}
  end

  # Re-derive the action list (Enable/Disable flips with operator status).
  defp refresh_op_actions(%{view: :ops_actions, ops: %{actions: {entry, _}}} = state, entry) do
    put_in(state.ops.actions, {entry, Operators.actions(entry.id)})
  end

  defp refresh_op_actions(state, _entry), do: state

  # -- Prompt / task flow -----------------------------------------------------

  defp select_item(state, item) do
    prompt = %{item: item, answers: [], input: "", error: nil, stage: :input}

    cond do
      item.params != [] -> %{state | view: :prompt, prompt: prompt}
      item[:confirm] -> %{state | view: :prompt, prompt: %{prompt | stage: :confirm}}
      true -> start_task(%{state | prompt: prompt})
    end
  end

  defp accept_input(%{prompt: prompt} = state) do
    param = Enum.at(prompt.item.params, length(prompt.answers))
    input = String.trim(prompt.input)

    cond do
      input == "" and not param.optional ->
        %{state | prompt: %{prompt | error: "Required."}}

      true ->
        prompt = %{prompt | answers: prompt.answers ++ [input], input: "", error: nil}

        cond do
          length(prompt.answers) < length(prompt.item.params) ->
            %{state | prompt: prompt}

          prompt.item[:confirm] ->
            %{state | prompt: %{prompt | stage: :confirm}}

          true ->
            start_task(%{state | prompt: prompt})
        end
    end
  end

  defp start_task(%{prompt: %{item: item, answers: answers}} = state) do
    runner = Runner.start(item.label, Menu.build_run(item, answers))

    %{
      state
      | view: :task,
        prompt: nil,
        task: %{name: item.label, runner: runner, lines: [], result: nil, scroll: 0}
    }
  end

  # -- Rendering --------------------------------------------------------------

  @impl true
  def render(%{data: data} = state, {cols, rows}) do
    right_w = 30
    left_w = cols - right_w
    left = 2
    right = left_w + 1
    panel_w = left_w - 2

    plant_h = 10
    mid_row = 3 + plant_h
    mid_h = 7
    ann_row = mid_row + mid_h
    ann_h = 4
    log_row = ann_row + ann_h

    demand_w = div(panel_w, 2)
    xenon_w = panel_w - demand_w

    Canvas.new(cols, rows)
    |> Canvas.box({1, 1, cols, rows}, title: "AUTONUKE", style: [:cyan])
    |> header(data, state, cols)
    |> plant_panel({3, left, panel_w, plant_h}, data, state)
    |> demand_panel({mid_row, left, demand_w, mid_h}, data, state.history)
    |> xenon_panel({mid_row, left + demand_w, xenon_w, mid_h}, data, state.history)
    |> annunciator_panel({ann_row, left, panel_w, ann_h}, data, state)
    |> operators_panel({3, right, right_w - 1, 16}, data)
    |> health_panel({19, right, right_w - 1, 6}, data, state.diag)
    |> tanks_panel({25, right, right_w - 1, 9}, data)
    |> session_panel({34, right, right_w - 1, 6}, state, rows)
    |> log_strip({log_row, left, panel_w, rows - log_row})
    |> hint_bar(state, rows)
    |> overlay(state, {cols, rows})
  end

  defp hint_bar(canvas, state, rows) do
    hints =
      case state.task do
        nil -> " [t]asks  [o]perators  [h]ealth  [d]rills  [l]og  [S]CRAM  [q]uit "
        %{result: nil} -> " [t] show task  [o]perators  [h]ealth  [l]og  [S]CRAM  [q]uit "
        %{result: _} -> " [t] task result  [o]perators  [h]ealth  [l]og  [S]CRAM  [q]uit "
      end

    canvas = Canvas.put_text(canvas, rows, 3, hints, [:cyan])

    case state.notice do
      nil -> canvas
      {:ok, msg} -> Canvas.put_text(canvas, rows, 46, Canvas.clip(" ✓ #{msg} ", 60), [:green, :bright])
      {:error, msg} -> Canvas.put_text(canvas, rows, 46, Canvas.clip(" ✖ #{msg} ", 60), [:red, :bright])
    end
  end

  defp overlay(canvas, %{view: :scram_confirm}, {cols, rows}) do
    w = 52
    h = 6
    row0 = div(rows - h, 2)
    col0 = div(cols - w, 2)

    canvas
    |> Canvas.box({row0, col0, w, h}, title: "☢ EMERGENCY SCRAM", style: [:red, :bright])
    |> Canvas.put_text(row0 + 1, col0 + 2, "Drop all control rods NOW?", [:red, :bright])
    |> Canvas.put_text(row0 + 2, col0 + 2, "ControlRods & CoreTemp operators will be")
    |> Canvas.put_text(row0 + 3, col0 + 2, "disabled so they can't fight the scram.")
    |> Canvas.put_text(row0 + h - 1, col0 + 2, " [y] SCRAM · [n/esc] cancel ", [:red])
  end

  defp overlay(canvas, %{view: :quit_confirm}, {cols, rows}) do
    w = 52
    h = 5
    row0 = div(rows - h, 2)
    col0 = div(cols - w, 2)

    canvas
    |> Canvas.box({row0, col0, w, h}, title: "QUIT", style: [:red, :bright])
    |> Canvas.put_text(row0 + 1, col0 + 2, "Operators are running this plant.", [:bright])
    |> Canvas.put_text(row0 + 2, col0 + 2, "Quitting stops all automation. Quit anyway?")
    |> Canvas.put_text(row0 + h - 1, col0 + 2, " [y] quit · [n/esc] stay ", [:red])
  end

  defp overlay(canvas, %{view: :health} = state, size), do: health_overlay(canvas, state, size)

  defp overlay(canvas, %{view: :log}, {cols, rows}) do
    w = cols - 4
    h = rows - 2
    row0 = 2
    col0 = 3

    canvas = Canvas.box(canvas, {row0, col0, w, h}, title: "LOG", style: [:cyan, :bright])

    canvas =
      LogBuffer.tail(h - 2)
      |> Enum.with_index()
      |> Enum.reduce(canvas, fn {entry, i}, acc ->
        Canvas.put_segments(acc, row0 + 1 + i, col0 + 2, log_segments(entry), w - 4)
      end)

    Canvas.put_text(canvas, row0 + h - 1, col0 + 2, " [l/esc] close ", [:cyan])
  end

  defp overlay(canvas, %{view: view} = state, size)
       when view in [:drills, :drill_confirm, :drill_prompt] do
    canvas = drills_overlay(canvas, state, size)

    case view do
      :drill_confirm -> drill_confirm_overlay(canvas, state, size)
      :drill_prompt -> drill_prompt_overlay(canvas, state, size)
      :drills -> canvas
    end
  end

  defp overlay(canvas, %{view: :ops} = state, size), do: ops_overlay(canvas, state, size)

  defp overlay(canvas, %{view: :ops_actions} = state, size) do
    canvas |> ops_overlay(state, size) |> ops_actions_overlay(state, size)
  end

  defp overlay(canvas, %{view: :ops_prompt} = state, size) do
    canvas
    |> ops_overlay(state, size)
    |> ops_actions_overlay(state, size)
    |> ops_prompt_overlay(state, size)
  end

  defp overlay(canvas, %{view: :menu} = state, size), do: menu_overlay(canvas, state, size)
  defp overlay(canvas, %{view: :prompt} = state, size), do: prompt_overlay(canvas, state, size)
  defp overlay(canvas, %{view: :task} = state, size), do: task_overlay(canvas, state, size)
  defp overlay(canvas, _state, _size), do: canvas

  # -- Header + panels --------------------------------------------------------

  defp header(canvas, data, state, cols) do
    {label, style} =
      cond do
        data.time == :err -> {"⚠ OFFLINE", [:red, :bright]}
        data.sim_speed == 0 -> {"⏸ PAUSED", [:yellow, :bright]}
        stale?(state) -> {"⚠ STALLED", [:yellow, :bright]}
        true -> {"▶ RUNNING", [:green, :bright]}
      end

    canvas
    |> Canvas.put_text(1, cols - 24, " ⏱ #{fmt(data.time)} ", [:cyan])
    |> Canvas.put_text(1, cols - 12, " #{label} ", style)
    |> Canvas.put_text(2, 3, power_line(data.power))
    |> task_chip(state, cols)
    |> override_chip(data.overrides, cols)
    |> tolerance_chip(Map.get(data, :tolerance, :normal), cols)
  end

  # Overrides mean the operators are NOT doing their normal thing — keep
  # that permanently visible while any are active.
  # A non-default tolerance mode is worth a glance at the header.
  defp tolerance_chip(canvas, :normal, _cols), do: canvas

  defp tolerance_chip(canvas, mode, cols) do
    Canvas.put_text(canvas, 2, cols - 32, " ⊙ #{mode} ", [:cyan, :bright])
  end

  defp override_chip(canvas, [], _cols), do: canvas

  defp override_chip(canvas, overrides, cols) do
    count = length(overrides)
    label = if count == 1, do: "1 OVERRIDE", else: "#{count} OVERRIDES"
    Canvas.put_text(canvas, 2, cols - 18, " ⚙ #{label} ", [:yellow, :bright])
  end

  defp task_chip(canvas, %{task: nil}, _cols), do: canvas

  defp task_chip(canvas, %{task: task}, cols) do
    {text, style} =
      case task.result do
        nil -> {"⚙ task running", [:yellow]}
        :ok -> {"✔ task done", [:green]}
        {:error, _} -> {"✖ task failed", [:red]}
      end

    Canvas.put_text(canvas, 1, cols - 40, " #{text} ", style)
  end

  # No tick from the Ticker for a while → connection to the game stalled.
  defp stale?(state), do: now_ms() - state.ticked_at > 5_000

  defp power_line(p) do
    "⚡ #{fmt_mw(p.gen_kw)} gen   #{fmt(p.demand_mw, "MW", 1)} demand   #{supply(p.supply)}"
  end

  # Where the plant's own internal power comes from right now.
  defp supply(:self), do: "supply: own turbines"
  defp supply(:external), do: "supply: external grid"
  defp supply(:diesel), do: "supply: DIESEL GENS ⚠"
  defp supply(:batteries), do: "supply: BATTERIES ⚠"
  defp supply(:err), do: "supply: ──"

  defp demand_panel(canvas, {row, col, w, _h} = rect, %{demand: demand} = data, history) do
    canvas = Canvas.box(canvas, rect, title: "DEMAND", style: [:green])

    case demand do
      :err ->
        Canvas.put_text(canvas, row + 2, col + 2, "SteamFlow operator not running.", [:faint])

      d ->
        {band_min, band_max} = d.band
        bw = min(max(w - 36, 10), 40)
        bar_c = col + 8

        supplied_ratio =
          case {d.supplied_kwh, d.demand_kw} do
            {s, t} when is_number(s) and is_number(t) and t > 0 -> s / t
            _ -> :err
          end

        levels =
          case d.power_levels do
            [] -> "no turbines"
            levels -> "MSCV " <> Enum.map_join(levels, "+", &to_string/1)
          end

        flags =
          case overrides_for(data, "SteamFlow") do
            [] -> []
            descs -> [{"   ⚙ " <> Enum.join(descs, " · "), [:yellow, :bright]}]
          end

        canvas
        |> Canvas.put_text(row + 1, col + 2, "hour ", [:cyan])
        |> Canvas.put_text(row + 1, bar_c, Canvas.bar(d.hour_elapsed, 1, bw), [:cyan])
        |> Canvas.put_text(row + 1, bar_c + bw + 1, pct(d.hour_elapsed))
        |> Canvas.put_text(row + 1, bar_c + bw + 7, levels, [:faint])
        |> Canvas.put_text(row + 2, col + 2, "MWh  ", [:cyan])
        |> Canvas.put_text(row + 2, bar_c, Canvas.bar(supplied_ratio, 1, bw), [:green])
        |> pace_marker(row + 2, bar_c, bw, d.hour_elapsed)
        |> Canvas.put_text(
          row + 2,
          bar_c + bw + 1,
          "#{fmt_mwh(d.supplied_kwh)} of #{fmt_mwh(d.demand_kw)}"
        )
        |> proj_scale(row + 3, col + 2, bar_c, bw, d.projected_ratio, band_min, band_max)
        |> Canvas.put_text(row + 4, col + 2, "net  ", [:cyan])
        |> Canvas.put_text(row + 4, bar_c, "#{fmt_mw(d.supply_kw)} ", [:bright])
        |> Canvas.put_text(
          row + 4,
          bar_c + 10,
          Canvas.sparkline(history.net_mw, max(w - (bar_c + 10 - col) - 2, 0)),
          [:green]
        )
        |> Canvas.put_segments(
          row + 5,
          col + 2,
          [{"target #{pct(d.target)}  band #{pct(band_min)}–#{pct(band_max)}", [:faint]} | flags],
          w - 4
        )
    end
  end

  # "You should be here by now": expected-pace tick on the supplied bar.
  defp pace_marker(canvas, r, bar_c, bw, hour) when is_number(hour) do
    Canvas.put_text(canvas, r, bar_c + round(hour * (bw - 1)), "┊", [:white, :bright])
  end

  defp pace_marker(canvas, _r, _bar_c, _bw, _hour), do: canvas

  # The projection drawn on a scale of the demand band: green band region,
  # ▲ marker at the projected ratio.
  defp proj_scale(canvas, r, label_c, bar_c, bw, ratio, band_min, band_max) do
    lo = band_min - 0.05
    hi = band_max + 0.05
    pos = fn x -> round((min(max(x, lo), hi) - lo) / (hi - lo) * (bw - 1)) end
    b0 = pos.(band_min)
    b1 = pos.(band_max)

    canvas =
      canvas
      |> Canvas.put_text(r, label_c, "proj ", [:cyan])
      |> Canvas.put_text(r, bar_c, String.duplicate("─", bw), [:faint])
      |> Canvas.put_text(r, bar_c + b0, String.duplicate("━", b1 - b0 + 1), [:green])

    case ratio do
      x when is_number(x) ->
        {text, style} = projection(x, band_min, band_max)

        hint =
          cond do
            x < band_min -> " LOW"
            x > band_max -> " HIGH"
            true -> " ✓"
          end

        canvas
        |> Canvas.put_text(r, bar_c + pos.(x), "▲", style ++ [:bright])
        |> Canvas.put_text(r, bar_c + bw + 1, text <> hint, style)

      _ ->
        Canvas.put_text(canvas, r, bar_c + bw + 1, "proj ──", [:faint])
    end
  end

  defp projection(ratio, band_min, band_max) do
    style =
      cond do
        ratio < band_min or ratio > band_max -> [:red, :bright]
        ratio < band_min + 0.01 or ratio > band_max - 0.01 -> [:yellow, :bright]
        true -> [:green, :bright]
      end

    {"proj #{pct(ratio)}", style}
  end

  defp health_panel(canvas, {row, col, w, h} = rect, %{health: health}, diag) do
    canvas = Canvas.box(canvas, rect, title: "HEALTH  [h] details", style: [:green])

    # Wear is a risk factor, not a failure — never alarm-coloured.
    # Integrity is the real signal: ≥99% is healthy, <70% is where the
    # game says continuous pressure bleed starts.
    integrity_style =
      case health.integrity do
        i when is_number(i) and i < 70 -> [:red, :bright]
        i when is_number(i) and i < 99 -> [:yellow]
        _ -> []
      end

    canvas =
      canvas
      |> Canvas.put_text(row + 1, col + 2, "Integrity #{fmt(health.integrity, "%", 0)}", integrity_style)
      |> Canvas.put_text(row + 2, col + 2, "Wear #{fmt(health.wear, "%", 1)}", [:faint])

    issue_rows = h - 4

    # Fold in maintenance items with real problems (integrity loss or
    # failure flags) — wear-only "attention" entries are not alarms.
    issues =
      case {health.issues, serious_attention_count(diag)} do
        {:err, _} -> :err
        {issues, count} when is_integer(count) and count > 0 -> issues ++ ["#{count} need attention"]
        {issues, _} -> issues
      end

    case issues do
      :err ->
        Canvas.put_text(canvas, row + 3, col + 2, "── unreadable", [:faint])

      [] ->
        Canvas.put_text(canvas, row + 3, col + 2, "✓ no active issues", [:green])

      issues ->
        {shown, rest} = Enum.split(issues, issue_rows)

        canvas =
          shown
          |> Enum.with_index()
          |> Enum.reduce(canvas, fn {issue, i}, acc ->
            Canvas.put_text(acc, row + 3 + i, col + 2, Canvas.clip("✖ #{issue}", w - 4), [:red, :bright])
          end)

        case rest do
          [] -> canvas
          more -> Canvas.put_text(canvas, row + h - 1, col + w - 12, " +#{length(more)} more ", [:red])
        end
    end
  end

  defp serious_attention_count(%{data: %{maintenance: %{items: items}}}) when is_list(items) do
    Enum.count(items, &serious_item?/1)
  end

  defp serious_attention_count(_diag), do: nil

  # Wear alone never makes an item serious.
  defp serious_item?(item) do
    (is_number(item.integrity) and item.integrity < 99.0) or item.flags != []
  end

  defp log_strip(canvas, {_row, _col, _w, h}) when h < 3, do: canvas

  defp log_strip(canvas, {row, col, w, h}) do
    canvas = Canvas.box(canvas, {row, col, w, h}, title: "LOG  [l] full view", style: [:cyan])

    LogBuffer.tail(h - 2)
    |> Enum.with_index()
    |> Enum.reduce(canvas, fn {entry, i}, acc ->
      Canvas.put_segments(acc, row + 1 + i, col + 2, log_segments(entry), w - 4)
    end)
  end

  # Syntax-highlighted log line: faint game-time stamp, severity-coloured
  # level tag, cyan operator prefix, message coloured only when it matters.
  defp log_segments(entry) do
    [
      {entry.time <> " ", [:faint]},
      {"[#{entry.level}] ", level_style(entry.level)},
      case entry.prefix do
        nil -> {"", []}
        prefix -> {"[#{prefix}] ", [:cyan]}
      end,
      {entry.text, message_style(entry.level)}
    ]
  end

  defp level_style(level) when level in [:emergency, :alert, :critical, :error], do: [:red, :bright]
  defp level_style(:warning), do: [:yellow, :bright]
  defp level_style(:notice), do: [:green]
  defp level_style(:debug), do: [:faint]
  defp level_style(_info), do: [:faint]

  defp message_style(level) when level in [:emergency, :alert, :critical, :error], do: [:red, :bright]
  defp message_style(:warning), do: [:yellow]
  defp message_style(:debug), do: [:faint]
  defp message_style(_), do: []

  # -- Plant schematic --------------------------------------------------------

  # The live mimic diagram: core vessel → SG manifold → per-loop lanes
  # (steam generator → turbine) → grid collector, with the condenser
  # return bus underneath. Flow markers march one cell per game tick, so
  # the plant visibly stops when the sim pauses.
  defp plant_panel(canvas, {row, col, w, _h} = rect, data, state) do
    %{pzr: pzr} = data
    phase = if is_number(data.sim_speed) and data.sim_speed > 0, do: state.anim, else: 0

    # Below ~125 interior columns the lanes switch to a compact format so
    # the turbine column still fits inside the panel.
    compact? = w < 125
    mc = col + 20
    lane_c = mc + 3
    sg_w = if compact?, do: 26, else: 36
    turb_w = if compact?, do: 18, else: 24
    cc = max(col + w - 30, lane_c + sg_w + turb_w + 7)
    steam_len = min(max(cc - lane_c - sg_w - turb_w - 7, 4), 16)
    turb_c = lane_c + sg_w + steam_len + 1
    grid_c = cc + 2
    geo = %{mc: mc, lane_c: lane_c, sg_w: sg_w, steam_len: steam_len, turb_c: turb_c, cc: cc, turb_w: turb_w, compact?: compact?}

    canvas =
      canvas
      |> Canvas.box(rect, title: "PLANT", style: [:green])
      |> core_vessel({row + 2, col + 2}, data)
      |> Canvas.put_segments(
        row + 1,
        mc + 3,
        [
          {"PZR ", [:cyan]},
          {"#{fmt(pzr.temp, "°C", 0)} · #{fmt(pzr.pressure, "bar", 1)} · heat #{onoff(pzr.heaters)}", []}
        ],
        w - 24
      )
      |> Canvas.put_text(row + 2, lane_c + 5, "STEAM GENERATORS", [:faint])
      |> Canvas.put_text(row + 2, turb_c + 3, "TURBINES", [:faint])
      |> flow_h(row + 4, col + 17, mc - col - 17, :right, phase, :red)
      |> Canvas.put_text(row + 3, mc, "╭", [:green])
      |> Canvas.put_text(row + 4, mc, "┤", [:green])
      |> Canvas.put_text(row + 5, mc, "╰", [:green])
      |> Canvas.put_text(row + 3, cc, "╮", [:green])
      |> Canvas.put_text(row + 4, cc, "├", [:green])
      |> Canvas.put_text(row + 5, cc, "╯", [:green])

    canvas =
      data.loops
      |> Enum.with_index()
      |> Enum.reduce(canvas, fn {l, i}, acc ->
        lane(acc, row + 3 + i, geo, data, l, phase)
      end)

    # The grid block only draws when the collector sits at its natural
    # spot; on very narrow panels it would smear across the border.
    canvas =
      if cc == col + w - 30 do
        canvas
        |> flow_h(row + 4, cc + 1, 3, :right, phase, :yellow)
        |> Canvas.put_segments(
          row + 4,
          grid_c + 3,
          [{"⌁ GRID ", [:yellow, :bright]}, {fmt_mw(data.power.gen_kw), [:bright]}],
          max(col + w - grid_c - 4, 0)
        )
        |> Canvas.put_text(row + 5, grid_c + 3, "load #{fmt(data.power.demand_mw, "MW", 1)}", [:faint])
      else
        canvas
      end

    condenser_bus(canvas, row + 7, mc, cc, data, phase)
  end

  # A double-line box — the vessel look for the core.
  defp dbox(canvas, {row, col, w, h}, title, style) do
    bottom = row + h - 1

    canvas
    |> Canvas.fill({row, col, w, h})
    |> Canvas.put_text(row, col, "╔" <> String.duplicate("═", w - 2) <> "╗", style)
    |> Canvas.put_text(bottom, col, "╚" <> String.duplicate("═", w - 2) <> "╝", style)
    |> then(fn acc ->
      Enum.reduce((row + 1)..(bottom - 1)//1, acc, fn r, a ->
        a
        |> Canvas.put_text(r, col, "║", style)
        |> Canvas.put_text(r, col + w - 1, "║", style)
      end)
    end)
    |> Canvas.put_text(row, col + 2, title, style)
  end

  defp core_vessel(canvas, {r, c}, %{core: core} = data) do
    title =
      case overrides_for(data, "ControlRods") do
        [] -> " CORE "
        _ -> " CORE ⚙ "
      end

    {target, target_style} =
      case {core.target, overrides_for(data, "CoreTemp")} do
        {:err, _} -> {"→ ──", [:faint]}
        {t, []} -> {"→ #{fmt(t, "°C", 1)}", [:faint]}
        {t, _} -> {"→ #{fmt(t, "°C", 1)} ⚙", [:yellow, :bright]}
      end

    {bars, margin} = rod_bars(core)

    rods_style =
      case margin do
        m when is_number(m) and m < 10 -> [:red, :bright]
        _ -> [:cyan]
      end

    canvas
    |> dbox({r, c, 15, 7}, title, [:green, :bright])
    |> Canvas.put_text(r + 1, c + 2, fmt(core.temp, "°C", 1), [:bright])
    |> Canvas.put_text(r + 2, c + 2, target, target_style)
    |> Canvas.put_text(r + 3, c + 2, "B #{fmt(core.boron_ppm, "ppm", 0)}")
    |> Canvas.put_text(r + 4, c + 2, "F #{fmt(core.fill, "m³", 0)}")
    |> Canvas.put_text(r + 5, c + 2, bars, rods_style)
    |> Canvas.put_text(r + 5, c + 11, margin_label(margin), [:faint])
  end

  @rod_glyphs ~w(▁ ▂ ▃ ▄ ▅ ▆ ▇ █)

  # One glyph per rod bank: bar height = insertion depth (the reactivity
  # reserve XenonGuard cares about). Absent banks render as dots.
  defp rod_bars(%{rods: rods} = core) do
    bars =
      Enum.map_join(rods, fn
        {_bank, pos} when is_number(pos) ->
          Enum.at(@rod_glyphs, round(min(max(pos, 0), 100) / 100 * 7))

        {_bank, _} ->
          "·"
      end)

    {bars, rod_margin(core)}
  end

  defp margin_label(m) when is_number(m), do: String.pad_leading("#{round(m)}", 3)
  defp margin_label(_), do: ""

  defp lane(canvas, r, geo, data, l, phase) do
    %{mc: mc, lane_c: lane_c, sg_w: sg_w, steam_len: steam_len, turb_c: turb_c, cc: cc, turb_w: turb_w, compact?: compact?} = geo
    {mark, mark_style, service?} = loop_state_mark(data, l.loop)
    base = if service?, do: [], else: [:faint]

    sg =
      if compact? do
        "#{String.pad_leading(fmt(l.sg_temp, "", 0), 4)}°C " <>
          "#{String.pad_leading(fmt(l.sg_pressure, "", 1), 5)}b " <>
          "#{String.pad_leading(fmt(l.outlet, "", 0), 3)}kg"
      else
        "#{String.pad_leading(fmt(l.sg_temp, "", 1), 6)}°C " <>
          "#{String.pad_leading(fmt(l.sg_pressure, "", 1), 5)} bar " <>
          "#{String.pad_leading(fmt(l.outlet, "", 0), 4)} kg/m"
      end

    boost =
      case overrides_for(data, "SecondaryFill L#{l.loop}") do
        [] -> ""
        _ -> "⚙"
      end

    canvas =
      canvas
      |> Canvas.put_text(r, mc + 1, "─▶", if(service?, do: [:red], else: [:faint]))
      |> Canvas.put_text(r, lane_c + 1, circled(l.loop), if(service?, do: [:cyan, :bright], else: [:faint]))
      |> Canvas.put_text(r, lane_c + 3, mark, mark_style)
      |> Canvas.put_text(r, lane_c + 5, sg, base)
      |> then(fn c ->
        if boost == "" do
          c
        else
          Canvas.put_text(c, r, lane_c + 5 + String.length(sg) + 1, boost, [:yellow, :bright])
        end
      end)

    steaming? = service? and is_number(l.outlet) and l.outlet > 1

    canvas =
      if steaming? do
        flow_h(canvas, r, lane_c + sg_w, steam_len, :right, phase, :white)
      else
        Canvas.put_text(canvas, r, lane_c + sg_w, String.duplicate("╌", steam_len), [:faint])
      end

    turb =
      case {service?, l.connected} do
        {false, _} ->
          [{"× out of service", [:faint]}]

        {_, true} when compact? ->
          [
            {"⚡", [:yellow, :bright]},
            {String.pad_leading(fmt_mw(l.gen_kw), 8), [:bright]},
            {" #{fmt(l.gen_hz, "", 1)} ", []},
            {hz_mark(l.gen_hz), hz_mark_style(l.gen_hz)}
          ]

        {_, true} ->
          [
            {"⚡ ", [:yellow, :bright]},
            {String.pad_leading(fmt_mw(l.gen_kw), 8), [:bright]},
            {" #{fmt(l.gen_hz, "Hz", 1)} ", []},
            {hz_mark(l.gen_hz), hz_mark_style(l.gen_hz)}
          ]

        {_, false} ->
          [{"○ off grid", [:faint]}]

        {_, :err} ->
          [{"──", [:faint]}]
      end

    canvas = Canvas.put_segments(canvas, r, turb_c + 1, turb, turb_w)

    link_c = turb_c + turb_w + 1
    link = String.duplicate(if(l.connected == true, do: "─", else: " "), max(cc - link_c, 0))
    Canvas.put_text(canvas, r, link_c, link, [:faint])
  end

  # 50 Hz within ±0.3 is synced; anything else deserves a glance.
  defp hz_mark(hz) when is_number(hz) and abs(hz - 50.0) <= 0.3, do: "✓"
  defp hz_mark(hz) when is_number(hz), do: "⚠"
  defp hz_mark(_), do: ""

  defp hz_mark_style(hz) when is_number(hz) and abs(hz - 50.0) <= 0.3, do: [:green]
  defp hz_mark_style(_), do: [:yellow, :bright]

  # The return bus: condensate flowing right-to-left back to the feed side.
  defp condenser_bus(canvas, r, mc, cc, data, phase) do
    c = data.condenser

    boosts =
      [
        {overrides_for(data, "CondenserFill"), " ⚙fill"},
        {overrides_for(data, "CondenserCooling"), " ⚙cool"}
      ]
      |> Enum.filter(fn {ovr, _} -> ovr != [] end)
      |> Enum.map(fn {_, label} -> {label, [:yellow, :bright]} end)

    segs =
      [
        {" CONDENSER ", [:cyan, :bright]},
        {"#{fmt(c.temp, "°C", 1)} · ", []},
        {"vac #{fmt(ratio_percent(c.vacuum), "%", 1)}", vac_style(c.vacuum)},
        {" · pump #{onoff(c.vac_active)} · fill #{fmt(c.fill, "%", 1)} · ret #{fmt(c.retention, "%", 1)}", []}
      ] ++ boosts ++ [{" ", []}]

    text_w = segs |> Enum.map(fn {t, _} -> Canvas.display_width(t) end) |> Enum.sum()

    canvas
    |> flow_h(r, mc, 5, :left, phase, :cyan)
    |> Canvas.put_segments(r, mc + 5, segs, max(cc - mc - 5, 0))
    |> flow_h(r, mc + 5 + text_w, cc - mc - 4 - text_w, :left, phase, :cyan)
  end

  defp vac_style(v) when is_number(v) and v < 0.90, do: [:red, :bright]
  defp vac_style(v) when is_number(v) and v < 0.95, do: [:yellow]
  defp vac_style(_), do: []

  # A pipe whose flow markers march along it, one cell per game tick.
  defp flow_h(canvas, _row, _col, len, _dir, _phase, _color) when len < 1, do: canvas

  defp flow_h(canvas, row, col, len, dir, phase, color) do
    canvas = Canvas.put_text(canvas, row, col, String.duplicate("═", len), [color, :faint])

    {marker, offset} =
      case dir do
        :right -> {"▶", fn i -> Integer.mod(i - phase, 4) end}
        :left -> {"◀", fn i -> Integer.mod(i + phase, 4) end}
      end

    0..(len - 1)
    |> Enum.filter(&(offset.(&1) == 0))
    |> Enum.reduce(canvas, &Canvas.put_text(&2, row, col + &1, marker, [color, :bright]))
  end

  # -- Xenon forecast ---------------------------------------------------------

  # Iodine on hand turns into xenon within hours (6 h on Normal, 4-10 h on
  # Advanced — AutoNuke.CoreModel), so xenon + iodine is the coming peak.
  # This panel is the early-warning radar: current xenon vs. XenonGuard's
  # ceiling (difficulty-dependent: it's a reactivity cost), the committed
  # xenon, the trend, and how much rod reserve is left to ride a wave out.
  defp xenon_panel(canvas, {row, col, w, _h} = rect, %{core: core} = data, history) do
    canvas = Canvas.box(canvas, rect, title: "XENON", style: [:green])

    advanced? = Map.get(core, :advanced?) == true
    ceiling = AutoNuke.Operator.XenonGuard.xenon_ceiling(advanced?)
    committed = committed_xenon(core, advanced?)
    wave? = Enum.any?(Map.get(data, :overrides, []), &(&1.op == "XenonGuard"))
    margin = rod_margin(core)

    bw = min(max(w - 34, 8), 30)
    bar_c = col + 8

    xe_style =
      cond do
        is_number(core.xenon) and core.xenon > ceiling -> [:red, :bright]
        is_number(core.xenon) and core.xenon > 0.8 * ceiling -> [:yellow]
        true -> [:green]
      end

    io_style =
      if is_number(committed) and committed > ceiling,
        do: [:yellow, :bright],
        else: []

    {rods_text, rods_style} =
      case margin do
        m when is_number(m) and m < 10 -> {"#{round(m)}% inserted — reserve nearly gone", [:red, :bright]}
        m when is_number(m) -> {"#{round(m)}% inserted — wave reserve", [:faint]}
        _ -> {"── no rod data", [:faint]}
      end

    {phase_text, phase_style} = xenon_phase(core, history, ceiling, committed, advanced?, wave?)

    canvas
    |> Canvas.put_text(row + 1, col + 2, Canvas.clip(phase_text, w - 4), phase_style)
    |> Canvas.put_text(row + 2, col + 2, "Xe   ", [:cyan])
    |> Canvas.put_text(row + 2, bar_c, Canvas.bar(core.xenon, ceiling * 1.2, bw), xe_style)
    |> Canvas.put_text(row + 2, bar_c + bw + 1, "#{fmt(core.xenon, "", 1)}  ceiling #{fmt(ceiling, "", 0)}")
    |> Canvas.put_text(row + 3, col + 2, "I    ", [:cyan])
    |> Canvas.put_segments(
      row + 3,
      bar_c,
      [
        {"#{fmt(core.iodine, "", 1)} stored → Xe #{fmt(committed, "", 1)} committed", io_style},
        {"  +#{fmt(core.iodine_gen, "", 2)}/cycle", [:faint]}
      ],
      w - (bar_c - col) - 2
    )
    |> Canvas.put_text(row + 4, col + 2, "trend", [:cyan])
    |> Canvas.put_text(row + 4, bar_c, Canvas.sparkline(history.xenon, max(w - (bar_c - col) - 2, 0)), [:green])
    |> Canvas.put_text(row + 5, col + 2, "rods ", [:cyan])
    |> Canvas.put_text(row + 5, bar_c, Canvas.bar(margin, 100, bw), if(rods_style == [:faint], do: [:cyan], else: rods_style))
    |> Canvas.put_text(row + 5, bar_c + bw + 1, Canvas.clip(rods_text, max(w - (bar_c + bw + 1 - col) - 2, 0)), rods_style)
  end

  defp committed_xenon(%{xenon: xe, iodine: io}, advanced?) when is_number(xe) and is_number(io),
    do: AutoNuke.Operator.XenonGuard.committed(xe, io, advanced?)

  defp committed_xenon(_core, _advanced?), do: nil

  defp xenon_phase(core, history, ceiling, committed, advanced?, wave?) do
    cond do
      wave? or (is_number(core.xenon) and core.xenon > ceiling) ->
        {"● WAVE IN PROGRESS — riding it out on rod and boron margin", [:red, :bright]}

      is_number(committed) and committed > ceiling ->
        eta = if advanced?, do: "4-10 h", else: "~6 h"
        {"● BUILDING — iodine on hand lands as a wave within #{eta}", [:yellow, :bright]}

      true ->
        case xenon_trend(history.xenon) do
          :rising -> {"● RISING", [:yellow]}
          :falling -> {"● DECAYING — burning off", [:green]}
          :flat -> {"● QUIET", [:green]}
        end
    end
  end

  defp xenon_trend(values) do
    case values |> Enum.filter(&is_number/1) |> Enum.take(-6) do
      [first | _] = ns when length(ns) >= 2 ->
        cond do
          List.last(ns) - first > 0.5 -> :rising
          List.last(ns) - first < -0.5 -> :falling
          true -> :flat
        end

      _ ->
        :flat
    end
  end

  defp rod_margin(core) do
    core.rods
    |> Enum.map(fn {_bank, pos} -> pos end)
    |> Enum.filter(&is_number/1)
    |> case do
      [] -> nil
      positions -> Enum.sum(positions) / length(positions)
    end
  end

  # -- Annunciator ------------------------------------------------------------

  # A classic control-room annunciator: a fixed grid of named tiles that
  # light yellow (attention) or red (alarm). Fixed positions mean the eye
  # learns where each fault lives; MELTDOWN flashes with the tick.
  defp annunciator_panel(canvas, {row, col, w, _h} = rect, data, state) do
    tiles = annunciator_tiles(data, state)
    lit = Enum.count(tiles, fn {_t, s} -> s != :off end)

    {title, style} =
      if lit == 0,
        do: {"ANNUNCIATOR — all clear", [:green]},
        else: {"ANNUNCIATOR — #{lit} LIT", [:yellow, :bright]}

    canvas = Canvas.box(canvas, rect, title: title, style: style)

    per_row = div(length(tiles) + 1, 2)
    tw = min(max(div(w - 3, per_row), 10), 15)

    tiles
    |> Enum.with_index()
    |> Enum.reduce(canvas, fn {{label, status}, i}, acc ->
      r = row + 1 + div(i, per_row)
      c = col + 2 + rem(i, per_row) * tw
      Canvas.put_text(acc, r, c, tile_label(label, tw - 1), tile_style(status, state.anim))
    end)
  end

  defp annunciator_tiles(%{health: health, demand: demand, power: power, condenser: cond, tanks: tanks} = data, state) do
    issues =
      case health.issues do
        :err -> []
        list -> list
      end

    has? = fn label -> label in issues end
    device? = Enum.any?(issues, &String.contains?(&1, ": "))

    proj_out =
      case demand do
        %{projected_ratio: r, band: {mn, mx}} when is_number(r) -> r < mn or r > mx
        _ -> false
      end

    integrity =
      case health.integrity do
        i when is_number(i) and i < 70 -> :alarm
        i when is_number(i) and i < 99 -> :warn
        _ -> :off
      end

    vac =
      case cond.vacuum do
        v when is_number(v) and v < 0.90 -> :alarm
        v when is_number(v) and v < 0.95 -> :warn
        _ -> :off
      end

    wave =
      if has?.("Xenon wave in progress") do
        case rod_margin(data.core) do
          m when is_number(m) and m < 10 -> :alarm
          _ -> :warn
        end
      else
        :off
      end

    tank_low = Enum.any?(tanks, fn {_label, f} -> is_number(f) and f < 15 end)

    [
      {"MELTDOWN", flag(has?.("MELTDOWN IMMINENT"), :flash)},
      {"ALARMS", flag(has?.("Alarms active"), :alarm)},
      {"INTEGRITY", integrity},
      {"XE WAVE", wave},
      {"IODINE", flag(has?.("Iodine production high"), :warn)},
      {"OFF-BAND", flag(proj_out, :warn)},
      {"RODS", flag(has?.("Rods deformed") or has?.("Rods misaligned"), :alarm)},
      {"CND PUMP", flag(has?.("Condenser pump overload"), :alarm)},
      {"DIESEL", flag(power.supply == :diesel, :alarm)},
      {"BATTERY", flag(power.supply == :batteries, :alarm)},
      {"EXT PWR", flag(power.supply == :external, :warn)},
      {"LOW VAC", vac},
      {"EM GEN",
       flag(
         has?.("Em. generator 1 maintenance") or has?.("Em. generator 2 maintenance"),
         :warn
       )},
      {"TANK LOW", flag(tank_low, :warn)},
      {"DEVICE", flag(device?, :alarm)},
      {"STALE", flag(data.time == :err or stale?(state), :warn)}
    ]
  end

  defp flag(true, level), do: level
  defp flag(_condition, _level), do: :off

  defp tile_label(label, width) do
    pad = max(width - String.length(label), 0)
    left = div(pad, 2)
    String.duplicate(" ", left) <> label <> String.duplicate(" ", pad - left)
  end

  defp tile_style(:off, _anim), do: [:faint]
  defp tile_style(:warn, _anim), do: [:yellow_background, :black]
  defp tile_style(:alarm, _anim), do: [:red_background, :white, :bright]

  defp tile_style(:flash, anim) do
    if rem(anim, 2) == 0, do: [:red_background, :white, :bright], else: [:red, :bright]
  end

  # -- Session scorecard panel ------------------------------------------------

  defp session_panel(canvas, {row, col, _w, h} = rect, %{session: session}, rows) do
    if row + h - 1 > rows - 1 do
      canvas
    else
      canvas = Canvas.box(canvas, rect, title: "SESSION", style: [:green])

      case session do
        nil ->
          Canvas.put_text(canvas, row + 1, col + 2, "collecting…", [:faint])

        s ->
          total = s.in_band + s.out_band

          {in_text, in_style} =
            case total do
              0 -> {"──", [:faint]}
              n -> in_band_score(s.in_band / n)
            end

          canvas
          |> Canvas.put_text(row + 1, col + 2, "uptime")
          |> Canvas.put_text(row + 1, col + 13, AutoNuke.Time.timestamp_to_string(s.last_ts - s.start_ts), [:bright])
          |> Canvas.put_text(row + 2, col + 2, "delivered")
          |> Canvas.put_text(row + 2, col + 13, "#{:erlang.float_to_binary(s.mwh, decimals: 1)} MWh", [:bright])
          |> Canvas.put_text(row + 3, col + 2, "in band")
          |> Canvas.put_text(row + 3, col + 13, in_text, in_style)
          |> Canvas.put_text(row + 4, col + 2, "peak")
          |> Canvas.put_text(row + 4, col + 13, fmt_mw(s.peak_kw), [:bright])
      end
    end
  end

  defp in_band_score(ratio) do
    text = "#{round(ratio * 100)}%"

    cond do
      ratio >= 0.95 -> {text, [:green, :bright]}
      ratio >= 0.80 -> {text, []}
      true -> {text, [:yellow, :bright]}
    end
  end

  # Intended vs. actual loop state, from the plant-wide intent registry
  # and the loop lists the operators actually hold:
  #   ✓ in service · × out of service · ~ starting up or still syncing
  defp loop_state_mark(%{loop_state: ls}, loop) do
    intent = Map.get(ls.intents, loop)

    managed =
      [ls.steam_flow, ls.core_temp]
      |> Enum.filter(&is_list/1)
      |> Enum.map(&(loop in &1))

    case {intent, managed} do
      {nil, _} -> {" ", [], true}
      {:active, []} -> {"✓", [:green], true}
      {:active, m} -> if Enum.all?(m), do: {"✓", [:green], true}, else: {"~", [:yellow, :bright], true}
      {:starting, _} -> {"~", [:yellow, :bright], true}
      {:stopped, m} -> if Enum.any?(m), do: {"~", [:yellow, :bright], true}, else: {"×", [:yellow], false}
    end
  end

  defp loop_state_mark(_data, _loop), do: {" ", [], true}

  # All active override/boost descriptions for one operator label.
  defp overrides_for(data, op) do
    Map.get(data, :overrides, [])
    |> Enum.filter(&(&1.op == op))
    |> Enum.map(& &1.desc)
  end

  defp operators_panel(canvas, {row, col, w, _h} = rect, %{operators: operators} = data) do
    canvas = Canvas.box(canvas, rect, title: "OPERATORS", style: [:green])

    operators
    |> Enum.with_index()
    |> Enum.reduce(canvas, fn {{name, status}, i}, acc ->
      {mark, style} =
        case status do
          true -> {"✓", [:green]}
          {:count, n} -> {"#{n}", [:green]}
          false -> {"·", [:faint]}
        end

      overridden? =
        Enum.any?(data.overrides, &String.starts_with?(&1.op, to_string(name)))

      acc
      |> Canvas.put_text(row + 1 + i, col + 2, mark, style)
      |> Canvas.put_text(row + 1 + i, col + 4, "#{name}", if(status == false, do: [:faint], else: []))
      |> then(fn c ->
        if overridden?, do: Canvas.put_text(c, row + 1 + i, col + w - 3, "⚙", [:yellow, :bright]), else: c
      end)
    end)
  end

  defp tanks_panel(canvas, {row, col, w, h} = rect, %{tanks: tanks}) do
    canvas = Canvas.box(canvas, rect, title: "TANKS %", style: [:green])
    bw = max(w - 22, 4)

    tanks
    |> Enum.take(max(h - 2, 0))
    |> Enum.with_index()
    |> Enum.reduce(canvas, fn {{label, fill}, i}, acc ->
      style =
        case fill do
          f when is_number(f) and f < 15 -> [:red, :bright]
          f when is_number(f) and f < 30 -> [:yellow]
          f when is_number(f) -> [:green]
          _ -> [:faint]
        end

      acc
      |> Canvas.put_text(row + 1 + i, col + 2, label)
      |> Canvas.put_text(row + 1 + i, col + 15, Canvas.bar(fill, 100, bw), style)
      |> Canvas.put_text(row + 1 + i, col + 15 + bw + 1, String.pad_leading(fmt(fill, "", 1), 5))
    end)
  end

  # -- Operators overlays -----------------------------------------------------

  defp ops_overlay(canvas, %{ops: ops, view: view, data: data}, {cols, rows}) do
    h = min(length(ops.list) + 5, rows - 2)
    w = 58
    row0 = max(div(rows - h, 2), 2)
    col0 = max(div(cols - w, 2), 2)

    canvas =
      canvas
      |> Canvas.box({row0, col0, w, h}, title: "OPERATORS", style: [:magenta, :bright])
      |> Canvas.put_text(
        row0 + h - 1,
        col0 + 2,
        " ↑↓ · enter adjust · [s] supervise all · esc ",
        [:magenta]
      )

    # Description of the operator under the cursor.
    canvas =
      case Enum.at(ops.list, ops.cursor) do
        %{desc: desc} -> Canvas.put_text(canvas, row0 + h - 3, col0 + 2, Canvas.clip(desc, w - 4), [:cyan])
        _ -> canvas
      end

    canvas =
      ops.list
      |> Enum.with_index()
      |> Enum.reduce(canvas, fn {entry, i}, acc ->
        r = row0 + 1 + i
        selected? = i == ops.cursor and view == :ops

        {mark, mark_style} =
          case entry.status do
            :supervised -> {"✓", [:green]}
            :unsupervised -> {"!", [:yellow]}
            :stopped -> {"·", [:faint]}
          end

        base = if selected?, do: [:magenta_background, :bright], else: []

        acc
        |> then(fn c ->
          if selected?, do: Canvas.fill(c, {r, col0 + 1, w - 2, 1}, " ", [:magenta_background]), else: c
        end)
        |> Canvas.put_text(r, col0 + 2, mark, mark_style ++ if(selected?, do: [:magenta_background], else: []))
        |> Canvas.put_text(r, col0 + 4, entry.label, base)
        |> Canvas.put_text(r, col0 + w - 15, status_word(entry.status), base ++ [:faint])
        |> then(fn c ->
          if override_for(data, entry.label) do
            Canvas.put_text(c, r, col0 + w - 3, "⚙", [:yellow, :bright] ++ if(selected?, do: [:magenta_background], else: []))
          else
            c
          end
        end)
      end)

    # Flash beats override detail on the shared line; both are transient.
    selected_override =
      case Enum.at(ops.list, ops.cursor) do
        %{label: label} -> override_for(data, label)
        _ -> nil
      end

    case {ops.flash, selected_override} do
      {{:ok, msg}, _} ->
        Canvas.put_text(canvas, row0 + h - 2, col0 + 2, Canvas.clip("✓ #{msg}", w - 4), [:green])

      {{:error, msg}, _} ->
        Canvas.put_text(canvas, row0 + h - 2, col0 + 2, Canvas.clip("✖ #{msg}", w - 4), [:red, :bright])

      {nil, %{desc: desc}} ->
        Canvas.put_text(canvas, row0 + h - 2, col0 + 2, Canvas.clip("⚙ active: #{desc}", w - 4), [:yellow, :bright])

      {nil, nil} ->
        canvas
    end
  end

  # SteamFlow can have both an override and a boost — show the first,
  # the ⚙ marker covers the rest.
  defp override_for(%{overrides: overrides}, label) do
    Enum.find(overrides, &(&1.op == label))
  end

  defp status_word(:supervised), do: "running"
  defp status_word(:unsupervised), do: "unsupervised"
  defp status_word(:stopped), do: "stopped"

  defp ops_actions_overlay(canvas, %{ops: %{actions: {entry, actions}} = ops, view: view}, {cols, rows}) do
    h = length(actions) + 3
    w = 40
    row0 = max(div(rows - h, 2), 2)
    col0 = max(div(cols - w, 2) + 10, 2)

    canvas =
      canvas
      |> Canvas.box({row0, col0, w, h}, title: entry.label, style: [:yellow, :bright])
      |> Canvas.put_text(row0 + h - 1, col0 + 2, " enter run · esc back ", [:yellow])

    actions
    |> Enum.with_index()
    |> Enum.reduce(canvas, fn {action, i}, acc ->
      r = row0 + 1 + i
      selected? = i == ops.action_cursor and view == :ops_actions

      if selected? do
        acc
        |> Canvas.fill({r, col0 + 1, w - 2, 1}, " ", [:yellow_background])
        |> Canvas.put_text(r, col0 + 2, "▸ #{action.label}", [:yellow_background, :black])
      else
        Canvas.put_text(acc, r, col0 + 3, action.label)
      end
    end)
  end

  defp ops_actions_overlay(canvas, _state, _size), do: canvas

  defp ops_prompt_overlay(canvas, %{ops: %{input: %{action: action, text: text}}}, {cols, rows}) do
    [param] = action.params
    w = 40
    h = 5
    row0 = max(div(rows - h, 2) + 3, 2)
    col0 = max(div(cols - w, 2) + 14, 2)

    canvas
    |> Canvas.box({row0, col0, w, h}, title: action.label, style: [:cyan, :bright])
    |> Canvas.put_text(row0 + 1, col0 + 2, Canvas.clip("#{param.label} (#{param.hint})", w - 4))
    |> Canvas.put_text(row0 + 2, col0 + 2, Canvas.clip("> #{text}█", w - 4), [:bright])
    |> Canvas.put_text(row0 + h - 1, col0 + 2, " enter apply · esc back ", [:cyan])
  end

  defp ops_prompt_overlay(canvas, _state, _size), do: canvas

  # -- Plant health overlay ---------------------------------------------------

  defp health_overlay(canvas, %{diag: diag, data: data, health_scroll: scroll}, {cols, rows}) do
    w = min(cols - 4, 90)
    h = rows - 2
    row0 = 2
    col0 = max(div(cols - w, 2), 2)

    canvas = Canvas.box(canvas, {row0, col0, w, h}, title: "PLANT HEALTH", style: [:green, :bright])

    lines = health_lines(diag.data, data, w - 4)
    visible = h - 2
    scroll = min(scroll, max(length(lines) - visible, 0))

    canvas =
      lines
      |> Enum.slice(scroll, visible)
      |> Enum.with_index()
      |> Enum.reduce(canvas, fn {{text, style}, i}, acc ->
        Canvas.put_text(acc, row0 + 1 + i, col0 + 2, Canvas.clip(text, w - 4), style)
      end)

    footer =
      case length(lines) - visible do
        rest when rest > 0 -> " ↑↓ pgup/pgdn scroll (#{scroll}/#{rest}) · esc close "
        _ -> " esc close "
      end

    Canvas.put_text(canvas, row0 + h - 1, col0 + 2, footer, [:green])
  end

  defp health_lines(:err, _data, _width) do
    [
      {"Diagnostics unavailable.", [:red, :bright]},
      {"", []},
      {"The AO diagnostics feed could not be read — game offline", [:faint]},
      {"or the endpoint failed. Retrying every few seconds.", [:faint]}
    ]
  end

  defp health_lines(diag, data, _width) do
    vitals =
      {"Core integrity #{fmt(data.health.integrity, "%", 0)} · core wear #{fmt(data.health.wear, "%", 1)}",
       [:bright]}

    [vitals, {"", []}]
    |> Kernel.++(named_list("ALARMS", diag.alarms, [:red, :bright]))
    |> Kernel.++(named_list("SITUATIONS", diag.situations, [:yellow, :bright]))
    |> Kernel.++(maintenance_lines(diag.maintenance))
  end

  defp named_list(title, entries, style) do
    case entries do
      [] -> [{"#{title}: none", [:faint]}]
      list -> [{"#{title}:", style} | Enum.map(list, &{"  ✖ #{&1}", style})]
    end
    |> Kernel.++([{"", []}])
  end

  defp maintenance_lines(nil) do
    [{"No maintenance analysis available.", [:faint]}]
  end

  defp maintenance_lines(ms) do
    header =
      {"MAINTENANCE — analysed #{ms.timestamp} (#{ms.age_minutes} min ago), " <>
         "#{ms.element_count} elements, #{ms.attention_count} need attention", [:cyan]}

    items =
      case ms.items do
        [] ->
          [{"  ✓ nothing needs attention", [:green]}]

        items ->
          items
          |> Enum.sort_by(fn item -> {item.integrity || 100.0, -(item.wear || 0.0)} end)
          |> Enum.flat_map(&item_lines/1)
      end

    [header, {"", []} | items]
  end

  defp item_lines(item) do
    # Integrity loss and failure flags are alarming; wear alone is just
    # elevated risk and renders unhighlighted.
    style =
      cond do
        is_number(item.integrity) and item.integrity < 70 -> [:red, :bright]
        is_number(item.integrity) and item.integrity < 99 -> [:yellow]
        item.flags != [] -> [:yellow]
        true -> [:faint]
      end

    flags = if item.flags == [], do: "", else: "  [#{Enum.join(item.flags, ", ")}]"

    radiation =
      case item.radiation do
        r when is_number(r) and r > 0 -> "  ☢ #{fmt(r, "", 1)}"
        _ -> ""
      end

    main =
      {"#{String.pad_trailing(item.label, 34)} int #{String.pad_leading(fmt(item.integrity, "%", 0), 5)}" <>
         "  wear #{String.pad_leading(fmt(item.wear, "%", 1), 6)}#{radiation}#{flags}", style}

    case item.summary do
      nil -> [main]
      "" -> [main]
      summary -> [main, {"    └ #{summary}", [:faint]}]
    end
  end

  # -- Drills overlays --------------------------------------------------------

  defp drills_overlay(canvas, %{drills: drills, view: view}, {cols, rows}) do
    items = Drills.items()
    h = min(length(items) + 4, rows - 2)
    w = 46
    row0 = max(div(rows - h, 2), 2)
    col0 = max(div(cols - w, 2), 2)

    canvas =
      canvas
      |> Canvas.box({row0, col0, w, h}, title: "⚠ DRILLS", style: [:yellow, :bright])
      |> Canvas.put_text(row0 + h - 1, col0 + 2, " ↑↓ · enter trigger · esc close ", [:yellow])

    canvas =
      items
      |> Enum.with_index()
      |> Enum.reduce(canvas, fn {item, i}, acc ->
        r = row0 + 1 + i
        selected? = i == drills.cursor and view == :drills

        if selected? do
          acc
          |> Canvas.fill({r, col0 + 1, w - 2, 1}, " ", [:yellow_background])
          |> Canvas.put_text(r, col0 + 2, "▸ #{item.label}", [:yellow_background, :black])
        else
          Canvas.put_text(acc, r, col0 + 3, item.label)
        end
      end)

    case drills.flash do
      nil -> canvas
      {:ok, msg} -> Canvas.put_text(canvas, row0 + h - 2, col0 + 2, Canvas.clip("✓ #{msg}", w - 4), [:green])
      {:error, msg} -> Canvas.put_text(canvas, row0 + h - 2, col0 + 2, Canvas.clip("✖ #{msg}", w - 4), [:red, :bright])
    end
  end

  defp drill_confirm_overlay(canvas, %{drills: drills}, {cols, rows}) do
    item = Enum.at(Drills.items(), drills.cursor)
    w = 44
    h = 5
    row0 = div(rows - h, 2)
    col0 = max(div(cols - w, 2) + 8, 2)

    canvas
    |> Canvas.box({row0, col0, w, h}, title: "CONFIRM DRILL", style: [:red, :bright])
    |> Canvas.put_text(row0 + 1, col0 + 2, Canvas.clip(item.label, w - 4), [:bright])
    |> Canvas.put_text(row0 + 2, col0 + 2, "Trigger this on the live plant?")
    |> Canvas.put_text(row0 + h - 1, col0 + 2, " [y] do it · [n/esc] back ", [:red])
  end

  defp drill_prompt_overlay(canvas, %{drills: %{input: %{item: item, text: text}}}, {cols, rows}) do
    [param] = item.params
    w = 44
    h = 5
    row0 = div(rows - h, 2) + 3
    col0 = max(div(cols - w, 2) + 10, 2)

    canvas
    |> Canvas.box({row0, col0, w, h}, title: item.label, style: [:cyan, :bright])
    |> Canvas.put_text(row0 + 1, col0 + 2, Canvas.clip("#{param.label} (#{param.hint})", w - 4))
    |> Canvas.put_text(row0 + 2, col0 + 2, Canvas.clip("> #{text}█", w - 4), [:bright])
    |> Canvas.put_text(row0 + h - 1, col0 + 2, " enter run · esc back ", [:cyan])
  end

  defp drill_prompt_overlay(canvas, _state, _size), do: canvas

  # -- Menu overlay -----------------------------------------------------------

  defp menu_overlay(canvas, %{menu: %{cursor: cursor}}, {cols, rows}) do
    items = Menu.items()
    display = display_rows(items)

    h = min(length(display) + 3, rows - 2)
    w = 58
    row0 = max(div(rows - h, 2), 2)
    col0 = max(div(cols - w, 2), 2)

    canvas =
      canvas
      |> Canvas.box({row0, col0, w, h}, title: "TASKS", style: [:magenta, :bright])
      |> Canvas.put_text(row0 + h - 1, col0 + 2, " ↑↓ move · enter run · esc close ", [:magenta])

    visible = h - 3
    cursor_display = display_index(display, cursor)
    scroll = max(cursor_display - visible + 2, 0)

    display
    |> Enum.drop(scroll)
    |> Enum.take(visible)
    |> Enum.with_index()
    |> Enum.reduce(canvas, fn {entry, i}, acc ->
      r = row0 + 1 + i

      case entry do
        {:header, group} ->
          Canvas.put_text(acc, r, col0 + 2, "· #{group} ·", [:magenta])

        {:item, item, idx} ->
          if idx == cursor do
            acc
            |> Canvas.fill({r, col0 + 1, w - 2, 1}, " ", [:magenta_background])
            |> Canvas.put_text(r, col0 + 3, "▸ #{item.label}", [:magenta_background, :bright])
          else
            Canvas.put_text(acc, r, col0 + 3, "  #{item.label}")
          end
      end
    end)
  end

  # Menu items interleaved with group headers.
  defp display_rows(items) do
    items
    |> Enum.with_index()
    |> Enum.chunk_by(fn {item, _} -> item.group end)
    |> Enum.flat_map(fn [{first, _} | _] = chunk ->
      [{:header, first.group} | Enum.map(chunk, fn {item, idx} -> {:item, item, idx} end)]
    end)
  end

  defp display_index(display, cursor) do
    Enum.find_index(display, fn
      {:item, _item, ^cursor} -> true
      _ -> false
    end) || 0
  end

  # -- Prompt overlay ---------------------------------------------------------

  defp prompt_overlay(canvas, %{prompt: prompt}, {cols, rows}) do
    w = 56
    h = 8 + length(prompt.answers)
    row0 = max(div(rows - h, 2), 2)
    col0 = max(div(cols - w, 2), 2)

    canvas =
      canvas
      |> Canvas.box({row0, col0, w, h}, title: "RUN TASK", style: [:yellow, :bright])
      |> Canvas.put_text(row0 + 1, col0 + 2, prompt.item.label, [:bright])

    canvas =
      prompt.answers
      |> Enum.with_index()
      |> Enum.reduce(canvas, fn {answer, i}, acc ->
        param = Enum.at(prompt.item.params, i)
        shown = if answer == "", do: "(default)", else: answer
        Canvas.put_text(acc, row0 + 3 + i, col0 + 4, "#{param.label}: #{shown}", [:faint])
      end)

    r = row0 + 3 + length(prompt.answers)

    case prompt.stage do
      :confirm ->
        confirm = prompt.item[:confirm] || "Run this task?"
        max_lines = row0 + h - 1 - (r + 1)

        canvas =
          confirm
          |> Canvas.wrap(w - 4)
          |> Enum.take(max_lines)
          |> Enum.with_index()
          |> Enum.reduce(canvas, fn {line, i}, acc ->
            Canvas.put_text(acc, r + 1 + i, col0 + 2, line, [:bright])
          end)

        Canvas.put_text(canvas, row0 + h - 1, col0 + 2, " [y] yes · [n/esc] no ", [:yellow])

      :input ->
        param = Enum.at(prompt.item.params, length(prompt.answers))

        canvas
        |> Canvas.put_text(r, col0 + 4, "#{param.label} (#{param.hint})")
        |> Canvas.put_text(r + 1, col0 + 4, "> #{prompt.input}█", [:bright])
        |> then(fn acc ->
          case prompt.error do
            nil -> acc
            error -> Canvas.put_text(acc, r + 2, col0 + 4, error, [:red, :bright])
          end
        end)
        |> Canvas.put_text(row0 + h - 1, col0 + 2, " enter accept · esc back ", [:yellow])
    end
  end

  # -- Task pane overlay ------------------------------------------------------

  defp task_overlay(canvas, %{task: nil} = _state, _size), do: canvas

  defp task_overlay(canvas, %{task: task}, {cols, rows}) do
    w = min(cols - 6, 76)
    h = rows - 4
    row0 = 3
    col0 = div(cols - w, 2)

    {status, style} =
      case task.result do
        nil -> {" RUNNING — [x] cancel · [b/esc] background · pgup/pgdn ", [:yellow]}
        :ok -> {" DONE — [enter] close · pgup/pgdn scroll ", [:green, :bright]}
        {:error, msg} -> {" FAILED: #{msg} — [enter] close ", [:red, :bright]}
      end

    canvas =
      canvas
      |> Canvas.box({row0, col0, w, h}, title: task.name, style: [:cyan, :bright])
      |> Canvas.put_text(row0 + h - 1, col0 + 2, Canvas.clip(status, w - 4), style)

    visible = h - 2
    total = length(task.lines)
    scroll = min(task.scroll, max(total - 1, 0))
    from = max(total - visible - scroll, 0)

    canvas =
      task.lines
      |> Enum.slice(from, visible)
      |> Enum.with_index()
      |> Enum.reduce(canvas, fn {line, i}, acc ->
        Canvas.put_text(acc, row0 + 1 + i, col0 + 2, Canvas.clip(line, w - 4))
      end)

    if scroll > 0 do
      Canvas.put_text(canvas, row0 + h - 1, col0 + w - 22, " ↓ #{scroll} more · [end] ", [:cyan, :bright])
    else
      canvas
    end
  end

  # -- Formatting -------------------------------------------------------------

  defp fmt(value, unit \\ "", decimals \\ nil)
  defp fmt(:err, _unit, _decimals), do: "──"
  defp fmt(value, "", nil), do: "#{value}"
  defp fmt(value, unit, nil), do: "#{value} #{unit}"

  defp fmt(value, unit, decimals) when is_number(value) do
    number = :erlang.float_to_binary(value / 1, decimals: decimals)
    if unit == "", do: number, else: "#{number} #{unit}"
  end

  defp fmt(value, unit, _decimals), do: fmt(value, unit, nil)

  defp fmt_mw(kw) when is_number(kw), do: "#{:erlang.float_to_binary(kw / 1000, decimals: 1)} MW"
  defp fmt_mw(_), do: "──"

  defp fmt_mwh(kwh) when is_number(kwh),
    do: "#{:erlang.float_to_binary(kwh / 1000, decimals: 2)} MWh"

  defp fmt_mwh(_), do: "──"

  defp pct(ratio) when is_number(ratio), do: "#{round(ratio * 100)}%"
  defp pct(_), do: "──"

  defp ratio_percent(value) when is_number(value), do: value * 100
  defp ratio_percent(other), do: other

  defp onoff(true), do: "ON"
  defp onoff(false), do: "off"
  defp onoff(_), do: "──"

  defp circled(1), do: "①"
  defp circled(2), do: "②"
  defp circled(3), do: "③"

  defp now_ms, do: System.monotonic_time(:millisecond)
end
