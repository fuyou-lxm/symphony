defmodule SymphonyT3.PlanTest do
  use ExUnit.Case, async: true

  alias SymphonyT3.Config
  alias SymphonyT3.Plan

  defp build_config(max_concurrent \\ 2, overrides \\ %{}) do
    base = %{
      "repository" => "Acme/PowerAgent",
      "project_id" => "PVT_1",
      "max_concurrent_agents" => max_concurrent,
      "states" => %{
        "dispatch" => ["Todo"],
        "in_progress" => ["In Progress"],
        "resume" => ["Rework"],
        "hold" => ["In Review", "Test"],
        "terminal" => ["Done"]
      }
    }

    {:ok, config} = Config.from_workflow(%{"t3" => Map.merge(base, overrides)})
    config
  end

  defp issue(number, state, opts \\ []) do
    %{
      id: "I_#{number}",
      number: number,
      ref: "Acme/PowerAgent##{number}",
      identifier: "Acme/PowerAgent##{number}",
      title: Keyword.get(opts, :title, "Issue #{number}"),
      description: "Body #{number}",
      url: "https://github.com/Acme/PowerAgent/issues/#{number}",
      state: state,
      status_updated_at: Keyword.get(opts, :status_updated_at),
      status_transition: Keyword.get(opts, :status_transition),
      issue_state: Keyword.get(opts, :issue_state, "OPEN"),
      state_reason: nil,
      assignees: Keyword.get(opts, :assignees, []),
      labels: Keyword.get(opts, :labels, []),
      blocked_by: Keyword.get(opts, :blocked_by, []),
      project_item_id: "PVTI_#{number}",
      created_at: "2026-12-09T00:00:00Z",
      updated_at: Keyword.get(opts, :updated_at, "2026-12-09T01:00:00Z")
    }
  end

  defp native_binding(repo, number) do
    %{
      "tracker" => "github",
      "host" => "github.com",
      "scope" => repo,
      "key" => "#{number}",
      "url" => "https://github.com/#{repo}/issues/#{number}"
    }
  end

  test "unlinked renamed managed runs with explicit ref isolate into binding_conflict while unattributed ones fail fast" do
    config = build_config()

    for title <- ["K-81 · Task", "[Acme/PowerAgent#81] Task", nil] do
      run = %{
        "threadId" => "unlinked",
        "status" => "idle",
        "managed" => true,
        "issue_ref" => "Acme/PowerAgent#81",
        "issues" => [],
        "title" => title
      }

      assert {:ok,
              [
                %{
                  thread_id: "unlinked",
                  issue_ref: "Acme/PowerAgent#81",
                  managed: true,
                  conflict: :missing_primary_link
                } = thread
              ]} =
               Plan.parse_threads([run], config)

      result = Plan.compute([issue(81, "Todo"), issue(82, "Todo")], [thread], config)

      assert [
               %{action: "report", issue_ref: "Acme/PowerAgent#81", thread_id: "unlinked", reason: "binding_conflict"},
               %{action: "dispatch", issue_ref: "Acme/PowerAgent#82"}
             ] = result.actions
    end

    no_explicit = %{
      "threadId" => "unlinked-no-ref",
      "status" => "idle",
      "managed" => true,
      "issues" => [],
      "title" => "[Acme/PowerAgent#81] Task"
    }

    assert {:error, :ambiguous_binding, _, %{thread_id: "unlinked-no-ref"}} =
             Plan.parse_threads([no_explicit], config)
  end

  test "managed run with verified explicit ref ignores secondary follow-up links and repairs missing primary link" do
    config = build_config(3, %{"thread_title_prefix" => "K"})
    primary = native_binding("Acme/PowerAgent", 195)
    follow_up = native_binding("Acme/PowerAgent", 211)

    foreign = %{
      "tracker" => "linear",
      "host" => "linear.app",
      "scope" => "team",
      "key" => "ABC-1",
      "url" => "https://linear.app/team/issue/ABC-1"
    }

    renamed_run = %{
      "threadId" => "run-195",
      "title" => "K-195 · Restore search clicks",
      "status" => "interrupted",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#195",
      "issues" => [primary, follow_up, foreign]
    }

    assert {:ok, [thread]} = Plan.parse_threads([renamed_run], config)
    assert thread.issue_ref == "Acme/PowerAgent#195"
    assert thread.managed == true
    refute Map.has_key?(thread, :repair)
    refute Map.has_key?(thread, :conflict)

    plan = Plan.compute([issue(195, "In Review"), issue(211, "Todo", title: "Follow-up test")], [thread], config)
    assert [%{action: "dispatch", issue_ref: "Acme/PowerAgent#211", title: "K-211 · Follow-up test"}] = plan.actions

    temp_with_primary_and_followup = %{
      renamed_run
      | "title" => "[acme/poweragent#195]",
        "issue_ref" => "https://github.com/acme/poweragent/issues/195"
    }

    assert {:ok, [%{repair: :rename}]} = Plan.parse_threads([temp_with_primary_and_followup], config)

    temp_missing_primary = %{renamed_run | "title" => "[acme/poweragent#195]", "issues" => [follow_up]}
    assert {:ok, [temp_thread]} = Plan.parse_threads([temp_missing_primary], config)
    assert temp_thread.repair == :link
    refute Map.has_key?(temp_thread, :conflict)

    repair_plan =
      Plan.compute([issue(195, "Todo", title: "Search clicks"), issue(211, "Todo")], [temp_thread], config)
      |> Plan.attach_tool_calls(%{"Acme/PowerAgent#211" => "Prompt 211"}, config)

    assert [
             %{
               action: "repair",
               issue_ref: "Acme/PowerAgent#195",
               link: true,
               tool_calls: [%{tool: "link_issue", arguments: %{"threadId" => "run-195"}}, %{tool: "t3_thread_update"}]
             },
             %{action: "dispatch", issue_ref: "Acme/PowerAgent#211"}
           ] = repair_plan.actions

    assert {:error, :ambiguous_binding, _, %{thread_id: "run-195"}} =
             Plan.parse_threads([%{renamed_run | "title" => "[Acme/PowerAgent#211]"}], config)

    assert {:error, :ambiguous_binding, _, %{thread_id: "run-195"}} =
             Plan.parse_threads([%{renamed_run | "issue_ref" => "other/repo#195"}], config)
  end

  test "isolated binding_conflict locks its issue, counts capacity, skips mutations, and never blocks healthy issues" do
    config = build_config(3)

    conflicted_running = %{
      "threadId" => "t-195-run",
      "title" => "K-195 · Unlinked primary",
      "status" => "running",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#195",
      "issues" => [native_binding("Acme/PowerAgent", 211)]
    }

    conflicted_error = %{
      "threadId" => "t-196-err",
      "title" => "K-196 · Errored unlinked",
      "status" => "failed",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#196",
      "issues" => []
    }

    conflicted_orphan_error = %{
      "threadId" => "t-199-orphan-err",
      "title" => "K-199 · Orphan errored unlinked",
      "status" => "failed",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#199",
      "issues" => []
    }

    conflicted_rework = %{
      "threadId" => "t-197-rework",
      "title" => "K-197 · Rework unlinked",
      "status" => "idle",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#197",
      "issues" => []
    }

    healthy_rework_peer = %{
      "threadId" => "t-197-peer",
      "title" => "K-197 · Peer",
      "status" => "idle",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#197",
      "issues" => [native_binding("Acme/PowerAgent", 197)]
    }

    conflicted_done = %{
      "threadId" => "t-198-done",
      "title" => "K-198 · Done unlinked",
      "status" => "idle",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#198",
      "issues" => []
    }

    done_rename_peer = %{
      "threadId" => "t-198-peer",
      "title" => "[Acme/PowerAgent#198]",
      "status" => "idle",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#198",
      "issues" => [native_binding("Acme/PowerAgent", 198)]
    }

    archived_conflicted = %{
      "threadId" => "t-206-old",
      "title" => "K-206 · Archived",
      "status" => "archived",
      "managed" => true,
      "issue_ref" => "Acme/PowerAgent#206",
      "issues" => []
    }

    assert {:ok, threads} =
             Plan.parse_threads(
               [
                 conflicted_running,
                 conflicted_error,
                 conflicted_orphan_error,
                 conflicted_rework,
                 healthy_rework_peer,
                 conflicted_done,
                 done_rename_peer,
                 archived_conflicted
               ],
               config
             )

    issues = [
      issue(195, "Todo"),
      issue(196, "In Progress"),
      issue(197, "Rework"),
      issue(198, "Done"),
      issue(206, "Todo"),
      issue(211, "Todo")
    ]

    result = Plan.compute(issues, threads, config)

    assert Enum.filter(result.actions, &(&1.action == "report")) == [
             %{action: "report", issue_ref: "Acme/PowerAgent#195", thread_id: "t-195-run", reason: "binding_conflict"},
             %{action: "report", issue_ref: "Acme/PowerAgent#196", thread_id: "t-196-err", reason: "binding_conflict"},
             %{
               action: "report",
               issue_ref: "Acme/PowerAgent#197",
               thread_id: "t-197-rework",
               reason: "binding_conflict"
             },
             %{action: "report", issue_ref: "Acme/PowerAgent#198", thread_id: "t-198-done", reason: "binding_conflict"},
             %{
               action: "report",
               issue_ref: "Acme/PowerAgent#199",
               thread_id: "t-199-orphan-err",
               reason: "binding_conflict"
             }
           ]

    assert Enum.filter(result.actions, &(&1.action in ["release", "resume", "repair"])) == []

    assert [%{action: "dispatch", issue_ref: "Acme/PowerAgent#206", client_request_id: "Acme/PowerAgent#206:re:1"}] =
             Enum.filter(result.actions, &(&1.action == "dispatch"))

    assert result.summary.running == 2
    assert result.summary.available_slots_before == 1
    assert result.summary.available_slots_after == 0
    assert result.summary.dispatched == 1
    assert result.summary.reported == 5
    assert result.summary.skipped_capacity == 1

    todo_conflict_with_repair = [
      %{
        thread_id: "t-220-conflict",
        status: "idle",
        issue_ref: "Acme/PowerAgent#220",
        managed: true,
        conflict: :missing_primary_link
      },
      %{
        thread_id: "t-220-repair",
        status: "idle",
        issue_ref: "Acme/PowerAgent#220",
        managed: true,
        repair: :link,
        conflict: nil
      }
    ]

    conflict_repair_plan = Plan.compute([issue(220, "Todo")], todo_conflict_with_repair, config)

    assert conflict_repair_plan.actions == [
             %{
               action: "report",
               issue_ref: "Acme/PowerAgent#220",
               thread_id: "t-220-repair",
               reason: "ambiguous_repair"
             },
             %{
               action: "report",
               issue_ref: "Acme/PowerAgent#220",
               thread_id: "t-220-conflict",
               reason: "binding_conflict"
             }
           ]
  end

  test "foreign native observations must contain an identity before filtering" do
    config = build_config()

    for binding <- [
          %{"tracker" => "", "host" => ""},
          %{"tracker" => "linear", "host" => "linear.app"},
          %{"tracker" => "github", "host" => "github.com ", "scope" => "Acme/PowerAgent", "key" => "81"},
          %{"tracker" => " github", "host" => "github.com", "scope" => "Acme/PowerAgent", "key" => "81"},
          %{"tracker" => "linear", "host" => "linear.app", "url" => "https://linear.app/"},
          %{
            "tracker" => "linear",
            "host" => "linear.app",
            "scope" => "team",
            "key" => "ABC-1",
            "url" => "https://linear.app:bad/issue/ABC-1"
          },
          %{"tracker" => "linear", "host" => "linear.app", "scope" => "", "key" => "ABC-1"},
          %{"tracker" => "linear", "host" => "linear.app", "scope" => "team", "key" => nil}
        ] do
      thread = %{
        "threadId" => "legacy",
        "title" => "[Acme/PowerAgent#81]",
        "status" => "idle",
        "issues" => [binding]
      }

      assert {:error, :invalid_threads, _, %{thread_id: "legacy"}} = Plan.parse_threads([thread], config)
    end

    foreign = %{"tracker" => "linear", "host" => "linear.app", "scope" => "team", "key" => "ABC-1"}

    assert {:ok, []} =
             Plan.parse_threads([%{"threadId" => "foreign", "status" => "idle", "issues" => [foreign]}], config)
  end

  test "GitHub URL-only identities use the URI path rather than query or fragment text" do
    config = build_config()
    legacy = %{"threadId" => "legacy", "title" => "[Acme/PowerAgent#81]", "status" => "running"}

    for url <- [
          "https://github.com/Acme/PowerAgent?view=/issues/81",
          "https://github.com/Acme/PowerAgent#view=/issues/81",
          "https://github.com/Acme/PowerAgent/issues/81/extra",
          "https://github.com:bad/Other/Project/issues/82",
          "https://github.com:443x/Other/Project/issues/82",
          "https://user@github.com/Acme/PowerAgent/issues/81",
          "https://github.com:8443/Acme/PowerAgent/issues/81"
        ] do
      assert {:error, :invalid_threads, _, _} =
               Plan.parse_threads([Map.put(legacy, "issues", [%{"url" => url}])], config)
    end

    for base <- ["https://github.com", "https://github.com:443", "http://github.com:80"],
        suffix <- ["", "?view=all", "#issuecomment-123", "?view=all#issuecomment-123"] do
      url = base <> "/Acme/PowerAgent/issues/81" <> suffix
      assert {:ok, [thread]} = Plan.parse_threads([Map.put(legacy, "issues", [%{"url" => url}])], config)
      assert thread.issue_ref == "Acme/PowerAgent#81"
      assert Plan.compute([issue(81, "Todo")], [thread], config).summary.dispatched == 1

      managed_url = Map.merge(legacy, %{"managed" => true, "issues" => [%{"url" => url}]})
      assert {:ok, [managed_thread]} = Plan.parse_threads([managed_url], config)
      assert Plan.compute([issue(81, "Todo")], [managed_thread], config).summary.dispatched == 0
    end
  end

  test "managed observations reject contradictory and incomplete full identities before repository filtering" do
    config = build_config()
    binding = native_binding("Acme/PowerAgent", 81)

    run = %{
      "threadId" => "run",
      "title" => "K-81 · Task",
      "status" => "running",
      "managed" => true,
      "issues" => [binding]
    }

    for broken <- [
          Map.put(binding, "host", "other.example"),
          Map.put(binding, "tracker", "linear"),
          Map.put(binding, "url", "not-a-url"),
          Map.put(binding, "url", 123)
        ] do
      assert {:error, :invalid_threads, _, _} = Plan.parse_threads([%{run | "issues" => [broken]}], config)
    end

    for broken <- [Map.delete(run, "issues"), %{run | "issues" => nil}] do
      assert {:error, :invalid_threads, _, _} = Plan.parse_threads([broken], config)
    end

    assert {:error, :ambiguous_binding, _, _} =
             Plan.parse_threads([%{run | "issues" => [binding, native_binding("other/repo", 82)]}], config)

    assert {:error, :ambiguous_binding, _, _} = Plan.parse_threads([%{run | "issues" => []}], config)

    assert {:ok, [%{issue_ref: "Acme/PowerAgent#82", conflict: :missing_primary_link}]} =
             Plan.parse_threads([Map.put(run, "issueRef", "Acme/PowerAgent#82")], config)

    foreign = %{
      "tracker" => "linear",
      "host" => "linear.app",
      "scope" => "team",
      "key" => "ABC-1",
      "url" => "https://linear.app/team/issue/ABC-1"
    }

    assert {:ok, []} = Plan.parse_threads([%{run | "managed" => false, "issues" => [foreign]}], config)
    assert {:error, :ambiguous_binding, _, _} = Plan.parse_threads([%{run | "issues" => [foreign]}], config)

    assert {:error, :ambiguous_binding, _, _} =
             Plan.parse_threads([%{run | "title" => "[Acme/PowerAgent#82]", "issues" => [binding]}], config)
  end

  test "unmanaged threads retain unknown references without blocking dispatch and reject contradictory explicit refs" do
    config = build_config()
    legacy = %{"threadId" => "old", "title" => "[Acme/PowerAgent#81]", "status" => "running", "issues" => []}

    for ref <- [nil, "", "ENG-123"] do
      assert {:ok, [thread]} = Plan.parse_threads([Map.put(legacy, "issue_ref", ref)], config)
      assert thread.issue_ref == "Acme/PowerAgent#81"
      assert Plan.compute([issue(81, "Todo")], [thread], config).summary.dispatched == 1
    end

    assert {:error, :ambiguous_binding, _, _} =
             Plan.parse_threads([Map.put(legacy, "issue_ref", "other/repo#19")], config)
  end

  test "canonical repository names beginning with http remain full issue references" do
    config = build_config(1, %{"repository" => "httpie/cli"})

    run = %{
      "threadId" => "http",
      "title" => "K-81 · Task",
      "status" => "running",
      "managed" => true,
      "issues" => [native_binding("httpie/cli", 81)]
    }

    assert {:ok, [thread]} = Plan.parse_threads([run], config)
    assert thread.issue_ref == "httpie/cli#81"
    assert Plan.compute([%{issue(81, "Todo") | ref: "httpie/cli#81"}], [thread], config).summary.dispatched == 0
  end

  test "public scheduler never infers ownership when managed is absent" do
    config = build_config()
    manual = %{thread_id: "manual", status: "idle", issue_ref: "Acme/PowerAgent#81", updated_at: nil}
    assert Plan.compute([issue(81, "Done")], [manual], config).actions == []
    result = Plan.compute([issue(81, "Rework")], [manual], config)
    assert result.summary.resumed == 0
    assert Enum.all?(result.actions, &(&1.action == "report"))
  end

  test "repair selects verified runs independently of infrastructure and reports deferred work" do
    config = build_config()

    pending = %{
      "threadId" => "run",
      "title" => "[Acme/PowerAgent#81]",
      "status" => "idle",
      "managed" => true,
      "issues" => []
    }

    infra = %{"threadId" => "infra", "status" => "running", "issues" => [native_binding("Acme/PowerAgent", 81)]}
    assert {:ok, threads} = Plan.parse_threads([pending, infra], config)
    assert [%{action: "repair", thread_id: "run"}] = Plan.compute([issue(81, "Todo")], threads, config).actions

    for state <- ["Rework", "Done", "Backlog"] do
      result = Plan.compute([issue(81, state)], threads, config)
      assert [%{action: "report", thread_id: "run", reason: "repair_deferred"}] = result.actions
    end

    assert {:ok, two} = Plan.parse_threads([pending, %{pending | "threadId" => "run-2"}], config)
    assert Enum.all?(Plan.compute([issue(81, "Todo")], two, config).actions, &(&1.reason == "ambiguous_repair"))
    linked = %{pending | "issues" => [native_binding("Acme/PowerAgent", 81)]}
    assert {:ok, [thread]} = Plan.parse_threads([linked], config)
    assert [%{action: "release"}] = Plan.compute([issue(81, "Done")], [thread], config).actions
    assert Plan.compute([issue(81, "Backlog")], [thread], config).actions == []
  end

  test "parse_threads normalizes raw T3 statuses, URL refs, title fallback, and skips unrelated threads" do
    config = build_config()

    raw = [
      %{"thread_id" => "t-1", "status" => "queued", "issue_ref" => "acme/poweragent#10"},
      %{"thread_id" => "t-2", "status" => "completed", "title" => "[acme/poweragent#20] Add feature"},
      %{"thread_id" => "t-3", "status" => "failed", "issue_ref" => "https://github.com/acme/poweragent/issues/21"},
      %{"thread_id" => "t-5", "status" => "preparing", "issue_ref" => "ENG-123", "title" => "[Acme/PowerAgent#23]"},
      %{"thread_id" => "t-6", "status" => "idle", "issue_ref" => "", "title" => "[other/repo#5] Ignored"},
      %{"thread_id" => "t-7", "status" => "running", "issue_ref" => "other/repo#9"},
      %{"thread_id" => "t-8", "status" => "archived", "title" => "General scratch chat"}
    ]

    assert {:ok, threads} = Plan.parse_threads(raw, config)

    assert Enum.map(threads, &Map.delete(&1, :managed)) == [
             %{thread_id: "t-1", status: "running", issue_ref: "Acme/PowerAgent#10", updated_at: nil},
             %{thread_id: "t-2", status: "idle", issue_ref: "Acme/PowerAgent#20", updated_at: nil},
             %{thread_id: "t-3", status: "error", issue_ref: "Acme/PowerAgent#21", updated_at: nil},
             %{thread_id: "t-5", status: "running", issue_ref: "Acme/PowerAgent#23", updated_at: nil}
           ]
  end

  test "parse_threads accepts native t3_thread_list wrapper, camelCase fields, timestamps, and skips currentThreadId" do
    config = build_config()

    wrapper = %{
      "currentThreadId" => "t-orchestrator",
      "threads" => [
        %{
          "threadId" => "t-orchestrator",
          "status" => "running",
          "title" => "[Acme/PowerAgent#99] Orchestrator self",
          "updatedAt" => "2026-12-09T10:06:46.687Z"
        },
        %{
          "threadId" => "t-camel",
          "status" => "completed",
          "issueRef" => "https://github.com/Acme/PowerAgent/issues/12",
          "updatedAt" => "2026-12-09T10:06:46.687Z"
        },
        %{
          "thread_id" => " t-both ",
          "threadId" => "t-both",
          "status" => "waiting",
          "issue_ref" => "Acme/PowerAgent#15",
          "issueRef" => " Acme/PowerAgent#15 ",
          "updated_at" => "2026-12-09T11:00:00Z",
          "updatedAt" => "2026-12-09T11:00:00Z"
        },
        %{
          "threadId" => "t-nil-ts",
          "status" => "idle",
          "issue_ref" => nil,
          "issueRef" => nil,
          "title" => "[Acme/PowerAgent#16] Both nil refs",
          "updatedAt" => nil
        }
      ]
    }

    assert {:ok, threads} = Plan.parse_threads(wrapper, config)

    assert Enum.map(threads, &Map.delete(&1, :managed)) == [
             %{
               thread_id: "t-camel",
               status: "idle",
               issue_ref: "Acme/PowerAgent#12",
               updated_at: ~U[2026-12-09 10:06:46.687Z]
             },
             %{
               thread_id: "t-both",
               status: "running",
               issue_ref: "Acme/PowerAgent#15",
               updated_at: ~U[2026-12-09 11:00:00Z]
             },
             %{
               thread_id: "t-nil-ts",
               status: "idle",
               issue_ref: "Acme/PowerAgent#16",
               updated_at: nil
             }
           ]

    assert {:ok, []} = Plan.parse_threads(%{"threads" => []}, config)

    snake_wrapper = %{
      "current_thread_id" => "t-self",
      "threads" => [
        %{"thread_id" => "t-self", "status" => "running", "title" => "[Acme/PowerAgent#99] Self"},
        %{"thread_id" => "t-other", "status" => "idle", "title" => "[Acme/PowerAgent#17] Real"}
      ]
    }

    assert {:ok, [%{thread_id: "t-other", issue_ref: "Acme/PowerAgent#17"}]} =
             Plan.parse_threads(snake_wrapper, config)
  end

  test "native bindings protect identity and unmanaged discussion or infra links never block dispatch or grant ownership" do
    config = build_config()

    binding = fn number ->
      %{
        "tracker" => "github",
        "host" => "github.com",
        "scope" => "Acme/PowerAgent",
        "key" => "#{number}",
        "url" => "https://github.com/Acme/PowerAgent/issues/#{number}"
      }
    end

    infra = %{"threadId" => "infra", "status" => "running", "issues" => [binding.(81), binding.(82)]}
    chat = %{"threadId" => "chat", "status" => "completed", "issues" => [binding.(84)]}

    owned = %{
      "threadId" => "run",
      "status" => "running",
      "managed" => true,
      "title" => "K-83 · Task",
      "issues" => [binding.(83), binding.(83)]
    }

    assert {:ok, threads} = Plan.parse_threads([infra, chat, owned], config)

    assert Enum.map(threads, & &1.issue_ref) == [
             "Acme/PowerAgent#82",
             "Acme/PowerAgent#81",
             "Acme/PowerAgent#84",
             "Acme/PowerAgent#83"
           ]

    result =
      Plan.compute(
        [issue(81, "Todo"), issue(82, "Done"), issue(83, "Todo"), issue(84, "Todo")],
        threads,
        config
      )

    assert [%{action: "dispatch", issue_ref: "Acme/PowerAgent#81"}] = result.actions
    assert result.summary.running == 1
    assert result.summary.dispatched == 1
    assert result.summary.skipped_capacity == 1

    assert {:error, :ambiguous_binding, _, _} = Plan.parse_threads([Map.put(infra, "managed", true)], config)

    assert {:ok, [%{issue_ref: "Acme/PowerAgent#84", conflict: :missing_primary_link}]} =
             Plan.parse_threads([Map.put(owned, "issueRef", "Acme/PowerAgent#84")], config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads([put_in(owned, ["issues"], [Map.put(binding.(83), "scope", "other/repo")])], config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads(
               [
                 put_in(owned, ["issues"], [
                   Map.put(binding.(83), "url", "https://evil.example/Acme/PowerAgent/issues/83")
                 ])
               ],
               config
             )

    foreign = %{
      "threadId" => "foreign",
      "status" => "idle",
      "title" => "[Acme/PowerAgent#83]",
      "issues" => [Map.put(binding.(83), "tracker", "linear")]
    }

    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([foreign], config)
  end

  test "archived unmanaged links do not change dispatch identity" do
    config = build_config()
    thread = %{thread_id: "infra", issue_ref: "Acme/PowerAgent#81", status: "archived", updated_at: nil, managed: false}
    assert [%{client_request_id: "Acme/PowerAgent#81"}] = Plan.compute([issue(81, "Todo")], [thread], config).actions
  end

  test "unmanaged infrastructure neither blocks new dispatch nor suppresses owned resumption" do
    config = build_config()

    threads = [
      %{thread_id: "run", issue_ref: "Acme/PowerAgent#81", status: "idle", updated_at: nil, managed: true},
      %{thread_id: "other", issue_ref: "Acme/PowerAgent#81", status: "running", updated_at: nil, managed: false},
      %{thread_id: "chat", issue_ref: "Acme/PowerAgent#82", status: "idle", updated_at: nil, managed: false}
    ]

    result = Plan.compute([issue(81, "Rework"), issue(82, "Todo")], threads, config)
    assert result.summary.resumed == 1
    assert result.summary.dispatched == 1
  end

  test "invalid managed flag and malformed or URL-only bindings are handled" do
    config = build_config()
    base = %{"threadId" => "t", "status" => "idle"}
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([Map.put(base, "managed", "yes")], config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([Map.put(base, "issues", [%{}])], config)

    for invalid <- ["https://evil.example/Acme/PowerAgent/issues/81", "Acme/PowerAgent#bad"] do
      assert {:error, :invalid_threads, _, _} = Plan.parse_threads([Map.put(base, "issueRef", invalid)], config)
    end

    url = "https://github.com/Acme/PowerAgent/issues/81"

    assert {:ok, [%{issue_ref: "Acme/PowerAgent#81"}]} =
             Plan.parse_threads([Map.put(base, "issues", [%{"url" => url}])], config)

    assert {:error, :ambiguous_binding, _, _} =
             Plan.parse_threads(
               [Map.merge(base, %{"issueRef" => "other/repo#81", "issues" => [%{"url" => url}]})],
               config
             )
  end

  test "temporary managed threads repair only after binding observation and never in Rework" do
    config = build_config()

    temp = %{
      "threadId" => "run",
      "status" => "idle",
      "managed" => true,
      "title" => "[Acme/PowerAgent#81]",
      "issues" => []
    }

    assert {:ok, [thread]} = Plan.parse_threads([temp], config)
    plan = Plan.compute([issue(81, "Todo")], [thread], config) |> Plan.attach_tool_calls(%{}, config)

    assert [
             %{
               action: "repair",
               tool_calls: [%{tool: "link_issue", arguments: %{"threadId" => "run"}}, %{tool: "t3_thread_update"}]
             }
           ] = plan.actions

    assert Plan.compute([issue(81, "Rework")], [thread], config).summary.resumed == 0

    linked =
      put_in(temp, ["issues"], [
        %{
          "tracker" => "github",
          "host" => "github.com",
          "scope" => "Acme/PowerAgent",
          "key" => "81",
          "url" => "https://github.com/Acme/PowerAgent/issues/81"
        }
      ])

    assert {:ok, [thread]} = Plan.parse_threads([linked], config)
    plan = Plan.compute([issue(81, "Todo")], [thread], config) |> Plan.attach_tool_calls(%{}, config)
    assert [%{action: "repair", tool_calls: [%{tool: "t3_thread_update"}]} | _] = plan.actions
    assert Enum.all?(Plan.compute([issue(81, "Rework")], [thread], config).actions, &(&1.action != "repair"))
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([Map.delete(temp, "issues")], config)
    assert {:ok, [thread]} = Plan.parse_threads([%{linked | "title" => "manual"}], config)
    refute Map.has_key?(thread, :repair)
  end

  test "parse_threads rejects invalid JSON structures, conflicting dual keys, bad timestamps, and bad statuses" do
    config = build_config()

    assert {:error, :invalid_threads, _, _} = Plan.parse_threads(%{}, config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads(%{"threads" => "bad"}, config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads(%{"threads" => [], "currentThreadId" => 123}, config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads(%{"threads" => [], "currentThreadId" => "   "}, config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads(%{"threads" => [], "current_thread_id" => "a", "currentThreadId" => "b"}, config)

    assert {:error, :invalid_threads, _, _} = Plan.parse_threads(["bad"], config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([%{"status" => "idle"}], config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([%{"thread_id" => "  ", "status" => "idle"}], config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([%{"threadId" => 123, "status" => "idle"}], config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([%{"thread_id" => "t1", "status" => "paused"}], config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([%{"thread_id" => "t1", "status" => 123}], config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads([%{"thread_id" => "t1", "threadId" => "t2", "status" => "idle"}], config)

    assert {:error, :invalid_threads, _, %{thread_id: "t1"}} =
             Plan.parse_threads(
               [
                 %{
                   "threadId" => "t1",
                   "status" => "idle",
                   "issue_ref" => "Acme/PowerAgent#1",
                   "issueRef" => "Acme/PowerAgent#2"
                 }
               ],
               config
             )

    assert {:error, :invalid_threads, _, %{thread_id: "t1"}} =
             Plan.parse_threads(
               [
                 %{
                   "threadId" => "t1",
                   "status" => "idle",
                   "updated_at" => "2026-12-09T10:00:00Z",
                   "updatedAt" => "2026-12-09T11:00:00Z"
                 }
               ],
               config
             )

    assert {:error, :invalid_threads, _, %{thread_id: "t1"}} =
             Plan.parse_threads(
               [%{"threadId" => "t1", "status" => "idle", "updated_at" => nil, "updatedAt" => "2026-12-09T11:00:00Z"}],
               config
             )

    for bad_ts <- [123, "", "not-a-timestamp", "2026-12-09T10:00:00"] do
      assert {:error, :invalid_threads, _, %{thread_id: "t1"}} =
               Plan.parse_threads([%{"threadId" => "t1", "status" => "idle", "updatedAt" => bad_ts}], config)
    end

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads([%{"thread_id" => "t1", "status" => "idle", "issue_ref" => 123}], config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads([%{"thread_id" => "t1", "status" => "idle", "issueRef" => 123}], config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads([%{"thread_id" => "t1", "status" => "idle", "title" => 123}], config)

    for bad_issues <- ["bad", 123, %{}, ["bad"], [123], [nil], [%{"key" => "1"}, "bad"]] do
      assert {:error, :invalid_threads, _, %{thread_id: "t1"}} =
               Plan.parse_threads([%{"threadId" => "t1", "status" => "idle", "issues" => bad_issues}], config)
    end

    assert {:error, :invalid_threads, _, %{thread_id: "t1"}} =
             Plan.parse_threads(
               [
                 %{"thread_id" => "t1", "status" => "idle", "issue_ref" => "Acme/PowerAgent#1"},
                 %{"threadId" => "t1", "status" => "running", "issue_ref" => "Acme/PowerAgent#2"}
               ],
               config
             )
  end

  test "format_short_title handles prefix/no-prefix, bracket tag stripping, fallbacks, whitespace, and 24-grapheme truncation" do
    no_prefix_cfg = build_config()
    prefixed_cfg = build_config(2, %{"thread_title_prefix" => "K"})

    cjk_issue = issue(81, "Todo", title: "[缺陷][PC智能问答台账] 内网环境打开智能问答台账页面加载失败")
    assert Plan.format_short_title(cjk_issue, prefixed_cfg) == "K-81 · 内网环境打开智能问答台账页面加载失败"
    assert Plan.format_short_title(cjk_issue, no_prefix_cfg) == "#81 · 内网环境打开智能问答台账页面加载失败"

    mixed_brackets = issue(82, "Todo", title: "  【缺陷】 [模块A]  【子模块】   修复\n\t登录   超时问题  ")
    assert Plan.format_short_title(mixed_brackets, prefixed_cfg) == "K-82 · 修复 登录 超时问题"

    bracket_only = issue(83, "Todo", title: "[PC智能问答台账]")
    assert Plan.format_short_title(bracket_only, prefixed_cfg) == "K-83 · PC智能问答台账"

    multi_bracket_only = issue(84, "Todo", title: "[缺陷] 【 PC   智能问答台账 】 ")
    assert Plan.format_short_title(multi_bracket_only, no_prefix_cfg) == "#84 · PC 智能问答台账"

    empty_bracket_only = issue(85, "Todo", title: "[]")
    assert Plan.format_short_title(empty_bracket_only, prefixed_cfg) == "K-85 · Issue 85"

    unclosed_ascii = issue(86, "Todo", title: "[unclosed summary")
    assert Plan.format_short_title(unclosed_ascii, prefixed_cfg) == "K-86 · [unclosed summary"

    unclosed_cjk = issue(87, "Todo", title: "【未闭合标题")
    assert Plan.format_short_title(unclosed_cjk, no_prefix_cfg) == "#87 · 【未闭合标题"

    assert Plan.format_short_title(issue(88, "Todo", title: ""), prefixed_cfg) == "K-88 · Issue 88"
    assert Plan.format_short_title(issue(88, "Todo", title: "   \n\t "), no_prefix_cfg) == "#88 · Issue 88"

    exact_24 = String.duplicate("字", 24)
    assert Plan.format_short_title(issue(89, "Todo", title: exact_24), prefixed_cfg) == "K-89 · #{exact_24}"

    over_24 = "[缺陷][PC智能问答台账] 内网环境打开智能问答台账页面加载失败并且控制台报错无法重试"
    formatted_over_24 = Plan.format_short_title(issue(90, "Todo", title: over_24), prefixed_cfg)
    assert formatted_over_24 == "K-90 · 内网环境打开智能问答台账页面加载失败并且控制台…"
    [_, summary_part] = String.split(formatted_over_24, " · ")
    assert length(String.graphemes(summary_part)) == 24

    space_at_23 = "1234567890123456789012 trailing words"

    assert Plan.format_short_title(issue(91, "Todo", title: space_at_23), no_prefix_cfg) ==
             "#91 · 1234567890123456789012…"
  end

  test "compute enforces dispatch, concurrency cap, existing thread dedup, and re-dispatch key after archived thread" do
    config = build_config(3)

    issues = [
      issue(30, "Todo", title: "Third", status_updated_at: "2026-12-09T08:00:00Z"),
      issue(10, "Todo", title: "First"),
      issue(20, "Todo", title: "Second"),
      issue(40, "Todo", title: "Fourth")
    ]

    threads = [
      %{managed: true, thread_id: "t-archived", status: "archived", issue_ref: "Acme/PowerAgent#10"},
      %{managed: true, thread_id: "t-existing", status: "running", issue_ref: "Acme/PowerAgent#20"}
    ]

    result = Plan.compute(issues, threads, config)

    assert result.actions == [
             %{
               action: "dispatch",
               issue_ref: "Acme/PowerAgent#10",
               launch_title: "[Acme/PowerAgent#10]",
               title: "#10 · First",
               url: "https://github.com/Acme/PowerAgent/issues/10",
               status: "Todo",
               client_request_id: "Acme/PowerAgent#10:re:1"
             },
             %{
               action: "dispatch",
               issue_ref: "Acme/PowerAgent#30",
               launch_title: "[Acme/PowerAgent#30]",
               title: "#30 · Third",
               url: "https://github.com/Acme/PowerAgent/issues/30",
               status: "Todo",
               client_request_id: "Acme/PowerAgent#30:2026-12-09T08:00:00Z"
             }
           ]

    assert result.summary == %{
             running: 1,
             max_concurrent_agents: 3,
             available_slots_before: 2,
             available_slots_after: 0,
             dispatched: 2,
             resumed: 0,
             released: 0,
             reported: 0,
             skipped_capacity: 1
           }
  end

  test "compute handles release, error report, missing resume thread, resume ordering, and hold/in_progress no-ops" do
    config = build_config(3)

    issues = [
      issue(9, "Todo", title: "Queued Todo"),
      issue(2, "Done"),
      issue(1, "In Progress", issue_state: "CLOSED"),
      issue(5, "Rework", updated_at: "2026-12-09T09:00:00Z"),
      issue(6, "Rework"),
      issue(7, "Rework", updated_at: nil),
      issue(8, "In Review"),
      issue(11, "In Progress"),
      issue(12, nil),
      issue(13, "Rework"),
      issue(14, "Rework")
    ]

    threads = [
      %{managed: true, thread_id: "t-done-b", status: "idle", issue_ref: "Acme/PowerAgent#2"},
      %{managed: true, thread_id: "t-done-a", status: "idle", issue_ref: "Acme/PowerAgent#2"},
      %{managed: true, thread_id: "t-closed", status: "idle", issue_ref: "Acme/PowerAgent#1"},
      %{managed: true, thread_id: "t-err", status: "error", issue_ref: "Acme/PowerAgent#13"},
      %{managed: true, thread_id: "t-err-idle", status: "idle", issue_ref: "Acme/PowerAgent#13"},
      %{managed: true, thread_id: "t-rework-running", status: "running", issue_ref: "Acme/PowerAgent#14"},
      %{managed: true, thread_id: "t-5-z", status: "idle", issue_ref: "Acme/PowerAgent#5"},
      %{managed: true, thread_id: "t-5-a", status: "idle", issue_ref: "Acme/PowerAgent#5"},
      %{managed: true, thread_id: "t-7", status: "idle", issue_ref: "Acme/PowerAgent#7"}
    ]

    result = Plan.compute(issues, threads, config)

    assert result.actions == [
             %{action: "release", issue_ref: "Acme/PowerAgent#1", thread_id: "t-closed", reason: "issue_closed"},
             %{action: "release", issue_ref: "Acme/PowerAgent#2", thread_id: "t-done-a", reason: "terminal_state"},
             %{action: "release", issue_ref: "Acme/PowerAgent#2", thread_id: "t-done-b", reason: "terminal_state"},
             %{action: "report", issue_ref: "Acme/PowerAgent#6", thread_id: nil, reason: "missing_thread_for_resume"},
             %{action: "report", issue_ref: "Acme/PowerAgent#13", thread_id: "t-err", reason: "thread_error"},
             %{
               action: "resume",
               issue_ref: "Acme/PowerAgent#5",
               thread_id: "t-5-a",
               status: "Rework",
               client_request_id: "resume:Acme/PowerAgent#5:2026-12-09T09:00:00Z"
             }
           ]

    assert result.summary == %{
             running: 2,
             max_concurrent_agents: 3,
             available_slots_before: 1,
             available_slots_after: 0,
             dispatched: 0,
             resumed: 1,
             released: 3,
             reported: 2,
             skipped_capacity: 2
           }
  end

  test "compute prefers status_updated_at on resume, reports orphan errors and wedged idle dispatch threads" do
    config = build_config(2)

    issues = [
      issue(1, "Rework", updated_at: nil, status_updated_at: nil),
      issue(2, "Rework", updated_at: "2026-12-09T01:00:00Z", status_updated_at: "2026-12-09T11:30:00Z"),
      issue(3, "Todo")
    ]

    threads = [
      %{managed: true, thread_id: "t-1", status: "idle", issue_ref: "Acme/PowerAgent#1"},
      %{managed: true, thread_id: "t-2", status: "idle", issue_ref: "Acme/PowerAgent#2"},
      %{managed: true, thread_id: "t-3-wedged", status: "idle", issue_ref: "Acme/PowerAgent#3"},
      %{managed: true, thread_id: "t-orphan", status: "error", issue_ref: "Acme/PowerAgent#999"}
    ]

    result = Plan.compute(issues, threads, config)

    assert [
             %{
               action: "report",
               issue_ref: "Acme/PowerAgent#3",
               thread_id: "t-3-wedged",
               reason: "dispatch_thread_idle"
             },
             %{action: "report", issue_ref: "Acme/PowerAgent#999", thread_id: "t-orphan", reason: "orphan_thread_error"}
           ] = Enum.filter(result.actions, &(&1.action == "report"))

    assert [
             %{
               action: "resume",
               issue_ref: "Acme/PowerAgent#1",
               thread_id: "t-1",
               client_request_id: "resume:Acme/PowerAgent#1:none"
             },
             %{
               action: "resume",
               issue_ref: "Acme/PowerAgent#2",
               thread_id: "t-2",
               client_request_id: "resume:Acme/PowerAgent#2:2026-12-09T11:30:00Z"
             }
           ] = Enum.filter(result.actions, &(&1.action == "resume"))
  end

  test "compute emits resume_unclaimed without consuming capacity and avoids double-reporting with blockers" do
    config = build_config(5)

    issues = [
      issue(1, "Rework", status_updated_at: "2026-12-09T10:00:00Z"),
      issue(2, "Rework", status_updated_at: "2026-12-09T10:00:00Z"),
      issue(3, "Rework", status_updated_at: "2026-12-09T10:00:00Z"),
      issue(4, "Rework", status_updated_at: "not-iso"),
      issue(5, "Rework", status_updated_at: "2026-12-09T10:00:00Z"),
      issue(6, "Rework", status_updated_at: "2026-12-09T10:00:00Z"),
      issue(7, "Todo", title: "Uses preserved slot", status_updated_at: "2026-12-09T10:00:00Z")
    ]

    threads = [
      %{
        managed: true,
        thread_id: "t-1",
        status: "idle",
        issue_ref: "Acme/PowerAgent#1",
        updated_at: ~U[2026-12-09 10:05:00Z]
      },
      %{
        managed: true,
        thread_id: "t-2",
        status: "idle",
        issue_ref: "Acme/PowerAgent#2",
        updated_at: ~U[2026-12-09 10:00:00Z]
      },
      %{
        managed: true,
        thread_id: "t-3",
        status: "idle",
        issue_ref: "Acme/PowerAgent#3",
        updated_at: ~U[2026-12-09 09:55:00Z]
      },
      %{
        managed: true,
        thread_id: "t-4",
        status: "idle",
        issue_ref: "Acme/PowerAgent#4",
        updated_at: ~U[2026-12-09 10:05:00Z]
      },
      %{
        managed: true,
        thread_id: "t-5-err",
        status: "error",
        issue_ref: "Acme/PowerAgent#5",
        updated_at: ~U[2026-12-09 10:05:00Z]
      },
      %{
        managed: true,
        thread_id: "t-5-idle",
        status: "idle",
        issue_ref: "Acme/PowerAgent#5",
        updated_at: ~U[2026-12-09 10:05:00Z]
      },
      %{
        managed: true,
        thread_id: "t-6-run",
        status: "running",
        issue_ref: "Acme/PowerAgent#6",
        updated_at: ~U[2026-12-09 10:05:00Z]
      },
      %{
        managed: true,
        thread_id: "t-6-idle",
        status: "idle",
        issue_ref: "Acme/PowerAgent#6",
        updated_at: ~U[2026-12-09 10:05:00Z]
      }
    ]

    result = Plan.compute(issues, threads, config)

    assert Enum.filter(result.actions, &(&1.action == "report")) == [
             %{action: "report", issue_ref: "Acme/PowerAgent#1", thread_id: "t-1", reason: "resume_unclaimed"},
             %{action: "report", issue_ref: "Acme/PowerAgent#5", thread_id: "t-5-err", reason: "thread_error"}
           ]

    assert Enum.map(Enum.filter(result.actions, &(&1.action == "resume")), & &1.issue_ref) == [
             "Acme/PowerAgent#2",
             "Acme/PowerAgent#3",
             "Acme/PowerAgent#4"
           ]

    assert [%{action: "dispatch", issue_ref: "Acme/PowerAgent#7"}] =
             Enum.filter(result.actions, &(&1.action == "dispatch"))

    assert result.summary == %{
             running: 1,
             max_concurrent_agents: 5,
             available_slots_before: 4,
             available_slots_after: 0,
             dispatched: 1,
             resumed: 3,
             released: 0,
             reported: 2,
             skipped_capacity: 0
           }
  end

  test "compute filters dispatch, resume, and role reports by assignees while preserving release and thread errors" do
    config = build_config(5, %{"assignees" => ["fuyou-lxm", "roadray1999"], "thread_title_prefix" => "K"})

    issues = [
      issue(1, "Todo", assignees: ["teammate"]),
      Map.delete(issue(2, "Todo"), :assignees),
      issue(3, "Rework", assignees: ["teammate"]),
      issue(4, "Rework", assignees: ["teammate"], status_updated_at: "2026-12-09T10:00:00Z"),
      issue(5, "Rework", assignees: ["teammate"], status_updated_at: "2026-12-09T10:00:00Z"),
      issue(6, "Rework", assignees: ["teammate"]),
      issue(7, "Done", assignees: ["teammate"]),
      issue(8, "In Progress", issue_state: "CLOSED", assignees: []),
      issue(9, "Todo", title: "My Todo", assignees: ["teammate", "FUYOU-LXM"]),
      issue(10, "Rework", assignees: ["RoadRay1999"], status_updated_at: "2026-12-09T10:00:00Z"),
      issue(11, "Rework", assignees: ["fuyou-lxm"]),
      issue(12, "Rework", assignees: ["roadray1999"], status_updated_at: "2026-12-09T10:00:00Z"),
      issue(13, "Todo", assignees: ["fuyou-lxm"])
    ]

    threads = [
      %{managed: true, thread_id: "t-2-wedged", status: "idle", issue_ref: "Acme/PowerAgent#2"},
      %{
        managed: true,
        thread_id: "t-4-unclaimed",
        status: "idle",
        issue_ref: "Acme/PowerAgent#4",
        updated_at: ~U[2026-12-09 10:05:00Z]
      },
      %{
        managed: true,
        thread_id: "t-5-idle",
        status: "idle",
        issue_ref: "Acme/PowerAgent#5",
        updated_at: ~U[2026-12-09 09:50:00Z]
      },
      %{managed: true, thread_id: "t-6-err", status: "error", issue_ref: "Acme/PowerAgent#6"},
      %{managed: true, thread_id: "t-7-done", status: "idle", issue_ref: "Acme/PowerAgent#7"},
      %{managed: true, thread_id: "t-8-closed", status: "idle", issue_ref: "Acme/PowerAgent#8"},
      %{
        managed: true,
        thread_id: "t-10-resume",
        status: "idle",
        issue_ref: "Acme/PowerAgent#10",
        updated_at: ~U[2026-12-09 09:50:00Z]
      },
      %{
        managed: true,
        thread_id: "t-12-unclaimed",
        status: "idle",
        issue_ref: "Acme/PowerAgent#12",
        updated_at: ~U[2026-12-09 10:05:00Z]
      },
      %{managed: true, thread_id: "t-13-wedged", status: "idle", issue_ref: "Acme/PowerAgent#13"},
      %{managed: true, thread_id: "t-orphan", status: "error", issue_ref: "Acme/PowerAgent#999"}
    ]

    result = Plan.compute(issues, threads, config)

    assert Enum.filter(result.actions, &(&1.action == "release")) == [
             %{action: "release", issue_ref: "Acme/PowerAgent#7", thread_id: "t-7-done", reason: "terminal_state"},
             %{action: "release", issue_ref: "Acme/PowerAgent#8", thread_id: "t-8-closed", reason: "issue_closed"}
           ]

    assert Enum.filter(result.actions, &(&1.action == "report")) == [
             %{action: "report", issue_ref: "Acme/PowerAgent#6", thread_id: "t-6-err", reason: "thread_error"},
             %{action: "report", issue_ref: "Acme/PowerAgent#11", thread_id: nil, reason: "missing_thread_for_resume"},
             %{
               action: "report",
               issue_ref: "Acme/PowerAgent#12",
               thread_id: "t-12-unclaimed",
               reason: "resume_unclaimed"
             },
             %{
               action: "report",
               issue_ref: "Acme/PowerAgent#13",
               thread_id: "t-13-wedged",
               reason: "dispatch_thread_idle"
             },
             %{action: "report", issue_ref: "Acme/PowerAgent#999", thread_id: "t-orphan", reason: "orphan_thread_error"}
           ]

    assert [%{action: "resume", issue_ref: "Acme/PowerAgent#10", thread_id: "t-10-resume"}] =
             Enum.filter(result.actions, &(&1.action == "resume"))

    assert [
             %{
               action: "dispatch",
               issue_ref: "Acme/PowerAgent#9",
               launch_title: "[Acme/PowerAgent#9]",
               title: "K-9 · My Todo"
             }
           ] = Enum.filter(result.actions, &(&1.action == "dispatch"))

    assert result.summary == %{
             running: 0,
             max_concurrent_agents: 5,
             available_slots_before: 5,
             available_slots_after: 3,
             dispatched: 1,
             resumed: 1,
             released: 2,
             reported: 5,
             skipped_capacity: 0
           }
  end

  test "attach_tool_calls builds ready-to-execute tool_calls for dispatch, resume, release, and report" do
    base_plan = %{
      actions: [
        %{action: "release", issue_ref: "Acme/PowerAgent#1", thread_id: "t-1", reason: "terminal_state"},
        %{action: "report", issue_ref: "Acme/PowerAgent#2", thread_id: "t-2", reason: "resume_unclaimed"},
        %{
          action: "resume",
          issue_ref: "Acme/PowerAgent#3",
          thread_id: "t-3",
          status: "Rework",
          client_request_id: "resume:Acme/PowerAgent#3:2026-12-09T10:00:00Z"
        },
        %{
          action: "dispatch",
          issue_ref: "Acme/PowerAgent#4",
          launch_title: "[Acme/PowerAgent#4]",
          title: "K-4 · Add V3+",
          url: "https://github.com/Acme/PowerAgent/issues/4",
          status: "Todo",
          client_request_id: "Acme/PowerAgent#4:2026-12-09T10:00:00Z"
        }
      ],
      summary: %{
        running: 0,
        max_concurrent_agents: 2,
        available_slots_before: 2,
        available_slots_after: 0,
        dispatched: 1,
        resumed: 1,
        released: 1,
        reported: 1,
        skipped_capacity: 0
      }
    }

    prompts = %{"Acme/PowerAgent#4" => "Rendered BRIEF for #4"}

    terminal_fallback_cfg =
      build_config(2, %{
        "states" => %{
          "dispatch" => ["Todo"],
          "in_progress" => ["Working"],
          "resume" => ["Rework"],
          "hold" => [],
          "terminal" => ["Done"]
        }
      })

    attached_default = Plan.attach_tool_calls(base_plan, prompts, terminal_fallback_cfg)
    [rel, rep, res, disp] = attached_default.actions

    assert rel.tool_calls == [
             %{tool: "t3_thread_organize", arguments: %{"threadId" => "t-1", "action" => "archive"}}
           ]

    assert rep.tool_calls == []

    assert [%{tool: "t3_thread_send", arguments: res_args}] = res.tool_calls
    assert res_args["threadId"] == "t-3"
    assert res_args["mode"] == "queue"
    assert res_args["clientRequestId"] == "resume:Acme/PowerAgent#3:2026-12-09T10:00:00Z"

    assert String.contains?(
             res_args["message"],
             ~s(symphony-t3 issue status "Acme/PowerAgent#3" --from "Rework" --to "Working")
           )

    # Terminal states (Done) are human-only: never instruct transitioning to Done when hold is empty
    assert String.contains?(res_args["message"], "3. Once verification passes, report completion in T3.")
    refute String.contains?(res_args["message"], ~s(--to "Done"))

    no_next_state_cfg =
      build_config(2, %{
        "states" => %{
          "dispatch" => ["Todo"],
          "in_progress" => ["Working"],
          "resume" => ["Rework"],
          "hold" => [],
          "terminal" => []
        }
      })

    attached_no_next =
      Plan.attach_tool_calls(base_plan, prompts, no_next_state_cfg, workflow_path: "/opt/symphony/WORKFLOW.md")

    [_, _, res_no_next, _] = attached_no_next.actions
    [%{tool: "t3_thread_send", arguments: res_no_next_args}] = res_no_next.tool_calls

    assert String.contains?(
             res_no_next_args["message"],
             ~s(symphony-t3 --workflow "/opt/symphony/WORKFLOW.md" issue status "Acme/PowerAgent#3" --from "Rework" --to "Working")
           )

    assert String.contains?(res_no_next_args["message"], "3. Once verification passes, report completion in T3.")

    launch_message = hd(disp.tool_calls).arguments["message"]
    ["SYMPHONY_T3_RUN_V1 " <> marker, rendered] = String.split(launch_message, "\n\n", parts: 2)
    assert rendered == "Rendered BRIEF for #4"

    assert Jason.decode!(marker) == %{
             "issue_ref" => "Acme/PowerAgent#4",
             "client_request_id" => "Acme/PowerAgent#4:2026-12-09T10:00:00Z"
           }

    assert disp.tool_calls == [
             %{
               tool: "t3_thread_launch",
               arguments: %{
                 "title" => "[Acme/PowerAgent#4]",
                 "message" => launch_message,
                 "workspaceStrategy" => %{"type" => "worktree", "startFromOrigin" => true},
                 "clientRequestId" => "Acme/PowerAgent#4:2026-12-09T10:00:00Z"
               }
             },
             %{
               tool: "link_issue",
               arguments: %{
                 "threadId" => "$launched.threadId",
                 "url" => "https://github.com/Acme/PowerAgent/issues/4"
               }
             },
             %{
               tool: "t3_thread_update",
               arguments: %{
                 "threadId" => "$launched.threadId",
                 "action" => "rename",
                 "title" => "K-4 · Add V3+",
                 "clientRequestId" => "rename:Acme/PowerAgent#4:2026-12-09T10:00:00Z"
               }
             },
             %{
               tool: "t3_thread_group",
               arguments: %{
                 "threadId" => "$launched.threadId",
                 "action" => "ungroup"
               }
             },
             %{
               tool: "t3_thread_organize",
               arguments: %{
                 "threadId" => "$launched.threadId",
                 "action" => "unpin"
               }
             }
           ]

    legacy_action_plan = %{
      base_plan
      | actions: [
          %{
            action: "dispatch",
            issue_ref: "Acme/PowerAgent#4",
            title: "[Acme/PowerAgent#4] Legacy fallback",
            url: "https://github.com/Acme/PowerAgent/issues/4",
            status: "Todo",
            client_request_id: "Acme/PowerAgent#4"
          }
        ]
    }

    [legacy_disp] = Plan.attach_tool_calls(legacy_action_plan, prompts, terminal_fallback_cfg).actions
    assert hd(legacy_disp.tool_calls).arguments["title"] == "[Acme/PowerAgent#4] Legacy fallback"

    full_cfg =
      build_config(2, %{
        "t3_project_id" => "proj-komp-target",
        "thread_title_prefix" => "K",
        "base_ref" => "origin/master",
        "model_selection" => %{
          "model" => "gpt-5.4",
          "provider" => "codex",
          "instance_id" => "inst-1",
          "options" => %{"reasoningEffort" => "high"}
        }
      })

    attached_full = Plan.attach_tool_calls(base_plan, prompts, full_cfg, workflow_path: "/abs/WORKFLOW.md")
    [_, _, res_full, disp_full] = attached_full.actions
    [%{tool: "t3_thread_send", arguments: full_res_args}] = res_full.tool_calls

    assert String.contains?(
             full_res_args["message"],
             ~s(symphony-t3 --workflow "/abs/WORKFLOW.md" issue status "Acme/PowerAgent#3" --from "In Progress" --to "In Review")
           )

    [
      %{tool: "t3_thread_launch", arguments: full_launch_args},
      %{tool: "link_issue", arguments: full_link_args},
      %{tool: "t3_thread_update", arguments: full_rename_args},
      %{tool: "t3_thread_group", arguments: %{"threadId" => "$launched.threadId", "action" => "ungroup"}},
      %{tool: "t3_thread_organize", arguments: %{"threadId" => "$launched.threadId", "action" => "unpin"}}
    ] = disp_full.tool_calls

    assert full_launch_args["title"] == "[Acme/PowerAgent#4]"
    assert full_launch_args["projectId"] == "proj-komp-target"

    assert full_launch_args["workspaceStrategy"] == %{
             "type" => "worktree",
             "startFromOrigin" => true,
             "baseRef" => "origin/master"
           }

    assert full_launch_args["modelSelection"] == %{
             "model" => "gpt-5.4",
             "provider" => "codex",
             "instanceId" => "inst-1",
             "options" => %{"reasoningEffort" => "high"}
           }

    assert full_link_args == %{
             "threadId" => "$launched.threadId",
             "url" => "https://github.com/Acme/PowerAgent/issues/4",
             "projectId" => "proj-komp-target"
           }

    assert full_rename_args == %{
             "threadId" => "$launched.threadId",
             "action" => "rename",
             "title" => "K-4 · Add V3+",
             "clientRequestId" => "rename:Acme/PowerAgent#4:2026-12-09T10:00:00Z"
           }
  end

  test "compute skips Todo dispatch for issues matching exclude_labels while preserving managed resume and release" do
    config =
      build_config(3, %{
        "exclude_labels" => ["triage:follow-up", "triage:needs-decision"]
      })

    issues = [
      issue(1, "Todo", labels: ["enhancement", "TRIAGE:FOLLOW-UP"]),
      issue(2, "Todo", labels: ["bug", "triage:needs-decision"]),
      issue(3, "Todo", labels: ["bug", "scope:agent"]),
      issue(4, "Rework", labels: ["triage:follow-up"], status_updated_at: "2026-12-09T10:00:00Z"),
      issue(5, "Done", labels: ["triage:follow-up"])
    ]

    threads = [
      %{
        managed: true,
        thread_id: "t-4",
        status: "idle",
        issue_ref: "Acme/PowerAgent#4",
        updated_at: ~U[2026-12-09 09:50:00Z]
      },
      %{managed: true, thread_id: "t-5", status: "idle", issue_ref: "Acme/PowerAgent#5"}
    ]

    result = Plan.compute(issues, threads, config)

    assert Enum.map(result.actions, &{&1.action, &1.issue_ref}) == [
             {"release", "Acme/PowerAgent#5"},
             {"resume", "Acme/PowerAgent#4"},
             {"dispatch", "Acme/PowerAgent#3"}
           ]

    assert result.summary.dispatched == 1
    assert result.summary.resumed == 1
    assert result.summary.released == 1
  end

  test "WIP slot accounting counts idle In Progress issues, releases In Review/Test, and deduplicates running+In Progress" do
    config = build_config(3)

    issues = [
      issue(1, "In Progress"),
      issue(2, "In Progress"),
      issue(3, "In Review"),
      issue(4, "Test"),
      issue(5, "Todo"),
      issue(6, "Todo")
    ]

    threads = [
      %{managed: true, thread_id: "t-1", status: "idle", issue_ref: "Acme/PowerAgent#1"},
      %{managed: true, thread_id: "t-2", status: "running", issue_ref: "Acme/PowerAgent#2"},
      %{managed: true, thread_id: "t-3", status: "idle", issue_ref: "Acme/PowerAgent#3"},
      %{managed: true, thread_id: "t-4", status: "idle", issue_ref: "Acme/PowerAgent#4"}
    ]

    result = Plan.compute(issues, threads, config)

    assert [%{action: "dispatch", issue_ref: "Acme/PowerAgent#5"}] = result.actions
    assert result.summary.running == 2
    assert result.summary.available_slots_before == 1
    assert result.summary.available_slots_after == 0
    assert result.summary.skipped_capacity == 1
  end

  test "multi-worker parse_snapshot, routing, overflow, WIP isolation, offline workers, and remote tool_calls" do
    multi_config =
      build_config(5, %{
        "thread_title_prefix" => "K",
        "assignees" => ["fuyou-lxm", "roadray1999"],
        "workers" => [
          %{
            "id" => "ming",
            "t3_project_id" => "proj-ming",
            "max_concurrent_agents" => 2,
            "cli_path" => "/Users/ming/.local/bin/symphony-t3",
            "workflow_path" => "/Users/ming/.config/symphony-t3/poweragent/WORKFLOW.md",
            "model_selection" => %{"provider" => "antigravity", "model" => "gemini-4-neon"}
          },
          %{
            "id" => "kang",
            "environment_id" => "env-kang",
            "t3_project_id" => "proj-kang",
            "max_concurrent_agents" => 2,
            "cli_path" => "/Users/kang/.local/bin/symphony-t3",
            "workflow_path" => "/Users/kang/.config/symphony-t3/poweragent/WORKFLOW.md",
            "model_selection" => %{"provider" => "codex", "model" => "gpt-6.2-sol"}
          }
        ]
      })

    snapshot_json = %{
      "currentThreadId" => "t-orch",
      "unavailableWorkers" => [],
      "threads" => [
        %{
          "threadId" => "t-orch",
          "status" => "running",
          "managed" => false
        },
        %{
          "threadId" => "t-ming-wip",
          "worker" => "ming",
          "status" => "completed",
          "title" => "K-1 · Ming idle WIP",
          "managed" => true,
          "issue_ref" => "Acme/PowerAgent#1",
          "issues" => [native_binding("Acme/PowerAgent", 1)]
        },
        %{
          "threadId" => "t-kang-rework",
          "environmentId" => "env-kang",
          "status" => "completed",
          "title" => "K-2 · Kang rework",
          "managed" => true,
          "issue_ref" => "Acme/PowerAgent#2",
          "updatedAt" => "2026-12-09T09:00:00Z"
        },
        %{
          "threadId" => "t-kang-rename",
          "worker" => "kang",
          "status" => "completed",
          "title" => "[Acme/PowerAgent#3]",
          "managed" => true,
          "issue_ref" => "Acme/PowerAgent#3"
        },
        %{
          "threadId" => "t-kang-done",
          "worker" => "kang",
          "status" => "completed",
          "title" => "K-4 · Kang done",
          "managed" => true,
          "issue_ref" => "Acme/PowerAgent#4"
        }
      ]
    }

    assert {:ok, %{threads: threads, unavailable_workers: []}} = Plan.parse_snapshot(snapshot_json, multi_config)

    issues = [
      issue(1, "In Progress", assignees: ["fuyou-lxm"]),
      issue(2, "Rework", assignees: ["roadray1999"], status_updated_at: "2026-12-09T10:00:00Z"),
      issue(3, "In Review", assignees: ["roadray1999"], title: "Remote rename"),
      issue(4, "Done", assignees: ["roadray1999"]),
      # Both ming (1/2) and kang (1/2 after rework) have 1 slot -> #5 goes to ming (tie -> first), #6 goes to kang;
      # #7 matches assignees -> skipped_capacity; #8 belongs to another teammate -> filtered out by t3.assignees
      issue(5, "Todo", assignees: ["roadray1999"], title: "Road task 1"),
      issue(6, "Todo", assignees: ["fuyou-lxm"], title: "Ming task 2"),
      issue(7, "Todo", assignees: ["fuyou-lxm"], title: "Queued task"),
      issue(8, "Todo", assignees: ["MenglingWang"], title: "Out of scan scope")
    ]

    result = Plan.compute(issues, threads, multi_config)

    assert Enum.map(result.actions, &{&1.action, &1.issue_ref, &1.worker}) == [
             {"repair", "Acme/PowerAgent#3", "kang"},
             {"release", "Acme/PowerAgent#4", "kang"},
             {"resume", "Acme/PowerAgent#2", "kang"},
             {"dispatch", "Acme/PowerAgent#5", "ming"},
             {"dispatch", "Acme/PowerAgent#6", "kang"}
           ]

    assert result.summary.running == 1
    assert result.summary.max_concurrent_agents == 4
    assert result.summary.available_slots_before == 3
    assert result.summary.available_slots_after == 0
    assert result.summary.skipped_capacity == 1

    assert result.summary.workers == [
             %{
               id: "ming",
               available: true,
               used: 1,
               max_concurrent_agents: 2,
               available_slots_before: 1,
               available_slots_after: 0
             },
             %{
               id: "kang",
               available: true,
               used: 0,
               max_concurrent_agents: 2,
               available_slots_before: 2,
               available_slots_after: 0
             }
           ]

    prompts = %{
      "Acme/PowerAgent#5" => "Prompt for #5",
      "Acme/PowerAgent#6" => "Prompt for #6"
    }

    with_tools = Plan.attach_tool_calls(result, prompts, multi_config, workflow_path: "/fallback/WORKFLOW.md")

    [repair_3, release_4, resume_2, dispatch_5, dispatch_6] = with_tools.actions

    assert [%{tool: "t3_thread_update", arguments: %{"environmentId" => "env-kang", "threadId" => "t-kang-rename"}}] =
             repair_3.tool_calls

    assert [%{tool: "t3_thread_organize", arguments: %{"environmentId" => "env-kang", "action" => "archive"}}] =
             release_4.tool_calls

    assert [%{tool: "t3_thread_send", arguments: resume_args}] = resume_2.tool_calls
    assert resume_args["environmentId"] == "env-kang"

    assert String.contains?(
             resume_args["message"],
             ~s(/Users/kang/.local/bin/symphony-t3 --workflow "/Users/kang/.config/symphony-t3/poweragent/WORKFLOW.md")
           )

    # Local dispatch (#5 on ming) keeps all 5 tool calls without environmentId
    assert [
             %{tool: "t3_thread_launch", arguments: ming_launch},
             %{tool: "link_issue"},
             %{tool: "t3_thread_update", arguments: ming_rename},
             %{tool: "t3_thread_group", arguments: ming_ungroup},
             %{tool: "t3_thread_organize", arguments: ming_unpin}
           ] =
             dispatch_5.tool_calls

    refute Map.has_key?(ming_launch, "environmentId")
    assert ming_launch["projectId"] == "proj-ming"
    refute Map.has_key?(ming_rename, "environmentId")
    assert ming_ungroup == %{"threadId" => "$launched.threadId", "action" => "ungroup"}
    assert ming_unpin == %{"threadId" => "$launched.threadId", "action" => "unpin"}

    # Remote dispatch (#6 on kang) omits cross-machine link_issue and propagates environmentId to ungroup/unpin
    assert [
             %{tool: "t3_thread_launch", arguments: kang_launch},
             %{tool: "t3_thread_update", arguments: kang_rename},
             %{tool: "t3_thread_group", arguments: kang_ungroup},
             %{tool: "t3_thread_organize", arguments: kang_unpin}
           ] =
             dispatch_6.tool_calls

    assert kang_launch["environmentId"] == "env-kang"
    assert kang_launch["projectId"] == "proj-kang"
    assert kang_launch["modelSelection"] == %{"provider" => "codex", "model" => "gpt-6.2-sol"}

    assert String.contains?(
             kang_launch["message"],
             ~s[call local `link_issue(url: "https://github.com/Acme/PowerAgent/issues/6")`]
           )

    assert String.contains?(kang_launch["message"], "/Users/kang/.local/bin/symphony-t3")
    assert kang_rename["environmentId"] == "env-kang"
    assert kang_ungroup == %{"threadId" => "$launched.threadId", "action" => "ungroup", "environmentId" => "env-kang"}
    assert kang_unpin == %{"threadId" => "$launched.threadId", "action" => "unpin", "environmentId" => "env-kang"}

    # Offline kang: no repair/release/resume/dispatch on kang; ming still handles its own capacity
    offline_result = Plan.compute(issues, threads, multi_config, unavailable_workers: ["kang"])

    assert Enum.map(offline_result.actions, &{&1.action, &1.issue_ref, &1.worker}) == [
             {"dispatch", "Acme/PowerAgent#5", "ming"}
           ]

    assert [
             %{id: "ming", available: true},
             %{id: "kang", available: false, available_slots_before: 0, available_slots_after: 0}
           ] =
             offline_result.summary.workers

    # Remote worker without cli_path/workflow_path uses default preamble cleanly
    minimal_remote_cfg =
      build_config(2, %{
        "workers" => [
          %{
            "id" => "kang",
            "environment_id" => "env-kang",
            "t3_project_id" => "proj-kang",
            "max_concurrent_agents" => 1
          }
        ]
      })

    minimal_plan = Plan.compute([issue(9, "Todo")], [], minimal_remote_cfg)
    minimal_tools = Plan.attach_tool_calls(minimal_plan, %{"Acme/PowerAgent#9" => "Body"}, minimal_remote_cfg)
    [%{tool_calls: [%{arguments: %{"message" => minimal_msg}} | _]}] = minimal_tools.actions
    refute String.contains?(minimal_msg, "Use this machine's Symphony CLI")

    # parse_snapshot validation errors for multi-worker & unavailable_workers
    assert {:ok, %{unavailable_workers: ["kang"]}} =
             Plan.parse_snapshot(%{"threads" => [], "unavailable_workers" => ["kang", "kang"]}, multi_config)

    assert {:ok, %{unavailable_workers: []}} =
             Plan.parse_snapshot(%{"threads" => [], "unavailable_workers" => nil}, multi_config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_snapshot(
               %{"threads" => [], "unavailable_workers" => [], "unavailableWorkers" => []},
               multi_config
             )

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_snapshot(%{"threads" => [], "unavailableWorkers" => "kang"}, multi_config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_snapshot(%{"threads" => [], "unavailableWorkers" => ["ghost"]}, multi_config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_snapshot([%{"threadId" => "t-1", "status" => "idle", "worker" => 123}], multi_config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_snapshot([%{"threadId" => "t-1", "status" => "idle", "worker" => ""}], multi_config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_snapshot([%{"threadId" => "t-1", "status" => "idle", "worker" => "ghost"}], multi_config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_snapshot(
               [%{"threadId" => "t-1", "status" => "idle", "worker" => "kang", "environmentId" => "wrong"}],
               multi_config
             )

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_snapshot(
               [%{"threadId" => "t-1", "status" => "idle", "environmentId" => "unknown-env"}],
               multi_config
             )

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_snapshot([%{"threadId" => "t-1", "status" => "idle"}], minimal_remote_cfg)
  end

  test "multi-worker dispatch decouples assignees (scan filter only) from balanced 5:2 worker routing" do
    balanced_cfg =
      build_config(5, %{
        "assignees" => ["fuyou-lxm", "roadray1999"],
        "workers" => [
          %{
            "id" => "ming",
            "t3_project_id" => "proj-ming",
            "max_concurrent_agents" => 5
          },
          %{
            "id" => "kang",
            "environment_id" => "env-kang",
            "t3_project_id" => "proj-kang",
            "max_concurrent_agents" => 2
          }
        ]
      })

    # 7 scanned Todo issues (all assigned to fuyou-lxm) distribute in exact 5:2 proportional ratio:
    # 1: ming (0/5 vs 0/2 tie -> ming)
    # 2: kang (1/5=20% vs 0/2=0% -> kang)
    # 3: ming (1/5=20% vs 1/2=50% -> ming)
    # 4: ming (2/5=40% vs 1/2=50% -> ming)
    # 5: kang (3/5=60% vs 1/2=50% -> kang)
    # 6: ming (kang full -> ming)
    # 7: ming (kang full -> ming)
    # 9 (other teammate): excluded by t3.assignees scan filter
    issues =
      Enum.map(1..8, &issue(&1, "Todo", assignees: ["fuyou-lxm"])) ++
        [issue(9, "Todo", assignees: ["MenglingWang"])]

    result = Plan.compute(issues, [], balanced_cfg)

    assert Enum.map(result.actions, &{&1.issue_ref, &1.worker}) == [
             {"Acme/PowerAgent#1", "ming"},
             {"Acme/PowerAgent#2", "kang"},
             {"Acme/PowerAgent#3", "ming"},
             {"Acme/PowerAgent#4", "ming"},
             {"Acme/PowerAgent#5", "kang"},
             {"Acme/PowerAgent#6", "ming"},
             {"Acme/PowerAgent#7", "ming"}
           ]

    assert result.summary.dispatched == 7
    assert result.summary.skipped_capacity == 1

    # When ming already has 2/5 (40%) and kang has 0/2 (0%), the next fuyou-lxm Todo goes to kang first
    # because assignees do not bind machines
    preloaded_threads = [
      %{managed: true, worker: "ming", thread_id: "t-10", status: "running", issue_ref: "Acme/PowerAgent#10"},
      %{managed: true, worker: "ming", thread_id: "t-11", status: "running", issue_ref: "Acme/PowerAgent#11"}
    ]

    mixed_issues = [
      issue(10, "In Progress", assignees: ["fuyou-lxm"]),
      issue(11, "In Progress", assignees: ["fuyou-lxm"]),
      issue(20, "Todo", assignees: ["fuyou-lxm"]),
      issue(21, "Todo", assignees: ["roadray1999"])
    ]

    mixed_result = Plan.compute(mixed_issues, preloaded_threads, balanced_cfg)

    assert Enum.map(mixed_result.actions, &{&1.issue_ref, &1.worker}) == [
             {"Acme/PowerAgent#20", "kang"},
             {"Acme/PowerAgent#21", "ming"}
           ]
  end

  test "compute skips Todo with OPEN blocked_by dependencies, dispatches once CLOSED, and releases WIP on Blocked hold state" do
    config =
      build_config(2, %{
        "states" => %{
          "dispatch" => ["Todo"],
          "in_progress" => ["In Progress"],
          "resume" => ["Rework"],
          "hold" => ["In Review", "Test", "Blocked"],
          "terminal" => ["Done"]
        }
      })

    issues = [
      # Blocked hold state with idle thread -> releases slot (0 WIP)
      issue(1, "Blocked"),
      # Dispatch-state issue with an OPEN prerequisite -> held back (not dispatched, not skipped_capacity)
      issue(2, "Todo", blocked_by: [%{ref: "Acme/PowerAgent#1", number: 1, state: "OPEN"}]),
      # Dispatch-state issue whose prerequisites are all CLOSED -> dispatches normally
      issue(3, "Todo", blocked_by: [%{ref: "Acme/PowerAgent#99", number: 99, state: "CLOSED"}]),
      # Rework still resumes even if blocked_by has an OPEN entry (explicit human action)
      issue(4, "Rework",
        status_updated_at: "2026-12-09T10:00:00Z",
        blocked_by: [%{ref: "Acme/PowerAgent#1", number: 1, state: "OPEN"}]
      )
    ]

    threads = [
      %{managed: true, thread_id: "t-1", status: "idle", issue_ref: "Acme/PowerAgent#1"},
      %{
        managed: true,
        thread_id: "t-4",
        status: "idle",
        issue_ref: "Acme/PowerAgent#4",
        updated_at: ~U[2026-12-09 09:00:00Z]
      }
    ]

    result = Plan.compute(issues, threads, config)

    assert Enum.map(result.actions, &{&1.action, &1.issue_ref}) == [
             {"resume", "Acme/PowerAgent#4"},
             {"dispatch", "Acme/PowerAgent#3"}
           ]

    assert result.summary.running == 0
    assert result.summary.available_slots_before == 2
    assert result.summary.available_slots_after == 0
    assert result.summary.skipped_capacity == 0
  end

  defp merging_config(overrides \\ %{}) do
    config = build_config(4, overrides)
    states = Map.put(config.states, :merging, ["Merging"])
    %{config | states: states, state_roles: Map.put(config.state_roles, "merging", {:merging, "Merging"})}
  end

  defp merge_owner(number, overrides \\ %{}) do
    Map.merge(
      %{
        managed: true,
        thread_id: "lead-#{number}",
        status: "idle",
        issue_ref: "Acme/PowerAgent##{number}",
        updated_at: ~U[2026-12-09 09:00:00Z]
      },
      overrides
    )
  end

  test "Merging requires opt-in and resumes only the oldest approval cycle on its original worker" do
    issues = [
      issue(1, "Merging", status_updated_at: "2026-12-09T12:00:00Z"),
      issue(3, "Merging", status_updated_at: "2026-12-09T10:00:00Z"),
      issue(2, "Merging", status_updated_at: "2026-12-09T10:00:00Z")
    ]

    threads = Enum.map([1, 2, 3], &merge_owner/1)
    assert Plan.compute(issues, threads, build_config()).actions == []

    config = merging_config()
    plan = Plan.compute(issues, threads, config)
    assert [%{action: "resume", phase: "merging", thread_id: "lead-2"} = action] = plan.actions
    assert action.client_request_id == "merge:Acme/PowerAgent#2:2026-12-09T10:00:00Z"
    assert action.status_updated_at == "2026-12-09T10:00:00Z"
    assert plan.summary.resumed == 1
    assert Plan.compute(Enum.reverse(issues), threads, config) == plan
    assert Plan.compute(issues, threads, config) == plan

    hydrated = Plan.attach_tool_calls(plan, %{}, config, workflow_path: "/local/WORKFLOW.md")
    assert [%{tool_calls: [%{tool: "t3_thread_send", arguments: args}]}] = hydrated.actions
    assert args["threadId"] == "lead-2"
    assert args["mode"] == "queue"
    assert args["clientRequestId"] == action.client_request_id
    assert args["message"] =~ "original managed Lead thread lead-2"
    assert args["message"] =~ "WORKFLOW.md Merging contract"
    assert args["message"] =~ "authoritative merging guard from origin/master"
    assert args["message"] =~ "exact current candidate"
    assert args["message"] =~ "2026-12-09T10:00:00Z"
    assert args["message"] =~ "Never grant or fabricate approval or candidate metadata"
    assert args["message"] =~ "Do not introduce unapproved feature edits in Merging"
    assert args["message"] =~ "power-land only"
    assert args["message"] =~ "outcome is unknown, reconcile only"
    assert args["message"] =~ "Never advance to Done"
    assert args["message"] =~ ~s(symphony-t3 --workflow "/local/WORKFLOW.md")
    refute args["message"] =~ "claim In Progress"
  end

  test "Merging globally blocks on a later awakened, uncertain or interrupted owner" do
    issues = [
      issue(1, "Merging", status_updated_at: "2026-12-09T10:00:00Z"),
      issue(2, "Merging", status_updated_at: "2026-12-09T11:00:00Z")
    ]

    for overrides <- [
          %{status: "running"},
          %{status: "error"},
          %{status: "idle", updated_at: ~U[2026-12-09 11:00:01Z]},
          %{status: "idle", updated_at: ~U[2026-12-09 11:00:00Z]},
          %{updated_at: nil}
        ] do
      threads = [merge_owner(1), merge_owner(2, overrides)]
      result = Plan.compute(issues, threads, merging_config())

      assert Enum.any?(
               result.actions,
               &(&1.reason == "merging_outcome_pending" and &1.issue_ref == "Acme/PowerAgent#2" and
                   &1.thread_id == "lead-2")
             )

      refute Enum.any?(result.actions, &(&1.action == "resume"))
    end

    interrupted = merge_owner(2, %{updated_at: ~U[2026-12-09 11:30:00Z]})
    result = Plan.compute([hd(issues), issue(2, "Test")], [merge_owner(1), interrupted], merging_config())
    assert [%{action: "resume", issue_ref: "Acme/PowerAgent#1"}] = result.actions

    # Lead self-transitioned In Progress -> Merging: thread.updated_at is after status_updated_at,
    # but explicit last_merging_wake_at proves this cycle has not been woken yet.
    lead_enqueued = merge_owner(1, %{updated_at: ~U[2026-12-09 10:00:15Z], last_merging_wake_at: nil})
    woken_result = Plan.compute([hd(issues)], [lead_enqueued], merging_config())
    assert [%{action: "resume", phase: "merging", issue_ref: "Acme/PowerAgent#1"}] = woken_result.actions

    re_entered =
      merge_owner(1, %{
        updated_at: ~U[2026-12-09 10:00:15Z],
        last_merging_wake_at: ~U[2026-12-09 09:00:00Z]
      })

    assert [%{action: "resume", phase: "merging", issue_ref: "Acme/PowerAgent#1"}] =
             Plan.compute([hd(issues)], [re_entered], merging_config()).actions

    already_woken =
      merge_owner(1, %{
        updated_at: ~U[2026-12-09 10:00:15Z],
        last_merging_wake_at: ~U[2026-12-09 10:00:00Z]
      })

    assert [%{action: "report", reason: "merging_outcome_pending", issue_ref: "Acme/PowerAgent#1"}] =
             Plan.compute([hd(issues)], [already_woken], merging_config()).actions

    assert {:ok, [%{last_merging_wake_at: nil}]} =
             Plan.parse_threads(
               [
                 %{
                   "threadId" => "lead-1",
                   "status" => "idle",
                   "managed" => true,
                   "issue_ref" => "Acme/PowerAgent#1",
                   "issues" => [%{"scope" => "Acme/PowerAgent", "key" => "1"}],
                   "last_merging_wake_at" => nil
                 }
               ],
               merging_config()
             )

    assert {:ok, [%{last_merging_wake_at: ~U[2026-12-09 09:00:00Z]}]} =
             Plan.parse_threads(
               [
                 %{
                   "threadId" => "lead-1",
                   "status" => "idle",
                   "managed" => true,
                   "issue_ref" => "Acme/PowerAgent#1",
                   "issues" => [%{"scope" => "Acme/PowerAgent", "key" => "1"}],
                   "lastMergingWakeAt" => "2026-12-09T09:00:00Z"
                 }
               ],
               merging_config()
             )

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads(
               [
                 %{
                   "threadId" => "lead-1",
                   "status" => "idle",
                   "managed" => true,
                   "issue_ref" => "Acme/PowerAgent#1",
                   "issues" => [%{"scope" => "Acme/PowerAgent", "key" => "1"}],
                   "last_merging_wake_at" => "not-a-timestamp"
                 }
               ],
               merging_config()
             )
  end

  test "Merging fails closed on missing revision, missing or duplicate owners and conflicts, while using a dedicated global serial lane" do
    config = merging_config()
    candidate = issue(1, "Merging", status_updated_at: "2026-12-09T10:00:00Z")

    for revision <- [nil, "bad"] do
      result = Plan.compute([%{candidate | status_updated_at: revision}], [merge_owner(1)], config)
      assert [%{action: "report", reason: "merging_outcome_pending"}] = result.actions
    end

    for threads <- [
          [],
          [merge_owner(1), merge_owner(1, %{thread_id: "duplicate"})],
          [merge_owner(1, %{repair: :link})],
          [merge_owner(1, %{conflict: :missing_primary_link})]
        ] do
      result = Plan.compute([candidate], threads, config)
      refute Enum.any?(result.actions, &(&1.action in ["resume", "dispatch", "repair"]))
      assert Enum.any?(result.actions, &(&1.action == "report"))
    end

    full = merging_config(%{"max_concurrent_agents" => 1})
    result = Plan.compute([candidate, issue(2, "In Progress")], [merge_owner(1), merge_owner(2)], full)
    assert [%{action: "resume", phase: "merging", thread_id: "lead-1"}] = result.actions
    assert result.summary.resumed == 1
    assert result.summary.skipped_capacity == 0
    assert result.summary.available_slots_before == 0
    assert result.summary.available_slots_after == 0

    with_todo = merging_config(%{"max_concurrent_agents" => 2})

    mixed =
      Plan.compute(
        [candidate, issue(2, "In Progress"), issue(3, "Todo")],
        [merge_owner(1), merge_owner(2)],
        with_todo
      )

    assert [
             %{action: "resume", phase: "merging", thread_id: "lead-1"},
             %{action: "dispatch", issue_ref: "Acme/PowerAgent#3"}
           ] = mixed.actions

    assert mixed.summary.available_slots_before == 1
    assert mixed.summary.available_slots_after == 0
  end

  test "Merging across workers keeps one global lane and sends the original remote CLI contract" do
    config =
      merging_config(%{
        "workers" => [
          %{"id" => "local", "max_concurrent_agents" => 2},
          %{
            "id" => "remote",
            "environment_id" => "env-r",
            "t3_project_id" => "proj-r",
            "max_concurrent_agents" => 2,
            "cli_path" => "/remote/symphony-t3",
            "workflow_path" => "/remote/WORKFLOW.md"
          }
        ]
      })

    issues = [
      issue(1, "Merging", status_updated_at: "2026-12-09T10:00:00Z"),
      issue(2, "Merging", status_updated_at: "2026-12-09T11:00:00Z")
    ]

    threads = [merge_owner(1, %{worker: "remote"}), merge_owner(2, %{worker: "local"})]
    plan = Plan.compute(issues, threads, config)
    assert [%{action: "resume", worker: "remote"}] = plan.actions
    hydrated = Plan.attach_tool_calls(plan, %{}, config)
    assert [%{tool_calls: [%{arguments: args}]}] = hydrated.actions
    assert args["environmentId"] == "env-r"
    assert args["message"] =~ ~s(/remote/symphony-t3 --workflow "/remote/WORKFLOW.md")

    offline = Plan.compute(issues, threads, config, unavailable_workers: ["local"])
    assert [%{action: "report", reason: "merging_worker_unavailable"}] = offline.actions
    running = Plan.compute(issues, [hd(threads), merge_owner(2, %{worker: "local", status: "running"})], config)
    refute Enum.any?(running.actions, &(&1.action == "resume"))
  end

  test "Merging does not claim Rework and Rework still follows its existing resume protocol" do
    issues = [issue(1, "Merging", status_updated_at: "2026-12-09T10:00:00Z"), issue(2, "Rework")]
    threads = [merge_owner(1, %{updated_at: ~U[2026-12-09 10:00:01Z]}), merge_owner(2)]
    config = merging_config()
    plan = Plan.compute(issues, threads, config) |> Plan.attach_tool_calls(%{}, config)
    assert [%{action: "report"}, %{action: "resume", issue_ref: "Acme/PowerAgent#2", tool_calls: [call]}] = plan.actions
    assert call.arguments["message"] =~ "claim In Progress"
    refute call.arguments["message"] =~ "Merging contract"
  end

  test "Merging waits for a revoked merge owner in hold while allowing parallel development" do
    candidate = issue(2, "Merging", status_updated_at: "2026-12-09T10:00:00Z")
    config = merging_config()

    for state <- ["In Review", "Rework", "In Progress", "Todo", "Backlog"], status <- ["running", "error"] do
      withdrawn = issue(1, state, status_transition: %{previous_status: "Merging"})
      result = Plan.compute([withdrawn, candidate], [merge_owner(1, %{status: status}), merge_owner(2)], config)

      assert Enum.any?(
               result.actions,
               &(&1.action == "report" and &1.reason == "merging_hold_activity_pending" and
                   &1.issue_ref == "Acme/PowerAgent#1" and &1.thread_id == "lead-1")
             )

      refute Enum.any?(result.actions, &(&1.action == "resume"))
    end

    for state <- ["In Review", "Rework", "In Progress", "Todo", "Backlog", "Test"], status <- ["running", "error"] do
      ordinary = issue(1, state, status_transition: %{previous_status: "In Progress"})
      result = Plan.compute([ordinary, candidate], [merge_owner(1, %{status: status}), merge_owner(2)], config)
      assert Enum.any?(result.actions, &(&1.action == "resume" and &1.issue_ref == "Acme/PowerAgent#2"))
    end

    for state <- ["In Review", "Rework", "In Progress", "Todo", "Backlog", nil], status <- ["running", "error"] do
      result =
        Plan.compute([issue(1, state), candidate], [merge_owner(1, %{status: status}), merge_owner(2)], config)

      assert Enum.any?(result.actions, &(Map.get(&1, :reason) == "merging_hold_activity_pending"))
    end

    for status <- ["running", "error"] do
      test_stage =
        Plan.compute([issue(1, "Test"), candidate], [merge_owner(1, %{status: status}), merge_owner(2)], config)

      assert Enum.any?(test_stage.actions, &(&1.action == "resume" and &1.issue_ref == "Acme/PowerAgent#2"))
    end

    for state <- ["In Review", "In Progress"] do
      result = Plan.compute([issue(1, state), candidate], [merge_owner(1, %{status: "idle"}), merge_owner(2)], config)
      assert Enum.any?(result.actions, &(&1.action == "resume" and &1.issue_ref == "Acme/PowerAgent#2"))
    end

    filtered_cfg = merging_config(%{"assignees" => ["fuyou-lxm"]})

    foreign_first =
      issue(1, "Merging",
        status_updated_at: "2026-12-09T08:00:00Z",
        assignees: ["MenglingWang"]
      )

    owned_second =
      issue(2, "Merging",
        status_updated_at: "2026-12-09T10:00:00Z",
        assignees: ["fuyou-lxm"]
      )

    filtered_plan = Plan.compute([foreign_first, owned_second], [merge_owner(2)], filtered_cfg)

    assert [%{action: "resume", phase: "merging", issue_ref: "Acme/PowerAgent#2"}] = filtered_plan.actions

    reassigned_running_plan =
      Plan.compute(
        [foreign_first, owned_second],
        [merge_owner(1, %{status: "running"}), merge_owner(2)],
        filtered_cfg
      )

    assert [%{action: "report", reason: "merging_outcome_pending", issue_ref: "Acme/PowerAgent#1", thread_id: "lead-1"}] =
             reassigned_running_plan.actions

    reassigned_solo_plan =
      Plan.compute([foreign_first], [merge_owner(1, %{status: "running"})], filtered_cfg)

    assert [%{action: "report", reason: "merging_outcome_pending", issue_ref: "Acme/PowerAgent#1", thread_id: "lead-1"}] =
             reassigned_solo_plan.actions
  end

  defp qa_config do
    build_config(2, %{
      "assignees" => ["dev"],
      "states" => %{
        "dispatch" => ["Todo"],
        "in_progress" => ["In Progress"],
        "resume" => ["Rework"],
        "merging" => ["Merging"],
        "hold" => ["In Review", "Test", "QA"],
        "terminal" => ["Done"]
      }
    })
  end

  test "QA holds the original Lead, preserves merge safety and reports a bypassed handoff" do
    config = qa_config()
    item = issue(1, "QA", assignees: ["dev"], status_transition: %{previous_status: "Test"})
    assert %{actions: [], summary: %{running: 0}} = Plan.compute([item], [merge_owner(1)], config)
    next = issue(2, "Merging", assignees: ["dev"], status_updated_at: "2026-12-09T10:00:00Z")
    active = [merge_owner(1, %{status: "running"}), merge_owner(2)]
    assert [%{phase: "merging", thread_id: "lead-2"}] = Plan.compute([item, next], active, config).actions

    plan =
      Plan.compute([item, next], active, config)
      |> Plan.attach_tool_calls(%{}, config, workflow_path: "/current/WORKFLOW.md")

    assert [%{tool_calls: [wake]}] = plan.actions
    assert wake.arguments["message"] =~ "/current/WORKFLOW.md"
    assert wake.arguments["message"] =~ "real environment"
    assert wake.arguments["message"] =~ "--regression-archive"
    assert wake.arguments["message"] =~ "accepted copy with --require-pass"

    for bad <- [nil, %{previous_status: "Merging"}, %{previous_status: "Todo"}] do
      plan = Plan.compute([%{item | status_transition: bad}, next], active, config)
      assert [%{reason: "qa_handoff_unverified"}, %{reason: "merging_hold_activity_pending"}] = plan.actions
    end
  end

  test "trusted regression can finish Test while ordinary completions require QA" do
    config = %{qa_config() | test_completion_login: "QA-Bot"}

    closed = %{
      issue(1, "Done", issue_state: "CLOSED", status_transition: %{previous_status: "Test", closed_by: "qa-bot"})
      | state_reason: "COMPLETED"
    }

    run = [merge_owner(1)]
    assert [%{action: "release"}] = Plan.compute([closed], run, config).actions
    assert [%{reason: "qa_closure_mismatch"}] = Plan.compute([closed], run, qa_config()).actions

    for bad <- [
          %{closed | issue_state: "OPEN"},
          %{closed | state_reason: "NOT_PLANNED"},
          %{closed | state: "QA"},
          %{closed | status_transition: %{previous_status: "Merging", closed_by: "qa-bot"}},
          %{closed | status_transition: %{previous_status: "Test", closed_by: "developer"}},
          %{closed | status_transition: %{previous_status: "Test"}}
        ] do
      refute Enum.any?(Plan.compute([bad], run, config).actions, &(&1.action == "release"))
    end

    qa = %{closed | status_transition: %{previous_status: "QA"}}
    assert [%{action: "release"}] = Plan.compute([qa], run, config).actions
  end

  test "QA release needs a consistent close, with distinct cancellation handling" do
    config = qa_config()

    closed = %{
      issue(1, "Done", issue_state: "CLOSED", status_transition: %{previous_status: "QA"})
      | state_reason: "COMPLETED"
    }

    run = [merge_owner(1)]
    assert [%{action: "release"}] = Plan.compute([closed], run, config).actions

    for bad <- [
          issue(1, "Done"),
          %{closed | status_transition: nil},
          %{closed | status_transition: %{previous_status: "Test"}},
          %{closed | state: "QA"},
          %{closed | state_reason: nil},
          %{closed | state_reason: "NOT_PLANNED"}
        ] do
      assert [%{action: "report", reason: "qa_closure_mismatch"}] = Plan.compute([bad], run, config).actions
    end

    assert [%{action: "release"}] =
             Plan.compute([%{closed | state: "QA", state_reason: "NOT_PLANNED"}], run, config).actions

    assert [] = Plan.compute([closed], [], config).actions
  end

  test "Test returns bind the original Lead and claim to one observed Rework event" do
    config = %{qa_config() | budget_shadow: true}
    run = merge_owner(1)

    plan = fn id ->
      item =
        issue(1, "Rework",
          assignees: ["dev"],
          status_transition: %{id: id, previous_status: "Test"},
          status_updated_at: "2026-12-09T10:00:00Z"
        )

      Plan.compute([item], [run], config) |> Plan.attach_tool_calls(%{}, config)
    end

    disabled = qa_config()
    item = issue(1, "Rework", assignees: ["dev"], status_transition: %{id: "R1", previous_status: "Test"})
    [legacy] = Plan.compute([item], [run], disabled).actions
    refute Map.has_key?(legacy, :rework_event_id)
    first = plan.("PVTISC_test-1")
    assert [%{thread_id: "lead-1", rework_event_id: "PVTISC_test-1", tool_calls: [call]}] = first.actions
    assert call.arguments["clientRequestId"] == "resume:Acme/PowerAgent#1:PVTISC_test-1"
    assert call.arguments["message"] =~ ~s(--from "Rework" --to "In Progress" --from-event "PVTISC_test-1")
    assert call.arguments["message"] =~ "Shadow Arbiter advice never grants rounds"
    assert first == plan.("PVTISC_test-1")
    refute hd(first.actions).client_request_id == hd(plan.("PVTISC_test-2").actions).client_request_id

    for id <- [nil, "", "$(id)", "two\nlines"] do
      assert [%{action: "report", reason: "invalid_rework_event"}] = plan.(id).actions
    end
  end

  test "QA rework requires a unique owner and reports assignment drift" do
    item =
      issue(1, "Rework",
        assignees: ["dev"],
        status_updated_at: "2026-12-09T10:00:00Z",
        status_transition: %{previous_status: "QA"}
      )

    config = qa_config()
    run = merge_owner(1)
    assert [%{reason: "rework_assignee_mismatch"}] = Plan.compute([%{item | assignees: ["qa"]}], [run], config).actions

    assert [%{reason: "ambiguous_rework_owner"}] =
             Plan.compute([item], [run, %{run | thread_id: "second"}], config).actions

    plan = Plan.compute([item], [run], config)

    assert [
             %{
               action: "resume",
               thread_id: "lead-1",
               client_request_id: "resume:Acme/PowerAgent#1:2026-12-09T10:00:00Z"
             }
           ] = plan.actions

    assert [%{tool_calls: [call]}] = Plan.attach_tool_calls(plan, %{}, config).actions
    assert call.arguments["message"] =~ "QA"
    assert call.arguments["message"] =~ "new PR"
    refute call.arguments["message"] =~ "--from-event"

    assert [%{reason: "resume_unclaimed"}] =
             Plan.compute([item], [%{run | updated_at: ~U[2026-12-09 11:00:00Z]}], config).actions
  end
end
