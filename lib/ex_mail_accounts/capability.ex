defmodule ExMailAccounts.Capability do
  @moduledoc false
  alias ExMailAccounts.{Account, Mode}

  @type result ::
          {:real_capable | :sandbox_capable | :inoperable, atom | nil}

  @spec capability(term, keyword) :: result
  def capability(_, opts) when not is_list(opts), do: {:inoperable, :invalid}

  def capability(%Account{} = account, opts) do
    compute(account, opts)
  rescue
    _ -> {:inoperable, :invalid}
  end

  def capability(id, opts) when is_binary(id) do
    case ExMailAccounts.get_account(id, opts) do
      {:ok, account} -> capability(account, opts)
      {:error, :not_found} -> {:inoperable, :not_found}
      {:error, _} -> {:inoperable, :invalid}
    end
  rescue
    _ -> {:inoperable, :invalid}
  end

  def capability(_, _), do: {:inoperable, :invalid}

  # Inactive is the only inoperable cause. Otherwise the first cause that applies, in
  # this order, makes the account sandbox-capable; none makes it real-capable.
  defp compute(account, opts) do
    cond do
      account.is_active != true -> {:inoperable, :inactive}
      account.provider != "smtp" -> {:sandbox_capable, :provider_unsupported}
      not complete?(account.settings) -> {:sandbox_capable, :incomplete_settings}
      true -> credential(account, opts)
    end
  end

  defp complete?(%{} = s) do
    present?(s["host"]) and is_integer(s["port"]) and present?(s["username"])
  end

  defp complete?(_), do: false

  defp present?(v), do: is_binary(v) and String.trim(v) != ""

  defp credential(account, opts) do
    case key_state(account, opts) do
      :none -> {:sandbox_capable, :no_credential}
      :unavailable -> {:sandbox_capable, :key_unavailable}
      :ok -> mode(account, opts)
    end
  end

  defp key_state(%Account{credential_ref: nil}, _), do: :none

  defp key_state(%Account{credential_ref: ref, id: id}, opts) do
    case SecretKeeper.describe(ref, ExMailAccounts.secrets_opts(opts)) do
      {:ok, %{owner_type: "mail_account", owner_id: ^id} = meta} ->
        if meta.key_available == true and
             SecretKeeper.key_status(ExMailAccounts.secrets_opts(opts)) == :ok,
           do: :ok,
           else: :unavailable

      _ ->
        # unowned, missing or undescribable ref: no usable credential
        case SecretKeeper.key_status(ExMailAccounts.secrets_opts(opts)) do
          :ok -> :none
          _ -> :unavailable
        end
    end
  end

  defp mode(account, opts) do
    cond do
      account.send_mode != "real" -> {:sandbox_capable, :mode_sandbox}
      Mode.max_mode(opts) != :real -> {:sandbox_capable, :ceiling_sandbox}
      account.last_test_status == "failed" -> {:sandbox_capable, :last_test_failed}
      true -> {:real_capable, nil}
    end
  end
end
