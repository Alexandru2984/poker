defmodule MicuPokerWeb.UserSocket do
  use Phoenix.Socket

  alias MicuPoker.Accounts
  alias MicuPoker.Accounts.UserToken
  alias MicuPoker.RateLimiter
  alias MicuPokerWeb.Plugs.RemoteIp

  channel "table:*", MicuPokerWeb.TableChannel

  @socket_salt "user session socket"
  @token_max_age 86_400

  @connect_limit 60
  @connect_window_ms :timer.minutes(1)

  @doc """
  Signs the short-lived token embedded in `<meta name="socket-token">`.

  It names a stored session, not a user, so it stops working as soon as that
  session ends: sign-out, password change, revocation or expiry.
  """
  def sign_token(%UserToken{id: id}) do
    Phoenix.Token.sign(MicuPokerWeb.Endpoint, @socket_salt, id)
  end

  @impl true
  def connect(params, socket, connect_info) do
    if connect_allowed?(connect_info) do
      authenticate(params, socket, connect_info)
    else
      :error
    end
  end

  defp authenticate(%{"token" => token}, socket, _connect_info) when is_binary(token) do
    case Phoenix.Token.verify(MicuPokerWeb.Endpoint, @socket_salt, token, max_age: @token_max_age) do
      {:ok, session_id} -> assign_session(socket, Accounts.get_active_session(session_id))
      {:error, _reason} -> :error
    end
  end

  defp authenticate(_params, socket, %{session: session}) when is_map(session) do
    token = session["user_token"] || session[:user_token]
    assign_session(socket, Accounts.get_session_by_token(token))
  end

  defp authenticate(_params, _socket, _connect_info), do: :error

  defp assign_session(_socket, nil), do: :error

  defp assign_session(socket, session) do
    {:ok, socket |> assign(:user_id, session.user_id) |> assign(:session_id, session.id)}
  end

  defp connect_allowed?(connect_info) do
    key = {:socket_connect, RemoteIp.from_connect_info(connect_info)}

    match?({:allow, _remaining}, RateLimiter.hit(key, @connect_limit, @connect_window_ms))
  end

  @impl true
  def id(socket), do: Accounts.session_topic(socket.assigns.session_id)
end
