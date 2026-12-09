{:ok, _} = :cover.start()
{:ok, SymphonyT3.CLI} = :cover.compile_beam(:code.which(SymphonyT3.CLI))

System.at_exit(fn _ ->
  cover_path = System.fetch_env!("T3_COVER_OUTPUT")
  :ok = :cover.export(String.to_charlist(cover_path))
end)

SymphonyT3.CLI.main(System.argv())
