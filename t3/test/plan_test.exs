defmodule SymphonyT3.PlanTest do
  use ExUnit.Case, async: true

  alias SymphonyT3.Config
  alias SymphonyT3.Plan

  defp build_config(max_concurrent \\ 2) do
    {:ok, config} =
      Config.from_workflow(%{
        "t3" => %{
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
      })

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
      issue_state: Keyword.get(opts, :issue_state, "OPEN"),
      state_reason: nil,
      labels: [],
      project_item_id: "PVTI_#{number}",
      created_at: "2026-12-09T00:00:00Z",
      updated_at: Keyword.get(opts, :updated_at, "2026-12-09T01:00:00Z")
    }
  end

  test "parse_threads normalizes matching refs from explicit issue_ref or title and skips unrelated threads" do
    config = build_config()

    raw = [
      %{"thread_id" => "t-1", "status" => "running", "issue_ref" => "acme/poweragent#10"},
      %{"thread_id" => "t-2", "status" => "idle", "title" => "[acme/poweragent#20] Add feature"},
      %{"thread_id" => "t-3", "status" => "idle", "issue_ref" => "", "title" => "[other/repo#5] Ignored"},
      %{"thread_id" => "t-4", "status" => "running", "issue_ref" => "other/repo#9"},
      %{"thread_id" => "t-5", "status" => "archived", "title" => "General scratch chat"}
    ]

    assert {:ok, threads} = Plan.parse_threads(raw, config)

    assert threads == [
             %{thread_id: "t-1", status: "running", issue_ref: "Acme/PowerAgent#10"},
             %{thread_id: "t-2", status: "idle", issue_ref: "Acme/PowerAgent#20"}
           ]
  end

  test "parse_threads rejects invalid JSON structures, duplicate thread_ids, bad statuses, and bad refs" do
    config = build_config()

    assert {:error, :invalid_threads, _, _} = Plan.parse_threads(%{}, config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads(["bad"], config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([%{"status" => "idle"}], config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([%{"thread_id" => "  ", "status" => "idle"}], config)
    assert {:error, :invalid_threads, _, _} = Plan.parse_threads([%{"thread_id" => "t1", "status" => "paused"}], config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads([%{"thread_id" => "t1", "status" => "idle", "issue_ref" => 123}], config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads([%{"thread_id" => "t1", "status" => "idle", "title" => 123}], config)

    assert {:error, :invalid_threads, _, _} =
             Plan.parse_threads([%{"thread_id" => "t1", "status" => "idle", "issue_ref" => "malformed"}], config)

    assert {:error, :invalid_threads, _, %{thread_id: "t1"}} =
             Plan.parse_threads(
               [
                 %{"thread_id" => "t1", "status" => "idle", "issue_ref" => "Acme/PowerAgent#1"},
                 %{"thread_id" => "t1", "status" => "running", "issue_ref" => "Acme/PowerAgent#2"}
               ],
               config
             )
  end

  test "compute enforces dispatch, concurrency cap, existing thread dedup, and archived thread ignore" do
    config = build_config(2)

    issues = [
      issue(30, "Todo", title: "Third"),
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
               client_request_id: "Acme/PowerAgent#10"
             }
           ]

    assert result.summary == %{
             running: 1,
             max_concurrent_agents: 2,
             available_slots_before: 1,
             available_slots_after: 0,
             dispatched: 1,
             resumed: 0,
             released: 0,
             reported: 0,
             skipped_capacity: 2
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

  test "compute uses 'none' fallback in resume client_request_id when updated_at is nil" do
    config = build_config(1)
    issues = [issue(1, "Rework", updated_at: nil), issue(2, "Rework", updated_at: "2026-12-09T02:00:00Z")]
    threads = [%{thread_id: "t-1", status: "idle", issue_ref: "Acme/PowerAgent#1"}]

    result = Plan.compute(issues, threads, config)

    assert [
             %{
               action: "resume",
               issue_ref: "Acme/PowerAgent#1",
               thread_id: "t-1",
               client_request_id: "resume:Acme/PowerAgent#1:none"
             }
           ] = Enum.filter(result.actions, &(&1.action == "resume"))
  end
end
