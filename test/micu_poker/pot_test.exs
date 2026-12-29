defmodule MicuPoker.Poker.PotTest do
  use ExUnit.Case, async: true

  alias MicuPoker.Poker.{Card, Pot}

  defp c(rank, suit), do: %Card{rank: rank, suit: suit}

  defp player(id, username, seat, cards, contribution) do
    %{
      user_id: id,
      username: username,
      seat_number: seat,
      stack: 0,
      bet: 0,
      cards: cards,
      folded: false,
      all_in: true,
      in_hand: true,
      contribution_total: contribution
    }
  end

  test "settles a main pot and side pot by eligibility" do
    board = [
      c(2, :hearts),
      c(3, :diamonds),
      c(4, :spades),
      c(9, :clubs),
      c(13, :diamonds)
    ]

    short_stack = player(1, "Short", 1, [c(14, :hearts), c(5, :hearts)], 50)
    side_winner = player(2, "Side", 2, [c(13, :hearts), c(12, :clubs)], 100)
    side_loser = player(3, "Caller", 3, [c(12, :hearts), c(11, :clubs)], 100)

    settlement = Pot.settle_showdown([short_stack, side_winner, side_loser], board)

    assert Enum.map(settlement.pots, & &1.amount) == [150, 100]
    assert Enum.map(settlement.awards, &{&1.user_id, &1.amount}) == [{1, 150}, {2, 100}]

    stacks = Map.new(settlement.players, &{&1.user_id, &1.stack})
    assert stacks == %{1 => 150, 2 => 100, 3 => 0}
  end

  test "a pot that does not divide evenly loses no chip" do
    board = [
      c(14, :hearts),
      c(13, :diamonds),
      c(12, :spades),
      c(11, :clubs),
      c(10, :diamonds)
    ]

    # The board is the best hand of all three, so they share a pot of 100 chips.
    first = player(1, "First", 2, [c(2, :hearts), c(3, :hearts)], 33)
    second = player(2, "Second", 5, [c(2, :clubs), c(3, :clubs)], 33)
    third = player(3, "Third", 7, [c(2, :spades), c(3, :spades)], 33)
    folded = %{player(4, "Folded", 1, [c(4, :hearts), c(5, :hearts)], 1) | folded: true}

    settlement = Pot.settle_showdown([third, folded, second, first], board)

    stacks = Map.new(settlement.players, &{&1.user_id, &1.stack})
    assert Enum.sum(Map.values(stacks)) == 100
    # The odd chip goes to the lowest seat among the winners.
    assert stacks == %{1 => 34, 2 => 33, 3 => 33, 4 => 0}
  end

  test "folded players fund pots but cannot win them" do
    board = [
      c(2, :hearts),
      c(7, :diamonds),
      c(8, :spades),
      c(9, :clubs),
      c(13, :diamonds)
    ]

    winner = player(1, "Winner", 1, [c(14, :hearts), c(14, :clubs)], 100)
    folded = %{player(2, "Folded", 2, [c(13, :hearts), c(13, :clubs)], 100) | folded: true}

    settlement = Pot.settle_showdown([winner, folded], board)

    assert Enum.map(settlement.awards, &{&1.user_id, &1.amount}) == [{1, 200}]
  end

  test "chips that only folded players put in go to the best hand still in" do
    board = [c(2, :hearts), c(7, :diamonds), c(8, :spades), c(9, :clubs), c(13, :diamonds)]
    winner = player(1, "Winner", 1, [c(14, :hearts), c(14, :clubs)], 50)
    loser = player(2, "Loser", 2, [c(3, :hearts), c(4, :clubs)], 50)
    left = %{player(3, "Left", 3, [c(13, :hearts), c(13, :clubs)], 300) | folded: true}
    folded = %{player(4, "Folded", 4, [c(12, :hearts), c(12, :clubs)], 300) | folded: true}

    settlement = Pot.settle_showdown([winner, loser, left, folded], board)

    assert Enum.map(settlement.awards, &{&1.user_id, &1.amount}) == [{1, 700}]
    assert Enum.map(settlement.pots, & &1.amount) == [700]
  end

  test "every showdown pays out exactly what was put in, and only to players still in" do
    :rand.seed(:exsss, {2026, 12, 29})

    for _ <- 1..2_000 do
      players = random_players()
      {board, _} = Enum.split(players.deck, 5)
      settlement = Pot.settle_showdown(players.list, board)
      put_in = Map.new(players.list, &{&1.user_id, &1.contribution_total})
      won = Map.new(settlement.players, &{&1.user_id, &1.stack})
      live = for p <- players.list, not p.folded, do: p.user_id
      context = inspect({put_in, live, won})

      assert Enum.sum(Map.values(won)) == Enum.sum(Map.values(put_in)), context
      assert Enum.all?(won, fn {id, amount} -> amount == 0 or id in live end), context

      # Nobody still in can win more from an opponent still in than they risked themselves.
      dead = for p <- players.list, p.folded, reduce: 0, do: (sum -> sum + p.contribution_total)

      for id <- live do
        limit = Enum.sum(for other <- live, do: min(put_in[other], put_in[id]))
        assert won[id] <= limit + dead, context
      end
    end
  end

  # Few different amounts, so that equal stacks and shared layers are common. At least two players stay in.
  defp random_players do
    deck =
      Enum.shuffle(
        for rank <- 2..14, suit <- [:hearts, :diamonds, :clubs, :spades], do: c(rank, suit)
      )

    count = Enum.random(2..9)
    in_hand = Enum.take_random(1..count, Enum.random(2..count))
    {hole, deck} = Enum.split(deck, count * 2)

    list =
      for {cards, id} <- hole |> Enum.chunk_every(2) |> Enum.with_index(1) do
        %{
          player(id, "P#{id}", id, cards, Enum.random([1, 7, 10, 33, 50, 100, 101, 300]))
          | folded: id not in in_hand
        }
      end

    %{list: list, deck: deck}
  end
end
