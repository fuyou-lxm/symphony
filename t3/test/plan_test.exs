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
      issue_state: Keyword.get(opts, :issue_state, "OPEN"),
      state_reason: nil,
      assignees: Keyword.get(opts, :assignees, []),
      labels: [],
      project_item_id: "PVTI_#{number}",
      created_at: "2026-12-09T00:00:00Z",
      updated_at: Keyword.get(opts, :updated_at, "2026-12-09T01:00:00Z")
    }
  end

  test "parse_threads normalizes raw T3 statuses, URL refs, title fallback, and skips unrelated threads" do
    config = build_config()

    raw = [
      %{"thread_id" => "t-1", "status" => "queued", "issue_ref" => "acme/poweragent#10"},
      %{"thread_id" => "t-2", "status" => "completed", "title" => "[acme/poweragent#20] Add feature"},
      %{"thread_id" => "t-3", "status" => "failed", "issue_ref" => "https://github.com/acme/poweragent/issues/21"},
      %{"thread_id" => "t-4", "status" => "waiting", "issue_ref" => "other/repo#9", "title" => "[Acme/PowerAgent#22]"},
      %{"thread_id" => "t-5", "status" => "preparing", "issue_ref" => "ENG-123", "title" => "[Acme/PowerAgent#23]"},
      %{"thread_id" => "t-6", "status" => "idle", "issue_ref" => "", "title" => "[other/repo#5] Ignored"},
      %{"thread_id" => "t-7", "status" => "running", "issue_ref" => "other/repo#9"},
      %{"thread_id" => "t-8", "status" => "archived", "title" => "General scratch chat"}
    ]

    assert {:ok, threads} = Plan.parse_threads(raw, config)

    assert threads == [
             %{thread_id: "t-1", status: "running", issue_ref: "Acme/PowerAgent#10", updated_at: nil},
             %{thread_id: "t-2", status: "idle", issue_ref: "Acme/PowerAgent#20", updated_at: nil},
             %{thread_id: "t-3", status: "error", issue_ref: "Acme/PowerAgent#21", updated_at: nil},
             %{thread_id: "t-4", status: "running", issue_ref: "Acme/PowerAgent#22", updated_at: nil},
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

    assert threads == [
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

    assert {:error, :invalid_threads, _, %{thread_id: "t1"}} =
             Plan.parse_threads(
               [
                 %{"thread_id" => "t1", "status" => "idle", "issue_ref" => "Acme/PowerAgent#1"},
                 %{"threadId" => "t1", "status" => "running", "issue_ref" => "Acme/PowerAgent#2"}
               ],
               config
             )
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
      %{thread_id: "t-archived", status: "archived", issue_ref: "Acme/PowerAgent#10"},
      %{thread_id: "t-existing", status: "running", issue_ref: "Acme/PowerAgent#20"}
    ]

    result = Plan.compute(issues, threads, config)

    assert result.actions == [
             %{
               action: "dispatch",
               issue_ref: "Acme/PowerAgent#10",
               title: "[Acme/PowerAgent#10] First",
               url: "https://github.com/Acme/PowerAgent/issues/10",
               status: "Todo",
               client_request_id: "Acme/PowerAgent#10:re:1"
             },
             %{
               action: "dispatch",
               issue_ref: "Acme/PowerAgent#30",
               title: "[Acme/PowerAgent#30] Third",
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
    config = build_config(2)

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
      %{thread_id: "t-done-b", status: "idle", issue_ref: "Acme/PowerAgent#2"},
      %{thread_id: "t-done-a", status: "idle", issue_ref: "Acme/PowerAgent#2"},
      %{thread_id: "t-closed", status: "idle", issue_ref: "Acme/PowerAgent#1"},
      %{thread_id: "t-err", status: "error", issue_ref: "Acme/PowerAgent#13"},
      %{thread_id: "t-err-idle", status: "idle", issue_ref: "Acme/PowerAgent#13"},
      %{thread_id: "t-rework-running", status: "running", issue_ref: "Acme/PowerAgent#14"},
      %{thread_id: "t-5-z", status: "idle", issue_ref: "Acme/PowerAgent#5"},
      %{thread_id: "t-5-a", status: "idle", issue_ref: "Acme/PowerAgent#5"},
      %{thread_id: "t-7", status: "idle", issue_ref: "Acme/PowerAgent#7"}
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
             running: 1,
             max_concurrent_agents: 2,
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
      %{thread_id: "t-1", status: "idle", issue_ref: "Acme/PowerAgent#1"},
      %{thread_id: "t-2", status: "idle", issue_ref: "Acme/PowerAgent#2"},
      %{thread_id: "t-3-wedged", status: "idle", issue_ref: "Acme/PowerAgent#3"},
      %{thread_id: "t-orphan", status: "error", issue_ref: "Acme/PowerAgent#999"}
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
      %{thread_id: "t-1", status: "idle", issue_ref: "Acme/PowerAgent#1", updated_at: ~U[2026-12-09 10:05:00Z]},
      %{thread_id: "t-2", status: "idle", issue_ref: "Acme/PowerAgent#2", updated_at: ~U[2026-12-09 10:00:00Z]},
      %{thread_id: "t-3", status: "idle", issue_ref: "Acme/PowerAgent#3", updated_at: ~U[2026-12-09 09:55:00Z]},
      %{thread_id: "t-4", status: "idle", issue_ref: "Acme/PowerAgent#4", updated_at: ~U[2026-12-09 10:05:00Z]},
      %{thread_id: "t-5-err", status: "error", issue_ref: "Acme/PowerAgent#5", updated_at: ~U[2026-12-09 10:05:00Z]},
      %{thread_id: "t-5-idle", status: "idle", issue_ref: "Acme/PowerAgent#5", updated_at: ~U[2026-12-09 10:05:00Z]},
      %{thread_id: "t-6-run", status: "running", issue_ref: "Acme/PowerAgent#6", updated_at: ~U[2026-12-09 10:05:00Z]},
      %{thread_id: "t-6-idle", status: "idle", issue_ref: "Acme/PowerAgent#6", updated_at: ~U[2026-12-09 10:05:00Z]}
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
    config = build_config(5, %{"assignees" => ["fuyou-lxm", "roadray1999"]})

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
      %{thread_id: "t-2-wedged", status: "idle", issue_ref: "Acme/PowerAgent#2"},
      %{
        thread_id: "t-4-unclaimed",
        status: "idle",
        issue_ref: "Acme/PowerAgent#4",
        updated_at: ~U[2026-12-09 10:05:00Z]
      },
      %{thread_id: "t-5-idle", status: "idle", issue_ref: "Acme/PowerAgent#5", updated_at: ~U[2026-12-09 09:50:00Z]},
      %{thread_id: "t-6-err", status: "error", issue_ref: "Acme/PowerAgent#6"},
      %{thread_id: "t-7-done", status: "idle", issue_ref: "Acme/PowerAgent#7"},
      %{thread_id: "t-8-closed", status: "idle", issue_ref: "Acme/PowerAgent#8"},
      %{
        thread_id: "t-10-resume",
        status: "idle",
        issue_ref: "Acme/PowerAgent#10",
        updated_at: ~U[2026-12-09 09:50:00Z]
      },
      %{
        thread_id: "t-12-unclaimed",
        status: "idle",
        issue_ref: "Acme/PowerAgent#12",
        updated_at: ~U[2026-12-09 10:05:00Z]
      },
      %{thread_id: "t-13-wedged", status: "idle", issue_ref: "Acme/PowerAgent#13"},
      %{thread_id: "t-orphan", status: "error", issue_ref: "Acme/PowerAgent#999"}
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

    assert [%{action: "dispatch", issue_ref: "Acme/PowerAgent#9", title: "[Acme/PowerAgent#9] My Todo"}] =
             Enum.filter(result.actions, &(&1.action == "dispatch"))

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
          title: "[Acme/PowerAgent#4] Add V3+",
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

    assert String.contains?(
             res_args["message"],
             ~s(symphony-t3 issue status "Acme/PowerAgent#3" --from "Working" --to "Done")
           )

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

    assert disp.tool_calls == [
             %{
               tool: "t3_thread_launch",
               arguments: %{
                 "title" => "[Acme/PowerAgent#4] Add V3+",
                 "message" => "Rendered BRIEF for #4",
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
             }
           ]

    full_cfg =
      build_config(2, %{
        "t3_project_id" => "proj-komp-target",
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
      %{tool: "link_issue", arguments: full_link_args}
    ] = disp_full.tool_calls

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
  end
end
