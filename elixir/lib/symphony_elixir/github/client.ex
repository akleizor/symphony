defmodule SymphonyElixir.GitHub.Client do
  @moduledoc """
  Thin GitHub REST client for repository issue polling.
  """

  require Logger
  alias SymphonyElixir.Config
  alias SymphonyElixir.Tracker.Issue

  @etag_table :symphony_github_etags
  @default_api_url "https://api.github.com"
  @api_version "2022-11-28"
  @page_size 100
  @user_agent "symphony"

  @spec validate_settings(map()) :: :ok | {:error, term()}
  def validate_settings(tracker_settings) do
    with {:ok, _settings} <- settings(tracker_settings), do: :ok
  end

  @spec secret_environment_names(map()) :: [String.t()]
  def secret_environment_names(tracker_settings) do
    provider = provider_settings(tracker_settings)

    [
      "GITHUB_TOKEN",
      "GH_TOKEN",
      "GITHUB_ENTERPRISE_TOKEN",
      "GH_ENTERPRISE_TOKEN" | env_reference_names([provider["token"]])
    ]
    |> Enum.uniq()
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names) when is_list(state_names) do
    fetch_issues_by_states(state_names, Config.settings!().tracker, &perform_request/5)
  end

  @spec fetch_issues_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_ids(issue_ids) when is_list(issue_ids) do
    fetch_issues_by_ids(issue_ids, Config.settings!().tracker, &perform_request/5)
  end

  @spec fetch_issues_updated_since([String.t()], String.t()) ::
          {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_updated_since(state_names, since)
      when is_list(state_names) and is_binary(since) do
    fetch_issues_updated_since(state_names, since, Config.settings!().tracker, &perform_request/5)
  end

  @spec request(String.t(), String.t(), map(), term(), keyword()) ::
          {:ok, %{status: integer(), body: term()}} | {:error, term()}
  def request(method, path, params, body, opts \\ [])
      when is_binary(method) and is_binary(path) and is_map(params) and is_list(opts) do
    tracker_settings = Keyword.get_lazy(opts, :tracker_settings, fn -> Config.settings!().tracker end)
    request_fun = Keyword.get(opts, :request_fun, &perform_request/5)

    with {:ok, github_settings} <- settings(tracker_settings) do
      request_fun.(method, path, params, body, github_settings)
    end
  end

  @doc false
  @spec normalize_issue_for_test(map(), String.t()) :: Issue.t() | nil
  def normalize_issue_for_test(issue, repo) when is_map(issue) and is_binary(repo) do
    normalize_issue(issue, repo)
  end

  @doc false
  @spec fetch_issues_by_states_for_test([String.t()], map(), function()) ::
          {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states_for_test(state_names, tracker_settings, request_fun)
      when is_list(state_names) and is_map(tracker_settings) and is_function(request_fun, 5) do
    fetch_issues_by_states(state_names, tracker_settings, request_fun)
  end

  @doc false
  @spec perform_request_for_test(String.t(), String.t(), map(), term(), map()) :: {:ok, map()} | {:error, term()}
  def perform_request_for_test(method, path, params, body, settings),
    do: perform_request(method, path, params, body, settings)

  @doc false
  @spec fetch_issues_by_ids_for_test([String.t()], map(), function()) ::
          {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_ids_for_test(issue_ids, tracker_settings, request_fun)
      when is_list(issue_ids) and is_map(tracker_settings) and is_function(request_fun, 5) do
    fetch_issues_by_ids(issue_ids, tracker_settings, request_fun)
  end

  @doc false
  @spec fetch_issues_updated_since_for_test([String.t()], String.t(), map(), function()) ::
          {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_updated_since_for_test(state_names, since, tracker_settings, request_fun)
      when is_list(state_names) and is_binary(since) and is_map(tracker_settings) and
             is_function(request_fun, 5) do
    fetch_issues_updated_since(state_names, since, tracker_settings, request_fun)
  end

  defp fetch_issues_by_states(state_names, tracker_settings, request_fun) do
    normalized_states = state_names |> Enum.map(&normalize_state/1) |> MapSet.new()

    case github_state_query(normalized_states) do
      nil ->
        {:ok, []}

      state_query ->
        with {:ok, github_settings} <- settings(tracker_settings) do
          do_fetch_pages(github_settings, state_query, normalized_states, 1, request_fun, %{}, [])
        end
    end
  end

  defp fetch_issues_updated_since(state_names, since, tracker_settings, request_fun) do
    normalized_states = state_names |> Enum.map(&normalize_state/1) |> MapSet.new()

    case github_state_query(normalized_states) do
      nil ->
        {:ok, []}

      state_query ->
        with {:ok, github_settings} <- settings(tracker_settings) do
          do_fetch_pages(
            github_settings,
            state_query,
            normalized_states,
            1,
            request_fun,
            %{"since" => since},
            []
          )
        end
    end
  end

  defp fetch_issues_by_ids(issue_ids, tracker_settings, request_fun) do
    ids = Enum.uniq(issue_ids)

    case ids do
      [] ->
        {:ok, []}

      ids ->
        with {:ok, github_settings} <- settings(tracker_settings) do
          fetch_issue_ids(ids, github_settings, request_fun, terminal_state(tracker_settings), [])
        end
    end
  end

  defp do_fetch_pages(settings, state_query, requested_states, page, request_fun, extra_params, acc) do
    params =
      Map.merge(
        %{
          "state" => state_query,
          "per_page" => @page_size,
          "page" => page,
          "sort" => "created",
          "direction" => "asc"
        },
        extra_params
      )

    with {:ok, payload} <-
           request_with_settings(
             "GET",
             repository_issues_path(settings),
             params,
             nil,
             settings,
             request_fun,
             false
           ),
         true <- is_list(payload) or {:error, :github_unknown_payload} do
      issues = normalize_state_page(payload, settings.repo, requested_states)
      updated_acc = [issues | acc]

      if length(payload) < @page_size do
        {:ok, updated_acc |> Enum.reverse() |> List.flatten()}
      else
        do_fetch_pages(
          settings,
          state_query,
          requested_states,
          page + 1,
          request_fun,
          extra_params,
          updated_acc
        )
      end
    end
  end

  defp fetch_issue_ids([], _settings, _request_fun, _terminal_state, acc),
    do: {:ok, Enum.reverse(acc)}

  defp fetch_issue_ids([id | rest], settings, request_fun, terminal_state, acc) do
    with {:ok, issue_number} <- parse_issue_number(id),
         {:ok, payload} <-
           request_with_settings(
             "GET",
             repository_issue_path(settings, issue_number),
             %{},
             nil,
             settings,
             request_fun,
             true
           ) do
      case issue_id_refresh(payload, issue_number, settings.repo, terminal_state) do
        {:ok, nil} -> fetch_issue_ids(rest, settings, request_fun, terminal_state, acc)
        {:ok, issue} -> fetch_issue_ids(rest, settings, request_fun, terminal_state, [issue | acc])
        {:error, _reason} = error -> error
      end
    end
  end

  defp issue_id_refresh(:not_found, _issue_number, _repo, _terminal_state), do: {:ok, nil}

  # A deleted issue answers 410 Gone: report it terminal under the requested id.
  defp issue_id_refresh(:gone, issue_number, _repo, terminal_state) do
    log_terminal_refresh(issue_number, "the issue was deleted")
    {:ok, terminal_issue(issue_number, terminal_state)}
  end

  defp issue_id_refresh(%{} = raw_issue, issue_number, repo, terminal_state) do
    if transferred_issue?(raw_issue, issue_number, repo) do
      log_terminal_refresh(issue_number, "the issue moved to another repository")
      {:ok, terminal_issue(issue_number, terminal_state)}
    else
      case normalize_issue(raw_issue, repo) do
        %Issue{} = issue -> {:ok, issue}
        nil -> {:error, :github_unknown_payload}
      end
    end
  end

  defp issue_id_refresh(_payload, _issue_number, _repo, _terminal_state),
    do: {:error, :github_unknown_payload}

  # A transferred issue answers the old repository's path with a redirect to its new home, so the
  # payload carries the target repository's issue: a different issue number or repository. Reporting
  # it terminal under the requested id routes it through the orchestrator's existing terminal path:
  # the agent stops and the workspace is removed. A 404 stays missing so a lost token or permission
  # can never wipe a workspace.
  defp transferred_issue?(raw_issue, requested_number, repo) do
    raw_issue["number"] != requested_number or issue_in_another_repository?(raw_issue, repo)
  end

  defp issue_in_another_repository?(raw_issue, repo) do
    requested_repo = String.downcase(repo)

    Enum.any?(["repository_url", "html_url", "url"], fn field ->
      case issue_repository(raw_issue[field]) do
        nil -> false
        issue_repo -> String.downcase(issue_repo) != requested_repo
      end
    end)
  end

  defp issue_repository(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{path: path} when is_binary(path) ->
        path
        |> String.split("/", trim: true)
        |> repository_from_segments()

      _ ->
        nil
    end
  end

  defp issue_repository(_url), do: nil

  defp repository_from_segments([owner, repo, "issues", _number | _rest]),
    do: repository_name(owner, repo)

  defp repository_from_segments(segments) do
    case Enum.find_index(segments, &(&1 == "repos")) do
      nil ->
        nil

      index ->
        case Enum.slice(segments, index + 1, 2) do
          [owner, repo] -> repository_name(owner, repo)
          _ -> nil
        end
    end
  end

  defp repository_name(owner, repo) when is_binary(owner) and is_binary(repo),
    do: String.trim_trailing("#{owner}/#{repo}", ".git")

  defp repository_name(_owner, _repo), do: nil

  defp terminal_issue(issue_number, state) do
    %Issue{
      id: Integer.to_string(issue_number),
      identifier: "GH-#{issue_number}",
      state: state
    }
  end

  defp log_terminal_refresh(issue_number, reason) do
    Logger.info("GitHub issue no longer in this repository: issue_id=#{issue_number} issue_identifier=GH-#{issue_number} reason=#{reason}; treating it as terminal")
  end

  # The orchestrator stops a run only in a state its workflow calls terminal. A GitHub issue is
  # either open or closed, and closed is the only terminal state the adapter accepts.
  defp terminal_state(tracker_settings) do
    tracker_settings
    |> Map.get(:terminal_states)
    |> List.wrap()
    |> Enum.find_value("closed", fn state ->
      if present_string?(state), do: state |> String.trim() |> String.downcase()
    end)
  end

  defp normalize_state_page(payload, repo, requested_states) do
    issues = Enum.map(payload, &normalize_issue(&1, repo))
    malformed_count = Enum.count(issues, &is_nil/1)

    if malformed_count > 0 do
      Logger.warning("Dropping malformed GitHub issue records count=#{malformed_count}")
    end

    issues
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&MapSet.member?(requested_states, normalize_state(&1.state)))
  end

  defp normalize_issue(issue, repo) when is_map(issue) and is_binary(repo) do
    issue_number = issue["number"]
    state = issue["state"]

    labels = extract_labels(issue)

    if is_integer(issue_number) and issue_number > 0 and
         Enum.all?([issue["title"], state], &present_string?/1) do
      %Issue{
        id: Integer.to_string(issue_number),
        native_ref: native_ref(issue, repo),
        identifier: "GH-#{issue_number}",
        title: issue["title"],
        description: issue["body"],
        state: state,
        url: issue["html_url"],
        assignee_id: get_in(issue, ["assignee", "login"]),
        labels: labels,
        priority: label_priority(labels),
        blocked_by: [],
        # GitHub's own count of open native blockers ("blocked by"): the issue waits until each one closes
        dispatchable: not Map.has_key?(issue, "pull_request") and open_blockers(issue) == 0,
        created_at: parse_datetime(issue["created_at"]),
        updated_at: parse_datetime(issue["updated_at"])
      }
    end
  end

  defp normalize_issue(_issue, _repo), do: nil

  defp open_blockers(%{"issue_dependencies_summary" => %{"blocked_by" => n}}) when is_integer(n), do: n
  defp open_blockers(_issue), do: 0

  defp native_ref(issue, repo) do
    %{
      "id" => issue["id"],
      "node_id" => issue["node_id"],
      "number" => issue["number"],
      "repo" => repo
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
    |> case do
      empty when map_size(empty) == 0 -> nil
      ref -> ref
    end
  end

  defp extract_labels(%{"labels" => labels}) when is_list(labels) do
    labels
    |> Enum.flat_map(fn
      %{"name" => name} when is_binary(name) -> [name]
      name when is_binary(name) -> [name]
      _ -> []
    end)
    |> Enum.map(&(String.trim(&1) |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp extract_labels(_issue), do: []

  # A `priority:N` label (N 1..4, Linear's scale) feeds the orchestrator's dispatch order; the lowest N wins.
  defp label_priority(labels) do
    labels
    |> Enum.flat_map(fn
      "priority:" <> n when n in ["1", "2", "3", "4"] -> [String.to_integer(n)]
      _ -> []
    end)
    |> Enum.min(fn -> nil end)
  end

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp parse_datetime(_value), do: nil

  defp request_with_settings(method, path, params, body, settings, request_fun, allow_not_found) do
    case request_fun.(method, path, params, body, settings) do
      {:ok, %{status: status, body: payload}} when status in 200..299 ->
        {:ok, payload}

      {:ok, %{status: 404}} when allow_not_found ->
        {:ok, :not_found}

      {:ok, %{status: 410}} when allow_not_found ->
        {:ok, :gone}

      {:ok, %{status: status}} when is_integer(status) ->
        Logger.error("GitHub API request failed status=#{status} method=#{method} path=#{path}")
        {:error, {:github_api_status, status}}

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :github_unknown_payload}
    end
  end

  defp perform_request(method, path, params, body, settings) do
    with {:ok, request_method} <- request_method(method) do
      request_opts = [
        method: request_method,
        url: settings.api_url <> path,
        headers: github_headers(settings.token),
        params: params,
        connect_options: [timeout: 30_000]
      ]

      request_opts = if is_nil(body), do: request_opts, else: Keyword.put(request_opts, :json, body)

      key = {request_opts[:url], params, settings.token}
      cached = if request_method == :get, do: etag_lookup(key)

      request_opts
      |> with_etag(cached)
      |> Req.request()
      |> etag_response(key, cached)
    end
  end

  defp with_etag(request_opts, nil), do: request_opts

  defp with_etag(request_opts, {etag, _body}),
    do: Keyword.update!(request_opts, :headers, &[{"If-None-Match", etag} | &1])

  # a 304 does not count against GitHub's REST rate limit: every unchanged poll is free
  defp etag_response({:ok, %{status: 304}}, _key, {_etag, body}), do: {:ok, %{status: 200, body: body}}

  defp etag_response({:ok, %{status: 200} = response}, key, _cached) do
    case Req.Response.get_header(response, "etag") do
      [etag | _] -> etag_store(key, etag, response.body)
      [] -> :ok
    end

    {:ok, %{status: 200, body: response.body}}
  end

  defp etag_response({:ok, response}, _key, _cached), do: {:ok, %{status: response.status, body: response.body}}
  defp etag_response({:error, reason}, _key, _cached), do: {:error, {:github_api_request, reason}}

  @doc "Creates the ETag cache; the caller owns it, so call it from a process that lives as long as the app."
  @spec init_etag_cache() :: :ok
  def init_etag_cache do
    if :ets.whereis(@etag_table) == :undefined,
      do: :ets.new(@etag_table, [:named_table, :public, :set, read_concurrency: true])

    :ok
  end

  # no table (a test that never started the app): every request is a plain one
  defp etag_lookup(key) do
    with tid when tid != :undefined <- :ets.whereis(@etag_table),
         [{^key, etag, body}] <- :ets.lookup(tid, key) do
      {etag, body}
    else
      _ -> nil
    end
  end

  defp etag_store(key, etag, body) do
    if :ets.whereis(@etag_table) != :undefined, do: :ets.insert(@etag_table, {key, etag, body})
    :ok
  end

  defp settings(tracker_settings) when is_map(tracker_settings) do
    provider = provider_settings(tracker_settings)
    api_url = provider["api_url"] || @default_api_url
    repo = resolve_setting(provider["repo"], System.get_env("GITHUB_REPO"))
    token = resolve_setting(provider["token"], System.get_env("GITHUB_TOKEN"))

    cond do
      not valid_api_url?(api_url) -> {:error, :invalid_github_api_url}
      not present_string?(repo) -> {:error, :missing_github_repo}
      not valid_repo?(repo) -> {:error, :invalid_github_repo}
      not present_string?(token) -> {:error, :missing_github_token}
      true -> {:ok, %{api_url: String.trim_trailing(api_url, "/"), repo: repo, token: token}}
    end
  end

  defp provider_settings(%{provider: provider}) when is_map(provider), do: provider
  defp provider_settings(_tracker_settings), do: %{}

  defp resolve_setting(nil, fallback), do: normalize_string(fallback)

  defp resolve_setting("$" <> env_name, fallback) do
    if valid_env_name?(env_name) do
      normalize_string(System.get_env(env_name) || fallback)
    else
      nil
    end
  end

  defp resolve_setting(value, _fallback), do: normalize_string(value)

  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(_value), do: nil

  defp env_reference_names(values) do
    Enum.flat_map(values, fn
      "$" <> env_name when is_binary(env_name) -> if valid_env_name?(env_name), do: [env_name], else: []
      _ -> []
    end)
  end

  defp valid_env_name?(name), do: String.match?(name, ~r/^[A-Za-z_][A-Za-z0-9_]*$/)

  defp valid_api_url?(value) when is_binary(value) do
    case URI.parse(value) do
      %URI{scheme: "https", host: host} when is_binary(host) -> true
      _ -> false
    end
  end

  defp valid_api_url?(_value), do: false
  defp valid_repo?(repo) when is_binary(repo), do: String.match?(repo, ~r/^[^\s\/]+\/[^\s\/]+$/)
  defp valid_repo?(_repo), do: false

  defp repository_issues_path(settings), do: "/repos/#{encoded_repo(settings.repo)}/issues"

  defp repository_issue_path(settings, issue_number),
    do: "#{repository_issues_path(settings)}/#{issue_number}"

  defp encoded_repo(repo) do
    repo
    |> String.split("/", parts: 2)
    |> Enum.map_join("/", fn segment -> URI.encode(segment, &URI.char_unreserved?/1) end)
  end

  defp github_headers(token) do
    [
      {"Accept", "application/vnd.github+json"},
      {"Authorization", "Bearer #{token}"},
      {"X-GitHub-Api-Version", @api_version},
      {"User-Agent", @user_agent}
    ]
  end

  defp github_state_query(states) do
    has_open? = MapSet.member?(states, "open")
    has_closed? = MapSet.member?(states, "closed")

    cond do
      has_open? and has_closed? -> "all"
      has_open? -> "open"
      has_closed? -> "closed"
      true -> nil
    end
  end

  defp parse_issue_number(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when number > 0 -> {:ok, number}
      _ -> {:error, :invalid_github_issue_id}
    end
  end

  defp parse_issue_number(_value), do: {:error, :invalid_github_issue_id}

  defp request_method("GET"), do: {:ok, :get}
  defp request_method("POST"), do: {:ok, :post}
  defp request_method("PATCH"), do: {:ok, :patch}
  defp request_method("PUT"), do: {:ok, :put}
  defp request_method("DELETE"), do: {:ok, :delete}
  defp request_method(_method), do: {:error, :invalid_github_method}

  defp normalize_state(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize_state(_value), do: ""

  defp present_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_string?(_value), do: false
end
