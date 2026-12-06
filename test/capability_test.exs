defmodule ExMailAccounts.CapabilityTest do
  use ExMailAccounts.DataCase, async: false

  alias ExMailAccounts.Account

  @owner {"site", 9}
  @settings %{"host" => "smtp.example.com", "port" => 587, "username" => "ida"}
  @attrs %{name: "main", email_address: "ida@example.com", settings: @settings}
  @bad_keys [key_provider: {ExMailAccounts.TestKeys, current: "k1", key: "", unavailable: true}]

  setup do
    old = Application.get_env(:ex_mail_accounts, :max_mode)
    on_exit(fn -> restore(old) end)
    :ok
  end

  defp restore(nil), do: Application.delete_env(:ex_mail_accounts, :max_mode)
  defp restore(v), do: Application.put_env(:ex_mail_accounts, :max_mode, v)

  defp account!(attrs \\ %{}, password \\ true) do
    {:ok, %Account{} = acc} = ExMailAccounts.create_account(@owner, Map.merge(@attrs, attrs))

    if password do
      {:ok, %Account{} = acc} = ExMailAccounts.set_password(acc.id, "pw")
      acc
    else
      acc
    end
  end

  test "inactive" do
    acc = account!(%{is_active: false})
    assert {:inoperable, :inactive} = ExMailAccounts.capability(acc)
  end

  test "graph provider" do
    acc = account!(%{provider: "graph"})
    assert {:sandbox_capable, :provider_unsupported} = ExMailAccounts.capability(acc)
  end

  test "incomplete settings" do
    for s <- [
          %{},
          Map.delete(@settings, "host"),
          Map.delete(@settings, "port"),
          Map.delete(@settings, "username")
        ] do
      acc =
        account!(%{name: "n#{map_size(s)}#{:erlang.unique_integer([:positive])}", settings: s})

      assert {:sandbox_capable, :incomplete_settings} = ExMailAccounts.capability(acc)
    end
  end

  test "no credential: nil ref, and a ref not owned by the account" do
    acc = account!(%{}, false)
    assert {:sandbox_capable, :no_credential} = ExMailAccounts.capability(acc)

    other = account!(%{name: "other"})
    stolen = %Account{acc | credential_ref: other.credential_ref}
    assert {:sandbox_capable, :no_credential} = ExMailAccounts.capability(stolen)

    gone = %Account{acc | credential_ref: Ecto.UUID.generate()}
    assert {:sandbox_capable, :no_credential} = ExMailAccounts.capability(gone)
  end

  test "key unavailable (Review Focus 4) without raising" do
    acc = account!()
    assert {:sandbox_capable, :key_unavailable} = ExMailAccounts.capability(acc, @bad_keys)
  end

  test "sandbox mode" do
    assert {:sandbox_capable, :mode_sandbox} = ExMailAccounts.capability(account!())
  end

  test "real account under a sandbox ceiling (Review Focus 2)" do
    acc = account!(%{send_mode: "real"})

    assert {:sandbox_capable, :ceiling_sandbox} =
             ExMailAccounts.capability(acc, max_mode: :sandbox)

    Application.put_env(:ex_mail_accounts, :max_mode, :sandbox)
    assert {:sandbox_capable, :ceiling_sandbox} = ExMailAccounts.capability(acc)

    assert {:sandbox_capable, :ceiling_sandbox} =
             ExMailAccounts.capability(acc, max_mode: :real)
  end

  test "last test failed" do
    acc = %Account{account!(%{send_mode: "real"}) | last_test_status: "failed"}
    assert {:sandbox_capable, :last_test_failed} = ExMailAccounts.capability(acc, max_mode: :real)
  end

  test "real capable" do
    acc = account!(%{send_mode: "real"})
    assert {:real_capable, nil} = ExMailAccounts.capability(acc, max_mode: :real)
    Application.put_env(:ex_mail_accounts, :max_mode, :real)
    assert {:real_capable, nil} = ExMailAccounts.capability(acc)
  end

  test "inactive is the only inoperable cause and wins over every other" do
    acc = %Account{
      account!(%{is_active: false, provider: "graph", send_mode: "real", settings: %{}}, false)
      | last_test_status: "failed"
    }

    assert {:inoperable, :inactive} = ExMailAccounts.capability(acc, max_mode: :real)
  end

  test "the first sandbox cause that applies is reported, in order" do
    real = [max_mode: :real]
    base = %Account{account!(%{send_mode: "real"}) | last_test_status: "failed"}

    steps = [
      {%Account{base | provider: "graph", settings: %{}, credential_ref: nil}, real,
       :provider_unsupported},
      {%Account{base | settings: %{}, credential_ref: nil}, real, :incomplete_settings},
      {%Account{base | credential_ref: nil}, real, :no_credential},
      {base, real ++ @bad_keys, :key_unavailable},
      {%Account{base | send_mode: "sandbox"}, [max_mode: :sandbox], :mode_sandbox},
      {base, [max_mode: :sandbox], :ceiling_sandbox},
      {base, real, :last_test_failed}
    ]

    for {acc, opts, cause} <- steps do
      assert {:sandbox_capable, ^cause} = ExMailAccounts.capability(acc, opts)
    end
  end

  test "accepts an id; unknown and bad input" do
    acc = account!()
    assert {:sandbox_capable, :mode_sandbox} = ExMailAccounts.capability(acc.id)
    assert {:inoperable, :not_found} = ExMailAccounts.capability(Ecto.UUID.generate())
    assert {:inoperable, :not_found} = ExMailAccounts.capability("nope")
    assert {:inoperable, :invalid} = ExMailAccounts.capability(nil)
    assert {:inoperable, :invalid} = ExMailAccounts.capability(42)
    assert {:inoperable, :invalid} = ExMailAccounts.capability(acc, :bad)
  end

  test "max_mode: opts can only lower the app env ceiling" do
    Application.put_env(:ex_mail_accounts, :max_mode, :real)
    assert ExMailAccounts.max_mode([]) == :real
    assert ExMailAccounts.max_mode(max_mode: :real) == :real
    assert ExMailAccounts.max_mode(max_mode: :sandbox) == :sandbox
    assert ExMailAccounts.max_mode(max_mode: "real") == :sandbox

    for env <- [:sandbox, :bogus, "real", nil] do
      if env, do: Application.put_env(:ex_mail_accounts, :max_mode, env)
      if is_nil(env), do: Application.delete_env(:ex_mail_accounts, :max_mode)
      assert ExMailAccounts.max_mode([]) == :sandbox
      assert ExMailAccounts.max_mode(max_mode: :real) == :sandbox
    end
  end

  test "capability is the only mode source: Mode has no effective/2" do
    Code.ensure_loaded!(ExMailAccounts.Mode)
    refute function_exported?(ExMailAccounts.Mode, :effective, 2)
  end
end
