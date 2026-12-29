defmodule MicuPoker.Poker.HandEngineTest do
  use ExUnit.Case, async: true

  alias MicuPoker.Poker.{Deck, HandEngine}

  defp player(seat, stack, attrs \\ %{}) do
    Map.merge(
      %{
        user_id: seat * 10,
        username: "p#{seat}",
        seat_number: seat,
        stack: stack,
        cards: [],
        folded: false,
        all_in: false,
        bet: 0,
        contribution_total: 0,
        connected: true,
        disconnect_deadline: nil,
        leaving: false,
        in_hand: false,
        revealed_cards: false,
        time_bank_used: false,
        reaction: nil,
        sitting_out: false
      },
      attrs
    )
  end

  defp table(players, attrs \\ %{}) do
    Map.merge(
      %{
        players: players,
        dealer_seat: nil,
        hand_number: 0,
        room: %{small_blind: 5, big_blind: 10},
        ante: 0,
        log: [],
        deck: [],
        board: [],
        pot: 0,
        stage: :waiting,
        last_winners: %{},
        hand: nil,
        small_blind_seat: nil,
        big_blind_seat: nil,
        current_bet: 0,
        min_raise: 0,
        acted: MapSet.new(),
        raise_closed: MapSet.new(),
        turn_seat: nil,
        action_deadline: nil
      },
      attrs
    )
  end

  defp start(table), do: HandEngine.start(table, :hand, Deck.shuffle())
  defp chips(table), do: table.pot + Enum.sum_by(table.players, & &1.stack)
  defp seat(table, number), do: Enum.find(table.players, &(&1.seat_number == number))
  defp positions(table), do: {table.dealer_seat, table.small_blind_seat, table.big_blind_seat}

  test "the button moves by seat and the blinds follow it" do
    players = for seat <- [2, 5, 7, 9], do: player(seat, 1000)
    assert positions(start(table(players))) == {2, 5, 7}
    assert positions(start(table(players, %{dealer_seat: 2}))) == {5, 7, 9}
    assert positions(start(table(players, %{dealer_seat: 6}))) == {7, 9, 2}
    assert positions(start(table(players, %{dealer_seat: 9}))) == {2, 5, 7}
  end

  test "heads-up, the button posts the small blind" do
    started = start(table([player(3, 1000), player(8, 1000)], %{dealer_seat: 3}))
    assert positions(started) == {8, 8, 3}
    assert {seat(started, 8).bet, seat(started, 3).bet, started.pot} == {5, 10, 15}
  end

  test "players who sit out, are away or have no chips get no cards and pay nothing" do
    out = [
      player(1, 500, %{sitting_out: true}),
      player(4, 500, %{connected: false}),
      player(6, 0)
    ]

    started = start(table(out ++ [player(2, 500), player(3, 500)], %{ante: 1}))

    for number <- [1, 4, 6] do
      assert %{in_hand: false, cards: [], contribution_total: 0} = seat(started, number)
    end

    dealt = Enum.flat_map(started.players, & &1.cards) ++ started.deck
    assert length(dealt) == 52 and Enum.uniq(dealt) == dealt
  end

  test "an ante is part of the pot and not of the bet" do
    started = start(table(for(seat <- 1..3, do: player(seat, 100)), %{ante: 2}))
    assert started.pot == 3 * 2 + 5 + 10
    assert %{bet: 0, contribution_total: 2, stack: 98} = seat(started, 1)
    assert %{bet: 10, contribution_total: 12, stack: 88} = seat(started, 3)
  end

  test "a short stack posts what it has, and the board runs out when nobody can act" do
    started = start(table([player(1, 3), player(2, 4)]))
    assert %{all_in: true, stack: 0, bet: 3} = seat(started, 1)
    assert HandEngine.all_in_runout?(started)

    {returned, {%{seat_number: 2}, 1}} = HandEngine.return_uncalled_bet(started)
    assert {returned.pot, seat(returned, 2).stack} == {6, 1}

    refute HandEngine.all_in_runout?(start(table([player(1, 100), player(2, 100)])))
  end

  test "matched chips are not returned" do
    started = start(table([player(1, 100), player(2, 100)], %{dealer_seat: 2}))
    matched = HandEngine.take_chips(started, 10, 5)
    assert HandEngine.return_uncalled_bet(matched) == {matched, nil}
  end

  test "no hand creates or loses chips" do
    :rand.seed(:exsss, {1, 2, 3})

    for _ <- 1..500 do
      players = for seat <- Enum.take_random(1..9, Enum.random(2..9)), do: player(seat, stack())
      before = table(players, %{ante: Enum.random([0, 0, 1, 30]), dealer_seat: Enum.random(1..9)})
      hand = start(before)
      assert chips(hand) == chips(before)

      hand = play(hand)
      {hand, _refund} = HandEngine.return_uncalled_bet(hand)
      assert chips(hand) == chips(before)

      {settled, awards} =
        case HandEngine.active_players(hand) do
          [winner] -> HandEngine.settle_uncontested(hand, winner)
          _several -> HandEngine.settle_showdown(hand)
        end

      assert chips(settled) == chips(before)
      assert Enum.sum_by(awards, & &1.amount) == hand.pot
      assert Enum.sum_by(Map.values(settled.last_winners), & &1.amount) == hand.pot
      assert settled.pot == 0 and Enum.all?(settled.players, &(&1.stack >= 0))
    end
  end

  defp stack, do: Enum.random([1, 4, 9, 10, 11, 60, 200, 1000])

  # Random bets and folds. Whoever stays has matched the highest bet or is all-in.
  defp play(hand) do
    hand =
      Enum.reduce(hand.players, hand, fn player, hand ->
        HandEngine.take_chips(hand, player.user_id, Enum.random([0, 7, 50, 5000]))
      end)

    [_stays | others] = Enum.shuffle(hand.players)

    folded =
      others |> Enum.filter(fn _ -> Enum.random([true, false]) end) |> Enum.map(& &1.user_id)

    top = hand.players |> Enum.map(& &1.contribution_total) |> Enum.max()

    hand =
      Enum.reduce(hand.players, hand, fn player, hand ->
        if player.user_id in folded,
          do: hand,
          else: HandEngine.take_chips(hand, player.user_id, top - player.contribution_total)
      end)

    {board, deck} = Deck.deal(hand.deck, 5)
    players = Enum.map(hand.players, &%{&1 | folded: &1.user_id in folded})
    %{hand | players: players, board: board, deck: deck, stage: :river}
  end
end
