defmodule ExMailAccounts.TestKeys do
  @moduledoc "Test-only SecretKeeper key provider with one fixed key; `unavailable: true` simulates an unreadable key file."
  @behaviour SecretKeeper.KeyProvider

  @impl true
  def current_key_id(opts) do
    if Keyword.get(opts, :unavailable, false),
      do: {:error, :key_unavailable},
      else: {:ok, Keyword.fetch!(opts, :current)}
  end

  @impl true
  def fetch_key(id, opts) do
    if id == Keyword.fetch!(opts, :current) and not Keyword.get(opts, :unavailable, false),
      do: {:ok, Keyword.fetch!(opts, :key)},
      else: {:error, :key_unavailable}
  end
end
