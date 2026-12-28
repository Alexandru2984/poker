defmodule MicuPoker.Poker.TableServer do
  @moduledoc """
  Authoritative in-memory poker table process.
  """

  use GenServer

  alias MicuPoker.Accounts
  alias MicuPoker.Poker.{Betting, Bot, Card, Deck, Pot, TableState}
  alias MicuPoker.Rooms

  @timeout_tick :turn_timeout
  @call_timeout 8_000
  @idle_check_interval_ms :timer.minutes(5)

  @reactions %{
    "nh" => "👏 Nice hand!",
    "gg" => "🤝 Good game",
    "wp" => "🔥 Well played",
    "gl" => "🍀 Good luck",
    "oof" => "😬 Tough beat",
    "think" => "🤔 Thinking..."
  }

  def start_link(room_id) do
    GenServer.start_link(__MODULE__, room_id, name: via(room_id))
  end

  def via(room_id), do: {:via, Registry, {MicuPoker.TableRegistry, room_id}}

  def join(room_id, user_id), do: call(room_id, {:join, user_id})
  def connect(room_id, user_id, ref), do: call(room_id, {:connect, user_id, ref})
  def disconnect(room_id, user_id), do: call(room_id, {:disconnect, user_id})
  def disconnect(room_id, user_id, ref), do: call(room_id, {:disconnect, user_id, ref})
  def leave(room_id, user_id), do: call(room_id, {:leave, user_id})

  @doc """
  Stops dealing `user_id` in from the next hand, without giving up their seat.
  """
  def sit_out(room_id, user_id), do: call(room_id, {:sit_out, user_id})

  @doc """
  Puts `user_id` back in the game from the next hand.
  """
  def sit_in(room_id, user_id), do: call(room_id, {:sit_in, user_id})

  @doc """
  Tops a busted player back up to the table's buy-in.
  """
  def rebuy(room_id, user_id), do: call(room_id, {:rebuy, user_id})

  @doc """
  Table dealer / host controls over fictional balances, stakes and table flow.
  """
  def dealer_grant_chips(room_id, dealer_id, seat_number, amount),
    do: call(room_id, {:dealer_grant_chips, dealer_id, seat_number, amount})

  def dealer_set_stack(room_id, dealer_id, seat_number, new_stack),
    do: call(room_id, {:dealer_set_stack, dealer_id, seat_number, new_stack})

  def dealer_reset_stacks(room_id, dealer_id),
    do: call(room_id, {:dealer_reset_stacks, dealer_id})

  def dealer_update_table(room_id, dealer_id, attrs),
    do: call(room_id, {:dealer_update_table, dealer_id, attrs})

  def dealer_toggle_pause(room_id, dealer_id),
    do: call(room_id, {:dealer_toggle_pause, dealer_id})

  def dealer_transfer(room_id, dealer_id, seat_number),
    do: call(room_id, {:dealer_transfer, dealer_id, seat_number})

  def dealer_kick_seat(room_id, dealer_id, seat_number),
    do: call(room_id, {:dealer_kick_seat, dealer_id, seat_number})

  def dealer_add_bot(room_id, dealer_id, profile \\ "balanced"),
    do: call(room_id, {:dealer_add_bot, dealer_id, profile})

  def dealer_remove_bots(room_id, dealer_id),
    do: call(room_id, {:dealer_remove_bots, dealer_id})

  def dealer_set_ante(room_id, dealer_id, ante),
    do: call(room_id, {:dealer_set_ante, dealer_id, ante})

  def dealer_set_blind_timer(room_id, dealer_id, minutes),
    do: call(room_id, {:dealer_set_blind_timer, dealer_id, minutes})

  def dealer_deal_now(room_id, dealer_id),
    do: call(room_id, {:dealer_deal_now, dealer_id})

  def show_cards(room_id, user_id),
    do: call(room_id, {:show_cards, user_id})

  def switch_seat(room_id, user_id, seat_number),
    do: call(room_id, {:switch_seat, user_id, seat_number})

  def use_time_bank(room_id, user_id),
    do: call(room_id, {:use_time_bank, user_id})

  def react(room_id, user_id, code),
    do: call(room_id, {:react, user_id, code})

  def reactions, do: @reactions

  def act(room_id, user_id, action, amount \\ 0),
    do: call(room_id, {:act, user_id, action, amount})

  def chat(room_id, user_id, message), do: call(room_id, {:chat, user_id, message})

  def state(room_id, viewer_id \\ nil) do
    case call(room_id, {:state, viewer_id}) do
      {:error, :table_unavailable} -> nil
      state -> state
    end
  end

  # A table that is restarting, overloaded or already gone must not take the
  # caller down with it: LiveViews and channels are supervised per connection,
  # and an exit here would drop a player's whole session.
  defp call(room_id, message) do
    GenServer.call(via(room_id), message, @call_timeout)
  catch
    :exit, {reason, _details} when reason in [:noproc, :normal, :shutdown, :timeout] ->
      {:error, :table_unavailable}

    :exit, {{:shutdown, _reason}, _details} ->
      {:error, :table_unavailable}
  end

  @impl true
  def init(room_id) do
    room = Rooms.get_room!(room_id)
    players = load_players(room_id)

    state = %{
      room_id: room_id,
      room: room,
      players: players,
      deck: [],
      board: [],
      pot: 0,
      stage: :waiting,
      paused: false,
      ante: 0,
      blind_level: 1,
      blind_interval_minutes: 0,
      next_blind_level_at: nil,
      last_winners: %{},
      hand_number: 0,
      hand: nil,
      current_bet: 0,
      min_raise: room.big_blind,
      dealer_seat: nil,
      small_blind_seat: nil,
      big_blind_seat: nil,
      turn_seat: nil,
      acted: MapSet.new(),
      raise_closed: MapSet.new(),
      action_deadline: nil,
      timer_ref: nil,
      next_hand_ref: nil,
      disconnect_timers: %{},
      connections: %{},
      rate_limits: %{chat: %{}, action: %{}},
      log: ["MicuPoker table opened. Play-money chips only; no real-world value."],
      chat: [],
      last_activity_at: System.monotonic_time(:millisecond),
      valid_actions_fun: &__MODULE__.valid_actions/2
    }

    schedule_idle_check()

    {:ok, maybe_start_hand(state) |> sync_room_status()}
  end

  @impl true
  def handle_call({:join, user_id}, _from, state) do
    result = Rooms.seat_user(state.room, user_id)

    case result do
      {:ok, _room_player} ->
        new_state =
          %{
            state
            | players: merge_seated_players(state.players, load_players(state.room_id)),
              room: Rooms.get_room!(state.room_id)
          }
          |> add_log("Player joined the table.")
          |> maybe_start_hand()
          |> sync_room_status()

        broadcast(new_state)
        {:reply, {:ok, TableState.sanitize(new_state, user_id)}, new_state}

      {:error, :room_full} ->
        if state.room.spectator_enabled do
          {:reply, {:spectator, TableState.sanitize(state, user_id)}, state}
        else
          {:reply, {:error, :room_full}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:connect, user_id, ref}, _from, state) do
    case seated_player(state, user_id) do
      {:ok, _player} ->
        new_state =
          state
          |> track_connection(user_id, ref)
          |> cancel_disconnect_grace(user_id)
          |> maybe_start_hand()
          |> sync_room_status()

        broadcast(new_state)
        {:reply, {:ok, TableState.sanitize(new_state, user_id)}, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:leave, user_id}, _from, state) do
    Rooms.leave_room(state.room_id, user_id)

    new_state =
      state
      |> clear_connections(user_id)
      |> cancel_disconnect_grace(user_id)
      |> remove_or_fold_player(user_id, "A player left the table.")
      |> sync_room_status()

    broadcast(new_state)
    {:reply, :ok, new_state}
  end

  def handle_call({:sit_out, user_id}, _from, state) do
    toggle_sitting_out(state, user_id, true, "#{username(state, user_id)} is sitting out.")
  end

  def handle_call({:sit_in, user_id}, _from, state) do
    toggle_sitting_out(state, user_id, false, "#{username(state, user_id)} is back in.")
  end

  def handle_call({:rebuy, user_id}, _from, state) do
    case seated_player(state, user_id) do
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      # Checked before the hand guard: a player who still has chips is told the
      # useful thing, rather than being sent away to wait for a hand to end.
      {:ok, %{stack: stack}} when stack > 0 ->
        {:reply, {:error, :stack_not_empty}, state}

      {:ok, %{in_hand: true, folded: false}} ->
        {:reply, {:error, :hand_in_progress}, state}

      {:ok, player} ->
        amount = state.room.starting_chips
        Rooms.record_rebuy(state.room_id, user_id, amount)

        new_state =
          state
          |> update_player(user_id, &%{&1 | stack: amount, sitting_out: false})
          |> add_log("#{player.username} bought in for #{amount}.")
          |> maybe_start_hand()
          |> sync_room_status()

        broadcast(new_state)
        {:reply, {:ok, TableState.sanitize(new_state, user_id)}, new_state}
    end
  end

  def handle_call({:dealer_grant_chips, dealer_id, seat_number, amount}, _from, state) do
    seat = normalize_amount(seat_number)
    amount = normalize_amount(amount)

    with :ok <- authorize_dealer(state, dealer_id),
         true <- amount > 0 and amount <= 100_000,
         {:ok, target} <- player_at_seat(state, seat),
         :ok <- ensure_player_not_contesting_hand(state, target) do
      new_stack = min(target.stack + amount, 500_000)
      actual_delta = new_stack - target.stack

      Rooms.record_dealer_adjustment(
        state.room_id,
        target.user_id,
        new_stack,
        actual_delta,
        "dealer_grant"
      )

      currency = state.room.currency || "CHIPS"

      new_state =
        state
        |> update_player(target.user_id, &%{&1 | stack: new_stack, sitting_out: false})
        |> add_log(
          "Dealer granted +#{actual_delta} #{currency} to #{target.username} (Seat #{seat})."
        )
        |> maybe_start_hand()
        |> sync_room_status()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      false -> {:reply, {:error, :invalid_amount}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_set_stack, dealer_id, seat_number, new_stack}, _from, state) do
    seat = normalize_amount(seat_number)
    new_stack = normalize_amount(new_stack)

    with :ok <- authorize_dealer(state, dealer_id),
         true <- new_stack >= 0 and new_stack <= 500_000,
         {:ok, target} <- player_at_seat(state, seat),
         :ok <- ensure_player_not_contesting_hand(state, target) do
      delta = new_stack - target.stack

      Rooms.record_dealer_adjustment(
        state.room_id,
        target.user_id,
        new_stack,
        delta,
        "dealer_adjust"
      )

      currency = state.room.currency || "CHIPS"

      new_state =
        state
        |> update_player(target.user_id, &%{&1 | stack: new_stack})
        |> add_log(
          "Dealer set #{target.username}'s stack (Seat #{seat}) to #{new_stack} #{currency}."
        )
        |> maybe_start_hand()
        |> sync_room_status()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      false -> {:reply, {:error, :invalid_amount}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_reset_stacks, dealer_id}, _from, state) do
    with :ok <- authorize_dealer(state, dealer_id),
         :ok <- ensure_between_hands(state) do
      buy_in = state.room.starting_chips
      currency = state.room.currency || "CHIPS"

      Enum.each(state.players, fn player ->
        delta = buy_in - player.stack

        Rooms.record_dealer_adjustment(
          state.room_id,
          player.user_id,
          buy_in,
          delta,
          "dealer_reset"
        )
      end)

      new_state =
        %{
          state
          | players: Enum.map(state.players, &%{&1 | stack: buy_in, sitting_out: false})
        }
        |> add_log("Dealer reset all stacks to #{buy_in} #{currency}.")
        |> maybe_start_hand()
        |> sync_room_status()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_update_table, dealer_id, attrs}, _from, state) do
    with :ok <- authorize_dealer(state, dealer_id),
         :ok <- ensure_between_hands(state),
         {:ok, updated_room} <- Rooms.update_room_settings(state.room, attrs) do
      new_state =
        %{
          state
          | room: updated_room,
            min_raise: updated_room.big_blind
        }
        |> add_log(
          "Dealer updated table stakes to #{updated_room.small_blind}/#{updated_room.big_blind} (#{updated_room.currency}, buy-in #{updated_room.starting_chips})."
        )
        |> touch()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      {:error, %Ecto.Changeset{}} -> {:reply, {:error, :invalid_table_settings}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_toggle_pause, dealer_id}, _from, state) do
    case authorize_dealer(state, dealer_id) do
      :ok ->
        paused? = not Map.get(state, :paused, false)

        new_state =
          if paused? do
            state
            |> Map.put(:paused, true)
            |> cancel_next_hand()
            |> add_log("Dealer paused dealing.")
          else
            state
            |> Map.put(:paused, false)
            |> add_log("Dealer resumed dealing.")
            |> maybe_start_hand()
          end
          |> sync_room_status()

        broadcast(new_state)
        {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_transfer, dealer_id, seat_number}, _from, state) do
    seat = normalize_amount(seat_number)

    with :ok <- authorize_dealer(state, dealer_id),
         {:ok, target} <- player_at_seat(state, seat),
         {:ok, updated_room} <- Rooms.assign_dealer(state.room, target.user_id) do
      new_state =
        %{state | room: updated_room}
        |> add_log("Dealer privileges transferred to #{target.username} (Seat #{seat}).")
        |> touch()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_kick_seat, dealer_id, seat_number}, _from, state) do
    seat = normalize_amount(seat_number)

    with :ok <- authorize_dealer(state, dealer_id),
         {:ok, target} <- player_at_seat(state, seat),
         false <- target.user_id == dealer_id do
      Rooms.leave_room(state.room_id, target.user_id)

      new_state =
        state
        |> clear_connections(target.user_id)
        |> cancel_disconnect_grace(target.user_id)
        |> remove_or_fold_player(
          target.user_id,
          "Dealer removed #{target.username} (Seat #{seat}) from the table."
        )
        |> sync_room_status()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      true -> {:reply, {:error, :cannot_kick_self}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_add_bot, dealer_id, profile}, _from, state) do
    profile_code = Bot.normalize_profile(profile)

    with :ok <- authorize_dealer(state, dealer_id),
         {:ok, bot_user} <- Accounts.create_bot_user(profile_code),
         {:ok, room_player} <- Rooms.seat_user(state.room, bot_user.id) do
      bot_entry = %{
        user_id: bot_user.id,
        username: bot_user.username,
        seat_number: room_player.seat_number,
        stack: room_player.stack,
        bet: 0,
        contribution_total: 0,
        cards: [],
        folded: false,
        all_in: false,
        in_hand: false,
        connected: true,
        disconnect_deadline: nil,
        leaving: false,
        sitting_out: false,
        is_bot: true,
        bot_profile: profile_code,
        revealed_cards: false,
        time_bank_used: false,
        reaction: nil
      }

      new_state =
        %{
          state
          | players: Enum.sort_by([bot_entry | state.players], & &1.seat_number),
            room: Rooms.get_room!(state.room_id)
        }
        |> add_log(
          "Dealer added practice bot #{bot_user.username} (#{String.upcase(profile_code)}) at Seat #{room_player.seat_number}."
        )
        |> maybe_start_hand()
        |> sync_room_status()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_remove_bots, dealer_id}, _from, state) do
    case authorize_dealer(state, dealer_id) do
      :ok ->
        bots = Enum.filter(state.players, &Map.get(&1, :is_bot, false))

        new_state =
          Enum.reduce(bots, state, fn bot, acc ->
            Rooms.leave_room(acc.room_id, bot.user_id)
            remove_or_fold_player(acc, bot.user_id, "Practice bot #{bot.username} removed.")
          end)
          |> Map.put(:room, Rooms.get_room!(state.room_id))
          |> sync_room_status()

        broadcast(new_state)
        {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_set_ante, dealer_id, ante_input}, _from, state) do
    ante = normalize_amount(ante_input)

    with :ok <- authorize_dealer(state, dealer_id),
         :ok <- ensure_between_hands(state),
         true <- ante >= 0 and ante <= state.room.small_blind do
      currency = state.room.currency || "CHIPS"

      new_state =
        %{state | ante: ante}
        |> add_log("Dealer set table ante to #{ante} #{currency}.")
        |> touch()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      false -> {:reply, {:error, :invalid_ante}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_set_blind_timer, dealer_id, minutes_input}, _from, state) do
    minutes = normalize_amount(minutes_input)

    with :ok <- authorize_dealer(state, dealer_id),
         true <- minutes >= 0 and minutes <= 60 do
      new_state =
        if minutes == 0 do
          %{state | blind_interval_minutes: 0, next_blind_level_at: nil}
          |> add_log("Dealer disabled automated blind level timer.")
          |> touch()
        else
          next_at = DateTime.add(DateTime.utc_now(:second), minutes * 60, :second)

          %{state | blind_interval_minutes: minutes, next_blind_level_at: next_at}
          |> add_log("Dealer enabled Sit & Go blind escalation every #{minutes} min.")
          |> touch()
        end

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      false -> {:reply, {:error, :invalid_blind_timer}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:dealer_deal_now, dealer_id}, _from, state) do
    with :ok <- authorize_dealer(state, dealer_id),
         :ok <- ensure_between_hands(state) do
      new_state =
        state
        |> Map.put(:paused, false)
        |> cancel_next_hand()
        |> auto_rebuy_bots()
        |> maybe_start_hand()
        |> sync_room_status()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, dealer_id)}, new_state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:show_cards, user_id}, _from, state) do
    with {:ok, player} <- seated_player(state, user_id),
         :ok <- validate_connected(player),
         true <- length(player.cards) == 2,
         true <- state.stage in [:complete, :showdown] or player.folded do
      cards_str = player.cards |> Enum.map(&Card.display/1) |> Enum.join(" ")

      new_state =
        state
        |> update_player(user_id, &Map.put(&1, :revealed_cards, true))
        |> add_log("#{player.username} showed [#{cards_str}].")
        |> touch()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, user_id)}, new_state}
    else
      false -> {:reply, {:error, :cannot_show_cards}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:switch_seat, user_id, target_seat}, _from, state) do
    seat = normalize_amount(target_seat)
    existing = Enum.find(state.players, &(&1.user_id == user_id))

    with :ok <-
           if(existing, do: ensure_player_not_contesting_hand(state, existing), else: :ok),
         {:ok, room_player} <- Rooms.change_seat(state.room, user_id, seat) do
      updated_players =
        if existing do
          state.players
          |> Enum.map(fn p ->
            if p.user_id == user_id,
              do: %{p | seat_number: room_player.seat_number, leaving: false},
              else: p
          end)
          |> Enum.sort_by(& &1.seat_number)
        else
          merge_seated_players(state.players, load_players(state.room_id))
        end

      new_state =
        %{
          state
          | players: updated_players,
            room: Rooms.get_room!(state.room_id)
        }
        |> add_log("#{room_player.user.username} moved to Seat #{seat}.")
        |> maybe_start_hand()
        |> sync_room_status()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, user_id)}, new_state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:use_time_bank, user_id}, _from, state) do
    with {:ok, player} <- seated_player(state, user_id),
         :ok <- validate_connected(player),
         :ok <- validate_turn(state, player),
         false <- Map.get(player, :time_bank_used, false) do
      extra_seconds = int_env("TIME_BANK_SECONDS", 20, min: 5, max: 120)
      now = DateTime.utc_now(:second)

      current_remaining =
        case state.action_deadline do
          %DateTime{} = dl -> max(DateTime.diff(dl, now, :second), 0)
          _ -> 0
        end

      total_seconds = current_remaining + extra_seconds
      state = cancel_timer(state)
      token = make_ref()
      timer_ref = Process.send_after(self(), {@timeout_tick, token}, total_seconds * 1_000)

      new_state =
        %{
          state
          | timer_ref: {timer_ref, token},
            action_deadline: DateTime.add(now, total_seconds, :second)
        }
        |> update_player(user_id, &Map.put(&1, :time_bank_used, true))
        |> add_log("#{player.username} used +#{extra_seconds}s time bank.")
        |> touch()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, user_id)}, new_state}
    else
      true -> {:reply, {:error, :time_bank_already_used}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:react, user_id, code}, _from, state) do
    normalized_code = code |> to_string() |> String.trim() |> String.downcase()

    with {:ok, player} <- seated_player(state, user_id),
         :ok <- validate_connected(player),
         {:ok, label} <- Map.fetch(@reactions, normalized_code),
         {:ok, state} <- allow_rate(state, :chat, user_id) do
      now = DateTime.utc_now(:second)
      reaction = %{code: normalized_code, label: label, at: now}
      chat_item = %{username: player.username, message: label, at: now}

      new_state =
        state
        |> update_player(user_id, &Map.put(&1, :reaction, reaction))
        |> Map.put(:chat, [chat_item | state.chat] |> Enum.take(40))
        |> touch()

      broadcast(new_state)
      {:reply, {:ok, TableState.sanitize(new_state, user_id)}, new_state}
    else
      :error -> {:reply, {:error, :invalid_reaction}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:disconnect, user_id}, _from, state) do
    new_state =
      state
      |> clear_connections(user_id)
      |> schedule_disconnect_grace(user_id)
      |> add_log("A player left the table.")
      |> sync_room_status()

    broadcast(new_state)
    {:reply, :ok, new_state}
  end

  def handle_call({:disconnect, user_id, ref}, _from, state) do
    state = untrack_connection(state, user_id, ref)

    new_state =
      if connected_refs?(state, user_id) do
        state
      else
        state
        |> schedule_disconnect_grace(user_id)
        |> add_log("A player left the table.")
        |> sync_room_status()
      end

    broadcast(new_state)
    {:reply, :ok, new_state}
  end

  def handle_call({:state, viewer_id}, _from, state),
    do: {:reply, TableState.sanitize(state, viewer_id), state}

  def handle_call({:chat, user_id, message}, _from, state) do
    with {:ok, player} <- seated_player(state, user_id),
         :ok <- validate_connected(player),
         {:ok, clean} <- clean_message(message),
         {:ok, state} <- allow_rate(state, :chat, user_id) do
      item = %{username: player.username, message: clean, at: DateTime.utc_now(:second)}
      new_state = touch(%{state | chat: [item | state.chat] |> Enum.take(40)})
      broadcast(new_state)
      {:reply, :ok, new_state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:act, user_id, action, amount}, _from, state) do
    action = normalize_action(action)
    amount = normalize_amount(amount)

    case allow_rate(state, :action, user_id) do
      {:ok, limited_state} ->
        case apply_action(limited_state, user_id, action, amount) do
          {:ok, new_state} ->
            new_state = touch(new_state)
            broadcast(new_state)
            {:reply, :ok, new_state}

          {:error, reason} ->
            {:reply, {:error, reason}, limited_state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_info({@timeout_tick, token}, %{timer_ref: {_timer_ref, token}, stage: stage} = state)
      when stage in [:preflop, :flop, :turn, :river] do
    case current_player(state) do
      nil ->
        {:noreply, state}

      player ->
        action = if call_amount(state, player) == 0, do: :check, else: :fold

        case apply_action(state, player.user_id, action, 0, true) do
          {:ok, new_state} ->
            broadcast(new_state)
            {:noreply, new_state}

          {:error, _reason} ->
            {:noreply, state}
        end
    end
  end

  def handle_info({@timeout_tick, _token}, state), do: {:noreply, state}

  def handle_info({:bot_turn, token}, %{timer_ref: {_timer_ref, token}, stage: stage} = state)
      when stage in [:preflop, :flop, :turn, :river] do
    case current_player(state) do
      %{is_bot: true} = bot ->
        {action, amount} = Bot.decide(state, bot)

        case apply_action(state, bot.user_id, action, amount, true) do
          {:ok, new_state} ->
            broadcast(new_state)
            {:noreply, new_state}

          {:error, _reason} ->
            fallback = if call_amount(state, bot) == 0, do: :check, else: :fold

            case apply_action(state, bot.user_id, fallback, 0, true) do
              {:ok, new_state} ->
                broadcast(new_state)
                {:noreply, new_state}

              {:error, _} ->
                {:noreply, state}
            end
        end

      _not_a_bot ->
        {:noreply, state}
    end
  end

  def handle_info({:bot_turn, _token}, state), do: {:noreply, state}

  def handle_info({:start_next_hand, token}, %{next_hand_ref: {_timer_ref, token}} = state) do
    state = auto_rebuy_bots(state)

    new_state =
      maybe_start_hand(%{
        state
        | players:
            Enum.filter(state.players, &(&1.stack > 0)) ++
              Enum.filter(state.players, &(&1.stack <= 0)),
          next_hand_ref: nil
      })
      |> sync_room_status()

    broadcast(new_state)
    {:noreply, new_state}
  end

  def handle_info({:start_next_hand, _token}, state), do: {:noreply, state}

  def handle_info({:disconnect_grace_expired, user_id, token}, state) do
    case Map.get(state.disconnect_timers, user_id) do
      {_timer_ref, ^token} ->
        state = %{state | disconnect_timers: Map.delete(state.disconnect_timers, user_id)}
        new_state = expire_disconnect_grace(state, user_id) |> sync_room_status()
        broadcast(new_state)
        {:noreply, new_state}

      _stale_or_missing ->
        {:noreply, state}
    end
  end

  # A table process is started on demand for any room and used to live forever,
  # so a burst of visited rooms leaked one GenServer each. An empty table now
  # shuts itself down; the next visitor starts a fresh one from the database.
  def handle_info(:check_idle, state) do
    schedule_idle_check()

    if idle?(state) do
      {:stop, :normal, state}
    else
      {:noreply, prune_rate_limits(state)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule_idle_check, do: Process.send_after(self(), :check_idle, @idle_check_interval_ms)

  defp idle?(state) do
    idle_for = System.monotonic_time(:millisecond) - state.last_activity_at

    Enum.empty?(state.connections) and state.stage in [:waiting, :complete, :showdown] and
      idle_for >= idle_shutdown_ms()
  end

  defp idle_shutdown_ms do
    # Zero is meaningful here — shut the table down the moment it empties — so
    # unlike the turn clock this one keeps the default minimum of 0.
    minutes = int_env("TABLE_IDLE_SHUTDOWN_MINUTES", 20)
    minutes * 60 * 1_000
  end

  defp touch(state), do: %{state | last_activity_at: System.monotonic_time(:millisecond)}

  # Rate-limit stamps are keyed by user id and used to survive every player who
  # ever sat down. Drop entries for anyone no longer at the table.
  defp prune_rate_limits(state) do
    seated = MapSet.new(state.players, & &1.user_id)

    pruned =
      Map.new(state.rate_limits, fn {bucket, stamps} ->
        {bucket, Map.filter(stamps, fn {user_id, _at} -> MapSet.member?(seated, user_id) end)}
      end)

    %{state | rate_limits: pruned}
  end

  @impl true
  def terminate(_reason, state) do
    cancel_timer(state)
    cancel_next_hand(state)

    Enum.each(state.disconnect_timers, fn {_user_id, timer} ->
      timer |> timer_reference() |> Process.cancel_timer()
    end)

    :ok
  end

  def valid_actions(state, player) do
    if actionable?(state, player) do
      Betting.valid_actions(state, player, state.room.big_blind)
    else
      %{actions: []}
    end
  end

  defp actionable?(state, player) do
    state.stage in [:preflop, :flop, :turn, :river] and player.in_hand and
      player.seat_number == state.turn_seat and not player.folded and not player.all_in
  end

  defp apply_action(state, user_id, action, amount, timeout? \\ false) do
    with {:ok, player} <- seated_player(state, user_id),
         :ok <- validate_connected(player, timeout?),
         :ok <- validate_turn(state, player),
         :ok <- validate_action(state, player, action, amount) do
      record_amount = action_record_amount(state, player, action, amount)

      new_state =
        state
        |> cancel_timer()
        |> commit_action(player, action, amount)
        |> record_action(player, action, record_amount, timeout?)
        |> settle_or_advance()

      {:ok, new_state}
    end
  end

  defp commit_action(state, player, :fold, _amount) do
    state
    |> update_player(player.user_id, &%{&1 | folded: true})
    |> add_log("#{player.username} folded.")
    |> mark_acted(player.user_id)
  end

  defp commit_action(state, player, :check, _amount) do
    state
    |> add_log("#{player.username} checked.")
    |> mark_acted(player.user_id)
  end

  defp commit_action(state, player, :call, _amount) do
    amount = min(call_amount(state, player), player.stack)

    state
    |> take_chips(player.user_id, amount)
    |> add_log("#{player.username} called #{amount}.")
    |> mark_acted(player.user_id)
  end

  defp commit_action(state, player, :bet, amount) do
    state
    |> take_chips(player.user_id, amount)
    |> Betting.bet(player.user_id, amount)
    |> add_log("#{player.username} bet #{amount}.")
  end

  defp commit_action(state, player, :raise, amount) do
    state
    |> take_chips(player.user_id, amount - player.bet)
    |> Betting.raise_to(player.user_id, amount)
    |> add_log("#{player.username} raised to #{amount}.")
  end

  defp commit_action(state, player, :all_in, _amount) do
    total = player.bet + player.stack

    state
    |> take_chips(player.user_id, player.stack)
    |> Betting.all_in(player.user_id, total)
    |> add_log("#{player.username} moved all-in for #{total}.")
    |> mark_acted(player.user_id)
  end

  defp settle_or_advance(state) do
    remaining = active_players(state)

    cond do
      # Everyone else folded; the pot is uncontested.
      length(remaining) <= 1 ->
        award_uncontested(state)

      # Somebody in this round still owes a decision.
      not betting_round_complete?(state) ->
        next_turn(state)

      # The round closed with at most one player holding chips behind, so no
      # further betting is possible. Run the board out instead of asking that
      # player to check down every remaining street on their own.
      Enum.count(remaining, &can_still_bet?/1) <= 1 ->
        state
        |> return_uncalled_bet()
        |> reveal_remaining_board()
        |> showdown()

      state.stage == :river ->
        state
        |> return_uncalled_bet()
        |> showdown()

      true ->
        advance_street(state)
    end
  end

  defp can_still_bet?(player), do: not player.all_in and player.stack > 0

  defp award_uncontested(state) do
    state = return_uncalled_bet(state)

    case active_players(state) do
      [winner] -> award_without_showdown(state, winner)
      _no_single_winner -> state
    end
  end

  defp advance_street(state) do
    {stage, draw_count} =
      case state.stage do
        :preflop -> {:flop, 3}
        :flop -> {:turn, 1}
        :turn -> {:river, 1}
      end

    {cards, deck} = Deck.deal(state.deck, draw_count)

    %{
      state
      | stage: stage,
        deck: deck,
        board: state.board ++ cards
    }
    |> Betting.open_round(state.room.big_blind)
    |> reset_player_bets()
    |> add_log("#{String.upcase(to_string(stage))} dealt.")
    |> start_street_turn()
  end

  # Chips nobody matched belong to the player who put them in, whether the hand
  # ends by folds or at showdown. Returning them before settlement keeps the pot
  # honest, keeps the ledger zero-sum, and removes the possibility of a side pot
  # whose only eligible player has folded, which would strand chips.
  defp return_uncalled_bet(state) do
    contributions =
      state.players
      |> Enum.map(&{&1, contribution_of(&1)})
      |> Enum.filter(fn {_player, total} -> total > 0 end)
      |> Enum.sort_by(fn {_player, total} -> total end, :desc)

    case contributions do
      [{player, top}, {_runner_up, second} | _rest] when top > second ->
        refund(state, player, top - second)

      [{player, top}] when top > 0 ->
        refund(state, player, top)

      _nothing_to_return ->
        state
    end
  end

  defp refund(state, player, amount) when amount > 0 do
    state
    |> update_player(player.user_id, fn current ->
      %{
        current
        | stack: current.stack + amount,
          bet: max(current.bet - amount, 0),
          contribution_total: max(contribution_of(current) - amount, 0),
          all_in: false
      }
    end)
    |> Map.update!(:pot, &max(&1 - amount, 0))
    |> add_log("#{player.username} takes back #{amount} uncalled.")
  end

  defp refund(state, _player, _amount), do: state

  defp contribution_of(player), do: Map.get(player, :contribution_total, 0)

  defp showdown(state) do
    board = state.board
    pot_total = state.pot
    original_players = state.players
    settlement = Pot.settle_showdown(state.players, board)

    summary =
      settlement.awards
      |> Enum.map(fn award ->
        "#{award.username} wins #{award.amount} with #{MicuPoker.Poker.HandSummary.human_rank(award.eval.name)}"
      end)
      |> Enum.join(", ")

    last_winners =
      settlement.awards
      |> Enum.group_by(& &1.user_id)
      |> Map.new(fn {uid, entries} ->
        total = Enum.sum(Enum.map(entries, & &1.amount))
        first = hd(entries)
        {uid, %{amount: total, hand: MicuPoker.Poker.HandSummary.human_rank(first.eval.name)}}
      end)

    state =
      %{
        state
        | players: settlement.players,
          stage: :showdown,
          last_winners: last_winners,
          pot: 0,
          current_bet: 0,
          turn_seat: nil,
          action_deadline: nil
      }
      |> add_log("Showdown: #{summary}.")
      |> persist_finished_hand(settlement.awards, original_players, board, pot_total, "showdown")
      |> schedule_next_hand()

    state
  end

  defp award_without_showdown(state, winner) do
    original_players = state.players

    state =
      state
      |> update_player(winner.user_id, &%{&1 | stack: &1.stack + state.pot, bet: 0})
      |> reset_player_bets()
      |> reset_contributions()
      |> Map.merge(%{
        stage: :complete,
        last_winners: %{winner.user_id => %{amount: state.pot, hand: "Uncontested"}},
        pot: 0,
        current_bet: 0,
        turn_seat: nil,
        action_deadline: nil
      })
      |> add_log("#{winner.username} wins the pot uncontested.")
      |> persist_finished_hand(
        [
          %{
            user_id: winner.user_id,
            username: winner.username,
            amount: state.pot,
            eval: %{name: :uncontested, score: [0]}
          }
        ],
        original_players,
        state.board,
        state.pot,
        "uncontested"
      )
      |> schedule_next_hand()

    state
  end

  defp maybe_start_hand(%{paused: true} = state) do
    state = %{state | players: Enum.reject(state.players, &Map.get(&1, :leaving, false))}

    if state.stage in [:waiting, :complete, :showdown] do
      %{state | turn_seat: nil, action_deadline: nil}
    else
      state
    end
  end

  defp maybe_start_hand(%{stage: stage} = state) when stage in [:waiting, :complete, :showdown] do
    state = %{state | players: Enum.reject(state.players, &Map.get(&1, :leaving, false))}
    playable = Enum.filter(state.players, &dealt_in?/1)
    human_playable? = Enum.any?(playable, &(not Map.get(&1, :is_bot, false)))

    if length(playable) >= 2 and human_playable? do
      start_hand(%{state | players: playable ++ Enum.reject(state.players, &dealt_in?/1)})
    else
      %{state | stage: :waiting, turn_seat: nil, action_deadline: nil}
    end
  end

  defp maybe_start_hand(state), do: state

  defp authorize_dealer(state, user_id) do
    if Rooms.dealer?(state.room, user_id) do
      :ok
    else
      {:error, :not_dealer}
    end
  end

  defp player_at_seat(state, seat_number) do
    case Enum.find(state.players, &(&1.seat_number == seat_number and not &1.leaving)) do
      nil -> {:error, :not_seated}
      player -> {:ok, player}
    end
  end

  defp ensure_between_hands(state) do
    if state.stage in [:waiting, :complete, :showdown] do
      :ok
    else
      {:error, :hand_in_progress}
    end
  end

  defp ensure_player_not_contesting_hand(state, player) do
    if state.stage in [:preflop, :flop, :turn, :river] and player.in_hand and not player.folded do
      {:error, :hand_in_progress}
    else
      :ok
    end
  end

  defp start_hand(state) do
    state =
      state
      |> cancel_next_hand()
      |> maybe_advance_blind_level()

    players =
      state.players
      |> Enum.filter(&dealt_in?/1)
      |> Enum.sort_by(& &1.seat_number)

    out_players =
      state.players
      |> Enum.reject(&dealt_in?/1)
      |> Enum.sort_by(& &1.seat_number)

    deck = Deck.shuffle()
    {hole_cards, deck} = Deck.deal(deck, length(players) * 2)

    players =
      players
      |> Enum.with_index()
      |> Enum.map(fn {player, index} ->
        cards = [Enum.at(hole_cards, index * 2), Enum.at(hole_cards, index * 2 + 1)]

        %{
          player
          | cards: cards,
            folded: false,
            all_in: false,
            bet: 0,
            contribution_total: 0,
            connected: true,
            disconnect_deadline: nil,
            leaving: false,
            in_hand: true,
            revealed_cards: false,
            time_bank_used: false,
            reaction: nil
        }
      end)

    # The button advances by seat, not by position in this hand's player list.
    # Indexing into a list that is re-filtered every hand made the button jump
    # backwards whenever somebody joined or busted out.
    dealer = next_seated_after(players, state.dealer_seat)
    dealer_index = Enum.find_index(players, &(&1.seat_number == dealer.seat_number))
    heads_up = length(players) == 2
    small_index = if heads_up, do: dealer_index, else: rem(dealer_index + 1, length(players))
    big_index = rem(small_index + 1, length(players))
    small = Enum.at(players, small_index)
    big = Enum.at(players, big_index)
    {:ok, hand} = Rooms.create_hand(state.room_id, state.hand_number + 1)

    state =
      %{
        state
        | players:
            players ++
              Enum.map(
                out_players,
                &%{&1 | cards: [], bet: 0, contribution_total: 0, in_hand: false}
              ),
          deck: deck,
          board: [],
          pot: 0,
          stage: :preflop,
          last_winners: %{},
          hand_number: state.hand_number + 1,
          hand: hand,
          dealer_seat: dealer.seat_number,
          small_blind_seat: small.seat_number,
          big_blind_seat: big.seat_number,
          current_bet: state.room.big_blind,
          min_raise: state.room.big_blind,
          acted: MapSet.new(),
          raise_closed: MapSet.new(),
          log: Enum.take(state.log, 60)
      }
      |> collect_antes(players)
      |> take_chips(small.user_id, state.room.small_blind)
      |> take_chips(big.user_id, state.room.big_blind)
      |> add_log(hand_start_log_line(state))

    # Preflop action opens to the left of the big blind. Heads-up that wraps
    # back to the button, who is also the small blind. When a short stack goes
    # all-in posting a blind, skip all-in seats or run out the board if no
    # player owes a decision.
    if preflop_all_in_runout?(state) do
      state
      |> return_uncalled_bet()
      |> reveal_remaining_board()
      |> showdown()
      |> sync_room_status()
    else
      state
      |> advance_turn(big.seat_number)
      |> sync_room_status()
    end
  end

  defp preflop_all_in_runout?(state) do
    remaining = active_players(state)
    can_bet = Enum.filter(remaining, &can_still_bet?/1)
    max_bet = remaining |> Enum.map(& &1.bet) |> Enum.max(fn -> 0 end)

    case can_bet do
      [] -> true
      [sole_bettor] -> sole_bettor.bet >= max_bet
      _multiple -> false
    end
  end

  defp hand_start_log_line(state) do
    ante = Map.get(state, :ante, 0)

    base =
      "Hand #{state.hand_number + 1} started. Blinds #{state.room.small_blind}/#{state.room.big_blind}"

    if ante > 0, do: "#{base} (ante #{ante}).", else: "#{base}."
  end

  defp collect_antes(state, dealt_players) do
    ante = Map.get(state, :ante, 0)

    if ante > 0 do
      Enum.reduce(dealt_players, state, fn player, acc ->
        take_ante_chips(acc, player.user_id, ante)
      end)
    else
      state
    end
  end

  defp take_ante_chips(state, user_id, amount) do
    player = Enum.find(state.players, &(&1.user_id == user_id))
    taken = min(player.stack, amount)

    update_player(state, user_id, fn p ->
      %{
        p
        | stack: p.stack - taken,
          contribution_total: Map.get(p, :contribution_total, 0) + taken,
          all_in: p.stack - taken == 0
      }
    end)
    |> Map.update!(:pot, &(&1 + taken))
  end

  defp maybe_advance_blind_level(state) do
    interval = Map.get(state, :blind_interval_minutes, 0)
    next_at = Map.get(state, :next_blind_level_at, nil)
    now = DateTime.utc_now(:second)

    if interval > 0 and is_struct(next_at, DateTime) and
         DateTime.compare(now, next_at) in [:gt, :eq] do
      room = state.room
      new_sb = min(max(div(room.small_blind * 3, 2), room.small_blind + 5), 1_000)
      new_bb = min(max(new_sb * 2, room.big_blind + 10), 2_000)
      new_buyin = max(room.starting_chips, new_bb * 10) |> min(100_000)
      new_level = Map.get(state, :blind_level, 1) + 1
      future_at = DateTime.add(now, interval * 60, :second)

      attrs = %{
        "small_blind" => to_string(new_sb),
        "big_blind" => to_string(new_bb),
        "starting_chips" => to_string(new_buyin),
        "currency" => room.currency || "CHIPS"
      }

      case Rooms.update_room_settings(room, attrs) do
        {:ok, updated_room} ->
          %{
            state
            | room: updated_room,
              min_raise: updated_room.big_blind,
              blind_level: new_level,
              next_blind_level_at: future_at
          }
          |> add_log("Tournament Level #{new_level}: Blinds increased to #{new_sb}/#{new_bb}!")

        {:error, _} ->
          %{state | next_blind_level_at: future_at}
      end
    else
      state
    end
  end

  # Every street after the flop opens with the first live player to the left of
  # the button, not with whoever happened to act last on the previous street.
  defp start_street_turn(state), do: advance_turn(state, state.dealer_seat)

  defp next_turn(state), do: advance_turn(state, state.turn_seat)

  defp advance_turn(state, from_seat) do
    case Enum.find(players_after_seat(state.players, from_seat), &can_act?/1) do
      nil -> state
      next -> schedule_timer(%{state | turn_seat: next.seat_number})
    end
  end

  defp can_act?(player) do
    player.in_hand && !player.folded && !player.all_in && player.stack > 0
  end

  # Seat order starting immediately clockwise of `seat`. Comparing seat numbers
  # rather than list positions keeps the order stable when the seat itself is
  # empty, which happens whenever the button sits on a player who has left.
  defp players_after_seat(players, nil), do: Enum.sort_by(players, & &1.seat_number)

  defp players_after_seat(players, seat) do
    sorted = Enum.sort_by(players, & &1.seat_number)
    {at_or_before, after_seat} = Enum.split_with(sorted, &(&1.seat_number <= seat))

    after_seat ++ at_or_before
  end

  defp next_seated_after(players, seat) do
    case players_after_seat(players, seat) do
      [next | _rest] -> next
      [] -> hd(players)
    end
  end

  defp betting_round_complete?(state), do: Betting.round_complete?(state, state.players)

  defp reveal_remaining_board(state) do
    needed = 5 - length(state.board)
    {cards, deck} = Deck.deal(state.deck, needed)
    %{state | board: state.board ++ cards, deck: deck}
  end

  defp validate_turn(state, player) do
    if state.stage in [:preflop, :flop, :turn, :river] && state.turn_seat == player.seat_number do
      :ok
    else
      {:error, :not_your_turn}
    end
  end

  defp validate_connected(player, timeout? \\ false)

  defp validate_connected(_player, true), do: :ok
  defp validate_connected(%{connected: true}, false), do: :ok
  defp validate_connected(_player, false), do: {:error, :not_connected}

  defp validate_action(state, player, action, amount) do
    valid = valid_actions(state, player)

    cond do
      action not in valid.actions -> {:error, :invalid_action}
      action == :bet and amount < valid.min_bet -> {:error, :bet_too_small}
      action == :bet and amount > valid.max_total_bet -> {:error, :bet_too_large}
      action == :raise and amount < valid.min_raise_to -> {:error, :raise_too_small}
      action == :raise and amount > valid.max_total_bet -> {:error, :raise_too_large}
      true -> :ok
    end
  end

  defp call_amount(state, player), do: max(state.current_bet - player.bet, 0)

  defp action_record_amount(state, player, :call, _amount),
    do: min(call_amount(state, player), player.stack)

  defp action_record_amount(_state, player, :all_in, _amount), do: player.bet + player.stack

  defp action_record_amount(_state, _player, action, amount) when action in [:bet, :raise],
    do: amount

  defp action_record_amount(_state, _player, _action, _amount), do: 0

  defp take_chips(state, user_id, amount) do
    player = Enum.find(state.players, &(&1.user_id == user_id))
    taken = min(player.stack, amount)

    update_player(state, user_id, fn player ->
      %{
        player
        | stack: player.stack - taken,
          bet: player.bet + taken,
          contribution_total: Map.get(player, :contribution_total, 0) + taken,
          all_in: player.stack - taken == 0
      }
    end)
    |> Map.update!(:pot, &(&1 + taken))
  end

  defp update_player(state, user_id, fun) do
    %{
      state
      | players:
          Enum.map(state.players, fn player ->
            if player.user_id == user_id, do: fun.(player), else: player
          end)
    }
  end

  defp reset_player_bets(state) do
    %{state | players: Enum.map(state.players, &%{&1 | bet: 0})}
  end

  defp reset_contributions(state) do
    %{state | players: Enum.map(state.players, &Map.put(&1, :contribution_total, 0))}
  end

  defp mark_acted(state, user_id), do: Betting.mark_acted(state, user_id)

  # Sitting out takes effect from the next hand: a player cannot walk away from
  # chips they have already committed to the pot.
  defp toggle_sitting_out(state, user_id, sitting_out?, message) do
    case seated_player(state, user_id) do
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      {:ok, %{sitting_out: ^sitting_out?}} ->
        {:reply, {:ok, TableState.sanitize(state, user_id)}, state}

      {:ok, _player} ->
        new_state =
          state
          |> update_player(user_id, &%{&1 | sitting_out: sitting_out?})
          |> add_log(message)
          |> maybe_start_hand()
          |> sync_room_status()

        broadcast(new_state)
        {:reply, {:ok, TableState.sanitize(new_state, user_id)}, new_state}
    end
  end

  defp username(state, user_id) do
    case Enum.find(state.players, &(&1.user_id == user_id)) do
      nil -> "A player"
      player -> player.username
    end
  end

  # Who the next hand is dealt to. A player who is disconnected, out of chips or
  # sitting out keeps their seat but is skipped.
  defp dealt_in?(player) do
    player.connected and player.stack > 0 and not Map.get(player, :sitting_out, false)
  end

  defp active_players(state), do: Enum.filter(state.players, &(&1.in_hand && !&1.folded))
  defp current_player(state), do: Enum.find(state.players, &(&1.seat_number == state.turn_seat))

  defp seated_player(state, user_id) do
    case Enum.find(state.players, &(&1.user_id == user_id)) do
      nil -> {:error, :not_seated}
      player -> {:ok, player}
    end
  end

  defp record_action(state, player, action, amount, timeout?) do
    suffix = if timeout?, do: "timeout_", else: ""

    if state.hand,
      do:
        Rooms.record_action(
          state.hand.id,
          player.user_id,
          "#{suffix}#{action}",
          amount,
          state.stage
        )

    state
  end

  defp persist_finished_hand(state, awards, original_players, board, pot_total, reason) do
    if state.hand do
      Rooms.persist_hand_result(
        state.hand,
        %{
          board_cards_sanitized: %{cards: Enum.map(board, &MicuPoker.Poker.Card.label/1)},
          winner_summary: %{
            winners:
              Enum.map(awards, fn award ->
                %{
                  username: award.username,
                  amount: award.amount,
                  hand: MicuPoker.Poker.HandSummary.human_rank(award.eval.name)
                }
              end)
          },
          pot_total: pot_total
        },
        state.players,
        ledger_entries(state.room_id, original_players, awards, reason)
      )
    end

    state
  end

  defp ledger_entries(room_id, original_players, awards, reason) do
    contributions =
      original_players
      |> Map.new(fn player -> {player.user_id, Map.get(player, :contribution_total, 0)} end)

    award_totals =
      awards
      |> Enum.group_by(& &1.user_id)
      |> Map.new(fn {user_id, entries} -> {user_id, Enum.sum(Enum.map(entries, & &1.amount))} end)

    (Map.keys(contributions) ++ Map.keys(award_totals))
    |> Enum.uniq()
    |> Enum.map(fn user_id ->
      %{
        user_id: user_id,
        room_id: room_id,
        delta: Map.get(award_totals, user_id, 0) - Map.get(contributions, user_id, 0),
        reason: reason
      }
    end)
  end

  defp schedule_next_hand(state) do
    state = cancel_next_hand(state)
    token = make_ref()
    timer_ref = Process.send_after(self(), {:start_next_hand, token}, next_hand_delay_ms())
    %{state | next_hand_ref: {timer_ref, token}}
  end

  defp next_hand_delay_ms, do: int_env("NEXT_HAND_DELAY_MS", 4000)

  # A malformed environment variable used to raise inside the table process and
  # take the whole hand down with it. Fall back to the default instead.
  defp int_env(name, default, opts \\ []), do: MicuPoker.Config.integer(name, default, opts)

  defp schedule_timer(state) do
    # Must match MicuPokerWeb.TableLive.turn_timeout_seconds/0: a zero here
    # would expire every turn instantly while the UI still drew a 30s clock.
    seconds = int_env("TURN_TIMEOUT_SECONDS", 30, min: 1)
    token = make_ref()
    timer_ref = Process.send_after(self(), {@timeout_tick, token}, seconds * 1_000)

    case current_player(state) do
      %{is_bot: true} ->
        Process.send_after(self(), {:bot_turn, token}, bot_turn_delay_ms())

      _human_or_none ->
        :ok
    end

    %{
      state
      | timer_ref: {timer_ref, token},
        action_deadline: DateTime.add(DateTime.utc_now(:second), seconds, :second)
    }
  end

  defp bot_turn_delay_ms, do: int_env("BOT_TURN_DELAY_MS", 350, min: 1)

  defp auto_rebuy_bots(state) do
    buy_in = state.room.starting_chips

    players =
      Enum.map(state.players, fn player ->
        if Map.get(player, :is_bot, false) and player.stack <= 0 do
          Rooms.record_rebuy(state.room_id, player.user_id, buy_in)
          %{player | stack: buy_in, sitting_out: false}
        else
          player
        end
      end)

    %{state | players: players}
  end

  defp cancel_timer(%{timer_ref: nil} = state), do: state

  defp cancel_timer(state) do
    state.timer_ref |> timer_reference() |> Process.cancel_timer()
    %{state | timer_ref: nil}
  end

  defp cancel_next_hand(%{next_hand_ref: nil} = state), do: state

  defp cancel_next_hand(state) do
    state.next_hand_ref |> timer_reference() |> Process.cancel_timer()
    %{state | next_hand_ref: nil}
  end

  defp timer_reference({timer_ref, _token}), do: timer_ref
  defp timer_reference(timer_ref), do: timer_ref

  defp cancel_timer_if_turn(state, player) do
    if state.turn_seat == player.seat_number, do: cancel_timer(state), else: state
  end

  defp load_players(room_id) do
    room_id
    |> Rooms.list_players()
    |> Enum.map(fn rp ->
      bot? = String.starts_with?(rp.user.username, "Bot-")

      %{
        user_id: rp.user_id,
        username: rp.user.username,
        seat_number: rp.seat_number,
        stack: rp.stack,
        bet: 0,
        contribution_total: 0,
        cards: [],
        folded: false,
        all_in: false,
        in_hand: false,
        connected: bot?,
        disconnect_deadline: nil,
        leaving: false,
        sitting_out: false,
        is_bot: bot?,
        bot_profile: if(bot?, do: "balanced", else: nil),
        revealed_cards: false,
        time_bank_used: false,
        reaction: nil
      }
    end)
  end

  defp merge_seated_players(current_players, seated_players) do
    current_by_user = Map.new(current_players, &{&1.user_id, &1})
    seated_ids = MapSet.new(seated_players, & &1.user_id)

    # Gone from the table, but their chips are still in the current pot.
    departed =
      Enum.filter(current_players, fn player ->
        player.leaving and chips_in_pot?(player) and
          not MapSet.member?(seated_ids, player.user_id)
      end)

    seated_players
    |> Enum.map(fn seated ->
      case Map.fetch(current_by_user, seated.user_id) do
        {:ok, current} ->
          %{
            current
            | username: seated.username,
              seat_number: seated.seat_number,
              leaving: false
          }

        :error ->
          seated
      end
    end)
    |> Enum.concat(departed)
    |> Enum.sort_by(& &1.seat_number)
  end

  defp add_log(state, message) do
    timestamp = DateTime.utc_now(:second) |> Calendar.strftime("%H:%M:%S")
    %{state | log: ["#{timestamp} #{message}" | state.log] |> Enum.take(120)}
  end

  defp clean_message(message) do
    max = int_env("MAX_CHAT_MESSAGE_LENGTH", 300, min: 1, max: 2_000)
    clean = message |> to_string() |> String.trim()

    cond do
      clean == "" -> {:error, :empty_message}
      String.length(clean) > max -> {:error, :message_too_long}
      true -> {:ok, clean}
    end
  end

  defp allow_rate(state, bucket, user_id) when bucket in [:chat, :action] do
    now = System.monotonic_time(:millisecond)
    interval = rate_limit_interval(bucket)
    bucket_limits = Map.get(state.rate_limits, bucket, %{})
    last = Map.get(bucket_limits, user_id, now - interval)

    if now - last >= interval do
      {:ok, put_in(state, [:rate_limits, bucket, user_id], now)}
    else
      {:error, :rate_limited}
    end
  end

  defp rate_limit_interval(:chat), do: int_env("CHAT_RATE_LIMIT_MS", 1200)
  defp rate_limit_interval(:action), do: int_env("ACTION_RATE_LIMIT_MS", 400)

  defp schedule_disconnect_grace(state, user_id) do
    case Enum.find(state.players, &(&1.user_id == user_id)) do
      nil ->
        state

      _player ->
        state = cancel_disconnect_grace(state, user_id)
        seconds = int_env("DISCONNECT_GRACE_SECONDS", 60)
        token = make_ref()

        timer_ref =
          Process.send_after(self(), {:disconnect_grace_expired, user_id, token}, seconds * 1_000)

        deadline = DateTime.add(DateTime.utc_now(:second), seconds, :second)

        state
        |> Map.update!(:disconnect_timers, &Map.put(&1, user_id, {timer_ref, token}))
        |> update_player(user_id, &%{&1 | connected: false, disconnect_deadline: deadline})
    end
  end

  defp expire_disconnect_grace(state, user_id) do
    case Enum.find(state.players, &(&1.user_id == user_id)) do
      nil ->
        state

      %{connected: true} ->
        state

      %{in_hand: true, folded: false} = player ->
        state
        |> cancel_timer_if_turn(player)
        |> commit_action(player, :fold, 0)
        |> record_action(player, :fold, 0, true)
        |> add_log("#{player.username} was folded after disconnect grace expired.")
        |> settle_or_advance()

      player ->
        Rooms.leave_room(state.room_id, user_id)

        state
        |> release_seat(player)
        |> add_log("#{player.username} was removed after disconnect grace expired.")
        |> maybe_start_hand()
    end
  end

  defp track_connection(state, user_id, ref) do
    update_in(state.connections, fn connections ->
      Map.update(connections, user_id, MapSet.new([ref]), &MapSet.put(&1, ref))
    end)
  end

  defp untrack_connection(state, user_id, ref) do
    update_in(state.connections, fn connections ->
      connections
      |> Map.update(user_id, MapSet.new(), &MapSet.delete(&1, ref))
      |> Map.reject(fn {_user_id, refs} -> MapSet.size(refs) == 0 end)
    end)
  end

  defp clear_connections(state, user_id) do
    %{state | connections: Map.delete(state.connections, user_id)}
  end

  defp connected_refs?(state, user_id) do
    state.connections
    |> Map.get(user_id, MapSet.new())
    |> MapSet.size()
    |> Kernel.>(0)
  end

  defp cancel_disconnect_grace(state, user_id) do
    case Map.pop(state.disconnect_timers, user_id) do
      {nil, _timers} ->
        update_player(state, user_id, &%{&1 | connected: true, disconnect_deadline: nil})

      {timer, timers} ->
        timer |> timer_reference() |> Process.cancel_timer()

        state
        |> Map.put(:disconnect_timers, timers)
        |> update_player(user_id, &%{&1 | connected: true, disconnect_deadline: nil})
    end
  end

  defp remove_or_fold_player(state, user_id, message) do
    case Enum.find(state.players, &(&1.user_id == user_id)) do
      nil ->
        state

      %{in_hand: true, folded: false} = player ->
        state
        |> cancel_timer_if_turn(player)
        |> update_player(user_id, &%{&1 | connected: false, leaving: true})
        |> commit_action(%{player | connected: false, leaving: true}, :fold, 0)
        |> record_action(player, :fold, 0, false)
        |> add_log(message)
        |> settle_or_advance()

      player ->
        state
        |> release_seat(player)
        |> add_log(message)
        |> maybe_start_hand()
    end
  end

  # Called on every join, connect, disconnect and deal. Skip the write when the
  # status has not actually moved, so a busy table is not issuing a redundant
  # UPDATE from inside the process that also owns the hand.
  defp sync_room_status(state) do
    status = room_status(state)
    state = touch(state)

    if status == state.room.status do
      state
    else
      Rooms.update_status(state.room_id, status)
      %{state | room: %{state.room | status: status}}
    end
  end

  defp room_status(state) do
    human_connected =
      Enum.count(state.players, fn player ->
        player.connected and not Map.get(player, :leaving, false) and
          not Map.get(player, :is_bot, false)
      end)

    connected_count = Enum.count(state.players, &(&1.connected && !Map.get(&1, :leaving, false)))

    cond do
      human_connected == 0 -> "complete"
      connected_count < 2 -> "waiting"
      true -> "active"
    end
  end

  # Side pots are built from what each player put in, so somebody who folded and
  # then left stays in the list, marked as leaving, until the hand is settled.
  # Dropping them earlier would take their chips out of the pot.
  defp release_seat(state, player) do
    if chips_in_pot?(player) do
      update_player(state, player.user_id, &%{&1 | connected: false, leaving: true})
    else
      %{state | players: Enum.reject(state.players, &(&1.user_id == player.user_id))}
    end
  end

  defp chips_in_pot?(player), do: contribution_of(player) > 0

  defp normalize_action(action) when is_atom(action), do: action

  defp normalize_action(action) do
    action |> to_string() |> String.replace("-", "_") |> String.to_existing_atom()
  rescue
    ArgumentError -> :invalid
  end

  defp normalize_amount(amount) when is_integer(amount), do: amount

  defp normalize_amount(amount) when is_binary(amount) do
    String.to_integer(amount)
  rescue
    _ -> 0
  end

  defp normalize_amount(_), do: 0

  defp broadcast(state) do
    Phoenix.PubSub.broadcast(
      MicuPoker.PubSub,
      "table:#{state.room_id}",
      {:table_state, TableState.sanitize(state)}
    )
  end
end
