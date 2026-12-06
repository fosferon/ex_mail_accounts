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
  defp no_leak(fun) do
    {result, log} = with_log([level: :debug], fun)
    refute log =~ @secret
    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ @secret
    result
  end

  defp account!(settings, attrs \\ %{}) do
    base = %{name: "main", email_address: "noreply@example.com", settings: settings}
    {:ok, acc} = ExMailAccounts.create_account(@owner, Map.merge(base, attrs))
    {:ok, acc} = ExMailAccounts.set_password(acc.id, @secret)
    acc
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
      {:ok, l} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(l)
      :gen_tcp.close(l)
      acc = account!(local(port))

      {us, {:ok, tested}} = :timer.tc(fn -> no_leak(fn -> ExMailAccounts.test(acc.id) end) end)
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

      assert :ok = no_leak(fn -> SMTP.deliver(email, SMTP.adapter_options(acc, @secret)) end)

      assert [{"noreply@example.com", ["someone@example.org"], data}] =
               TestSMTPServer.messages(server)

      assert data =~ "Subject: Hi"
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
               no_leak(fn -> SMTP.deliver(email, SMTP.adapter_options(acc, @secret)) end)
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

      assert {:error, "timeout"} =
               no_leak(fn -> SMTP.deliver(email, SMTP.adapter_options(acc, @secret), 300) end)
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

      opts = SMTP.adapter_options(acc, @secret)
      assert opts[:relay] == "smtp.example.com"
      assert opts[:port] == 465
      assert opts[:ssl] == true
      assert opts[:tls] == :never
      assert opts[:auth] == :always
      assert opts[:retries] == 1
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

      opts = SMTP.adapter_options(acc, @secret)
      assert opts[:ssl] == false
      assert opts[:tls] == :always
      assert opts[:tls_options][:verify] == :verify_peer
      assert opts[:tls_options][:server_name_indication] == ~c"smtp.example.com"
      assert opts[:tls_options][:depth] == 99
      refute Keyword.has_key?(opts, :sockopts)
    end

    test "tls defaults to always when unset" do
      acc = %Account{settings: %{"host" => "h", "port" => 587, "username" => "u"}}
      assert SMTP.adapter_options(acc, "x")[:tls] == :always
      assert SMTP.adapter_options(acc, "x")[:ssl] == false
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
