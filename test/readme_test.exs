defmodule ExMailAccounts.ReadmeTest do
  # Runs the README's snippets. Install and Configure are checked against mix.exs and the
  # config; the Zoho and `test/2` snippets run against the local test SMTP server (no network).
  use ExMailAccounts.DataCase, async: false

  import Swoosh.Email

  alias ExMailAccounts.TestSMTPServer

  @readme File.read!("README.md")

  test "Install snippet matches mix.exs" do
    assert @readme =~ ~s({:ex_mail_accounts, github: "fosferon/ex_mail_accounts", tag: "v0.1.0"})
    assert @readme =~ ~s({:ex_secrets, github: "fosferon/ex_secrets", tag: "v0.1.0"})

    assert File.read!("mix.exs") =~
             ~s({:ex_secrets, github: "fosferon/ex_secrets", tag: "v0.1.0"})

    assert File.read!("mix.exs") =~ ~s(version: "0.1.0")
    assert Application.fetch_env!(:swoosh, :api_client) == false
  end

  test "Configure: the documented keys are the ones read" do
    for key <- ~w(repo: prefix: max_mode: resolver:), do: assert(@readme =~ key)
    assert ExMailAccounts.max_mode([]) == :real
    assert ExMailAccounts.max_mode(max_mode: :sandbox) == :sandbox
    # opts can only lower the ceiling
    old = Application.get_env(:ex_mail_accounts, :max_mode)
    Application.put_env(:ex_mail_accounts, :max_mode, :sandbox)

    try do
      assert ExMailAccounts.max_mode(max_mode: :real) == :sandbox
      assert ExMailAccounts.max_mode([]) == :sandbox
    after
      Application.put_env(:ex_mail_accounts, :max_mode, old)
    end
  end

  test "Configure: max_mode is set at runtime from MAIL_MAX_MODE, never per MIX_ENV" do
    snippet =
      ~s|config :ex_mail_accounts, max_mode: if(System.get_env("MAIL_MAX_MODE") == "real", do: :real, else: :sandbox)|

    assert @readme =~ snippet
    assert @readme =~ "config/runtime.exs"
    refute @readme =~ "config/prod.exs"

    [expr] =
      Regex.run(~r/max_mode: (if\(System\.get_env.*?\))$/m, snippet, capture: :all_but_first)

    old_env = System.get_env("MAIL_MAX_MODE")
    old = Application.get_env(:ex_mail_accounts, :max_mode)

    try do
      for {value, expected} <- [
            {"real", :real},
            {"REAL", :sandbox},
            {"sandbox", :sandbox},
            {nil, :sandbox}
          ] do
        if value,
          do: System.put_env("MAIL_MAX_MODE", value),
          else: System.delete_env("MAIL_MAX_MODE")

        assert {^expected, _} = Code.eval_string(expr)
      end

      # a string "real" in config is not :real: the ceiling stays sandbox
      Application.put_env(:ex_mail_accounts, :max_mode, "real")
      assert ExMailAccounts.max_mode([]) == :sandbox
    after
      if old_env,
        do: System.put_env("MAIL_MAX_MODE", old_env),
        else: System.delete_env("MAIL_MAX_MODE")

      Application.put_env(:ex_mail_accounts, :max_mode, old)
    end
  end

  test "Production checklist and go-live gate are documented" do
    assert @readme =~ "## Production checklist"
    assert @readme =~ ~s(last_test_status)
    assert @readme =~ "MAIL_MAX_MODE=real"
    assert @readme =~ "{:sandbox_capable, :key_unavailable}"
    assert @readme =~ "{:ok, :captured}"
  end

  test "Create the tables snippet" do
    defmodule Migration do
      use Ecto.Migration

      def up do
        ExSecrets.Migration.up()
        ExMailAccounts.Migration.up()
      end

      def down do
        ExMailAccounts.Migration.down()
        ExSecrets.Migration.down()
      end
    end

    assert function_exported?(Migration, :up, 0)
    assert function_exported?(Migration, :down, 0)
    assert %{rows: []} = TestRepo.query!("select 1 from mail_accounts limit 0")
  end

  test "Accounts, Password, Capability, Send and list_deliveries snippets" do
    owner = {"site", 3}

    {:ok, account} =
      ExMailAccounts.create_account(owner, %{
        name: "main",
        email_address: "info@example.com",
        display_name: "Example Shop",
        is_default: true,
        send_mode: "sandbox",
        settings: %{
          "host" => "smtp.example.com",
          "port" => 587,
          "ssl" => false,
          "tls" => "always",
          "username" => "info@example.com"
        }
      })

    {:ok, account} = ExMailAccounts.update_account(account.id, %{display_name: "Example"})
    {:ok, ^account} = ExMailAccounts.get_account(account.id)
    {:ok, [^account]} = ExMailAccounts.list_accounts(owner)

    assert {:error, :conflict} =
             ExMailAccounts.create_account(owner, %{
               name: "second",
               email_address: "x@example.com",
               is_default: true
             })

    {:ok, account} = ExMailAccounts.set_password(account.id, "app-specific-password")
    assert is_binary(account.credential_ref)
    assert ExMailAccounts.capability(account) == {:sandbox_capable, :mode_sandbox}

    # a host change deletes the stored password; a port change keeps it
    {:ok, kept} =
      ExMailAccounts.update_account(account.id, %{
        settings: Map.put(account.settings, "port", 465)
      })

    assert kept.credential_ref == account.credential_ref

    {:ok, moved} =
      ExMailAccounts.update_account(account.id, %{
        settings: Map.put(kept.settings, "host", "smtp.other.example")
      })

    assert moved.credential_ref == nil
    {:ok, account} = ExMailAccounts.set_password(account.id, "app-specific-password")
    {:ok, cleared} = ExMailAccounts.clear_password(account.id)
    assert cleared.credential_ref == nil
    {:ok, account} = ExMailAccounts.set_password(account.id, "app-specific-password")

    # Capability, with the ceiling lowered and with a real account
    {:ok, account} = ExMailAccounts.update_account(account.id, %{send_mode: "real"})
    assert ExMailAccounts.capability(account) == {:real_capable, nil}
    assert ExMailAccounts.capability(account.id) == {:real_capable, nil}

    assert ExMailAccounts.capability(account, max_mode: :sandbox) ==
             {:sandbox_capable, :ceiling_sandbox}

    # Send
    email =
      new()
      |> to("ann@example.org")
      |> subject("Your order")
      |> text_body("Thank you.")

    assert {:ok, :captured} =
             ExMailAccounts.deliver(email, {"site", 3}, context: "order 1042", max_mode: :sandbox)

    assert {:ok, [%ExMailAccounts.Delivery{status: "captured", context: "order 1042"} | _]} =
             ExMailAccounts.list_deliveries({"site", 3})

    # an owner with no account: no_account and a refused row; a scope that is no owner: no row
    assert {:error, :no_account} = ExMailAccounts.deliver(email, {"site", 999})

    assert {:ok, [%{status: "refused", reason: "no_account"}]} =
             ExMailAccounts.list_deliveries({"site", 999})

    before = TestRepo.aggregate(ExMailAccounts.Delivery, :count)
    assert {:error, :no_account} = ExMailAccounts.deliver(email, :nobody)
    assert TestRepo.aggregate(ExMailAccounts.Delivery, :count) == before

    # the custom resolver snippet
    defmodule MyApp.MailResolver do
      @behaviour ExMailAccounts.Resolver

      def resolve({:site, id}, opts),
        do: ExMailAccounts.Resolver.Default.resolve({"site", id}, opts)

      def resolve(scope, opts), do: ExMailAccounts.Resolver.Default.resolve(scope, opts)
    end

    assert {:ok, :captured} =
             ExMailAccounts.deliver(email, {:site, 3},
               resolver: MyApp.MailResolver,
               max_mode: :sandbox
             )

    # inactive is the only inoperable cause
    {:ok, off} = ExMailAccounts.update_account(account.id, %{is_active: false})
    assert ExMailAccounts.capability(off) == {:inoperable, :inactive}
    assert {:error, :inactive} = ExMailAccounts.deliver(email, {:account, off.id})

    {:ok, _} = ExMailAccounts.delete_account(account.id)
  end

  test "capability causes appear in the documented order" do
    owner = {"site", 4}
    settings = %{"host" => "smtp.example.com", "port" => 587, "username" => "u"}

    {:ok, a} =
      ExMailAccounts.create_account(owner, %{
        name: "a",
        email_address: "a@example.com",
        provider: "graph",
        settings: settings
      })

    assert ExMailAccounts.capability(a) == {:sandbox_capable, :provider_unsupported}

    {:ok, a} =
      ExMailAccounts.update_account(a.id, %{provider: "smtp", settings: %{"port" => nil}})

    assert ExMailAccounts.capability(a) == {:sandbox_capable, :incomplete_settings}
    {:ok, a} = ExMailAccounts.update_account(a.id, %{settings: settings})
    assert ExMailAccounts.capability(a) == {:sandbox_capable, :no_credential}
    {:ok, a} = ExMailAccounts.set_password(a.id, "pw")
    assert ExMailAccounts.capability(a) == {:sandbox_capable, :mode_sandbox}
    {:ok, a} = ExMailAccounts.update_account(a.id, %{send_mode: "real"})

    assert ExMailAccounts.capability(a, max_mode: :sandbox) ==
             {:sandbox_capable, :ceiling_sandbox}

    assert ExMailAccounts.capability("00000000-0000-0000-0000-000000000000") ==
             {:inoperable, :not_found}
  end

  test "Test a connection snippet" do
    server = TestSMTPServer.start(username: "info@example.com", password: "pw")
    on_exit(fn -> TestSMTPServer.stop(server) end)

    {:ok, account} =
      ExMailAccounts.create_account({"site", 5}, %{
        name: "local",
        email_address: "info@example.com",
        settings: %{
          "host" => "127.0.0.1",
          "port" => server.port,
          "ssl" => false,
          "tls" => "never",
          "username" => "info@example.com"
        }
      })

    {:ok, account} = ExMailAccounts.set_password(account.id, "pw")
    # connect_to is honoured in the test configuration only
    {:ok, account} = ExMailAccounts.test(account.id, connect_to: {"127.0.0.1", server.port})
    assert account.last_test_status == "ok"
  end

  test "Zoho example snippet" do
    {:ok, account} =
      ExMailAccounts.create_account({"site", 3}, %{
        name: "zoho",
        email_address: "info@example.com",
        display_name: "Example Shop",
        is_default: true,
        send_mode: "real",
        settings: %{
          "host" => "smtp.zoho.com",
          "port" => 465,
          "ssl" => true,
          "username" => "info@example.com"
        }
      })

    {:ok, account} = ExMailAccounts.set_password(account.id, "the-app-specific-password")
    assert ExMailAccounts.capability(account) == {:real_capable, nil}

    # the 587 variant
    {:ok, account} =
      ExMailAccounts.update_account(account.id, %{
        settings: %{
          "host" => "smtp.zoho.com",
          "port" => 587,
          "ssl" => false,
          "tls" => "always",
          "username" => "info@example.com"
        }
      })

    assert {:ok, opts} = ExMailAccounts.SMTP.adapter_options(account, "pw")
    assert opts[:tls] == :always and opts[:ssl] == false and opts[:port] == 587
  end
end
