defmodule SymphonyT3.MainTest do
  use ExUnit.Case, async: false

  test "CLI.main/1 emits single-line JSON and exits with mapped exit codes" do
    dir = Path.join(System.tmp_dir!(), "t3-main-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    for {args, expected_status, expected_ok} <- [
          {["--help"], 0, true},
          {["--workflow", Path.join(dir, "missing.md"), "doctor"], 2, false}
        ] do
      cover = Path.join(dir, "#{expected_status}.coverdata")

      {output, status} =
        System.cmd("mix", ["run", "--no-start", "test/support/cover_main.exs" | args],
          env: [{"T3_COVER_OUTPUT", cover}, {"ERL_FLAGS", "+S 2:2"}, {"MIX_ENV", "test"}]
        )

      assert status == expected_status
      lines = output |> String.trim() |> String.split("\n")
      assert length(lines) == 1
      assert %{"ok" => ^expected_ok} = Jason.decode!(hd(lines))

      if :cover.is_compiled(SymphonyT3.CLI) != false do
        assert :ok = :cover.import(String.to_charlist(cover))
      end
    end
  end
end
