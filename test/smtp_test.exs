defmodule ExMailAccounts.SMTPTest do
  use ExMailAccounts.DataCase, async: false

  import ExUnit.CaptureLog

  alias ExMailAccounts.{Account, Redact, SMTP, TestSMTPServer}

  @owner {"site", 42}
  @user "mailer@example.com"
  @secret "Pw-9f3c1d7e-not-in-logs"

  setup do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    server = TestSMTPServer.start(username: @user, password: @secret)
    on_exit(fn -> TestSMTPServer.stop(server) end)
    %{server: server}
  end

  # Every test body runs under capture_log at debug level; no line may hold the password.
  # The test SMTP server's own debug logging is silenced in TestSMTPServer.start/1
  # (:logger module level for gen_smtp_server_session), so what is captured here is the
  # client side: the library, Swoosh and gen_smtp_client.
  defp no_leak(fun) do
    {result, log} = with_log([level: :debug], fun)
    shown = inspect(result, limit: :infinity, printable_limit: :infinity)

    for needle <- [
          @secret,
          Base.encode64(@secret),
          Base.encode64("\0" <> @user <> "\0" <> @secret)
        ] do
      refute log =~ needle
      refute shown =~ needle
    end

    result
  end

  defp opts!(acc) do
    {:ok, opts} = SMTP.adapter_options(acc, @secret)
    opts
  end

  defp account!(settings, attrs \\ %{}) do
    base = %{name: "main", email_address: "noreply@example.com", settings: settings}
    {:ok, acc} = ExMailAccounts.create_account(@owner, Map.merge(base, attrs))
    {:ok, acc} = ExMailAccounts.set_password(acc.id, @secret)
    acc
  end

  # Holds a listener on a free port while the account is set up and closes it right before
  # the test dials. Another process could grab the port in between, so a run that does not
  # see "connection refused" is retried with a fresh port.
  defp refused_test(attempts) do
    {:ok, l} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(l)
    acc = account!(local(port), %{name: "refused-#{attempts}"})
    :ok = :gen_tcp.close(l)

    {us, {:ok, tested}} = :timer.tc(fn -> no_leak(fn -> ExMailAccounts.test(acc.id) end) end)

    if tested.last_error != "connection refused" and attempts > 1,
      do: refused_test(attempts - 1),
      else: {us, tested}
  end

  defp local(port, extra \\ %{}) do
    Map.merge(
      %{
        "host" => "127.0.0.1",
        "port" => port,
        "ssl" => false,
        "tls" => "never",
        "username" => @user
      },
      extra
    )
  end

  describe "test/2" do
    test "a session that authenticates records ok", %{server: server} do
      acc = account!(local(server.port))

      assert {:ok, %Account{} = tested} = no_leak(fn -> ExMailAccounts.test(acc.id) end)
      assert tested.last_test_status == "ok"
      assert tested.last_error == nil
      assert %DateTime{} = tested.last_test_at
      assert TestSMTPServer.messages(server) == []

      assert {:ok, reloaded} = ExMailAccounts.get_account(acc.id)
      assert reloaded.last_test_status == "ok"
    end

    test "a wrong password records failed with an authentication reason", %{server: server} do
      acc = account!(local(server.port))
      Agent.update(server.agent, &%{&1 | password: "something-else"})

      assert {:ok, tested} = no_leak(fn -> ExMailAccounts.test(acc.id) end)
      assert tested.last_test_status == "failed"
      assert tested.last_error =~ "authentication"
      refute tested.last_error =~ @secret
    end

    test "a server that rejects AUTH records failed", %{server: server} do
      Agent.update(server.agent, &%{&1 | mode: :reject_auth})
      acc = account!(local(server.port))

      assert {:ok, tested} = no_leak(fn -> ExMailAccounts.test(acc.id) end)
      assert tested.last_test_status == "failed"
      assert tested.last_error == "authentication failed"
    end

    test "nothing listening fails quickly with connection refused" do
      assert {us, tested} = refused_test(5)
      assert tested.last_test_status == "failed"
      assert tested.last_error == "connection refused"
      assert us < 5_000_000
    end

    test "Review Focus 1: a silent server on 465 without SSL names the mismatch within the bound" do
      silent = TestSMTPServer.start_silent()
      on_exit(fn -> TestSMTPServer.stop_silent(silent) end)
      acc = account!(local(465))

      {us, {:ok, tested}} =
        :timer.tc(fn ->
          no_leak(fn ->
            ExMailAccounts.test(acc.id,
              connect_to: {"127.0.0.1", silent.port},
              probe_timeout: 300
            )
          end)
        end)

      assert tested.last_test_status == "failed"
      assert tested.last_error =~ ~r/port 465/i
      assert tested.last_error =~ "SSL"
      assert us < 3_000_000
    end

    test "a silent server on another port gets the general silence message" do
      silent = TestSMTPServer.start_silent()
      on_exit(fn -> TestSMTPServer.stop_silent(silent) end)
      acc = account!(local(silent.port))

      assert {:ok, tested} = no_leak(fn -> ExMailAccounts.test(acc.id, probe_timeout: 300) end)
      assert tested.last_test_status == "failed"
      assert tested.last_error =~ "never answered"
      refute tested.last_error =~ "465"
    end

    test "a blank host records failed without dialling" do
      acc = account!(%{"port" => 587, "username" => @user})
      assert {:ok, tested} = no_leak(fn -> ExMailAccounts.test(acc.id) end)
      assert tested.last_test_status == "failed"
      assert tested.last_error =~ "No server address"
    end

    test "a missing port records failed without dialling" do
      acc = account!(%{"host" => "127.0.0.1", "username" => @user})
      assert {:ok, tested} = no_leak(fn -> ExMailAccounts.test(acc.id) end)
      assert tested.last_test_status == "failed"
      assert tested.last_error =~ "port"
    end

    test "no credential: {:error, :no_credential} and failed is recorded", %{server: server} do
      {:ok, acc} =
        ExMailAccounts.create_account(@owner, %{
          name: "nocred",
          email_address: "a@example.com",
          settings: local(server.port)
        })

      assert {:error, :no_credential} = ExMailAccounts.test(acc.id)
      {:ok, reloaded} = ExMailAccounts.get_account(acc.id)
      assert reloaded.last_test_status == "failed"
      assert reloaded.last_error == "no credential"
    end

    test "key unavailable: {:error, :key_unavailable} and failed is recorded", %{server: server} do
      acc = account!(local(server.port))
      bad = [key_provider: {ExMailAccounts.TestKeys, current: "k1", key: "", unavailable: true}]

      assert {:error, :key_unavailable} = no_leak(fn -> ExMailAccounts.test(acc.id, bad) end)
      {:ok, reloaded} = ExMailAccounts.get_account(acc.id)
      assert reloaded.last_test_status == "failed"
      assert reloaded.last_error == "key unavailable"
    end

    test "bad input and unknown ids" do
      assert {:error, :invalid} = ExMailAccounts.test(Ecto.UUID.generate(), :nope)
      assert {:error, :not_found} = ExMailAccounts.test(Ecto.UUID.generate())
      assert {:error, :not_found} = ExMailAccounts.test("not-a-uuid")
      assert {:error, :not_found} = ExMailAccounts.test(nil)
    end
  end

  describe "bounded runner" do
    test "a raise, an exit or a kill in the work never reaches the caller" do
      assert {:error, :crashed} =
               no_leak(fn -> SMTP.run_bounded(fn -> raise @secret end, 1_000) end)

      assert {:error, :crashed} =
               no_leak(fn -> SMTP.run_bounded(fn -> exit(@secret) end, 1_000) end)

      assert {:error, :crashed} =
               no_leak(fn -> SMTP.run_bounded(fn -> throw(@secret) end, 1_000) end)

      assert {:error, :crashed} =
               no_leak(fn -> SMTP.run_bounded(fn -> Process.exit(self(), :kill) end, 1_000) end)

      assert :timeout =
               no_leak(fn -> SMTP.run_bounded(fn -> Process.sleep(:infinity) end, 50) end)

      assert {:ok, 1} = SMTP.run_bounded(fn -> 1 end, 1_000)
      assert Process.alive?(self())
      refute_received {:EXIT, _, _}
    end
  end

  describe "deliver/2" do
    test "sends through the local server", %{server: server} do
      acc = account!(local(server.port))

      email =
        Swoosh.Email.new(
          from: {"Ida", "noreply@example.com"},
          to: "someone@example.org",
          subject: "Hi",
          text_body: "Hello"
        )

      assert :ok = no_leak(fn -> SMTP.deliver(email, opts!(acc)) end)

      assert [{"noreply@example.com", ["someone@example.org"], data}] =
               TestSMTPServer.messages(server)

      assert data =~ "Subject: Hi"
    end

    test "refuses to send unless the app env ceiling is :real", %{server: server} do
      acc = account!(local(server.port))
      email = Swoosh.Email.new(to: "x@example.org", subject: "s", text_body: "b")
      old = Application.get_env(:ex_mail_accounts, :max_mode)

      try do
        for ceiling <- [:sandbox, "real", nil] do
          if ceiling,
            do: Application.put_env(:ex_mail_accounts, :max_mode, ceiling),
            else: Application.delete_env(:ex_mail_accounts, :max_mode)

          assert {:error, "sending is disabled on this host"} =
                   SMTP.deliver(email, opts!(acc))
        end
      after
        Application.put_env(:ex_mail_accounts, :max_mode, old)
      end

      assert TestSMTPServer.messages(server) == []
    end

    test "a rejected login is a redacted error", %{server: server} do
      Agent.update(server.agent, &%{&1 | mode: :reject_auth})
      acc = account!(local(server.port))

      email =
        Swoosh.Email.new(
          from: "noreply@example.com",
          to: "x@example.org",
          subject: "s",
          text_body: "b"
        )

      assert {:error, "authentication failed"} =
               no_leak(fn -> SMTP.deliver(email, opts!(acc)) end)
    end

    test "a silent server is cut off at the bound" do
      silent = TestSMTPServer.start_silent()
      on_exit(fn -> TestSMTPServer.stop_silent(silent) end)
      acc = account!(local(silent.port))

      email =
        Swoosh.Email.new(
          from: "noreply@example.com",
          to: "x@example.org",
          subject: "s",
          text_body: "b"
        )

      assert {:error, text} = no_leak(fn -> SMTP.deliver(email, opts!(acc), 300) end)
      assert text == "timeout (the message may have been sent)"
    end
  end

  describe "timeout messages" do
    test "465/993 without SSL name the mismatch; SSL names the bound in whole seconds" do
      assert SMTP.timeout_message(465, false, 15_000) =~ ~r/port 465/i
      assert SMTP.timeout_message(993, false, 15_000) =~ ~r/port 993/i

      assert SMTP.timeout_message(465, true, 15_000) ==
               "the server did not finish the session within 15 seconds"

      assert SMTP.timeout_message(465, true, 300) ==
               "the server did not finish the session within 1 seconds"

      assert SMTP.timeout_message(2525, false, 15_000) =~ "never answered"
    end
  end

  describe "update_account/3 and the stored password" do
    test "changing host clears the credential and the last test", %{server: server} do
      acc = account!(local(server.port))
      {:ok, acc} = ExMailAccounts.test(acc.id)
      assert acc.last_test_status == "ok"
      ref = acc.credential_ref

      settings = Map.put(acc.settings, "host", "smtp.other.example")
      assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{settings: settings})
      assert up.credential_ref == nil
      assert up.last_test_at == nil
      assert up.last_test_status == nil
      assert up.last_error == nil
      assert {:error, :not_found} = SecretKeeper.describe(ref, repo: TestRepo)
      assert {:error, :no_credential} = ExMailAccounts.fetch_password(up)
    end

    test "removing host clears the credential", %{server: server} do
      acc = account!(local(server.port))
      assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{settings: %{"host" => nil}})
      assert up.credential_ref == nil
    end

    test "settings merge: absent keys keep their value, a nil key is removed",
         %{server: server} do
      acc = account!(local(server.port))
      {:ok, acc} = ExMailAccounts.test(acc.id)
      ref = acc.credential_ref

      assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{settings: %{"port" => 2626}})
      assert up.settings == Map.put(acc.settings, "port", 2626)
      assert up.credential_ref == ref
      assert up.last_test_status == nil

      assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{settings: %{tls: nil}})
      assert up.settings == acc.settings |> Map.put("port", 2626) |> Map.delete("tls")
      assert up.credential_ref == ref

      assert {:ok, same} = ExMailAccounts.update_account(acc.id, %{settings: %{}})
      assert same.settings == up.settings
    end

    test "settings merge: host change detection uses the merged result", %{server: server} do
      acc = account!(local(server.port))
      ref = acc.credential_ref

      # host absent from the update: same server, credential kept
      assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{settings: %{"username" => "x"}})
      assert up.settings["host"] == "127.0.0.1"
      assert up.credential_ref == ref

      # host removed with nil: credential cleared
      assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{settings: %{"host" => nil}})
      refute Map.has_key?(up.settings, "host")
      assert up.credential_ref == nil
    end

    test "a host differing only in case keeps the credential (whitespace is rejected by the changeset)" do
      acc = account!(local(25, %{"host" => "smtp.example.com"}))
      ref = acc.credential_ref

      for host <- ["SMTP.Example.COM", "smtp.EXAMPLE.com"] do
        settings = Map.put(acc.settings, "host", host)
        assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{settings: settings})
        assert up.credential_ref == ref
      end
    end

    for {key, value} <- [
          {"port", 2626},
          {"username", "someone-else"},
          {"ssl", true},
          {"tls", "if_available"}
        ] do
      test "changing #{key} keeps the credential and resets the last test", %{server: server} do
        acc = account!(local(server.port))
        {:ok, acc} = ExMailAccounts.test(acc.id, connect_to: {"127.0.0.1", 1})
        assert acc.last_test_status == "failed"
        assert acc.last_error
        ref = acc.credential_ref

        settings = Map.put(acc.settings, unquote(key), unquote(Macro.escape(value)))
        assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{settings: settings})
        assert up.credential_ref == ref
        assert up.last_test_at == nil
        assert up.last_test_status == nil
        assert up.last_error == nil
        assert {:ok, @secret} = ExMailAccounts.fetch_password(up)
      end
    end

    test "removing port resets the last test", %{server: server} do
      acc = account!(local(server.port))
      {:ok, acc} = ExMailAccounts.test(acc.id)
      assert {:ok, up} = ExMailAccounts.update_account(acc.id, %{settings: %{"port" => nil}})
      assert up.credential_ref == acc.credential_ref
      assert up.last_test_at == nil and up.last_test_status == nil
    end

    test "unchanged connection settings and other fields keep the credential and the last test",
         %{server: server} do
      acc = account!(local(server.port))
      {:ok, acc} = ExMailAccounts.test(acc.id)
      ref = acc.credential_ref

      assert {:ok, up} =
               ExMailAccounts.update_account(acc.id, %{
                 settings: Map.new(acc.settings),
                 display_name: "Other",
                 name: "renamed",
                 send_mode: "real"
               })

      assert up.last_test_at == acc.last_test_at

      assert up.credential_ref == ref
      assert up.last_test_status == "ok"
      assert {:ok, @secret} = ExMailAccounts.fetch_password(up)
    end

    test "a failed update leaves the credential in place", %{server: server} do
      acc = account!(local(server.port))
      ref = acc.credential_ref

      assert {:error, :invalid} =
               ExMailAccounts.update_account(acc.id, %{
                 settings: Map.put(acc.settings, "host", "x"),
                 email_address: "not an address"
               })

      assert {:ok, reloaded} = ExMailAccounts.get_account(acc.id)
      assert reloaded.credential_ref == ref
      assert {:ok, _} = SecretKeeper.describe(ref, repo: TestRepo)
    end
  end

  describe "connect_to gate" do
    test "ignored unless :allow_connect_to is set; the configured host is dialled",
         %{server: server} do
      Application.put_env(:ex_mail_accounts, :allow_connect_to, false)
      on_exit(fn -> Application.put_env(:ex_mail_accounts, :allow_connect_to, true) end)

      silent = TestSMTPServer.start_silent()
      on_exit(fn -> TestSMTPServer.stop_silent(silent) end)
      acc = account!(local(server.port))

      assert {:ok, tested} =
               no_leak(fn ->
                 ExMailAccounts.test(acc.id,
                   connect_to: {"127.0.0.1", silent.port},
                   probe_timeout: 2_000
                 )
               end)

      assert tested.last_test_status == "ok"
    end
  end

  describe "TLS mismatch" do
    test "SSL against a STARTTLS port names the mismatch", %{server: server} do
      acc = account!(local(587, %{"ssl" => true}))

      assert {:ok, tested} =
               no_leak(fn ->
                 ExMailAccounts.test(acc.id,
                   connect_to: {"127.0.0.1", server.port},
                   probe_timeout: 3_000
                 )
               end)

      assert tested.last_test_status == "failed"

      assert tested.last_error ==
               "port 587 expects STARTTLS; turn SSL off for this port (or use 465 with SSL)"
    end
  end

  describe "adapter_options/2" do
    test "465 with ssl verifies the peer, in tls_options and sockopts" do
      acc = %Account{
        settings: %{
          "host" => " smtp.example.com ",
          "port" => 465,
          "ssl" => true,
          "username" => "u"
        }
      }

      {:ok, opts} = SMTP.adapter_options(acc, @secret)
      refute Keyword.has_key?(opts, :trace_fun)
      assert opts[:relay] == "smtp.example.com"
      assert opts[:port] == 465
      assert opts[:ssl] == true
      assert opts[:tls] == :never
      assert opts[:auth] == :always
      # no retry: a retry after DATA could send the message twice
      assert opts[:retries] == 0
      assert opts[:no_mx_lookups] == true
      assert opts[:username] == "u"
      assert opts[:password] == @secret

      for key <- [:tls_options, :sockopts] do
        tls = Keyword.fetch!(opts, key)
        assert tls[:verify] == :verify_peer
        assert tls[:server_name_indication] == ~c"smtp.example.com"
        assert tls[:depth] == 99
        assert is_list(tls[:cacerts]) and tls[:cacerts] != []
      end
    end

    test "587 with tls always verifies the peer for STARTTLS, no sockopts" do
      acc = %Account{
        settings: %{
          "host" => "smtp.example.com",
          "port" => 587,
          "ssl" => false,
          "tls" => "always",
          "username" => "u"
        }
      }

      {:ok, opts} = SMTP.adapter_options(acc, @secret)
      refute Keyword.has_key?(opts, :trace_fun)
      assert opts[:ssl] == false
      assert opts[:tls] == :always
      assert opts[:tls_options][:verify] == :verify_peer
      assert opts[:tls_options][:server_name_indication] == ~c"smtp.example.com"
      assert opts[:tls_options][:depth] == 99
      refute Keyword.has_key?(opts, :sockopts)
    end

    test "tls defaults to always when unset" do
      acc = %Account{settings: %{"host" => "h", "port" => 587, "username" => "u"}}
      assert elem(SMTP.adapter_options(acc, "x"), 1)[:tls] == :always
      assert elem(SMTP.adapter_options(acc, "x"), 1)[:ssl] == false
    end

    test "no plain-text AUTH to a remote host: tls never/if_available become always" do
      for tls <- ["never", "if_available"], host <- ["smtp.example.com", "10.0.0.5", "::2"] do
        acc = %Account{settings: %{"host" => host, "port" => 25, "tls" => tls, "username" => "u"}}
        assert {:ok, opts} = SMTP.adapter_options(acc, "x")
        assert opts[:tls] == :always, "#{host} #{tls}"
      end
    end

    test "loopback keeps the stored tls" do
      for tls <- ["never", "if_available"],
          host <- ["127.0.0.1", "127.1.2.3", "::1", "localhost", "LOCALHOST"] do
        acc = %Account{settings: %{"host" => host, "port" => 25, "tls" => tls, "username" => "u"}}
        assert {:ok, opts} = SMTP.adapter_options(acc, "x")
        assert opts[:tls] == String.to_atom(tls), "#{host} #{tls}"
      end
    end
  end

  describe "Redact.reason/1" do
    test "known gen_smtp shapes" do
      assert Redact.reason(
               {:error, :retries_exceeded, {:network_failure, ~c"h", {:error, :econnrefused}}}
             ) == "connection refused"

      assert Redact.reason({:retries_exceeded, {:network_failure, ~c"h", {:error, :nxdomain}}}) ==
               "host not found"

      assert Redact.reason({:no_more_hosts, {:permanent_failure, ~c"h", :auth_failed}}) ==
               "authentication failed"

      assert Redact.reason({:no_more_hosts, {:permanent_failure, ~c"h", "535 5.7.8 no\r\n"}}) ==
               "authentication failed"

      assert Redact.reason(:timeout) == "timeout"

      assert Redact.reason({:retries_exceeded, {:network_failure, ~c"h", {:error, :timeout}}}) ==
               "timeout"

      assert Redact.reason({:retries_exceeded, {:missing_requirement, ~c"h", :tls}}) =~ "TLS"

      assert Redact.reason({:retries_exceeded, {:missing_requirement, ~c"h", :auth}}) =~
               "authentication"

      assert Redact.reason({:retries_exceeded, {:unexpected_response, ~c"h", ["x"]}}) ==
               "unexpected server response"

      assert Redact.reason(:no_more_hosts) == "host not found"

      assert Redact.reason(
               {:retries_exceeded,
                {:network_failure, ~c"h", {:error, {:tls_alert, {:unexpected_message, ~c"x"}}}}}
             ) == "TLS negotiation failed"

      assert Redact.reason({:tls_alert, :x}, port: 25, ssl: true) =~ "port 25 expects STARTTLS"
      assert Redact.reason({:tls_alert, :x}, port: 465, ssl: true) == "TLS negotiation failed"
      assert Redact.reason({:tls_alert, :x}, port: 587, ssl: false) == "TLS negotiation failed"
      assert Redact.reason({:error, :nxdomain}) == "host not found"
    end

    test "unknown terms never leak" do
      for term <- [
            {:weird, @secret},
            @secret,
            %{password: @secret},
            [password: @secret],
            {:no_more_hosts, {:permanent_failure, ~c"h", "550 " <> @secret}},
            %RuntimeError{message: @secret}
          ] do
        text = Redact.reason(term)
        assert is_binary(text)
        refute text =~ @secret
      end

      assert Redact.reason({:weird, :thing}) == "delivery failed"
    end
  end
end
