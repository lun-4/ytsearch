defmodule YtSearch.QueryLabelTest do
  use ExUnit.Case, async: true

  import YtSearch.Repo.Instrumenter, only: [normalize_query: 1]

  test "collapses IN placeholder lists regardless of arity" do
    three = ~s{SELECT s0."id" FROM "slots_v3" AS s0 WHERE (s0."id" IN (?,?,?))}

    twenty_five =
      ~s{SELECT s0."id" FROM "slots_v3" AS s0 WHERE (s0."id" IN (#{Enum.join(List.duplicate("?", 25), ",")}))}

    assert normalize_query(three) == normalize_query(twenty_five)

    assert normalize_query(three) ==
             ~s{SELECT s0."id" FROM "slots_v3" AS s0 WHERE (s0."id" IN (...))}
  end

  test "single placeholder is left alone" do
    query = ~s{SELECT s0."id" FROM "slots_v3" AS s0 WHERE (s0."id" = ?)}
    assert normalize_query(query) == query
  end

  test "collapses the janitor's repeated OR groups" do
    group =
      ~s{(((unixepoch(s0."inserted_at") < ?) AND (s0."youtube_id" = ?)) AND (s0."language" = ?))}

    query =
      ~s{DELETE FROM "subtitles" AS s0 WHERE ((0)) OR } <>
        Enum.join(List.duplicate(group, 40), " OR ")

    assert normalize_query(query) ==
             ~s{DELETE FROM "subtitles" AS s0 WHERE ((0)) OR #{group}}
  end

  test "distinct OR branches are unchanged" do
    query = ~s{SELECT * FROM "a" WHERE (x = ?) OR (y = ?)}
    assert normalize_query(query) == query
  end

  test "truncates unbounded queries as a backstop" do
    query = "SELECT " <> String.duplicate("a", 500)
    result = normalize_query(query)
    assert byte_size(result) == 403
    assert String.ends_with?(result, "...")
  end

  test "fixed queries pass through untouched" do
    for query <- ["begin", "commit", "PRAGMA optimize;", "PRAGMA wal_checkpoint(TRUNCATE);"] do
      assert normalize_query(query) == query
    end
  end

  test "nil query becomes empty string" do
    assert normalize_query(nil) == ""
  end
end
