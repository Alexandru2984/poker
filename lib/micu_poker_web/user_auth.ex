defmodule MicuPokerWeb.UserAuth do
  @moduledoc """
  Resolves the current player for both plug pipelines and LiveViews.

  Accounts and guests both hold a `:user_token`, looked up through `user_tokens`,
  so every session can be ended on the server. `MicuPokerWeb.Plugs.GuestSession`
  runs afterwards on app routes and creates a guest only when there is none.

  Cookies from before guests had tokens carry a `:guest_user_id` instead. They
  are exchanged for a token on the next page load.

  LiveView hooks never create a user. A LiveView cannot write back to the
  session cookie, so creating one there would mint a fresh orphan row on every
  mount and every socket reconnect.
  """

  use MicuPokerWeb, :verified_routes

  import Plug.Conn
  import Phoenix.Controller, only: [put_flash: 3, redirect: 2]

  alias MicuPoker.Accounts
  alias MicuPokerWeb.UserSocket

  ## Plug pipeline

  def fetch_current_user(conn, _opts) do
    session = conn |> get_session(:user_token) |> Accounts.get_session_by_token()

    cond do
      session -> put_identity(conn, session)
      guest = legacy_guest(get_session(conn, :guest_user_id)) -> start_session(conn, guest)
      true -> put_identity(conn, nil)
    end
  end

  @doc """
  Starts a stored session for `user` in the current cookie.
  """
  def start_session(conn, user) do
    {token, session} = Accounts.create_session(user)

    conn
    |> delete_session(:guest_user_id)
    |> put_session(:user_token, token)
    |> put_session(:live_socket_id, Accounts.session_topic(session.id))
    |> put_identity(session)
  end

  @doc """
  Signs `user` in, rotating the session so a pre-login cookie cannot be replayed.
  """
  def log_in_user(conn, user, params \\ %{}) do
    Accounts.touch_last_login(user)
    conn |> get_session(:user_token) |> Accounts.delete_session_token()

    conn
    |> renew_session()
    |> start_session(user)
    |> redirect(to: post_login_path(params))
  end

  def log_out_user(conn) do
    # Also closes the live sockets this session still holds open.
    conn
    |> get_session(:user_token)
    |> Accounts.delete_session_token()

    conn
    |> renew_session()
    |> put_identity(nil)
    |> redirect(to: ~p"/")
  end

  def require_account(conn, _opts) do
    case conn.assigns[:current_user] do
      %{is_guest: false} ->
        conn

      _guest_or_nobody ->
        conn
        |> put_flash(:error, "Sign in to use that page.")
        |> redirect(to: ~p"/login")
        |> halt()
    end
  end

  def redirect_if_authenticated(conn, _opts) do
    case conn.assigns[:current_user] do
      %{is_guest: false} -> conn |> redirect(to: ~p"/lobby") |> halt()
      _guest_or_nobody -> conn
    end
  end

  @doc """
  Attaches the user of a stored session (or nobody) to the connection.

  The socket token feeds `<meta name="socket-token">`, which is how a raw
  channel client authenticates without replaying the session cookie.
  """
  def put_identity(conn, nil) do
    conn
    |> assign(:current_user, nil)
    |> assign(:socket_token, nil)
  end

  def put_identity(conn, session) do
    conn
    |> assign(:current_user, session.user)
    |> assign(:socket_token, UserSocket.sign_token(session))
  end

  defp legacy_guest(id) do
    case Accounts.get_user(id) do
      %{is_guest: true} = guest -> guest
      _account_or_missing -> nil
    end
  end

  # Wipes the session contents but keeps the flash, so a stale guest id or a
  # replayed pre-login cookie cannot survive a sign-in or sign-out.
  defp renew_session(conn) do
    Plug.CSRFProtection.delete_csrf_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  defp post_login_path(%{"return_to" => path}) when is_binary(path) do
    if safe_local_path?(path) do
      path
    else
      ~p"/lobby"
    end
  end

  defp post_login_path(_params), do: ~p"/lobby"

  @doc """
  Verifies that `path` is a strictly local relative path and cannot be
  interpreted by browsers as a protocol-relative or backslash-normalized URL.
  """
  def safe_local_path?(path) when is_binary(path) do
    String.starts_with?(path, "/") and
      not String.starts_with?(path, "//") and
      not String.starts_with?(path, "/\\") and
      not String.contains?(path, ["\\", "\r", "\n", "\t", <<0>>])
  end

  def safe_local_path?(_path), do: false

  ## LiveView

  def on_mount(:default, _params, session, socket) do
    case current_user(session) do
      nil ->
        {:halt, halt_to(socket, "Your session expired. Start again from the lobby.", ~p"/")}

      user ->
        {:cont, Phoenix.Component.assign(socket, :current_user, user)}
    end
  end

  def on_mount(:require_account, _params, session, socket) do
    case current_user(session) do
      %{is_guest: false} = user ->
        {:cont, Phoenix.Component.assign(socket, :current_user, user)}

      _guest_or_nobody ->
        {:halt, halt_to(socket, "Sign in to use that page.", ~p"/login")}
    end
  end

  def on_mount(:mount_current_user, _params, session, socket) do
    {:cont, Phoenix.Component.assign(socket, :current_user, current_user(session))}
  end

  defp halt_to(socket, message, path) do
    socket
    |> Phoenix.LiveView.put_flash(:error, message)
    |> Phoenix.LiveView.redirect(to: path)
  end

  # A page opened before an upgrade reconnects with its old cookie. Accepting the
  # guest id here keeps that player at the table.
  defp current_user(session) do
    user =
      session
      |> value(:user_token)
      |> Accounts.get_user_by_session_token()

    user || legacy_guest(value(session, :guest_user_id))
  end

  defp value(session, key), do: session[to_string(key)] || session[key]
end
