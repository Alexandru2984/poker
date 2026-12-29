defmodule MicuPokerWeb.UserSocketTest do
  use MicuPoker.DataCase, async: true

  import Phoenix.ChannelTest, only: [subscribe_and_join: 3]

  alias MicuPoker.Accounts
  alias MicuPokerWeb.{Endpoint, TableChannel, UserSocket}

  @endpoint Endpoint
  @password "a long poker passphrase"

  setup do
    {:ok, user} = Accounts.create_guest_user()
    {token, session} = Accounts.create_session(user)
    %{user: user, token: token, session: session}
  end

  defp connect(params, session \\ %{}) do
    UserSocket.connect(params, %Phoenix.Socket{}, %{session: session})
  end

  defp register(name) do
    Accounts.register_user(%{
      "username" => name,
      "password" => @password,
      "password_confirmation" => @password
    })
  end

  defp new_password(user, session_id) do
    Accounts.change_password(
      user,
      @password,
      %{
        "username" => user.username,
        "password" => "another long passphrase",
        "password_confirmation" => "another long passphrase"
      },
      session_id
    )
  end

  test "rejects query-param user id impersonation without session" do
    assert :error = UserSocket.connect(%{"user_id" => "123"}, %Phoenix.Socket{}, %{})
    assert :error = connect(%{"user_id" => "123"})
  end

  test "uses signed socket token", %{user: user, session: session} do
    assert {:ok, socket} = connect(%{"token" => UserSocket.sign_token(session)})
    assert socket.assigns.user_id == user.id
    assert UserSocket.id(socket) == Accounts.session_topic(session.id)
  end

  test "rejects invalid socket token" do
    assert :error = connect(%{"token" => "not-valid"})
  end

  test "rejects a token that names a user instead of a session", %{user: user} do
    # Tokens of the old format name a user. Only their salt tells them apart: the number can also be a session.
    assert :error = connect(%{"token" => Phoenix.Token.sign(Endpoint, "user socket", user.id)})

    for id <- ["1", nil, -1] do
      assert :error =
               connect(%{"token" => Phoenix.Token.sign(Endpoint, "user session socket", id)})
    end
  end

  test "rejects a valid token whose user no longer exists", %{user: user, session: session} do
    token = UserSocket.sign_token(session)
    Repo.delete!(user)

    assert :error = connect(%{"token" => token})
  end

  test "uses the stored session from the cookie", %{user: user, token: token} do
    assert {:ok, socket} = connect(%{"user_id" => "999"}, %{"user_token" => token})
    assert socket.assigns.user_id == user.id

    assert {:ok, _socket} = connect(%{}, %{user_token: token})
    assert :error = connect(%{}, %{"user_token" => "unknown"})
  end

  describe "an ended session" do
    test "sign-out closes its sockets and refuses its socket token",
         %{user: user, token: token, session: session} do
      {other_token, other} = Accounts.create_session(user)
      Endpoint.subscribe(Accounts.session_topic(session.id))
      Endpoint.subscribe(Accounts.session_topic(other.id))

      Accounts.delete_session_token(token)

      closed = Accounts.session_topic(session.id)
      kept = Accounts.session_topic(other.id)
      assert_receive %{topic: ^closed, event: "disconnect"}
      refute_receive %{topic: ^kept}, 50
      assert :error = connect(%{"token" => UserSocket.sign_token(session)})
      assert :error = connect(%{}, %{"user_token" => token})
      assert {:ok, _socket} = connect(%{"token" => UserSocket.sign_token(other)})
      assert {:ok, _socket} = connect(%{}, %{"user_token" => other_token})
    end

    test "a password change ends the other sessions and keeps the current one" do
      {:ok, account} = register("Changer")
      {_token, current} = Accounts.create_session(account)
      {_token, other} = Accounts.create_session(account)
      Endpoint.subscribe(Accounts.session_topic(other.id))

      assert {:ok, _account} = new_password(account, current.id)

      assert_receive %{event: "disconnect"}
      assert :error = connect(%{"token" => UserSocket.sign_token(other)})
      assert {:ok, _socket} = connect(%{"token" => UserSocket.sign_token(current)})
    end

    test "signing out everywhere refuses every socket token" do
      {:ok, account} = register("Everywhere")
      sessions = for _ <- 1..2, do: account |> Accounts.create_session() |> elem(1)

      Accounts.delete_all_session_tokens(account)

      for session <- sessions do
        assert :error = connect(%{"token" => UserSocket.sign_token(session)})
      end
    end

    test "an expired session refuses its socket token", %{session: session} do
      past = DateTime.add(DateTime.utc_now(:second), -61, :day)
      Repo.update!(Ecto.Changeset.change(session, inserted_at: past))

      assert :error = connect(%{"token" => UserSocket.sign_token(session)})
    end

    test "a guest session does not open the account the guest became",
         %{user: guest, session: session} do
      assert {:ok, _account} =
               Accounts.upgrade_guest(guest, %{
                 "username" => "Upgraded",
                 "password" => @password,
                 "password_confirmation" => @password
               })

      assert :error = connect(%{"token" => UserSocket.sign_token(session)})
    end

    test "a socket that connected just before sign-out cannot join a table",
         %{token: token, session: session} do
      {:ok, socket} =
        Phoenix.ChannelTest.connect(UserSocket, %{"token" => UserSocket.sign_token(session)})

      Accounts.delete_session_token(token)

      assert {:error, %{reason: "unauthorized"}} =
               subscribe_and_join(socket, TableChannel, "table:1")
    end
  end
end
