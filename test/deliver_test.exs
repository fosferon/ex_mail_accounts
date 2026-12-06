defmodule ExMailAccounts.DeliverTest do
  use ExMailAccounts.DataCase, async: false

  import ExUnit.CaptureLog
  import Swoosh.Email

  alias ExMailAccounts.{Delivery, TestSMTPServer}

  @owner {"site", 7}
  @user "mailer@example.com"
  @secret "Pw-5be0a2c4-deliver-secret"
  @bad_keys [key_provider: {ExMailAccounts.TestKeys, current: "k1", key: "", unavailable: true}]
  @real [max_mode: :real]

  setup do
    server = TestSMTPServer.start(username: @user, password: @secret)
    on_exit(fn -> TestSMTPServer.stop(server) end)
    %{server: server}
  end

  defp account!(server, attrs \\ %{}, password \\ @secret) do
    base = %{
      name: "main",
      email_address: "noreply@shop.example",
      is_default: true,
      settings: %{
        "host" => "127.0.0.1",
        "port" => server.port,
        "ssl" => false,
        "tls" => "never",
        "username" => @user
      }
    }

    {:ok, acc} = ExMailAccounts.create_account(@owner, Map.merge(base, attrs))
    {:ok, acc} = ExMailAccounts.set_password(acc.id, password)
    acc
  end

  defp message do
    new()
    |> from({"Caller Name", "spoof@attacker.example"})
    |> to([{"Ann", "ann@example.org"}, "bob@example.org"])
    |> cc({"Cy", "cy@example.org"})
    |> bcc("dee@example.org")
    |> reply_to({"Visitor", "visitor@example.net"})
    |> subject("Hello")
    |> text_body("plain body")
    |> html_body("<p>html body</p>")
  end

  defp rows, do: TestRepo.all(Delivery)

  defp hdr(data, name) do
    unfolded = String.replace(data, ~r/\r\n[ \t]+/, " ")

    for [_, value] <- Regex.scan(~r/^#{name}: ([^\r\n]*)\r?$/mi, unfolded), do: value
  end

  defp head(data), do: data |> String.split("\r\n\r\n", parts: 2) |> hd()

  defp from_mailboxes(data) do
    [from] = hdr(head(data), "From")
    {:ok, list} = :smtp_util.parse_rfc5322_addresses(from)
    list
  end

  describe "sandbox" do
    test "captures the full message into the log and sends nothing", %{server: server} do
      acc = account!(server)

      assert {:ok, :captured} =
               ExMailAccounts.deliver(message(), @owner, context: "form:contact")

      assert TestSMTPServer.messages(server) == []
      assert [row] = rows()
      assert row.status == "captured"
      assert row.mode == "sandbox"
      assert row.account_id == acc.id
      assert {row.owner_type, row.owner_id} == {"site", "7"}
      assert row.context == "form:contact"
      assert row.to == ["ann@example.org", "bob@example.org"]
      assert row.cc == ["cy@example.org"]
      assert row.bcc == ["dee@example.org"]
      assert row.reply_to == "visitor@example.net"
      assert row.subject == "Hello"
      assert row.text_body == "plain body"
      assert row.html_body == "<p>html body</p>"
      assert row.recipient_count == 4
      assert row.reason == nil
    end

    test "ceiling sandbox caps an account switched to real (Review Focus 2)", %{server: server} do
      acc = account!(server, %{send_mode: "real"})

      assert {:sandbox_capable, :ceiling_sandbox} =
               ExMailAccounts.capability(acc, max_mode: :sandbox)

      assert {:ok, :captured} = ExMailAccounts.deliver(message(), @owner, max_mode: :sandbox)
      assert TestSMTPServer.messages(server) == []
      assert Enum.map(rows(), & &1.status) == ["captured"]
    end

    test "opts cannot raise a sandbox app ceiling to real", %{server: server} do
      account!(server, %{send_mode: "real"})
      Application.put_env(:ex_mail_accounts, :max_mode, :sandbox)
      on_exit(fn -> Application.put_env(:ex_mail_accounts, :max_mode, :real) end)

      assert {:ok, :captured} = ExMailAccounts.deliver(message(), @owner, max_mode: :real)
      assert TestSMTPServer.messages(server) == []
      assert [%{status: "captured", mode: "sandbox"}] = rows()
    end
  end

  describe "real" do
    test "reaches the server with From forced and Reply-To kept; the row has no content",
         %{server: server} do
      acc = account!(server, %{send_mode: "real", display_name: "Shop"})

      assert {:ok, :sent} = ExMailAccounts.deliver(message(), @owner, @real)

      assert [{envelope_from, rcpts, data}] = TestSMTPServer.messages(server)
      assert envelope_from == "noreply@shop.example"

      assert Enum.sort(rcpts) ==
               Enum.sort(~w(ann@example.org bob@example.org cy@example.org dee@example.org))

      assert [{~c"Shop", ~c"noreply@shop.example"}] = from_mailboxes(data)
      refute data =~ "spoof@attacker.example"
      assert [reply_to] = hdr(head(data), "Reply-To")
      assert reply_to =~ "visitor@example.net"
      assert hdr(head(data), "Bcc") == []

      assert [row] = rows()
      assert row.status == "sent" and row.mode == "real" and row.account_id == acc.id
      assert row.subject == "Hello"
      assert row.recipient_count == 4
      assert row.to == nil and row.cc == nil and row.bcc == nil and row.reply_to == nil
      assert row.text_body == nil and row.html_body == nil
    end

    test "the caller's display name is used when the account has none", %{server: server} do
      account!(server, %{send_mode: "real"})
      assert {:ok, :sent} = ExMailAccounts.deliver(message(), @owner, @real)
      [{_, _, data}] = TestSMTPServer.messages(server)
      assert [{~c"Caller Name", ~c"noreply@shop.example"}] = from_mailboxes(data)
    end

    test "no name at all gives the bare address", %{server: server} do
      account!(server, %{send_mode: "real"})
      email = %{message() | from: nil}
      assert {:ok, :sent} = ExMailAccounts.deliver(email, @owner, @real)
      [{_, _, data}] = TestSMTPServer.messages(server)
      assert [from] = hdr(head(data), "From")
      assert String.trim(from) == "noreply@shop.example"
    end

    test "a hostile display name still yields exactly one mailbox with our address",
         %{server: server} do
      account!(server, %{send_mode: "real"})

      for name <- [
            ~s(Ελένη "x", <evil@bad.example>),
            ~s(Evil", <evil@bad.example>, "x),
            "Line\r\nBcc: victim@example.com"
          ] do
        email = from(message(), {name, "spoof@attacker.example"})
        assert {:ok, :sent} = ExMailAccounts.deliver(email, @owner, @real)
      end

      messages = TestSMTPServer.messages(server)
      assert length(messages) == 3

      for {from, rcpts, data} <- messages do
        assert from == "noreply@shop.example"
        refute "victim@example.com" in rcpts
        assert [{_name, ~c"noreply@shop.example"}] = from_mailboxes(data)
        assert hdr(head(data), "Bcc") == []
      end
    end

    test "CR/LF in the subject cannot inject a header", %{server: server} do
      account!(server, %{send_mode: "real"})
      email = subject(message(), "Hi\r\nBcc: victim@example.com\r\n\tX-Evil: 1")

      assert {:ok, :sent} = ExMailAccounts.deliver(email, @owner, @real)
      [{_, rcpts, data}] = TestSMTPServer.messages(server)
      refute "victim@example.com" in rcpts
      assert hdr(head(data), "Bcc") == []
      assert hdr(head(data), "X-Evil") == []
      assert [_one_subject] = hdr(head(data), "Subject")
      assert [row] = rows()
      assert row.subject == "Hi Bcc: victim@example.com X-Evil: 1"
    end

    test "caller headers cannot set Sender, From or recipients", %{server: server} do
      account!(server, %{send_mode: "real"})

      email =
        message()
        |> header("Sender", "spoof@attacker.example")
        |> header("bcc", "victim@example.com")
        |> header("X-Ok", "kept\r\nX-Evil: 1")

      assert {:ok, :sent} = ExMailAccounts.deliver(email, @owner, @real)
      [{envelope_from, _, data}] = TestSMTPServer.messages(server)
      assert envelope_from == "noreply@shop.example"
      refute data =~ "spoof@attacker.example"
      refute data =~ "victim@example.com"
      assert hdr(head(data), "X-Ok") == ["kept X-Evil: 1"]
      assert hdr(head(data), "X-Evil") == []
    end

    test "caller headers: only the allowlist survives", %{server: server} do
      account!(server, %{send_mode: "real"})

      kept = [
        {"X-Campaign", "c1"},
        {"x-original-to", "kept-too"},
        {"List-Unsubscribe", "<mailto:u@example.org>"},
        {"List-Id", "news.example.org"},
        {"In-Reply-To", "<a1@example.org>"},
        {"References", "<a0@example.org> <a1@example.org>"},
        {"Auto-Submitted", "auto-generated"},
        {"Precedence", "bulk"}
      ]

      dropped = [
        {"Resent-From", "resent@attacker.example"},
        {"Content-ID", "<cid1@attacker.example>"},
        {"Disposition-Notification-To", "dnt@attacker.example"},
        {"Return-Path", "rp@attacker.example"},
        {"Organization", "Evil Corp"},
        {"Date", "Mon, 1 Jan 2001 00:00:00 +0000"}
      ]

      email = Enum.reduce(kept ++ dropped, message(), fn {k, v}, e -> header(e, k, v) end)
      assert {:ok, :sent} = ExMailAccounts.deliver(email, @owner, @real)
      [{_, _, data}] = TestSMTPServer.messages(server)
      h = head(data)

      for {k, v} <- kept, do: assert(hdr(h, k) == [v], k)
      for {k, _} <- dropped, k != "Date", do: assert(hdr(h, k) == [], k)
      refute data =~ "attacker.example"
      refute data =~ "Evil Corp"
      refute data =~ "2001"
    end

    test "Message-ID is ours unless the caller supplied a well-formed one", %{server: server} do
      account!(server, %{send_mode: "real"})

      emails = [
        message(),
        header(message(), "message-id", "<caller.1@example.org>"),
        header(message(), "Message-ID", "not an id\r\nBcc: v@example.com")
      ]

      for e <- emails, do: assert({:ok, :sent} = ExMailAccounts.deliver(e, @owner, @real))
      [d1, d2, d3] = Enum.map(TestSMTPServer.messages(server), fn {_, _, d} -> head(d) end)

      ours = ~r/\A<[0-9a-f]{32}@shop\.example>\z/
      assert [id1] = hdr(d1, "Message-ID")
      assert id1 =~ ours
      assert hdr(d2, "Message-ID") == ["<caller.1@example.org>"]
      assert [id3] = hdr(d3, "Message-ID")
      assert id3 =~ ours
      assert id1 != id3
    end

    test "wrong password: delivery_failed, a failed row, and the password nowhere (Review Focus 3)",
         %{server: server} do
      account!(server, %{send_mode: "real"}, "Wrong-" <> @secret)
      ref = make_ref()
      parent = self()

      :telemetry.attach_many(
        "deliver-test-#{inspect(ref)}",
        [
          [:ex_mail_accounts, :deliver, :start],
          [:ex_mail_accounts, :deliver, :stop],
          [:ex_mail_accounts, :deliver, :exception]
        ],
        fn event, measurements, meta, _ ->
          send(parent, {:telemetry, event, measurements, meta})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("deliver-test-#{inspect(ref)}") end)

      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      {result, log} =
        with_log([level: :debug], fn -> ExMailAccounts.deliver(message(), @owner, @real) end)

      assert result == {:error, :delivery_failed}
      assert TestSMTPServer.messages(server) == []
      assert [row] = rows()
      assert row.status == "failed"
      assert row.reason == "authentication failed"

      assert_receive {:telemetry, [:ex_mail_accounts, :deliver, :start], _, start_meta}
      assert_receive {:telemetry, [:ex_mail_accounts, :deliver, :stop], _, stop_meta}

      assert Map.drop(stop_meta, [:telemetry_span_context]) == %{
               account_id: row.account_id,
               owner_type: "site",
               mode: :real,
               status: :failed
             }

      wrong = "Wrong-" <> @secret

      haystack =
        log <>
          inspect([result, rows(), start_meta, stop_meta],
            limit: :infinity,
            printable_limit: :infinity
          )

      for needle <- [wrong, Base.encode64(wrong), Base.encode64("\0" <> @user <> "\0" <> wrong)] do
        refute haystack =~ needle
      end
    end
  end

  describe "capability decides the mode" do
    test "key unavailable on a real account captures, needing no key (Review Focus 4)",
         %{server: server} do
      acc = account!(server, %{send_mode: "real"})

      assert {:ok, :captured} = ExMailAccounts.deliver(message(), @owner, @real ++ @bad_keys)
      assert TestSMTPServer.messages(server) == []
      assert [%{status: "captured", mode: "sandbox", account_id: id}] = rows()
      assert id == acc.id
    end

    test "a failed last test captures instead of sending", %{server: server} do
      acc = account!(server, %{send_mode: "real"})
      {:ok, _} = ExMailAccounts.test(acc.id, connect_to: {"127.0.0.1", 1})

      assert {:sandbox_capable, :last_test_failed} =
               ExMailAccounts.capability(acc.id, @real)

      assert {:ok, :captured} = ExMailAccounts.deliver(message(), @owner, @real)
      assert TestSMTPServer.messages(server) == []
    end

    test "an account with no password, incomplete settings or graph still captures",
         %{server: server} do
      acc = account!(server, %{send_mode: "real"})
      {:ok, acc} = ExMailAccounts.clear_password(acc.id)
      assert {:ok, :captured} = ExMailAccounts.deliver(message(), acc, @real)

      {:ok, acc} = ExMailAccounts.update_account(acc.id, %{settings: %{"port" => nil}})
      assert {:ok, :captured} = ExMailAccounts.deliver(message(), acc, @real)

      {:ok, acc} = ExMailAccounts.update_account(acc.id, %{provider: "graph"})
      assert {:ok, :captured} = ExMailAccounts.deliver(message(), acc, @real)

      assert TestSMTPServer.messages(server) == []
      assert Enum.map(rows(), & &1.status) == ~w(captured captured captured)
    end
  end

  describe "refusals" do
    test "inactive: :inactive and a refused row", %{server: server} do
      acc = account!(server, %{is_active: false, send_mode: "real"})

      assert {:error, :inactive} =
               ExMailAccounts.deliver(message(), {:account, acc.id}, @real)

      assert TestSMTPServer.messages(server) == []
      assert [row] = rows()
      assert row.status == "refused" and row.reason == "inactive"
      assert row.account_id == acc.id
      assert row.to == nil and row.text_body == nil
    end

    test "no account: :no_account and a refused row without an account" do
      assert {:error, :no_account} = ExMailAccounts.deliver(message(), @owner)
      assert [row] = rows()
      assert row.status == "refused" and row.reason == "no_account"
      assert row.account_id == nil
      assert {row.owner_type, row.owner_id} == {"site", "7"}
    end

    test "an inactive default is not resolved by owner", %{server: server} do
      account!(server, %{is_active: false})
      assert {:error, :no_account} = ExMailAccounts.deliver(message(), @owner)
    end

    test "a non-Email message is :invalid and never raises", %{server: server} do
      acc = account!(server)

      for bad <- [nil, %{to: "x@example.org"}, "mail", {:email}] do
        assert {:error, :invalid} = ExMailAccounts.deliver(bad, @owner)
      end

      assert {:error, :invalid} = ExMailAccounts.deliver(:nope, {:account, acc.id})
      assert Enum.all?(rows(), &(&1.status == "refused" and &1.account_id == acc.id))
      assert length(rows()) == 5

      TestRepo.delete_all(Delivery)
      assert {:error, :invalid} = ExMailAccounts.deliver(:nope, {"site", "no-such-owner"})
      assert [%{account_id: nil, owner_id: "no-such-owner"}] = rows()

      TestRepo.delete_all(Delivery)
      assert {:error, :invalid} = ExMailAccounts.deliver(:nope, :garbage_scope)
      assert rows() == []
    end

    test "messages without a body or recipients, or with bad addresses, are :invalid",
         %{server: server} do
      account!(server)

      bad = [
        %{message() | text_body: nil, html_body: nil},
        %{message() | to: [], cc: [], bcc: []},
        %{message() | to: [{"x", "not an address"}]},
        %{message() | to: [{"x", "a@b.example\r\nRCPT TO:<v@example.com>"}]},
        %{message() | reply_to: {"x", 42}},
        %{message() | subject: 42},
        %{message() | text_body: 42}
      ]

      for email <- bad, do: assert({:error, :invalid} = ExMailAccounts.deliver(email, @owner))

      assert length(rows()) == length(bad)
      assert Enum.all?(rows(), &(&1.status == "refused"))
    end

    test "addresses use the account email allowlist, in both modes", %{server: server} do
      account!(server, %{send_mode: "real"})

      bad = [
        %{message() | to: [{"", "a,b@c.test"}]},
        %{message() | cc: [{"", "a,b@c.test"}]},
        %{message() | reply_to: {"", "a,b@c.test"}},
        %{message() | to: [{"", "user@localhost"}]},
        %{message() | to: [{"", "\"q\"@example.org"}]},
        %{message() | to: [{"", String.duplicate("a", 250) <> "@b.co"}]},
        %{message() | to: [{"", "a..b@x.com"}]},
        %{message() | cc: [{"", ".a@x.com"}]},
        %{message() | bcc: [{"", "a@-x.com"}]},
        %{message() | reply_to: {"", "a@x-.com"}}
      ]

      for opts <- [@real, [max_mode: :sandbox]], email <- bad do
        assert {:error, :invalid} = ExMailAccounts.deliver(email, @owner, opts)
      end

      assert TestSMTPServer.messages(server) == []
      assert Enum.all?(rows(), &(&1.status == "refused"))
    end

    test "Reply-To with two or more entries is :invalid in both modes, with a refused row",
         %{server: server} do
      acc = account!(server, %{send_mode: "real"})
      two = [{"A", "a@example.org"}, "b@example.org"]
      three = ["a@example.org", "b@example.org", "c@example.org"]

      for opts <- [@real, [max_mode: :sandbox]], list <- [two, three] do
        assert {:error, :invalid} =
                 ExMailAccounts.deliver(%{message() | reply_to: list}, @owner, opts)
      end

      assert TestSMTPServer.messages(server) == []
      assert length(rows()) == 4

      assert Enum.all?(
               rows(),
               &(&1.status == "refused" and &1.account_id == acc.id and &1.reply_to == nil)
             )

      # one entry in a list is still accepted
      assert {:ok, :captured} =
               ExMailAccounts.deliver(%{message() | reply_to: ["a@example.org"]}, @owner,
                 max_mode: :sandbox
               )
    end

    test "bad opts are :invalid without a row" do
      assert {:error, :invalid} = ExMailAccounts.deliver(message(), @owner, :bad)
      assert {:error, :invalid} = ExMailAccounts.deliver(message(), @owner, [:bad])
      assert {:error, :invalid} = ExMailAccounts.deliver(message(), @owner, repo: NotARepo)
      assert rows() == []
    end
  end

  describe "resolver" do
    defmodule RaisingResolver do
      @behaviour ExMailAccounts.Resolver
      def resolve(_, _), do: raise("boom with secrets")
    end

    defmodule GarbageResolver do
      @behaviour ExMailAccounts.Resolver
      def resolve(_, _), do: {:ok, :not_an_account}
    end

    defmodule FixedResolver do
      @behaviour ExMailAccounts.Resolver
      def resolve({:form, id}, opts), do: ExMailAccounts.get_account(id, opts)
    end

    test "raising or garbage resolvers give :no_account", %{server: server} do
      account!(server)

      for r <- [RaisingResolver, GarbageResolver, NoSuchModule, "nope"] do
        assert {:error, :no_account} = ExMailAccounts.deliver(message(), @owner, resolver: r)
      end
    end

    test "a host resolver chosen per call or by config", %{server: server} do
      acc = account!(server)

      assert {:ok, :captured} =
               ExMailAccounts.deliver(message(), {:form, acc.id}, resolver: FixedResolver)

      Application.put_env(:ex_mail_accounts, :resolver, FixedResolver)
      on_exit(fn -> Application.delete_env(:ex_mail_accounts, :resolver) end)
      assert {:ok, :captured} = ExMailAccounts.deliver(message(), {:form, acc.id})
      assert [%{account_id: id}, %{account_id: id}] = rows()
      assert id == acc.id
    end
  end

  describe "cleaning" do
    alias ExMailAccounts.Deliver

    test "display names lose control characters and are capped at 128" do
      assert Deliver.clean_name("Ann\r\nBcc: x\u2028y\0") == "AnnBcc: xy"
      assert Deliver.clean_name(String.duplicate("Ω", 200)) == String.duplicate("Ω", 128)
      assert Deliver.clean_name("  \t ") == nil
      assert Deliver.clean_name(<<0xFF>>) == nil
      assert Deliver.clean_name(:atom) == nil
    end

    test "subjects fold line-break and tab runs into one space" do
      assert Deliver.flatten("a\r\n\r\n\tb\u2028c\0d") == "a b cd"
    end
  end

  describe "delivery log" do
    test "a failed row write never fails the send", %{server: server} do
      account!(server)
      # Postgres text cannot hold NUL, so the capture row insert fails.
      email = text_body(message(), "nul\0byte")

      log =
        capture_log(fn ->
          assert {:ok, :captured} = ExMailAccounts.deliver(email, @owner)
        end)

      assert log =~ "could not be recorded"
      refute log =~ "nul"
      assert rows() == []
    end

    test "list_deliveries: newest first, limited, never raises", %{server: server} do
      account!(server)

      for i <- 1..3 do
        {:ok, :captured} = ExMailAccounts.deliver(subject(message(), "n#{i}"), @owner)
      end

      subjects = fn opts ->
        {:ok, list} = ExMailAccounts.list_deliveries(@owner, opts)
        Enum.map(list, & &1.subject)
      end

      assert subjects.([]) == ~w(n3 n2 n1)
      assert subjects.(limit: 2) == ~w(n3 n2)
      assert length(subjects.(limit: 10_000)) == 3
      assert length(subjects.(limit: -1)) == 3
      assert ExMailAccounts.list_deliveries({"site", "other"}) == {:ok, []}
      assert ExMailAccounts.list_deliveries(:bad) == {:error, :invalid}
      assert ExMailAccounts.list_deliveries(@owner, :bad) == {:error, :invalid}
      assert ExMailAccounts.list_deliveries(@owner, repo: NotARepo) == {:error, :invalid}
    end
  end
end
