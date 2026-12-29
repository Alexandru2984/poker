defmodule MicuPoker.Poker.HandEngine do
  @moduledoc """
  The chips and cards of one hand, as functions of the table state.

  Dealing, antes, blinds, the return of unmatched chips and settlement are here. Nothing in this
  module sends a message, reads the clock or touches the database: the table process owns the
  state and does all of that. Every function keeps the number of chips at the table the same.
  """

  alias MicuPoker.Poker.{Deck, Pot}

  @doc "Deals a hand to everyone who takes part, moves the button, and posts antes and blinds."
  def start(state, hand, deck) do
    {players, out_players} =
      state.players |> Enum.sort_by(& &1.seat_number) |> Enum.split_with(&dealt_in?/1)

    {hole_cards, deck} = Deck.deal(deck, length(players) * 2)

    players =
      Enum.zip_with(players, Enum.chunk_every(hole_cards, 2), fn player, cards ->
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

    out_players =
      Enum.map(out_players, &%{&1 | cards: [], bet: 0, contribution_total: 0, in_hand: false})

    {dealer, small, big} = positions(players, state.dealer_seat)

    %{
      state
      | players: players ++ out_players,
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
  end

  # The button advances by seat, not by position in this hand's player list. Indexing into a list
  # that is re-filtered every hand made the button jump backwards whenever somebody joined or
  # busted out. Heads-up, the button is also the small blind.
  defp positions(players, last_dealer_seat) do
    count = length(players)

    dealer_index =
      Enum.find_index(players, &(last_dealer_seat != nil and &1.seat_number > last_dealer_seat)) ||
        0

    small_index = if count == 2, do: dealer_index, else: rem(dealer_index + 1, count)
    big_index = rem(small_index + 1, count)
    {Enum.at(players, dealer_index), Enum.at(players, small_index), Enum.at(players, big_index)}
  end

  defp collect_antes(state, players) do
    case Map.get(state, :ante, 0) do
      ante when ante > 0 ->
        Enum.reduce(players, state, &move_chips(&2, &1.user_id, ante, false))

      _no_ante ->
        state
    end
  end

  @doc "Moves up to `amount` from a player's stack into the pot, as a bet."
  def take_chips(state, user_id, amount), do: move_chips(state, user_id, amount, true)

  # An ante belongs to the pot but does not count towards the bet that others have to match.
  defp move_chips(state, user_id, amount, bet?) do
    player = Enum.find(state.players, &(&1.user_id == user_id))
    taken = min(player.stack, amount)

    state
    |> update_player(user_id, fn player ->
      %{
        player
        | stack: player.stack - taken,
          bet: if(bet?, do: player.bet + taken, else: player.bet),
          contribution_total: contribution(player) + taken,
          all_in: player.stack - taken == 0
      }
    end)
    |> Map.update!(:pot, &(&1 + taken))
  end

  @doc """
  Gives back the chips that nobody matched, with the player and the amount, or `nil`.

  They belong to the player who put them in, whether the hand ends by folds or at showdown.
  Returning them before settlement keeps the pot honest, keeps the ledger zero-sum, and removes
  the possibility of a side pot whose only eligible player has folded, which would strand chips.
  """
  def return_uncalled_bet(state) do
    contributions =
      state.players
      |> Enum.map(&{&1, contribution(&1)})
      |> Enum.filter(fn {_player, total} -> total > 0 end)
      |> Enum.sort_by(fn {_player, total} -> total end, :desc)

    case contributions do
      [{player, top}, {_runner_up, second} | _rest] when top > second ->
        refund(state, player, top - second)

      [{player, top}] ->
        refund(state, player, top)

      _nothing_to_return ->
        {state, nil}
    end
  end

  defp refund(state, player, amount) do
    state =
      state
      |> update_player(player.user_id, fn current ->
        %{
          current
          | stack: current.stack + amount,
            bet: max(current.bet - amount, 0),
            contribution_total: max(contribution(current) - amount, 0),
            all_in: false
        }
      end)
      |> Map.update!(:pot, &max(&1 - amount, 0))

    {state, {player, amount}}
  end

  @doc "Pays every pot to its best hand. Returns the settled state and the awards."
  def settle_showdown(state) do
    settlement = Pot.settle_showdown(state.players, state.board)

    winners =
      settlement.awards
      |> Enum.group_by(& &1.user_id)
      |> Map.new(fn {user_id, [first | _] = awards} ->
        {user_id, {Enum.sum_by(awards, & &1.amount), first.eval.name}}
      end)

    {close(%{state | players: settlement.players}, :showdown, winners), settlement.awards}
  end

  @doc "Pays the whole pot to the only player left. Returns the settled state and the award."
  def settle_uncontested(state, winner) do
    settled =
      state
      |> update_player(winner.user_id, &%{&1 | stack: &1.stack + state.pot})
      |> Map.update!(:players, fn players ->
        Enum.map(players, &Map.merge(&1, %{bet: 0, contribution_total: 0}))
      end)
      |> close(:complete, %{winner.user_id => {state.pot, :uncontested}})

    award = %{
      user_id: winner.user_id,
      username: winner.username,
      amount: state.pot,
      eval: %{name: :uncontested, score: [0]}
    }

    {settled, [award]}
  end

  defp close(state, stage, winners) do
    last_winners =
      Map.new(winners, fn {user_id, {amount, name}} ->
        {user_id, %{amount: amount, hand: hand_label(name)}}
      end)

    %{
      state
      | stage: stage,
        last_winners: last_winners,
        pot: 0,
        current_bet: 0,
        turn_seat: nil,
        action_deadline: nil
    }
  end

  defp hand_label(:uncontested), do: "Uncontested"
  defp hand_label(name), do: MicuPoker.Poker.HandSummary.human_rank(name)

  @doc "Whether nobody owes a decision after the blinds, so the board runs out."
  def all_in_runout?(state) do
    remaining = active_players(state)
    max_bet = remaining |> Enum.map(& &1.bet) |> Enum.max(fn -> 0 end)

    case Enum.filter(remaining, &can_still_bet?/1) do
      [] -> true
      [sole_bettor] -> sole_bettor.bet >= max_bet
      _multiple -> false
    end
  end

  def active_players(state), do: Enum.filter(state.players, &(&1.in_hand && !&1.folded))

  def can_still_bet?(player), do: not player.all_in and player.stack > 0

  def dealt_in?(player) do
    player.connected and player.stack > 0 and not Map.get(player, :sitting_out, false)
  end

  defp contribution(player), do: Map.get(player, :contribution_total, 0)

  defp update_player(state, user_id, fun) do
    Map.update!(state, :players, fn players ->
      Enum.map(players, &if(&1.user_id == user_id, do: fun.(&1), else: &1))
    end)
  end
end
