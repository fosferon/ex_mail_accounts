defmodule ExMailAccounts.TestKeys do
  @moduledoc "Test-only ExSecrets key provider with one fixed key."
  @behaviour ExSecrets.KeyProvider

  @impl true
  def current_key_id(opts), do: {:ok, Keyword.fetch!(opts, :current)}

  @impl true
  def fetch_key(id, opts) do
    if id == Keyword.fetch!(opts, :current),
      do: {:ok, Keyword.fetch!(opts, :key)},
      else: {:error, :key_unavailable}
  end
end
