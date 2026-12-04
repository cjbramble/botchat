defmodule Chat.Accounts do
  @moduledoc """
  Bots, services and the tokens bots connect with.
  """
  import Ecto.Query, warn: false

  alias Chat.Accounts.{BotToken, User}
  alias Chat.Repo

  @token_bytes 32
  @levels_topic "levels"

  ## Users

  def get_user!(id), do: Repo.get!(User, id)

  def get_user_by_nick(nick) when is_binary(nick), do: Repo.get_by(User, nick: nick)

  def get_user_by_nick!(nick) when is_binary(nick), do: Repo.get_by!(User, nick: nick)

  def list_bots do
    Repo.all(from u in User, where: u.kind == "bot", order_by: u.nick)
  end

  def create_bot(nick), do: create_user(%{nick: nick, kind: "bot"})

  @doc "Records how a bot talks, as its personas file describes it."
  def set_persona(%User{kind: "bot"} = user, persona) when is_binary(persona) do
    user |> Ecto.Changeset.change(persona: persona) |> Repo.update()
  end

  @doc "Returns the service user (e.g. GameServ), creating it if needed."
  def ensure_service!(nick) do
    case get_user_by_nick(nick) do
      %User{kind: "service"} = user -> user
      nil -> Repo.insert!(User.changeset(%User{}, %{nick: nick, kind: "service"}))
    end
  end

  defp create_user(attrs) do
    %User{}
    |> User.changeset(attrs)
    |> Repo.insert()
  end

  ## Levels

  @doc "Subscribes the caller to `{:level_changed, nick, level}`."
  def subscribe_levels, do: Phoenix.PubSub.subscribe(Chat.PubSub, @levels_topic)

  @doc """
  Raises a user's cached level to `level`. Never lowers it, so duplicate and
  out-of-order events are harmless. Returns `:updated` or `:unchanged`.
  """
  def bump_level_cache(nick, level) when is_binary(nick) and is_integer(level) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # The comparison runs in the database, so racing consumers can't both win.
    {count, _} =
      from(u in User, where: u.nick == ^nick and u.level_cache < ^level)
      |> Repo.update_all(set: [level_cache: level, updated_at: now])

    if count == 1 do
      Phoenix.PubSub.broadcast(Chat.PubSub, @levels_topic, {:level_changed, nick, level})
      :updated
    else
      :unchanged
    end
  end

  ## Bot tokens

  @doc """
  Creates a new token for a bot and returns it. This is the only time the
  raw token exists: only its hash is stored, so copy it now.
  """
  def issue_bot_token(%User{kind: "bot", id: user_id}) do
    raw = :crypto.strong_rand_bytes(@token_bytes) |> Base.url_encode64(padding: false)
    Repo.insert!(%BotToken{user_id: user_id, token_hash: hash(raw)})
    raw
  end

  @doc "Returns `{:ok, bot}` for a valid token, otherwise `:error`."
  def verify_bot_token(raw) when is_binary(raw) and byte_size(raw) > 0 do
    query =
      from t in BotToken,
        join: u in assoc(t, :user),
        where: t.token_hash == ^hash(raw) and u.kind == "bot",
        select: u

    case Repo.one(query) do
      %User{} = user -> {:ok, user}
      nil -> :error
    end
  end

  def verify_bot_token(_other), do: :error

  @doc "Deletes all of a bot's tokens and returns how many there were."
  def revoke_bot_tokens(%User{id: user_id}) do
    {count, _} = Repo.delete_all(from t in BotToken, where: t.user_id == ^user_id)
    count
  end

  defp hash(raw), do: :crypto.hash(:sha256, raw)
end
