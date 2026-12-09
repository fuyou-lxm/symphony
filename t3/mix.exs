defmodule SymphonyT3.MixProject do
  use Mix.Project

  def project do
    [
      app: :symphony_t3,
      version: "0.1.0",
      elixir: "~> 1.19",
      escript: [app: nil, main_module: SymphonyT3.CLI, name: "symphony-t3"],
      test_coverage: [summary: [threshold: 100]],
      test_ignore_filters: ["test/support/cover_main.exs"],
      dialyzer: [plt_add_apps: [:mix, :public_key, :symphony_elixir, :req, :jason]],
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger, :eex] ++ if(Mix.env() == :test, do: [:tools], else: [])]
  end

  defp deps do
    [
      {:symphony_elixir, path: "../elixir", runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: :dev, runtime: false}
    ]
  end
end
