defmodule SymphonyT3.IssueRefTest do
  use ExUnit.Case, async: true

  alias SymphonyT3.Config
  alias SymphonyT3.IssueRef

  setup do
    {:ok, config} =
      Config.from_workflow(%{
        "t3" => %{
          "repository" => "Acme/PowerAgent",
          "project_id" => "PVT_1",
          "states" => %{"dispatch" => ["Todo"]}
        }
      })

    {:ok, config: config}
  end

  test "parses matching refs case-insensitively into canonical repository casing", %{config: config} do
    assert {:ok, %{owner: "Acme", repo: "PowerAgent", number: 42, ref: "Acme/PowerAgent#42"}} =
             IssueRef.parse("acme/poweragent#42", config)
  end

  test "returns not_found for valid refs targeting a different repository", %{config: config} do
    assert {:error, :not_found} = IssueRef.parse("other/repo#42", config)
    assert {:error, :not_found} = IssueRef.parse("Acme/OtherRepo#42", config)
  end

  test "returns usage for malformed issue reference syntax", %{config: config} do
    for invalid <- ["", "42", "#42", "Acme/PowerAgent", "Acme/PowerAgent#0", "Acme/PowerAgent#-1", "a/b/c#1", "a/b#x"] do
      assert {:error, :usage} = IssueRef.parse(invalid, config)
    end
  end

  test "parses GitHub issue URLs case-insensitively and rejects non-matching or malformed URLs", %{config: config} do
    assert {:ok, %{owner: "Acme", repo: "PowerAgent", number: 42, ref: "Acme/PowerAgent#42"}} =
             IssueRef.parse_url("https://github.com/acme/poweragent/issues/42#issuecomment-1", config)

    assert {:error, :not_found} = IssueRef.parse_url("https://github.com/other/repo/issues/42", config)
    assert {:error, :usage} = IssueRef.parse_url("https://github.com/Acme/PowerAgent/pull/42", config)
    assert {:error, :usage} = IssueRef.parse_url("not-a-url", config)
  end

  test "extracts leading bracketed issue reference from T3 thread titles" do
    assert {:ok, "Acme/PowerAgent#42"} = IssueRef.extract_from_title("[Acme/PowerAgent#42] Fix race")
    assert {:ok, "Acme/PowerAgent#7"} = IssueRef.extract_from_title("  [Acme/PowerAgent#7]")
    assert :error = IssueRef.extract_from_title("Fix race [Acme/PowerAgent#42]")
    assert :error = IssueRef.extract_from_title("[invalid] Fix race")
    assert :error = IssueRef.extract_from_title(nil)
  end
end
